<#
.SYNOPSIS
  双屏自动亮度（内置屏 WMI 背光 + 外接 HDR 屏 CCD 白电平），环境光来自内置摄像头。
.DESCRIPTION
  每 间隔秒 采样一次：摄像头灰度 → 归一化亮度 → 夜间上限 → 指数平滑 → 死区比较 → 写入两块屏。
  摄像头异常（被禁用 / 不存在 / 无权限 / 被占用 / 镜头被遮挡）时**不调整亮度**，改为桌面通知提示，
  同一异常状态默认 10 分钟内只提示一次，避免刷屏。
  必须运行在普通用户进程里（不要用受限沙箱启动）：WMI 与 ffmpeg 取帧在受限沙箱下会被管道拦截。
.PARAMETER Once
  只跑一轮后退出（用于自检 / 计划任务单次触发）。
.PARAMETER DryRun
  只计算并记录目标值，不真正写入任何屏幕。
.PARAMETER Interval
  覆盖配置里的采样间隔（秒）。
.PARAMETER NoToast
  关闭桌面通知，只写日志。
.PARAMETER TestNorm
  跳过摄像头采样，直接用给定的归一化亮度（0..1）跑完整流程。**仅供调试**：
  受限进程里摄像头恒为 UNVERIFIED，第 5 段的外接屏通道因此一行都跑不到，
  这个参数让 DDC/CI 与 NvAPI 两条通道能在没有摄像头的情况下被端到端验证。
  刻意做成显式开关，不做隐式回退 —— 摄像头坏掉却偷偷用常数调屏，
  会让用户误信亮度来自环境光。
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File AutoBrightness.ps1
  powershell -ExecutionPolicy Bypass -File AutoBrightness.ps1 -Once -DryRun
  powershell -ExecutionPolicy Bypass -File AutoBrightness.ps1 -Once -DryRun -TestNorm 0.6
#>
[CmdletBinding()]
param(
  [switch]$Once,
  [switch]$DryRun,
  [int]$Interval = 0,
  [switch]$NoToast,
  # 必须声明成 object 而不是 double：PowerShell 会把绑定的 $null 强制转成 0，
  # 那样“用户没给 -TestNorm”与“用户给了 -TestNorm 0”就完全无法区分，
  # 摄像头坏掉时会拿着常数 0（最暗）去调屏，而且日志里看不出亮度是假的。
  [object]$TestNorm = $null
)

Set-StrictMode -Off
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

$Root = $PSScriptRoot
if (-not $Root) { $Root = Split-Path -Parent $MyInvocation.MyCommand.Path }

# 单实例：同一会话只允许一个调光进程。重复实例会各自采样、互相覆盖亮度，摄像头也会被反复打开。
# 计划任务的 MultipleInstances=IgnoreNew 只挡"任务实例"，挡不住 wscript 退出后残留的 powershell
# 被再次拉起；这里用会话内命名互斥体兜底，拿不到就直接退出。
$engineMutex = New-Object System.Threading.Mutex($false, 'Local\ScreenAutoBrightnessEngine')
if (-not $engineMutex.WaitOne(0)) {
  Write-Host '已有一个调光进程在运行，本次启动退出。' -ForegroundColor Yellow
  exit 0
}

# ── 载入模块 ────────────────────────────────────────────────
foreach ($m in @('Util', 'Brightness', 'Displays', 'Camera', 'NvApi', 'DdcCi', 'SdrWhite')) {
  $mp = Join-Path $Root "lib\$m.psm1"
  try { Import-Module $mp -Force -ErrorAction Stop }
  catch {
    Write-Host "[致命] 无法加载模块 $mp ：$($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        常见原因：文件缺少 UTF-8 BOM（Windows PowerShell 5.1 会按 GBK 解码导致中文语法错误），或用 -ExecutionPolicy Bypass 启动。' -ForegroundColor Yellow
    exit 2
  }
}

# ── 读配置 ──────────────────────────────────────────────────
$cfgPath = Join-Path $Root 'config.json'
if (-not (Test-Path -LiteralPath $cfgPath)) { Write-Host "[致命] 缺少 config.json" -ForegroundColor Red; exit 2 }
try { $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json }
catch { Write-Host "[致命] config.json 解析失败：$($_.Exception.Message)" -ForegroundColor Red; exit 2 }

# ── GUI 覆盖层：app 的设置界面写 ui.json，优先级高于 config.json，只覆盖关心的键 ──
#   分成两层的好处：config.json 仍是可手工精调的完整配置；ui.json 是界面托管的那部分，
#   用户在界面点“保存”不会把 config.json 里的注释与高级字段冲掉。
function Set-CfgForce($obj, [string]$name, $value) {
  if ($null -eq $obj -or $null -eq $value) { return }
  if ($obj.PSObject.Properties[$name]) { $obj.PSObject.Properties[$name].Value = $value }
  else { $obj | Add-Member -NotePropertyName $name -NotePropertyValue $value }
}
$uiPath = Join-Path $Root 'ui.json'
if (Test-Path -LiteralPath $uiPath) {
  try {
    $ui = Get-Content -LiteralPath $uiPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Set-CfgForce $cfg.'采样'     '间隔秒'         $ui.intervalSec
    Set-CfgForce $cfg.'内置屏'   '启用'           $ui.internalEnabled
    Set-CfgForce $cfg.'内置屏'   '最小百分比'     $ui.internalMinPct
    Set-CfgForce $cfg.'内置屏'   '最大百分比'     $ui.internalMaxPct
    Set-CfgForce $cfg.'内置屏'   '变化死区百分比' $ui.internalDeadzonePct
    Set-CfgForce $cfg.'外接屏'   '启用'           $ui.externalEnabled
    Set-CfgForce $cfg.'外接屏'   '控制通道'       $ui.channel
    Set-CfgForce $cfg.'外接屏'   '变化死区nits'   $ui.externalDeadzoneNits
    if ($ui.targets) {
      Set-CfgForce $cfg.'外接屏'.'白点目标nits' '零' $ui.targets.dark
      Set-CfgForce $cfg.'外接屏'.'白点目标nits' '半' $ui.targets.mid
      Set-CfgForce $cfg.'外接屏'.'白点目标nits' '一' $ui.targets.bright
    }
    if ($ui.night) {
      Set-CfgForce $cfg.'外接屏'.'夜间保护' '启用'         $ui.night.enabled
      Set-CfgForce $cfg.'外接屏'.'夜间保护' '起始时间'     $ui.night.start
      Set-CfgForce $cfg.'外接屏'.'夜间保护' '结束时间'     $ui.night.end
      Set-CfgForce $cfg.'外接屏'.'夜间保护' '上限百分比'   $ui.night.maxPct
    }
    Set-CfgForce $cfg.'摄像头'   '设备名'         $ui.cameraDevice
  } catch { Write-Host "[警告] ui.json 解析失败，忽略界面设置：$($_.Exception.Message)" -ForegroundColor Yellow }
}

$logCfg = $cfg.'日志'
Initialize-Logging -File (Get-CfgValue $logCfg '文件' 'log.txt') -Level (Get-CfgValue $logCfg '级别' 'info')

$sec = if ($Interval -gt 0) { $Interval } else { [int](Get-CfgValue $cfg.'采样' '间隔秒' 30) }
$sec = [Math]::Max(5, $sec)
$camCfg = $cfg.'摄像头'
$intCfg = $cfg.'内置屏'
$extCfg = $cfg.'外接屏'
$curvePts = Get-CfgValue $cfg.'环境光曲线' '控制点' @()

# ── 与托盘 GUI 的接口（只走文件，不开任何网络/命名管道/COM，避免被寄生调用） ──
$statusFile   = Join-Path $Root 'status.json'      # 引擎 → 托盘：状态快照
$pauseFile    = Join-Path $Root 'pause.flag'        # 托盘 → 引擎：存在即暂停自动
$stopFile     = Join-Path $Root 'stop.flag'         # 托盘 → 引擎：存在即整进程退出（关托盘/卸载时）
$camCheckFile = Join-Path $Root 'camera.check.flag' # 托盘 → 引擎：正在跑摄像头诊断，先让出摄像头
# 上次异常退出可能留下 stop.flag；超过 60 秒的视为陈旧标志，启动时清掉，避免开机自启被误杀。
if (Test-Path -LiteralPath $stopFile) {
  try { if ([Math]::Abs(((Get-Date) - (Get-Item -LiteralPath $stopFile -Force).LastWriteTime).TotalSeconds) -gt 60) { Remove-Item -LiteralPath $stopFile -Force } } catch { }
}
$overrideFile = Join-Path $Root 'override.json'     # 托盘 → 引擎：手动亮度
function Write-Status {
  param($Mode = 'auto', $Note = '', $Gray = $null, $Norm = $null, $InternalPct = $null,
        $ExtPresent = $false, $ExtName = '', $ExtMode = '', $ExtValue = '', $ExtNits = $null, $ErrorText = '',
        $ExtPct = $null, $BaseExtPct = $null,
        $BasePct = $null, $BaseNits = $null, $ExtLuidLow = 0, $ExtLuidHigh = 0, $ExtTargetId = 0,
        $CamState = '', $CamMean = $null, $CamStd = $null, $CamRange = $null, $Displays = $null)
  $obj = [ordered]@{
    time = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); pid = $PID; mode = $Mode; note = $Note
    gray = $Gray; norm = $Norm; internalPct = $InternalPct
    # 摄像头原始统计：界面判断“快门被挡”不能只看灰度中位数，否则暗房间和遮挡分不开
    camState = $CamState; camMean = $CamMean; camStd = $CamStd; camRange = $CamRange
    # basePct / baseNits = 不叠加「用户偏好」时的自动值，界面用它来换算偏好偏移，
    # 否则连续拖动时基准会跟着漂，越拖越偏。
    basePct = $BasePct; baseNits = $BaseNits
    extPresent = $ExtPresent; extName = $ExtName; extMode = $ExtMode; extValue = $ExtValue
    extNits = $(if ($null -ne $ExtNits) { [Math]::Round([double]$ExtNits) } else { $null })
    extPct = $ExtPct; baseExtPct = $BaseExtPct
    # 逐屏数组：内置屏 + 每块外接屏各一条，界面据此生成/移除卡片
    displays = @($Displays)
    # 外接屏的 CCD 目标标识：界面在拖动时用它在进程内直写 HDR 白电平，不必等引擎
    extLuidLow = $ExtLuidLow; extLuidHigh = $ExtLuidHigh; extTargetId = $ExtTargetId
    error = $ErrorText
  }
  try { ($obj | ConvertTo-Json -Compress) | Set-Content -LiteralPath $statusFile -Encoding UTF8 -ErrorAction Stop }
  catch { Write-Log "状态文件写入失败：$($_.Exception.Message)" -Level debug }
}

# ── 逐屏配置读取：ui.json 的 displayEnabled / displayBias 是唯一来源，旧字段只做迁移兜底 ──
function Get-DisplayKey($d) {
  if ($null -eq $d) { return '' }
  if ($d.IsBuiltIn) { return 'internal' }
  return "ext:$($d.SourceGdi)"
}

function Get-DisplayEnabledByKey([string]$key) {
  $u = if ($null -ne $script:UiLive) { $script:UiLive } else { $ui }
  try {
    if ($u -and $u.displayEnabled) {
      $p = $u.displayEnabled.PSObject.Properties[$key]
      if ($p) { return [bool]$p.Value }
    }
  } catch { }
  if ($key -eq 'internal') {
    try { if ($u -and $null -ne $u.internalEnabled) { return [bool]$u.internalEnabled } } catch { }
    return [bool](Get-CfgValue $intCfg '启用' $true)
  }
  try { if ($u -and $null -ne $u.externalEnabled) { return [bool]$u.externalEnabled } } catch { }
  return [bool](Get-CfgValue $extCfg '启用' $true)
}

function Get-DisplayBiasByKey([string]$key, [double]$fallback = 0) {
  $u = if ($null -ne $script:UiLive) { $script:UiLive } else { $ui }
  try {
    if ($u -and $u.displayBias) {
      $p = $u.displayBias.PSObject.Properties[$key]
      if ($p) { return [double]$p.Value }
    }
  } catch { }
  if ($key -eq 'internal') {
    try { if ($u -and $null -ne $u.internalBias) { return [double]$u.internalBias } } catch { }
    return [double](Get-CfgValue $intCfg '界面偏移' 0)
  }
  return $fallback
}

function Get-DisplayState([string]$key) {
  if (-not $state.Displays.ContainsKey($key)) {
    $state.Displays[$key] = @{ ExtNits = $null; ExtDdcValue = $null; DdcState = $null; SdrWhiteState = $null
                               Pct = $null; BaseNits = $null; BasePct = $null; Method = 'none' }
  }
  return $state.Displays[$key]
}

# 用户偏好偏移：界面拖滑杆时不再锁死成手动，而是把「自动调节的工作点」整体平移。
#   往高拖 → 之后自动就在更亮的区间浮动；往低拖 → 更暗的区间。数值写在 ui.json，随界面保存。
function Get-BiasOffset {
  $b = @{ I = 0.0; E = 0.0 }
  try {
    if (Test-Path -LiteralPath $uiPath) {
      $u = Get-Content -LiteralPath $uiPath -Raw -Encoding UTF8 | ConvertFrom-Json
      if ($null -ne $u.internalBias) { $b.I = [double]$u.internalBias }
      if ($null -ne $u.externalBias) { $b.E = [double]$u.externalBias }
    }
  } catch { }
  return $b
}

# 等待下一轮：平时按采样间隔等，但控制文件（暂停/手动/界面设置）一变就立刻返回，
# 这样拖完滑杆是「马上变」，而不是等满 5 秒。
function Get-ControlStamp {
  $parts = @()
  foreach ($f in @($pauseFile, $overrideFile, $uiPath)) {
    try { $parts += (Get-Item -LiteralPath $f -Force).LastWriteTime.Ticks } catch { $parts += 0 }
  }
  return ($parts -join ':')
}
function Wait-NextTick([double]$seconds) {
  $t0 = Get-Date
  $stamp = Get-ControlStamp
  while (((Get-Date) - $t0).TotalSeconds -lt $seconds) {
    Start-Sleep -Milliseconds 250
    if ((Get-ControlStamp) -ne $stamp) { break }
  }
}

# 异常状态提示节流：同一状态在 NotifyCooldown 秒内只提示一次
$notifyCooldown = 600
$lastState = $null
$lastNotifyAt = [datetime]::MinValue

# 运行期缓存
$state = @{
  Smoothed    = $null      # 平滑后的归一化亮度
  InternalPct = $null      # 上次写入的内置屏百分比
  ExtNits     = $null      # 上次写入的外接屏 nits
  BiasI       = 0.0        # 上一轮的界面偏好（内置屏百分比偏移）
  BiasE       = 0.0        # 上一轮的界面偏好（外接屏 nits 偏移）
  # 每种情形各自一个标志：共用一个会导致提示要么每轮刷屏、要么被别的情形吞掉
  NoExtWarned   = $false   # 没找到外接屏
  NotHdrWarned  = $false   # 外接屏不在 HDR 模式
  NvApiWarned   = $false   # NvAPI 初始化失败
  MapWarned     = $false   # QDC → NvAPI displayId 对账失败
  GateWarned    = $false   # 写入通道未确认（门禁拒绝，属预期状态）
  DdcState      = $null    # 上一轮 DDC/CI 的分类结果，用于按状态节流（不是按轮次刷屏）
  ExtDdcValue   = $null    # 上次写入的 DDC 绝对档位（注意：不是百分比，范围由屏自报）
  ChanLocked    = $false   # 「控制通道」锁成 ddc 而 DDC 不可用 —— 独立标志，
                           # 绝不能复用 DdcState：把 CHANNEL_LOCKED 写进 DdcState 会让下一轮
                           # 的真实 DDC 状态被判定成“状态变化”，从而每轮重复刷同一条日志
  ExtOffLogged  = $false   # 「控制通道」= off，只需说明一次
  BadChan       = $false   # 「控制通道」值非法，已降级 auto —— 每个进程只报一次
  SdrWhiteState = $null    # CCD 白电平通道上一轮失败分类（按状态节流，不每轮刷屏）
  SdrLocked     = $false   # 锁 sdrwhite 但不适用，只提示一次
  Displays      = @{}      # 逐屏运行状态：key → @{ExtNits;ExtDdcValue;DdcState;...}
  DisplayRows   = @()      # 本轮逐屏快照，给界面生成卡片
  BaseNorm      = $null    # 本轮的自动归一化值（不含用户偏好）
  DisplayBiasLast = @{}    # 上一轮逐屏偏好，用于判断是否需要绕过死区
}
$pauseLogged = $false
$overrideLogged = $false
# 用户拖动/手动设值后的保持窗口：这段时间内不跑自动，避免刚写下去的亮度被环境光目标立刻盖回去
$manualHold = [datetime]::MinValue

Write-Log "==== 自动亮度启动（PID $PID，间隔 ${sec}s，DryRun=$DryRun，Once=$Once）====" -Level info
Write-Host "自动亮度已启动：采样间隔 ${sec} 秒。按 Ctrl+C 退出。" -ForegroundColor Cyan

# ── NvAPI（外接 HDR 屏通道）初始化 ──────────────────────────
$nvReady = $false
if (Get-CfgValue $extCfg '启用' $true) {
  $nv = Initialize-NvApi
  $nvReady = $nv.Ok
  if ($nvReady) { Write-Log "NvAPI：$($nv.Detail)" -Level info }
  else {
    Write-Log "NvAPI：$($nv.Detail)" -Level warn
    Write-Host "[提示] 外接 HDR 屏暂时不可控：$($nv.Detail)" -ForegroundColor Yellow
    Write-Host '        内置屏自动调光仍正常工作。结构体核对完成后无需改代码，重启本脚本即可。' -ForegroundColor Yellow
  }
}

# ── Ctrl+C 优雅退出 ────────────────────────────────────────
# [Console]::TreatControlCAsInput 与 KeyAvailable 在**没有控制台**的环境下会抛
# “The handle is invalid.”（服务会话、输出被重定向、受限沙箱都会如此）。
# 早前这里是裸赋值，异常直接打进用户窗口，看起来像脚本坏了 —— 而真实原因只是环境没有控制台。
# 处理方式：能装就装，装不上就降级，并明确说出降级了什么；绝不静默假装 Ctrl+C 仍然可用，
# 也绝不因为一个可选的便利功能让整个脚本起不来。
$cancel = $false
$consoleIo = $false
try {
  [Console]::TreatControlCAsInput = $true
  $consoleIo = $true
} catch {
  # 异常消息本身带换行（“The handle is invalid.\r\n”），直接拼进日志会把后面正常的日志行切成两半。
  # 取首行并剥掉 .NET 外层包装，只留真正的原因。
  $raw = (("$($_.Exception.Message)") -split '\r?\n')[0]
  $raw = $raw -replace '^Exception setting "[^"]+":\s*', '' -replace '^"+|"+$', ''
  Write-Log "控制台输入不可用（多半是无控制台的会话），热键退出降级为 Ctrl+Break／关窗：$raw" -Level warn
}
try {
  while (-not $cancel) {
    # 逐屏开关/偏移在运行中可能被改；每轮重读一次 ui.json，卡片改动下一拍就生效，不必重启引擎
    try { if (Test-Path -LiteralPath $uiPath) { $script:UiLive = Get-Content -LiteralPath $uiPath -Raw -Encoding UTF8 | ConvertFrom-Json } } catch { }
    # 0) 托盘请求整进程退出：删标志后 break，让 finally 正常收尾（关摄像头、写日志）
    if (Test-Path -LiteralPath $stopFile) {
      try { Remove-Item -LiteralPath $stopFile -Force } catch { }
      Write-Log '收到托盘停止请求，引擎退出' -Level info
      break
    }
    # 0a) 托盘正在跑摄像头诊断：让出设备，不写状态也不调亮度，检查完立刻恢复
    if (Test-Path -LiteralPath $camCheckFile) {
      $age = 999.0
      try { $age = [Math]::Abs(((Get-Date) - (Get-Item -LiteralPath $camCheckFile -Force).LastWriteTime).TotalSeconds) } catch { }
      if ($age -gt 90) { try { Remove-Item -LiteralPath $camCheckFile -Force } catch { } }
      else { Wait-NextTick 0.5; continue }
    }
    if (Test-Path -LiteralPath $pauseFile) {
      if (-not $pauseLogged) { Write-Log '托盘请求暂停：本轮起不再自动调节（点托盘「恢复自动」即恢复）' -Level info; $pauseLogged = $true }
      # 暂停时仍要上报屏幕拓扑，否则界面会把「暂停」误读成「未检测到外接显示器」
      $extP = $null
      try { if (Get-CfgValue $extCfg '启用' $true) { $extP = Find-ExternalDisplay -Ident (Get-CfgValue $extCfg '标识' $null) } } catch { $extP = $null }
      # 刚启动就处于暂停态时还没有本轮写入值，直接回读一次，让界面显示真实 nits 而不是空白
      if ($null -eq $state.ExtNits -and $extP -and [int]$extP.ActiveColorMode -eq 2) {
        try { $q = Get-SdrWhiteLevel -LuidLow ([uint32]$extP.AdapterLuidLow) -LuidHigh ([int]$extP.AdapterLuidHigh) -TargetId ([uint32]$extP.TargetId); if ($q.Ok) { $state.ExtNits = $q.Nits } } catch { }
      }
      if ($null -eq $state.InternalPct) {
        try { $cur = Get-InternalWmiBrightness; if ($cur -and $cur.Available -and $cur.Current -gt 0) { $state.InternalPct = [int]$cur.Current } } catch { }
      }
      Write-Status -Mode 'paused' -Note '托盘已暂停自动调节' -InternalPct $state.InternalPct -BasePct $state.BasePct -BaseNits $state.BaseNits `
        -ExtPresent ([bool]$extP) -ExtName $(if ($extP) { $extP.FriendlyName } else { '' }) `
        -ExtMode $(if ($extP -and [int]$extP.ActiveColorMode -eq 2) { 'hdr' } elseif ($extP) { 'sdr' } else { '' }) `
        -ExtValue $(if ($null -ne $state.ExtNits) { "$([Math]::Round([double]$state.ExtNits)) nits" } else { '' }) -ExtNits $state.ExtNits -Displays $state.DisplayRows      Wait-NextTick $sec; continue
    } elseif ($pauseLogged) { Write-Log '托盘已恢复自动调节' -Level info; $pauseLogged = $false }

    # 1) 拓扑刷新（拔插屏 / 切 HDR 后自动跟随）
    $allExt = @()
    $ext = $null
    $snapAll = Get-DisplaySnapshot
    $allExt = @($snapAll | Where-Object { -not $_.IsBuiltIn })
    $internalD = $snapAll | Where-Object { $_.IsBuiltIn } | Select-Object -First 1
    if ($allExt.Count -gt 0) { $ext = $allExt[0] }
    # QDC 的 targetId 与 NvAPI 的 displayId 是两套编号，必须每轮按 GDI 路径重新对账。
    # 这里只解析、不提示 —— 提示统一由第 5 段按 MapWarned 处理，避免同一情形说两遍。
    $extNv = $null
    if ($ext -and $nvReady) { $extNv = Resolve-NvDisplayId -QdcDisplay $ext }

    # 0b) 托盘手动亮度：设置后本进程不再跟随环境光，直到 override.json 被删除
    if (Test-Path -LiteralPath $overrideFile) {
      # 手动值只在最后一次操作后的 15 分钟内有效。
      # 否则一次拖动留下的 override.json 会让引擎永远停在手动模式：
      # 界面上「自动调节」看着是开着的，亮度却再也不随环境变（实测踩过）。
      $ovAgeMin = 999.0
      try { $ovAgeMin = [Math]::Abs(((Get-Date) - (Get-Item -LiteralPath $overrideFile -Force).LastWriteTime).TotalMinutes) } catch { }
      if ($ovAgeMin -gt 15) {
        try {
          Remove-Item -LiteralPath $overrideFile -Force -ErrorAction Stop
          Write-Log "手动亮度已 $([Math]::Round($ovAgeMin)) 分钟没有更新，自动恢复环境光调节" -Level info
          $overrideLogged = $false
        } catch { }
      }
      try { $ov = Get-Content -LiteralPath $overrideFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $ov = $null }
      if ($ov) {
        $ip = $null; $valText = ''
        if ($null -ne $ov.internalPct) {
          $ip = [Math]::Max(1, [Math]::Min(100, [int]$ov.internalPct))
          if (-not $DryRun) { Set-InternalWmiBrightness -Level $ip | Out-Null }
          $valText = "内置 $ip%"
        }
        if ($null -ne $ov.extNits -and $ext -and [int]$ext.ActiveColorMode -eq 2) {
          $n2 = [Math]::Max(80.0, [Math]::Min(480.0, [double]$ov.extNits))
          if (-not $DryRun) { Set-SdrWhiteLevel -LuidLow ([uint32]$ext.AdapterLuidLow) -LuidHigh ([int]$ext.AdapterLuidHigh) -TargetId ([uint32]$ext.TargetId) -Nits $n2 | Out-Null }
          $state.ExtNits = $n2
          $valText = ($valText + " / 外接 $([Math]::Round($n2))nits").Trim(' /')
        }
        if ($null -ne $ov.extPct -and $ext -and [int]$ext.ActiveColorMode -ne 2) {
          $p2 = [Math]::Max(0, [Math]::Min(100, [int]$ov.extPct))
          try {
            $tp = Get-DdcCiTopology
            $en = @($tp | Where-Object { "$($_.GdiPath)".Trim() -eq "$($ext.SourceGdi)".Trim() -and $_.GdiPath }) | Select-Object -First 1
            if ($en -and ($null -ne $en.Min) -and ($null -ne $en.Max)) {
              $v2 = [uint32][Math]::Round([double]$en.Min + ($p2 / 100.0) * ([double]$en.Max - [double]$en.Min))
              if (-not $DryRun) { Set-DdcCiBrightness -GdiPath "$($ext.SourceGdi)" -Value $v2 | Out-Null }
              $state.ExtDdcValue = $v2; $state.ExtPct = $p2
              $valText = ($valText + " / 外接 $p2%").Trim(' /')
            }
          } catch { }
        }
        # 逐屏手动值：界面任意一张外接卡拖动后写 screens[key]=nits(HDR) 或 pct(DDC)
        if ($ov.screens) {
          try {
            foreach ($p in $ov.screens.PSObject.Properties) {
              $key = $p.Name; $one = $null
              foreach ($d in $allExt) { if ((Get-DisplayKey $d) -eq $key) { $one = $d; break } }
              if (-not $one) { continue }
              $ds = Get-DisplayState $key
              if ([int]$one.ActiveColorMode -eq 2) {
                $n3 = [Math]::Max(80.0, [Math]::Min(480.0, [double]$p.Value))
                if (-not $DryRun) { Set-SdrWhiteLevel -LuidLow ([uint32]$one.AdapterLuidLow) -LuidHigh ([int]$one.AdapterLuidHigh) -TargetId ([uint32]$one.TargetId) -Nits $n3 | Out-Null }
                $ds.ExtNits = $n3; $ds.Method = 'hdr'
              } else {
                $p3 = [Math]::Max(0, [Math]::Min(100, [int]$p.Value))
                $tp2 = Get-DdcCiTopology
                $en2 = @($tp2 | Where-Object { "$($_.GdiPath)".Trim() -eq "$($one.SourceGdi)".Trim() -and $_.GdiPath }) | Select-Object -First 1
                if ($en2 -and ($null -ne $en2.Min) -and ($null -ne $en2.Max)) {
                  $v3 = [uint32][Math]::Round([double]$en2.Min + ($p3 / 100.0) * ([double]$en2.Max - [double]$en2.Min))
                  if (-not $DryRun) { Set-DdcCiBrightness -GdiPath "$($one.SourceGdi)" -Value $v3 | Out-Null }
                  $ds.ExtDdcValue = $v3; $ds.Pct = $p3; $ds.Method = 'ddc'
                }
              }
            }
          } catch { }
        }
        if (-not $overrideLogged) { Write-Log "应用一次手动值：$valText（随后按界面偏好继续自动）" -Level info; $overrideLogged = $true }
        # 只调内置屏时，外接屏的数值也要照实上报（回读当前 SDR 白电平），否则界面会显示空白
        if ($null -eq $state.ExtNits -and $ext -and [int]$ext.ActiveColorMode -eq 2) {
          try { $q = Get-SdrWhiteLevel -LuidLow ([uint32]$ext.AdapterLuidLow) -LuidHigh ([int]$ext.AdapterLuidHigh) -TargetId ([uint32]$ext.TargetId); if ($q.Ok) { $state.ExtNits = $q.Nits } } catch { }
        }
        if ($null -ne $ip) { $state.InternalPct = $ip }
        Write-Status -Mode 'manual' -Note '已应用手动亮度，下一拍继续自动' -InternalPct $state.InternalPct `
          -ExtPresent ([bool]$ext) -ExtName $(if ($ext) { $ext.FriendlyName } else { '' }) `
          -ExtMode $(if ($ext -and [int]$ext.ActiveColorMode -eq 2) { 'hdr' } elseif ($null -ne $state.ExtPct) { 'ddc' } else { 'none' }) -ExtValue $valText -ExtNits $state.ExtNits -ExtPct $state.ExtPct -BaseExtPct $state.BaseExtPct -Displays $state.DisplayRows
        # 一次性命令：用完即删
        try { Remove-Item -LiteralPath $overrideFile -Force -ErrorAction Stop } catch { }
        # 拖动预览约 140ms 写一次：进入 3 秒保持窗口，期间只认手动值，绝不跑自动目标。
        # 否则同一拍里自动算出的亮度会把刚写下去的值立刻盖回去，表现为"跟手一下又弹回"。
        $manualHold = (Get-Date).AddSeconds(1.5)
        if ($Once) { break }
        Wait-NextTick 0.25; continue
      }
    } elseif ((Get-Date) -lt $manualHold) {
      # 保持窗口：手动值已经写进屏幕，这里只上报状态并快速轮询，等用户松手/提交
      $extP = $null
      try { if (Get-CfgValue $extCfg '启用' $true) { $extP = Find-ExternalDisplay -Ident (Get-CfgValue $extCfg '标识' $null) } } catch { }
      Write-Status -Mode 'manual' -Note '按手动值保持（用户正在调整）' -InternalPct $state.InternalPct `
        -ExtPresent ([bool]$extP) -ExtName $(if ($extP) { $extP.FriendlyName } else { '' }) `
        -ExtMode $(if ($extP -and [int]$extP.ActiveColorMode -eq 2) { 'hdr' } elseif ($null -ne $state.ExtPct) { 'ddc' } else { 'none' }) `
        -ExtNits $state.ExtNits -ExtPct $state.ExtPct -BaseExtPct $state.BaseExtPct -Displays $state.DisplayRows
      if ($Once) { break }
      Wait-NextTick 0.25; continue
    } elseif ($overrideLogged) { Write-Log '手动亮度已解除，恢复自动调节' -Level info; $overrideLogged = $false }

    # 2) 环境光采样
    #    -TestNorm 是**显式**调试入口：直接给定归一化亮度，完全跳过摄像头。
    #    刻意做成显式参数而不是隐式回退——摄像头不可用却偷偷拿假亮度去调屏，
    #    会让用户误信“亮度来自环境光”，而真实情况是它在用一个常数。
    #    有了它，受限进程里也能端到端验证外接屏通道（否则第 5 段永远被摄像头门槛挡住）。
    if ($null -ne $TestNorm) {
      # [double]"abc" 会抛异常，而 $ErrorActionPreference 是 Continue —— 那样本轮会带着
      # 一个未定义的亮度继续跑下去（比直接退出更糟：可能把屏幕写成 0 档）。
      # 所以先用 TryParse 判定，非数值直接终止脚本，并说清是哪个参数错了。
      $tn = 0.0
      if (-not [double]::TryParse("$TestNorm", [ref]$tn)) {
        Write-Log "[-TestNorm] 『$TestNorm』不是数值，脚本终止" -Level error
        Write-Host "[-TestNorm] 『$TestNorm』不是数值。用法：-TestNorm 0.6" -ForegroundColor Red
        exit 2
      }
      if ($tn -lt 0 -or $tn -gt 1) {
        # 越界要说出来：静默夹值会让人以为参数生效了，实际却是另一个数
        $clamped = [Math]::Max(0.0, [Math]::Min(1.0, $tn))
        Write-Log "[-TestNorm] $tn 越出 0..1，已夹到 $clamped" -Level warn
        $tn = $clamped
      }
      $norm = $tn
      if ($lastState) { Write-Log "[-TestNorm] 跳过摄像头采样（上一状态 $lastState），本轮亮度由参数给定" -Level info }
      $lastState = $null
    } else {
      $sample = Get-AmbientSample -Cfg $camCfg

      if ($sample.State -ne 'OK') {
        # 异常：不动亮度，只提示（带节流）
        $now = Get-Date
        $isNewState = ($lastState -ne $sample.State)
        $cooldownOk = (($now - $lastNotifyAt).TotalSeconds -ge $notifyCooldown)
        if ($isNewState -or $cooldownOk) {
          $title = switch ($sample.State) {
            'DISABLED'   { '摄像头被禁用' }
            'ABSENT'     { '找不到摄像头' }
            'DENY'       { '摄像头无访问权限' }
            'BUSY'       { '摄像头取帧失败' }
            'BLOCKED'    { '摄像头镜头被遮挡' }
            'NO_FFMPEG'  { '缺少 ffmpeg' }
            'UNVERIFIED' { '摄像头状态无法确认' }
            default      { '摄像头异常' }
          }
          if (-not $NoToast) { Show-Toast -Title "$title（自动亮度已暂停）" -Message $sample.Detail -Kind 'warning' | Out-Null }
          Write-Log "摄像头异常 [$($sample.State)]：$($sample.Detail)" -Level warn
          $lastNotifyAt = $now
        }
        $lastState = $sample.State
# 外接屏是否在场与摄像头是否可用无关：报错也要带上拓扑，否则界面会误报“未检测到外接显示器”
        $errPct = $state.InternalPct
        if ($null -eq $errPct) {
          try { $ci = Get-InternalWmiBrightness; if ($ci -and $ci.Available) { $errPct = [int]$ci.Current } } catch { }
        }
        if ($null -eq $state.ExtNits -and $ext -and [int]$ext.ActiveColorMode -eq 2) {
          try { $q = Get-SdrWhiteLevel -LuidLow ([uint32]$ext.AdapterLuidLow) -LuidHigh ([int]$ext.AdapterLuidHigh) -TargetId ([uint32]$ext.TargetId); if ($q.Ok) { $state.ExtNits = $q.Nits } } catch { }
        }
        Write-Status -Mode 'error' -Note '摄像头异常，保持原亮度' -ErrorText "$($sample.State)：$($sample.Detail)" -BasePct $basePct -BaseNits $baseNits `
          -InternalPct $errPct `
          -ExtPresent ([bool]$ext) -ExtName $(if ($ext) { $ext.FriendlyName } else { '' }) `
          -ExtMode $(if ($ext -and [int]$ext.ActiveColorMode -eq 2) { 'hdr' } else { 'sdr' }) `
          -ExtValue $(if ($null -ne $state.ExtNits) { "$([Math]::Round([double]$state.ExtNits)) nits" } else { '' }) -ExtNits $state.ExtNits -Displays $state.DisplayRows `
          -CamState $sample.State -CamMean $sample.Mean -CamStd $sample.StdDev -CamRange $sample.Range
        if ($Once) { break }
        Wait-NextTick $sec
        continue
      }
      if ($lastState) { Write-Log "摄像头恢复正常（此前：$lastState）" -Level info }
      $lastState = $null

      # 3) 灰度 → 归一化亮度
      $norm = Convert-GrayToNormalized -Gray ([double]$sample.Gray) -Points $curvePts
    }
    # 两条亮度来源（摄像头 / -TestNorm）在此汇合，之后共用夜间上限与平滑
    $night = Limit-Night -Norm $norm -NightCfg (Get-CfgValue $extCfg '夜间保护' $null)
    if ($night.InNight) {
      if ($norm -gt $night.Cap) { Write-Log "夜间保护：$([Math]::Round($norm*100,1))% → 上限 $([Math]::Round($night.Cap*100,1))%" -Level debug }
      $norm = $night.Norm
    }
    $norm = Update-Smoothed -New $norm -Old $state.Smoothed -Alpha 0.4
    $state.Smoothed = $norm
    $src = if ($null -ne $TestNorm) { 'TestNorm' } else { "灰度=$($sample.Gray)" }
    Write-Log "环境光 $src → 归一化 $([Math]::Round($norm*100,1))%" -Level debug

    # 用户偏好：把自动工作点整体平移（不锁死成手动）
    $bias = Get-BiasOffset
    $biasChanged = ([Math]::Abs($bias.I - [double]$state.BiasI) -gt 0.4) -or ([Math]::Abs($bias.E - [double]$state.BiasE) -gt 0.4)
    $state.BiasI = $bias.I; $state.BiasE = $bias.E
    $basePct = $null; $baseNits = $null

    # 4) 内置屏（WMI 背光）
    $basePct = Convert-NormalizedToPercent -Norm $norm -InternalCfg $intCfg
    if (Get-DisplayEnabledByKey 'internal') {
      $lo = [double](Get-CfgValue $intCfg '最小百分比' 5)
      $hi = [double](Get-CfgValue $intCfg '最大百分比' 100)
      # 偏好直接加在自动值上，并夹到用户设定的上下限之间
      $pct = [int][Math]::Round([Math]::Max($lo, [Math]::Min($hi, $basePct + $bias.I)))
      $dead = [double](Get-CfgValue $intCfg '变化死区百分比' 3)
      if ($biasChanged) { $dead = 0 }   # 拖完滑杆要立刻落到目标，不被死区挡掉
      if ($null -eq $state.InternalPct -or [Math]::Abs($pct - $state.InternalPct) -ge $dead) {
        if ($DryRun) { Write-Log "[DryRun] 内置屏 → $pct%" -Level info }
        else {
          $ok = Set-InternalWmiBrightness -Level $pct
          if ($ok) { Write-Log "内置屏背光 → $pct%" -Level info; $state.InternalPct = $pct }
          else { Write-Log "内置屏背光写入失败（目标 $pct%）" -Level error }
        }
      } else { Write-Log "内置屏跳过（差值 < 死区 $dead%）" -Level debug }
    }

    # 5) 外接屏（逐屏循环；每块屏独立通道、独立偏好、独立开关）
    $chan = "$((Get-CfgValue $extCfg '控制通道' 'auto'))".ToLowerInvariant()
    $knownChan = @('auto', 'sdrwhite', 'ddc', 'nvapi', 'off')
    if ($knownChan -notcontains $chan) {
      if (-not $state.BadChan) {
        $ok = $knownChan -join ' / '
        Write-Log "『控制通道』的值『$chan』无效（可用：$ok），本轮起按 auto 处理" -Level error
        if (-not $NoToast) { Show-Toast -Title '配置文件有误' -Message "外接屏『控制通道』=『$chan』不是合法值，已按 auto 运行。请改 config.json 后重启。" -Kind 'warning' | Out-Null }
        $state.BadChan = $true
      }
      $chan = 'auto'
    }
    if ($allExt.Count -eq 0) {
      if (-not $state.NoExtWarned) {
        Write-Log "未找到外接屏（可能已拔掉），跳过外接屏调节" -Level warn
        if (-not $NoToast) { Show-Toast -Title '未检测到外接屏' -Message '自动亮度暂时跳过外接屏，接回后会自动恢复。' -Kind 'info' | Out-Null }
        $state.NoExtWarned = $true
      }
    } else { $state.NoExtWarned = $false }

    $displayRows = @()
    $intEnabled = Get-DisplayEnabledByKey 'internal'
    $displayRows += [ordered]@{
      key = 'internal'; name = '内置屏'; kind = 'internal'; method = 'wmi'; enabled = [bool]$intEnabled
      pct = $state.InternalPct; nits = $null
      basePct = $(if ($null -ne $basePct) { [Math]::Round([double]$basePct) } else { $null }); baseNits = $null
      luidLow = 0; luidHigh = 0; targetId = 0; sourceGdi = $(if ($internalD) { "$($internalD.SourceGdi)" } else { '' })
    }

    $extIndex = 0
    foreach ($d in $allExt) {
      $key = Get-DisplayKey $d
      $ds = Get-DisplayState $key
      $oneEnabled = Get-DisplayEnabledByKey $key
      # 第一块外接屏沿用旧 externalBias 做迁移；第二块起默认 0，由各自 displayBias 独立控制。
      $biasFallback = if ($extIndex -eq 0) { [double]$bias.E } else { 0.0 }
      $biasOne = Get-DisplayBiasByKey $key $biasFallback
      $extIndex++
      $oldBias = if ($state.DisplayBiasLast.ContainsKey($key)) { [double]$state.DisplayBiasLast[$key] } else { $biasOne }
      $biasOneChanged = ([Math]::Abs($biasOne - $oldBias) -gt 0.4)
      $state.DisplayBiasLast[$key] = $biasOne
      $oneBaseNits = $null
      $extHandled = $false

      if ($oneEnabled -and $chan -ne 'off') {
        if ($chan -in @('auto', 'sdrwhite', 'nvapi')) {
          $adjW = Invoke-SdrWhiteAdjust -Display $d -Norm $norm `
                    -Map (Get-CfgValue $extCfg '白点目标nits' $null) `
                    -Range (Get-CfgValue $extCfg 'SDR白电平范围nits' @()) `
                    -DeadNits ([double](Get-CfgValue $extCfg '变化死区nits' 8)) `
                    -BiasNits ([double]$biasOne) -BiasChanged:$biasOneChanged `
                    -DryRun:$DryRun -Label "外接屏($($d.FriendlyName))" -State $ds
          if ($adjW.Log) { Write-Log $adjW.Log -Level $adjW.Level }
          if ($adjW.Toast -and -not $NoToast) { Show-Toast -Title $adjW.Toast.Title -Message $adjW.Toast.Message -Kind $adjW.Toast.Kind | Out-Null }
          $extHandled = [bool]$adjW.Handled
          if ($adjW.ContainsKey('BaseNits')) { $oneBaseNits = $adjW.BaseNits }
          if ($extHandled) { $ds.Method = 'hdr'; $ds.BaseNits = $oneBaseNits; $ds.BasePct = [Math]::Round($norm * 100) }
        }
        if (-not $extHandled -and $chan -in @('auto', 'ddc', 'nvapi')) {
          $ddcNorm = [Math]::Max(0.0, [Math]::Min(1.0, $norm + ($biasOne / 100.0)))
          $ddcTopo = Get-DdcCiTopology
          $adj = Invoke-DdcAdjust -GdiPath "$($d.SourceGdi)" -Topo $ddcTopo -Norm $ddcNorm `
                    -DeadZonePct ([double](Get-CfgValue $extCfg 'DDC死区百分比' 3)) `
                    -FloorPct ([int](Get-CfgValue $extCfg 'DDC下限' 0)) `
                    -CeilPct ([int](Get-CfgValue $extCfg 'DDC上限' 100)) `
                    -DryRun:$DryRun -Label "外接屏($($d.FriendlyName))" -State $ds
          if ($adj.Log) { Write-Log $adj.Log -Level $adj.Level }
          if ($adj.Toast -and -not $NoToast) { Show-Toast -Title $adj.Toast.Title -Message $adj.Toast.Message -Kind $adj.Toast.Kind | Out-Null }
          $extHandled = [bool]$adj.Handled
          if ($extHandled -and $adj.Entry) {
            $ddcMin = [double]$adj.Entry.Min; $ddcMax = [double]$adj.Entry.Max
            if (($ddcMax - $ddcMin) -gt 0) {
              $ddcVal = if ($adj.ContainsKey('Value') -and $null -ne $adj.Value) { [double]$adj.Value } elseif ($null -ne $ds.ExtDdcValue) { [double]$ds.ExtDdcValue } else { $ddcMin }
              $ds.Pct = [Math]::Round((($ddcVal - $ddcMin) / ($ddcMax - $ddcMin)) * 100)
              $ds.BasePct = [Math]::Round($norm * 100)
              $ds.Method = 'ddc'
            }
          }
        }
        if (-not $extHandled -and $chan -eq 'sdrwhite') {
          if (-not $state.SdrLocked) {
            Write-Log "『控制通道』= sdrwhite，但该屏当前非 HDR 或白电平命令被拒，本轮不调节（不回退 DDC）" -Level warn
            if (-not $NoToast) { Show-Toast -Title '外接屏白电平通道不适用' -Message '配置锁定 sdrwhite，但屏幕不在 HDR 模式或驱动拒绝写入。可改回 auto 让非 HDR 时走 DDC/CI。' -Kind 'info' | Out-Null }
            $state.SdrLocked = $true
          }
        }
        if (-not $extHandled -and $chan -eq 'off') {
          if (-not $state.ExtOffLogged) { Write-Log "『控制通道』= off：不调节外接屏，内置屏照常" -Level info; $state.ExtOffLogged = $true }
        }
      }

      $rowNits = if ($null -ne $ds.ExtNits) { [Math]::Round([double]$ds.ExtNits) } else { $null }
      $rowPct = $null
      if ($null -ne $rowNits) { $rowPct = [int][Math]::Round([Math]::Max(1.0, [Math]::Min(100.0, (([double]$rowNits - 80.0) / 400.0) * 100.0))) }
      elseif ($null -ne $ds.Pct) { $rowPct = [int]$ds.Pct }
      $method = if ($ds.Method) { $ds.Method } elseif ([int]$d.ActiveColorMode -eq 2) { 'hdr' } else { 'none' }
      $displayRows += [ordered]@{
        key = $key; name = $(if ($d.FriendlyName) { $d.FriendlyName } else { '外接屏' }); kind = 'ext'; method = $method; enabled = [bool]$oneEnabled
        pct = $rowPct; nits = $rowNits
        basePct = $(if ($null -ne $ds.BasePct) { [int]$ds.BasePct } else { [Math]::Round($norm * 100) })
        baseNits = $(if ($null -ne $ds.BaseNits) { [Math]::Round([double]$ds.BaseNits) } else { $null })
        hdr = ([int]$d.ActiveColorMode -eq 2)
        luidLow = [uint32]$d.AdapterLuidLow; luidHigh = [int]$d.AdapterLuidHigh; targetId = [uint32]$d.TargetId
        sourceGdi = "$($d.SourceGdi)"
      }
      if ($null -eq $baseNits -and $null -ne $ds.BaseNits) { $baseNits = $ds.BaseNits }
    }
    $state.DisplayRows = $displayRows

    # 兼容旧状态字段：第一块外接屏仍写 extNits/extPct，供旧界面与快捷键使用
    $firstExtRow = @($displayRows | Where-Object { $_.kind -eq 'ext' } | Select-Object -First 1)
    if ($firstExtRow.Count -gt 0) {
      $state.ExtNits = $firstExtRow[0].nits
      $state.ExtPct = $firstExtRow[0].pct
      $state.BaseExtPct = $firstExtRow[0].basePct
    } else { $state.ExtNits = $null; $state.ExtPct = $null; $state.BaseExtPct = $null }

    # 5.5) 状态快照给托盘（只写本地文件）
    $extValText = if ($null -ne $state.ExtNits) { "$([Math]::Round([double]$state.ExtNits)) nits" }
                  elseif ($null -ne $state.ExtDdcValue) { "DDC $($state.ExtDdcValue)" } else { '' }
    $grayOut = if ($null -ne $TestNorm) { $null } else { $sample.Gray }
    Write-Status -Mode 'auto' -Gray $grayOut -Norm ([Math]::Round($norm * 100, 1)) `
      -InternalPct $state.InternalPct -BasePct $basePct -BaseNits $baseNits `
      -ExtPresent ([bool]$ext) -ExtName $(if ($ext) { $ext.FriendlyName } else { '' }) `
      -ExtMode $(if ($ext -and [int]$ext.ActiveColorMode -eq 2) { 'hdr' } elseif ($ext -and $null -ne $state.ExtPct) { 'ddc' } elseif ($ext) { 'none' } else { '' }) -ExtValue $extValText -ExtNits $state.ExtNits `
      -ExtPct $state.ExtPct -BaseExtPct $state.BaseExtPct -Displays $state.DisplayRows `
      -ExtLuidLow $(if ($ext) { [uint32]$ext.AdapterLuidLow } else { 0 }) `
      -ExtLuidHigh $(if ($ext) { [int]$ext.AdapterLuidHigh } else { 0 }) `
      -ExtTargetId $(if ($ext) { [uint32]$ext.TargetId } else { 0 }) `
      -CamState $(if ($sample) { $sample.State } else { '' }) -CamMean $(if ($sample) { $sample.Mean } else { $null }) -CamStd $(if ($sample) { $sample.StdDev } else { $null }) -CamRange $(if ($sample) { $sample.Range } else { $null })

    if ($Once) { break }

    # 6) 休眠，期间仍可响应 Ctrl+C；控制文件（暂停/手动/界面偏好）一变就立刻进入下一轮
    $slept = 0
    $stamp = Get-ControlStamp
    while ($slept -lt $sec -and -not $cancel) {
      Start-Sleep -Milliseconds 250
      $slept += 0.25
      if ((Get-ControlStamp) -ne $stamp) { break }
      if (Test-Path -LiteralPath $stopFile) { break }
      if (-not $consoleIo) { continue }
      try {
        if ([Console]::KeyAvailable) {
          $k = [Console]::ReadKey($true)
          if (($k.Key -eq 'C' -and ($k.Modifiers -band [ConsoleModifiers]::Control)) -or $k.Key -eq 'Escape') { $cancel = $true }
        }
      } catch {
        # 运行途中控制台被断开（例如从交互式终端切到被重定向的会话）：同样降级，不让它炸掉主循环
        $consoleIo = $false
        Write-Log "控制台输入中途失效，已降级为定时轮询：$((("$($_.Exception.Message)") -split '\r?\n')[0])" -Level warn
      }
    }
  }
} finally {
  if ($consoleIo) {
    try { [Console]::TreatControlCAsInput = $false } catch { }   # 收尾失败不该掩盖真正的退出原因
  }
  Write-Log '==== 自动亮度退出 ====' -Level info
  Write-Host '已退出自动亮度。' -ForegroundColor Cyan
}

