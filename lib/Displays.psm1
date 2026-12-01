# Displays.psm1 — 显示拓扑查询（QDC）+ 内置屏 WMI 亮度控制
# 实测结论（实测-11-23）：
#   - QueryDisplayConfig 在此系统 (25H2 build 26220) 只有 flags=2(活动路径)/1(数据库) 合法，0 会返回 87
#   - 内置屏: outTech=11 (DP Embedded) 2560x1600@240, EDID product 0x0B8B (BOE0B8B), WMI 可调背光
#   - 外接屏: 示例 outTech=5 (HDMI), 4K 高刷, EDID 厂商/产品号, HDR 激活
#   - SDR 白电平 (DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL, type=11): raw/1000*80 = nits

$QdcCSharp = @'
using System;
using System.Runtime.InteropServices;

public static class QdcNative {
    [StructLayout(LayoutKind.Sequential)] public struct LUID { public uint Low; public int High; }
    [StructLayout(LayoutKind.Sequential)] public struct RATIONAL { public uint Num, Den; }
    [StructLayout(LayoutKind.Sequential)] public struct SIZE2D { public uint cx, cy; }
    [StructLayout(LayoutKind.Sequential)] public struct POINTL { public int x, y; }
    [StructLayout(LayoutKind.Sequential)] public struct VIDEO_SIGNAL_INFO {
        public ulong pixelRate; public RATIONAL hSyncFreq, vSyncFreq;
        public SIZE2D activeSize, totalSize; public uint videoStandard; public int scanLineOrdering;
    }
    [StructLayout(LayoutKind.Sequential)] public struct TARGET_MODE { public VIDEO_SIGNAL_INFO info; }
    [StructLayout(LayoutKind.Sequential)] public struct SOURCE_MODE {
        public uint width, height; public int pixelFormat; public POINTL position;
    }
    [StructLayout(LayoutKind.Explicit)] public struct MODE_INFO_UNION {
        [FieldOffset(0)] public TARGET_MODE target;
        [FieldOffset(0)] public SOURCE_MODE source;
    }
    [StructLayout(LayoutKind.Sequential)] public struct MODE_INFO {
        public int infoType; public uint id; public LUID adapterId; public MODE_INFO_UNION u;
    }
    [StructLayout(LayoutKind.Sequential)] public struct PATH_SOURCE_INFO {
        public LUID adapterId; public uint id; public uint modeInfoIdx; public uint statusFlags;
    }
    [StructLayout(LayoutKind.Sequential)] public struct PATH_TARGET_INFO {
        public LUID adapterId; public uint id; public uint modeInfoIdx;
        public int outputTechnology; public int rotation; public int scaling;
        public RATIONAL refreshRate; public int scanLineOrdering;
        public int targetAvailable; public uint statusFlags;
    }
    [StructLayout(LayoutKind.Sequential)] public struct PATH_INFO {
        public PATH_SOURCE_INFO sourceInfo; public PATH_TARGET_INFO targetInfo; public uint flags;
    }
    [StructLayout(LayoutKind.Sequential)] public struct DEVICE_INFO_HEADER {
        public int type; public uint size; public LUID adapterId; public uint id;
    }
    [StructLayout(LayoutKind.Sequential)] public struct GET_ACINFO2 {
        public DEVICE_INFO_HEADER header; public uint flags; public int colorEncoding;
        public uint bitsPerColorChannel; public int activeColorMode;
    }
    [StructLayout(LayoutKind.Sequential)] public struct SDR_WHITE {
        public DEVICE_INFO_HEADER header; public uint sdrWhiteLevel;
    }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] public struct TARGET_NAME {
        public DEVICE_INFO_HEADER header; public uint flags; public int outputTechnology;
        public ushort edidManu, edidProduct; public uint connectorInstance;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=64)] public string friendly;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string devicePath;
    }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] public struct SOURCE_NAME {
        public DEVICE_INFO_HEADER header;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string viewGdi;
    }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] public struct ADAPTER_NAME {
        public DEVICE_INFO_HEADER header;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string adapterDevicePath;
    }

    [DllImport("user32.dll")] public static extern int GetDisplayConfigBufferSizes(uint flags, out uint pathCount, out uint modeCount);
    [DllImport("user32.dll")] public static extern int QueryDisplayConfig(uint flags, ref uint pathCount, [Out] PATH_INFO[] paths, ref uint modeCount, [Out] MODE_INFO[] modes, IntPtr reserved);
    [DllImport("user32.dll")] public static extern int DisplayConfigGetDeviceInfo(ref GET_ACINFO2 info);
    [DllImport("user32.dll")] public static extern int DisplayConfigGetDeviceInfo(ref SDR_WHITE info);
    [DllImport("user32.dll")] public static extern int DisplayConfigGetDeviceInfo(ref TARGET_NAME info);
    [DllImport("user32.dll")] public static extern int DisplayConfigGetDeviceInfo(ref SOURCE_NAME info);
    [DllImport("user32.dll")] public static extern int DisplayConfigGetDeviceInfo(ref ADAPTER_NAME info);

    // 一次性返回所有活动路径的完整快照（每屏一条 PSCustomObject）
    public static System.Collections.Generic.List<object> Snapshot() {
        var list = new System.Collections.Generic.List<object>();
        uint pc, mc;
        int rc = GetDisplayConfigBufferSizes(2, out pc, out mc);
        if (rc != 0) rc = GetDisplayConfigBufferSizes(4, out pc, out mc); // 兜底
        if (rc != 0) return list;
        PATH_INFO[] paths = new PATH_INFO[pc];
        MODE_INFO[] modes = new MODE_INFO[mc];
        rc = QueryDisplayConfig(2, ref pc, paths, ref mc, modes, IntPtr.Zero);
        if (rc != 0) rc = QueryDisplayConfig(4, ref pc, paths, ref mc, modes, IntPtr.Zero);
        if (rc != 0) return list;
        for (int i = 0; i < pc; i++) {
            var p = paths[i];
            if ((p.flags & 1) == 0) continue;                       // 只要 ACTIVE 路径
            if (p.targetInfo.targetAvailable == 0) continue;
            int ti = (int)(p.targetInfo.modeInfoIdx & 0xFFFF);
            int si = (int)(p.sourceInfo.modeInfoIdx & 0xFFFF);
            int w = 0, h = 0, x = 0, y = 0; double hz = 0;
            if (si >= 0 && si < mc && modes[si].infoType == 1) {
                x = modes[si].u.source.position.x; y = modes[si].u.source.position.y;
                w = (int)modes[si].u.source.width; h = (int)modes[si].u.source.height;
            }
            if (ti >= 0 && ti < mc && modes[ti].infoType == 2) {
                var v = modes[ti].u.target.info;
                w = (int)v.activeSize.cx; h = (int)v.activeSize.cy;
                hz = (double)v.vSyncFreq.Num / Math.Max(1, v.vSyncFreq.Den);
            }
            TARGET_NAME tn = new TARGET_NAME();
            tn.header.type = 2; tn.header.size = (uint)Marshal.SizeOf(typeof(TARGET_NAME));
            tn.header.adapterId = p.targetInfo.adapterId; tn.header.id = p.targetInfo.id;
            DisplayConfigGetDeviceInfo(ref tn);
            SOURCE_NAME sn = new SOURCE_NAME();
            sn.header.type = 1; sn.header.size = (uint)Marshal.SizeOf(typeof(SOURCE_NAME));
            sn.header.adapterId = p.sourceInfo.adapterId; sn.header.id = p.sourceInfo.id;
            DisplayConfigGetDeviceInfo(ref sn);
            ADAPTER_NAME an = new ADAPTER_NAME();
            an.header.type = 4; an.header.size = (uint)Marshal.SizeOf(typeof(ADAPTER_NAME));
            an.header.adapterId = p.targetInfo.adapterId; an.header.id = 0;
            DisplayConfigGetDeviceInfo(ref an);
            uint acFlags = 0; int acMode = -1; uint bpc = 0;
            GET_ACINFO2 ac = new GET_ACINFO2();
            ac.header.type = 15; ac.header.size = (uint)Marshal.SizeOf(typeof(GET_ACINFO2));
            ac.header.adapterId = p.targetInfo.adapterId; ac.header.id = p.targetInfo.id;
            if (DisplayConfigGetDeviceInfo(ref ac) == 0) { acFlags = ac.flags; acMode = ac.activeColorMode; bpc = ac.bitsPerColorChannel; }
            uint sdrRaw = 0;
            SDR_WHITE sw = new SDR_WHITE();
            sw.header.type = 11; sw.header.size = (uint)Marshal.SizeOf(typeof(SDR_WHITE));
            sw.header.adapterId = p.targetInfo.adapterId; sw.header.id = p.targetInfo.id;
            if (DisplayConfigGetDeviceInfo(ref sw) == 0) sdrRaw = sw.sdrWhiteLevel;

            var d = new System.Collections.Generic.Dictionary<string, object>();
            d["OutputTechnology"] = p.targetInfo.outputTechnology;
            d["IsBuiltIn"] = (p.targetInfo.outputTechnology == 6 || p.targetInfo.outputTechnology == 11);
            d["FriendlyName"] = tn.friendly;
            d["EdidManuId"] = tn.edidManu;
            d["EdidProductId"] = tn.edidProduct;
            d["ConnectorInstance"] = tn.connectorInstance;
            d["SourceGdi"] = sn.viewGdi;
            d["AdapterPath"] = an.adapterDevicePath;
            d["AdapterLuidLow"] = p.targetInfo.adapterId.Low;
            d["AdapterLuidHigh"] = p.targetInfo.adapterId.High;
            d["TargetId"] = p.targetInfo.id;
            d["Width"] = w; d["Height"] = h; d["PosX"] = x; d["PosY"] = y;
            d["RefreshHz"] = Math.Round(hz, 2);
            d["AdvancedColorSupported"] = (int)((acFlags >> 0) & 1);
            d["AdvancedColorActive"] = (int)((acFlags >> 1) & 1);
            d["HdrSupported"] = (int)((acFlags >> 4) & 1);
            d["HdrUserEnabled"] = (int)((acFlags >> 5) & 1);
            d["ActiveColorMode"] = acMode;              // 0=SDR 1=WCG 2=HDR
            d["BitsPerChannel"] = bpc;
            d["SdrWhiteRaw"] = sdrRaw;
            d["SdrWhiteNits"] = Math.Round(sdrRaw / 1000.0 * 80.0, 2);
            list.Add(d);
        }
        return list;
    }
}
'@

if (-not ('QdcNative' -as [type])) {
  Add-Type -TypeDefinition $QdcCSharp -ReferencedAssemblies 'System','System.Core' -ErrorAction Stop
}

function Get-DisplaySnapshot {
  <# 返回活动显示路径列表，每项为 hashtable（见 C# 字段）。 #>
  $raw = [QdcNative]::Snapshot()
  return ,$raw
}

function Convert-HexToU16 {
  param($v)
  # 接受 "0xABCD" / "ABCD" / 43981，统一成 ushort；解析失败返回 $null
  if ($null -eq $v) { return $null }
  $s = ("$v").Trim().ToUpper()
  if ($s -match '^\d+$') { return [uint16]$s }        # 纯十进制
  $s = $s -replace '^0X', ''
  try { return [Convert]::ToUInt16($s, 16) } catch { return $null }
}

function Find-ExternalDisplay {
  param($Ident)   # config 的 外接屏.标识（PSCustomObject 或 hashtable 皆可）
  $snap = Get-DisplaySnapshot
  $wantM = $null; $wantP = $null
  if ($Ident) {
    $wantM = Convert-HexToU16 $Ident.edidManu
    $wantP = Convert-HexToU16 $Ident.edidProduct
  }
  foreach ($d in $snap) {
    if ($d.IsBuiltIn) { continue }
    if ($null -ne $wantM -and $wantM -ne [uint16]$d.EdidManuId) { continue }
    if ($null -ne $wantP -and $wantP -ne [uint16]$d.EdidProductId) { continue }
    return $d
  }
  # 标识不匹配时退化为“任意一块外接屏”，避免因 EDID 变化而完全失效
  if ($Ident) {
    foreach ($d in $snap) { if (-not $d.IsBuiltIn) { return $d } }
  }
  return $null
}

function Get-InternalWmiBrightness {
  param([switch]$Detailed)
  <# 返回 @{ Current; InstanceName; Available; Reason } 或 $null。
     必须区分两种完全不同的失败：
       - 类不存在/查不到实例  → 机型不支持 WMI 背光（真结论，内置屏自动调光不可用）
       - 拒绝访问(HRESULT 0x80041003) → 当前进程无权访问 WMI（环境限制，**不能**判成机型问题）
     CIM 走 DCOM/命名管道，受限沙箱里必然被拒，且 Get-PnpDevice 在 PS 5.1 也是 CIM 后端，
     会被同一原因静默清空 —— 所以“空结果”在这里一律不等于“设备不存在”。 #>
  $err = $null
  try {
    $b = Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorBrightness -ErrorAction Stop | Select-Object -First 1
    if (-not $b) {
      if ($Detailed) { return @{ Available = $false; Reason = 'NO_CLASS'; Current = $null; InstanceName = $null } }
      return $null
    }
    $r = @{ Available = $true; Current = [int]$b.CurrentBrightness; InstanceName = $b.InstanceName; Reason = '' }
    return $r
  } catch {
    $err = $_.Exception
  }
  $msg = "$($err.Message)"
  $hresult = ''
  try { $hresult = '0x{0:X8}' -f $err.HResult } catch { }
  if ($msg -match '拒绝访问|Access is denied|PermissionDenied' -or $hresult -eq '0x80041003') {
    if ($Detailed) { return @{ Available = $false; Reason = 'DENIED'; Current = $null; InstanceName = $null } }
    return $null
  }
  if ($Detailed) { return @{ Available = $false; Reason = "ERROR: $msg"; Current = $null; InstanceName = $null } }
  return $null
}

function Set-InternalWmiBrightness {
  param([int]$Level)
  <# WmiSetBrightness(Timeout, Brightness)。Timeout=0 表示不设恢复时限。返回 $true/$false #>
  $Level = [Math]::Max(1, [Math]::Min(100, $Level))
  try {
    $m = Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorBrightnessMethods -ErrorAction Stop | Select-Object -First 1
    if (-not $m) { return $false }
    $r = Invoke-CimMethod -InputObject $m -MethodName WmiSetBrightness -Arguments @{ Timeout = [uint32]0; Brightness = [uint32]$Level } -ErrorAction Stop
    return ($r.ReturnValue -eq 0 -or $r.ReturnValue -eq $null)
  } catch { Write-Verbose "WmiSetBrightness 失败: $($_.Exception.Message)"; return $false }
}

Export-ModuleMember -Function Get-DisplaySnapshot, Find-ExternalDisplay, Convert-HexToU16, Get-InternalWmiBrightness, Set-InternalWmiBrightness
