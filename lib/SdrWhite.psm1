# SdrWhite.psm1 — 外接 HDR 屏 SDR 白电平写入通道（CCD / DisplayConfigSetDeviceInfo）
#
# 通道出处（不是推测，逐字段核对过公开源码）：
#   Monitorian（emoacht/Monitorian，Source/Monitorian.Core/Models/Monitor/DisplayConfig.cs）
#   与 Twinkle Tray（xanderfrangos/twinkle-tray，windows-hdr 模块）都用同一未文档化命令：
#     DISPLAYCONFIG_DEVICE_INFO_SET_SDR_WHITE_LEVEL = 0xFFFFFFEE（公开 wingdi.h 只到 GET=11）
#     结构 = DISPLAYCONFIG_DEVICE_INFO_HEADER(20B) + uint SDRWhiteLevel + byte flag(=1)，
#     自然对齐后 Marshal.SizeOf=28B（Monitorian 传的也是这个值，实测一致）
#     数值 = nits / 80 * 1000（1000 → 80 nits，与 GET_SDR_WHITE_LEVEL 同一换算）
#   它改的正是 Windows「HDR → SDR 内容亮度」滑杆背后的驱动状态：HDR 输出模式下
#   显卡对 SDR 内容（桌面/绝大多数应用）的输出幅度。与面板 OSD 背光正交，
#   外接屏 OSD 在 HDR 下锁死也不影响本通道。
#
# 与 NvAPI 通道的关系：公开 NvAPI 无 HDR 亮度滑杆写入入口（见 说明.md 的 16 条 Disp_* 核对），
#   本通道是外接 HDR 屏的第一候选；DDC/CI 退为非 HDR 模式下的备选。
#
# 失败分类原则（与 DdcCi.psm1 一致）：
#   NOT_SUPPORTED(50)  → 驱动/屏不支持（真结论，可回退 DDC）
#   INVALID_PARAM(87)  → 参数/结构问题（多半是代码或拓扑对账错了，不是屏的错）
#   READBACK_MISMATCH  → 写后轮询回读仍不符（生效慢或驱动拒绝，透出 Attempts 供区分）
#   绝不把"查不了"说成"不支持"。

$SdrWhiteCSharp = @'
using System;
using System.Runtime.InteropServices;

public static class SdrWhiteNative {
    [StructLayout(LayoutKind.Sequential)] public struct HEADER {
        public int type; public uint size; public uint luidLow; public int luidHigh; public uint id;
    }
    [StructLayout(LayoutKind.Sequential)] public struct GET_WHITE {
        public HEADER header; public uint raw;
    }
    [StructLayout(LayoutKind.Sequential)] public struct SET_WHITE {
        public HEADER header; public uint raw; public byte flag;
    }
    [DllImport("user32.dll")] public static extern int DisplayConfigGetDeviceInfo(ref GET_WHITE info);
    [DllImport("user32.dll")] public static extern int DisplayConfigSetDeviceInfo(ref SET_WHITE info);

    public static int Get(uint luidLow, int luidHigh, uint targetId, out uint raw) {
        GET_WHITE g = new GET_WHITE();
        g.header.type = 11; // DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL（公开文档值）
        g.header.size = (uint)Marshal.SizeOf(typeof(GET_WHITE));
        g.header.luidLow = luidLow; g.header.luidHigh = luidHigh; g.header.id = targetId;
        int rc = DisplayConfigGetDeviceInfo(ref g);
        raw = g.raw;
        return rc;
    }
    public static int Set(uint luidLow, int luidHigh, uint targetId, uint raw) {
        SET_WHITE s = new SET_WHITE();
        s.header.type = unchecked((int)0xFFFFFFEE); // SET_SDR_WHITE_LEVEL（未文档化，Monitorian/TwinkleTray 实证）
        s.header.size = (uint)Marshal.SizeOf(typeof(SET_WHITE)); // 28（自然对齐）
        s.header.luidLow = luidLow; s.header.luidHigh = luidHigh; s.header.id = targetId;
        s.raw = raw;
        s.flag = 1; // Monitorian 固定传 1；含义未文档化，照抄实证值，不猜
        return DisplayConfigSetDeviceInfo(ref s);
    }
    public static int SetStructSize() { return Marshal.SizeOf(typeof(SET_WHITE)); }
}
'@

if (-not ('SdrWhiteNative' -as [type])) {
  $swErr = $null
  Add-Type -TypeDefinition $SdrWhiteCSharp -ReferencedAssemblies 'System','System.Core' -ErrorAction SilentlyContinue -ErrorVariable swErr
  if (-not ('SdrWhiteNative' -as [type])) {
    $detail = if ($swErr) { ($swErr | ForEach-Object { "$_" }) -join ' | ' } else { '未知编译错误' }
    throw "SdrWhite 桥接层编译失败（BRIDGE_FAIL，改代码而不是换线）：$detail"
  }
}

function Get-SdrWhiteLevel {
  <# 读当前 SDR 白电平。返回 @{ Ok; Raw; Nits; Err; ErrName } #>
  param([uint32]$LuidLow, [int]$LuidHigh, [uint32]$TargetId)
  $raw = [uint32]0
  $rc = [SdrWhiteNative]::Get($LuidLow, $LuidHigh, $TargetId, [ref]$raw)
  if ($rc -ne 0) {
    return @{ Ok = $false; Raw = 0; Nits = 0.0; Err = $rc; ErrName = (Get-SdrWhiteErrName $rc) }
  }
  return @{ Ok = $true; Raw = $raw; Nits = [Math]::Round($raw / 1000.0 * 80.0, 2); Err = 0; ErrName = '' }
}

function Get-SdrWhiteErrName {
  param([int]$Err)
  switch ($Err) {
    0  { 'OK' }
    50 { 'NOT_SUPPORTED' }      # ERROR_NOT_SUPPORTED：驱动/屏不支持该命令
    87 { 'INVALID_PARAM' }      # ERROR_INVALID_PARAMETER：id/LUID/结构问题
    default { "WIN32_$Err" }
  }
}

function Set-SdrWhiteLevel {
  <# 写 SDR 白电平（nits），写后轮询回读（最多 16×50ms，DDC 通道同款教训：
     写完立即读会拿到旧值，一个假阴性丢的是整条通道）。
     返回 @{ Ok; Err; ErrName; Detail; Attempts; ReadBackNits } #>
  param([uint32]$LuidLow, [int]$LuidHigh, [uint32]$TargetId, [double]$Nits)
  if ($Nits -le 0) { return @{ Ok = $false; Err = -1; ErrName = 'BAD_NITS'; Detail = "nits=$Nits 非法"; Attempts = 0; ReadBackNits = 0 } }
  $targetRaw = [uint32][Math]::Round($Nits / 80.0 * 1000.0, [MidpointRounding]::AwayFromZero)
  $rc = [SdrWhiteNative]::Set($LuidLow, $LuidHigh, $TargetId, $targetRaw)
  if ($rc -ne 0) {
    $name = Get-SdrWhiteErrName $rc
    return @{ Ok = $false; Err = $rc; ErrName = $name; Detail = "SetDeviceInfo 返回 $rc ($name)"; Attempts = 0; ReadBackNits = 0 }
  }
  # 轮询回读
  $attempts = 0
  for ($i = 0; $i -lt 16; $i++) {
    $attempts++
    Start-Sleep -Milliseconds 50
    $g = Get-SdrWhiteLevel -LuidLow $LuidLow -LuidHigh $LuidHigh -TargetId $TargetId
    if ($g.Ok -and $g.Raw -eq $targetRaw) {
      return @{ Ok = $true; Err = 0; ErrName = ''; Detail = "raw=$targetRaw 回读一致"; Attempts = $attempts; ReadBackNits = $g.Nits }
    }
  }
  $rb = if ($g.Ok) { "$($g.Nits) nits (raw=$($g.Raw))" } else { "读失败 $($g.ErrName)" }
  return @{ Ok = $false; Err = -2; ErrName = 'READBACK_MISMATCH'; Detail = "目标 raw=$targetRaw，轮询 $attempts 次后回读 $rb"; Attempts = $attempts; ReadBackNits = $(if ($g.Ok) { $g.Nits } else { 0 }) }
}

function Invoke-SdrWhiteAdjust {
  <# 外接屏 HDR 白电平调节的完整判断+执行（放模块里而不是主循环内联，
     保证没有摄像头也能被合成拓扑单测到 —— 本项目既有教训）。
     -Display 传 Get-DisplaySnapshot 的单条 hashtable。
     返回 @{ Handled; Log; Level; Toast }：
       Handled=$true  本通道已处理（成功 / 已按状态节流报告），主循环不再走后续通道
       Handled=$false 本通道不适用（非 HDR / NOT_SUPPORTED），主循环可回退 DDC #>
  param($Display, [double]$Norm, $Map, $Range, [double]$DeadNits = 8, [double]$BiasNits = 0,
        [switch]$BiasChanged, [switch]$DryRun, [string]$Label = '外接屏', $State)
  if (-not $Display) { return @{ Handled = $false; Log = $null; Level = 'debug'; Toast = $null } }
  if ([int]$Display.ActiveColorMode -ne 2) {
    return @{ Handled = $false; Log = $null; Level = 'debug'; Toast = $null }   # 非 HDR，交给 DDC
  }
  $baseNits = [double](Convert-NormalizedToNits -Norm $Norm -Map $Map -Range $Range)
  # 界面偏好整体平移工作点，并夹在驱动实测可写区间 80–480 nits
  $nits = [int][Math]::Round([Math]::Max(80.0, [Math]::Min(480.0, $baseNits + $BiasNits)))
  $deadEff = if ($BiasChanged) { 0.0 } else { $DeadNits }
  $last = $State.ExtNits
  if ($null -ne $last -and [Math]::Abs($nits - [double]$last) -lt $deadEff) {
    return @{ Handled = $true; BaseNits = $baseNits; Log = "$Label 白电平跳过（差值 < 死区 $deadEff nits）"; Level = 'debug'; Toast = $null }
  }
  if ($DryRun) {
    return @{ Handled = $true; BaseNits = $baseNits; Log = "[DryRun] $Label HDR 白电平 → $nits nits（targetId=$($Display.TargetId)）"; Level = 'info'; Toast = $null }
  }
  $r = Set-SdrWhiteLevel -LuidLow ([uint32]$Display.AdapterLuidLow) -LuidHigh ([int]$Display.AdapterLuidHigh) -TargetId ([uint32]$Display.TargetId) -Nits $nits
  if ($r.Ok) {
    $State.ExtNits = $nits
    $State.SdrWhiteState = $null
    return @{ Handled = $true; BaseNits = $baseNits; Log = "$Label HDR 白电平 → $nits nits（回读 $($r.ReadBackNits)，$($r.Attempts) 次）"; Level = 'info'; Toast = $null }
  }
  if ($r.ErrName -eq 'NOT_SUPPORTED') {
    # 真不支持：让主循环回退 DDC。只报一次。
    if ($State.SdrWhiteState -ne 'NOT_SUPPORTED') {
      $State.SdrWhiteState = 'NOT_SUPPORTED'
      return @{ Handled = $false; BaseNits = $baseNits; Log = "$Label CCD 白电平通道 NOT_SUPPORTED，回退 DDC/CI"; Level = 'info'; Toast = $null }
    }
    return @{ Handled = $false; Log = $null; Level = 'debug'; Toast = $null }
  }
  # 其他失败：本通道认领（Handled=true），按状态节流，不每轮刷屏
  $newState = "$($r.ErrName)"
  if ($State.SdrWhiteState -ne $newState) {
    $State.SdrWhiteState = $newState
    return @{ Handled = $true; Log = "$Label 白电平写入失败 [$($r.ErrName)]：$($r.Detail)"; Level = 'error';
              Toast = @{ Title = '外接屏白电平写入失败'; Message = "$Label：$($r.Detail)。内置屏不受影响。"; Kind = 'warning' } }
  }
  return @{ Handled = $true; Log = $null; Level = 'debug'; Toast = $null }
}

Export-ModuleMember -Function Get-SdrWhiteLevel, Set-SdrWhiteLevel, Get-SdrWhiteErrName, Invoke-SdrWhiteAdjust