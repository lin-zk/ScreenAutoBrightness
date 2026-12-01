# Util.psm1 — 日志 + 桌面气泡通知（摄像头被关时提示用户）

$script:LogPath = $null
$script:LogLevel = 'info'
$script:LogMaxBytes = [long]10 * 1024 * 1024
$script:LogKeepBytes = [long]9 * 1024 * 1024
$script:LogBytes = [long]0
$levels = @{ debug = 0; info = 1; warn = 2; error = 3 }
# 模块根目录（lib 的上一级）。$PSScriptRoot 在模块脚本作用域里是可靠路径。
$script:ModuleRoot = Split-Path -Parent $PSScriptRoot

# 日志超过 10MB 时只回退最旧约 1MB，保留末尾 9MB，避免长期运行把磁盘写满。
function Compress-LogFile {
  param([string]$Path)
  try {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { $script:LogBytes = [long]0; return }
    $len = (Get-Item -LiteralPath $Path -Force).Length
    if ($len -le $script:LogMaxBytes) { $script:LogBytes = [long]$len; return }
    $keep = [Math]::Min($script:LogKeepBytes, $len)
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
      [void]$fs.Seek(-$keep, [System.IO.SeekOrigin]::End)
      $buf = New-Object byte[] ([int]$keep)
      $read = 0
      while ($read -lt $keep) {
        $n = $fs.Read($buf, $read, [int]($keep - $read))
        if ($n -le 0) { break }
        $read += $n
      }
    } finally { $fs.Close() }
    $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
    $nl = $text.IndexOf("`n")
    if ($nl -ge 0) { $text = $text.Substring($nl + 1) }
    $header = "===== 日志超过 10MB，已自动保留最近部分 =====`r`n"
    [System.IO.File]::WriteAllText($Path, $header + $text, (New-Object System.Text.UTF8Encoding($true)))
    $script:LogBytes = [System.Text.Encoding]::UTF8.GetByteCount($header + $text)
  } catch {
    try { $script:LogBytes = (Get-Item -LiteralPath $Path -Force).Length } catch { }
  }
}

function Initialize-Logging {
  param([string]$File, [string]$Level)
  $script:LogLevel = if ($Level) { "$Level".ToLower() } else { 'info' }
  if ($File) {
    if (-not [System.IO.Path]::IsPathRooted($File)) {
      $File = Join-Path $script:ModuleRoot $File
    }
    $script:LogPath = $File
    $dir = Split-Path -Parent $File
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    Compress-LogFile $File
  }
}

function Write-Log {
  param([string]$Message, [string]$Level = 'info', [switch]$Console)
  $lv = $Level.ToLower()
  $cur = if ($levels.ContainsKey($script:LogLevel)) { $levels[$script:LogLevel] } else { 1 }
  $this = if ($levels.ContainsKey($lv)) { $levels[$lv] } else { 1 }
  if ($this -lt $cur) { return }
  $line = "{0} [{1,-5}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $lv.ToUpper(), $Message
  if ($script:LogPath) {
    try {
      $bytes = [System.Text.Encoding]::UTF8.GetByteCount($line + [Environment]::NewLine)
      if (($script:LogBytes + $bytes) -gt $script:LogMaxBytes) { Compress-LogFile $script:LogPath }
      [System.IO.File]::AppendAllText($script:LogPath, $line + [Environment]::NewLine, [System.Text.Encoding]::UTF8)
      $script:LogBytes += $bytes
    } catch {}
  }
  if ($Console) { Write-Host $line }
}

# ── 桌面通知（不弹窗抢焦点）──────────────────────────────────────
Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue

$script:NotifyIcon = $null
function Get-NotifyIcon {
  if (-not $script:NotifyIcon) {
    if (-not ('System.Windows.Forms.NotifyIcon' -as [type])) { return $null }
    $icon = [System.Drawing.SystemIcons]::Warning
    try {
      # 优先用 shell32 里的灯泡图标，更像“提示”
      $icoPath = "$env:SystemRoot\System32\shell32.dll"
      if (Test-Path $icoPath) {
        [System.Reflection.Assembly]::LoadWithPartialName('System.Drawing') | Out-Null
        $extracted = [System.Drawing.Icon]::ExtractAssociatedIcon($icoPath)
        if ($extracted) { $icon = $extracted }
      }
    } catch {}
    $script:NotifyIcon = New-Object System.Windows.Forms.NotifyIcon
    $script:NotifyIcon.Icon = $icon
    $script:NotifyIcon.Visible = $true
    $script:NotifyIcon.Text = '屏幕自动亮度'
  }
  return $script:NotifyIcon
}

function Show-Toast {
  param([string]$Title, [string]$Message, [string]$Kind = 'warning', [int]$Seconds = 12)
  # 1) 优先 Windows 原生 toast（Win10/11 通知中心，可留存）
  $toastShown = $false
  try {
    [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType=WindowsRuntime] | Out-Null
    # duration 只接受 short | long，不能填秒数（填数字会被 XmlDocument.LoadXml 拒绝）
    $dur = if ($Seconds -gt 15) { 'long' } else { 'short' }
    $tpl = @"
<toast duration="$dur">
  <visual>
    <binding template="ToastText02">
      <text>$([System.Security.SecurityElement]::Escape($Title))</text>
      <text id="1">$([System.Security.SecurityElement]::Escape($Message))</text>
    </binding>
  </visual>
</toast>
"@
    $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
    $xml.LoadXml($tpl)
    $toast = New-Object Windows.UI.Notifications.ToastNotification $xml
    $notifier = [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('ScreenAutoBrightness')
    $notifier.Show($toast)
    $toastShown = $true
  } catch { $toastShown = $false }
  # 2) 回退：托盘气泡
  if (-not $toastShown) {
    $ni = Get-NotifyIcon
    if ($ni) {
      $tip = switch ($Kind) { 'info' {[System.Windows.Forms.ToolTipIcon]::Info} 'error' {[System.Windows.Forms.ToolTipIcon]::Error} default {[System.Windows.Forms.ToolTipIcon]::Warning} }
      $ni.ShowBalloonTip($Seconds * 1000, $Title, $Message, $tip)
    }
  }
  Write-Log "$Title :: $Message" warn
  return $toastShown
}

Export-ModuleMember -Function Initialize-Logging, Write-Log, Show-Toast, Get-NotifyIcon
