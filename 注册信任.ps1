# 注册信任.ps1 —— 让系统与火绒不再拦截本程序（需要管理员）
#   1) Windows Defender 排除本程序目录（含取帧组件 bin\ScreenAutoBrightness.Camera.exe），避免实时扫描误报/拖慢
#   2) Windows 防火墙：为本程序与取帧程序建立"出站阻断"规则 —— 物理上证明它不能联网
#   3) 打印火绒信任区的三步点选（火绒配置是加密库、无公开 CLI，只能界面点选一次）
# 本脚本绝不修改火绒任何文件/配置，只做系统侧登记 + 给出点选指引。
[CmdletBinding()]
param([switch]$NoElevate)

$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Tray = Join-Path $Root 'ScreenAutoBrightness.exe'
$Ffmpeg = Join-Path $Root 'bin\ScreenAutoBrightness.Camera.exe'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
  if ($NoElevate) { Write-Host '[需要管理员] 当前不是管理员，本脚本需要提权才能登记 Defender 排除与防火墙规则。' -ForegroundColor Yellow; exit 3 }
  Write-Host '需要管理员权限来登记 Defender 排除与防火墙规则，正在请求提权（会弹 UAC）…' -ForegroundColor Yellow
  Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',"`"$PSCommandPath`"",'-NoElevate') -Wait
  exit 0
}

Write-Host '── 1. Windows Defender 排除' -ForegroundColor Cyan
try {
  Add-MpPreference -ExclusionPath $Root -ErrorAction Stop
  Write-Host "  ✔ 已排除目录 $Root" -ForegroundColor Green
} catch {
  Write-Host "  [!] Defender 排除失败：$($_.Exception.Message)（若装了第三方杀软，Defender 可能已让位，不影响后续）" -ForegroundColor Yellow
}

Write-Host '── 2. 防火墙：出站阻断（证明完全离线）' -ForegroundColor Cyan
foreach ($p in @($Tray, $Ffmpeg)) {
  if (-not (Test-Path -LiteralPath $p)) { Write-Host "  [!] 找不到 $p，跳过" -ForegroundColor Yellow; continue }
  $name = '屏幕自动亮度-禁止联网-' + (Split-Path -Leaf $p)
  try {
    Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName $name -Direction Outbound -Program $p -Action Block -Profile Any -ErrorAction Stop | Out-Null
    Write-Host ("  ✔ 已阻断出站：{0}" -f (Split-Path -Leaf $p)) -ForegroundColor Green
  } catch { Write-Host "  [!] 防火墙规则创建失败：$($_.Exception.Message)" -ForegroundColor Yellow }
}

Write-Host '── 3. 火绒（Huorong）信任区登记 —— 必须界面点选一次' -ForegroundColor Cyan
Write-Host '  火绒的信任区是加密配置库，没有公开 CLI，无法脚本写入；只能点 3 次：' -ForegroundColor DarkGray
Write-Host ''
Write-Host '  A. 主界面右下角托盘图标 → 右键「火绒安全」→ 打开主界面' -ForegroundColor White
Write-Host '  B. 主界面右上角「三横线」菜单 → 设置 → 信任区 → 添加目录' -ForegroundColor White
Write-Host ("     添加这个目录：{0}" -f $Root) -ForegroundColor Yellow
Write-Host '  C. 若仍弹「正在使用摄像头」：主界面 → 系统防护 → 摄像头保护 → 把本程序改为「允许」并勾选「记住」' -ForegroundColor White
Write-Host ''
Write-Host '  为什么加了信任就不弹了：摄像头提示针对的是"发起取帧的程序"。' -ForegroundColor DarkGray
Write-Host '  本程序已把取帧组件收进自己的目录并固定路径（bin\ScreenAutoBrightness.Camera.exe），' -ForegroundColor DarkGray
Write-Host '  信任整个目录后，取帧程序与托盘程序都在信任范围内，不会再逐次询问。' -ForegroundColor DarkGray

$huorong = @((Join-Path $env:ProgramFiles 'Huorong\Sysdiag\bin\HipsMain.exe'), (Join-Path ${env:ProgramFiles(x86)} 'Huorong\Sysdiag\bin\HipsMain.exe')) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if ($huorong -and (Test-Path -LiteralPath $huorong)) {
  Write-Host ''
  Write-Host '  正在打开火绒主界面，请按上面 A/B/C 点选（本脚本不会等待，点完直接关窗口即可）。' -ForegroundColor Cyan
  try { Start-Process -FilePath $huorong | Out-Null } catch { Write-Host '  打开失败，请手动从托盘图标进火绒。' -ForegroundColor Yellow }
}

Write-Host ''
Write-Host '── 4. 结果核对' -ForegroundColor Cyan
try {
  $ex = (Get-MpPreference).ExclusionPath
  Write-Host ("  Defender 排除项：{0}" -f (($ex | Where-Object { $_ -eq $Root }) -join ', ') )
} catch { }
Get-NetFirewallRule -DisplayName '屏幕自动亮度-禁止联网-*' -ErrorAction SilentlyContinue |
  Select-Object DisplayName, Enabled, Direction, Action | Format-Table -AutoSize

# 留下结果文件：提权窗口关掉后，托盘/命令行都能核对到底登记成功没有
try {
  $report = @()
  $report += '=== 注册信任结果 ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' ==='
  try { $report += 'Defender 排除: ' + (((Get-MpPreference).ExclusionPath | Where-Object { $_ -eq $Root }) -join ', ') } catch { $report += 'Defender 排除: 读取失败' }
  $report += '防火墙规则: ' + ((Get-NetFirewallRule -DisplayName '屏幕自动亮度-禁止联网-*' -ErrorAction SilentlyContinue | ForEach-Object { $_.DisplayName + '(' + $_.Enabled + ')' }) -join '；')
  [IO.File]::WriteAllLines((Join-Path $Root '注册信任-结果.txt'), $report, (New-Object System.Text.UTF8Encoding($true)))
} catch { }

Write-Host '完成。重启托盘程序后生效：退出托盘并重新运行安装目录下的 ScreenAutoBrightness.exe。' -ForegroundColor Green