# 检查-摄像头.ps1 —— 一条命令说清楚"取帧程序能不能读到内置摄像头"
#   只看两件事：① dshow 能否枚举到摄像头；② 能否真的捞到一帧。
#   两者都过 → 摄像头通道 OK（模型侧不需要任何配置）。
#   枚举过、捞帧失败 → 99% 是安全软件（火绒）摄像头防护拦了本程序的取帧组件。
[CmdletBinding()]
param([string]$Root = $PSScriptRoot)

$ErrorActionPreference = 'Continue'
$ff = Join-Path $Root 'bin\ScreenAutoBrightness.Camera.exe'
$out = Join-Path $Root 'tmp\cam_check.bmp'
$log = Join-Path $Root 'tmp\cam_check.log'
New-Item -ItemType Directory -Force -Path (Join-Path $Root 'tmp') | Out-Null

Write-Host '正在检查摄像头通道…' -ForegroundColor Cyan
if (-not (Test-Path -LiteralPath $ff)) { Write-Host '[失败] 安装不完整：缺少取帧组件 bin\ScreenAutoBrightness.Camera.exe。' -ForegroundColor Red; exit 1 }

$hashFile = Join-Path $Root 'bin\ScreenAutoBrightness.Camera.sha256'
if (Test-Path -LiteralPath $hashFile) {
  $want = ((Get-Content -LiteralPath $hashFile -Raw).Trim() -split '\s+')[0].ToUpper()
  $got = (Get-FileHash -LiteralPath $ff -Algorithm SHA256).Hash
  if ($got -ne $want) { Write-Host '[失败] 取帧组件完整性校验不通过，拒绝使用。' -ForegroundColor Red; exit 2 }
}

# 设备名优先取 config.json；没有配置时枚举第一块 DirectShow 视频设备。
$devName = ''
$cfgPath = Join-Path $Root 'config.json'
if (Test-Path -LiteralPath $cfgPath) {
  try { $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json; $devName = [string]$cfg.'摄像头'.'设备名' } catch { }
}
$devOut = (& $ff -hide_banner -loglevel info -f dshow -list_devices true -i dummy 2>&1 | Out-String)
if (-not $devName) {
  $videoSection = $false
  foreach ($line in ($devOut -split "`r?`n")) {
    if ($line -match 'DirectShow video devices') { $videoSection = $true; continue }
    if ($videoSection -and $line -match '"([^"]+)"') { $devName = $Matches[1]; break }
    if ($videoSection -and $line -match 'DirectShow audio devices') { break }
  }
}
if (-not $devName) {
  Write-Host '[失败] 没有检测到可用的摄像头。请确认系统相机可见，或在 config.json 填写摄像头设备名。' -ForegroundColor Red
  exit 3
}

Write-Host ("正在试取一帧（设备：{0}）…" -f $devName) -ForegroundColor Cyan
$p = Start-Process -FilePath $ff -ArgumentList @('-hide_banner','-loglevel','error','-y','-f','dshow','-i',('"video=' + $devName + '"'),'-frames:v','1','-f','image2',$out) `
  -RedirectStandardError $log -PassThru -WindowStyle Hidden
if (-not $p.WaitForExit(25000)) { $p | Stop-Process -Force }
Start-Sleep -Milliseconds 200

if (Test-Path -LiteralPath $out) {
  Remove-Item -LiteralPath $out -Force
  Write-Host '[OK] 摄像头通道可用。' -ForegroundColor Green
  exit 0
}

Write-Host '[失败] 摄像头能枚举到，但取不到画面。' -ForegroundColor Red
Get-Content -LiteralPath $log -ErrorAction SilentlyContinue | Select-Object -Last 3 | ForEach-Object { '  ' + $_ }
Write-Host '处理：关掉正在占用摄像头的程序；或将 bin\ScreenAutoBrightness.Camera.exe 加入火绒/系统相机信任。' -ForegroundColor Yellow
exit 4
