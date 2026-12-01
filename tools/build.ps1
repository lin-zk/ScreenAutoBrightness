# 一键构建：完整性清单 -> payload.zip -> 安装包 -> 可选签名 -> release/
# 用法：
#   pwsh -File tools\build.ps1
#   pwsh -File tools\build.ps1 -PfxPath C:\path\cert.pfx -PfxPassword '***'
# 说明：
#   - 签名是可选的；不传 PfxPath 时产出未签名安装包。
#   - PFX 与密码不要放进仓库，用参数或环境变量 SAB_PFX / SAB_PFX_PASSWORD 传入。
#   - bin\ScreenAutoBrightness.Camera.exe 是二进制依赖，见 bin\README.md。
[CmdletBinding()]
param(
  [string]$Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path,
  [string]$Csc = '',
  [string]$SignTool = '',
  [string]$PfxPath = $env:SAB_PFX,
  [string]$PfxPassword = $env:SAB_PFX_PASSWORD,
  [string]$CertThumbprint = $env:SAB_CERT_THUMBPRINT,
  [string]$Version = '1.1.0',
  [switch]$SkipSign
)

$ErrorActionPreference = 'Stop'

function Find-Csc {
  if ($Csc) { if (Test-Path -LiteralPath $Csc) { return (Resolve-Path -LiteralPath $Csc).Path }; throw "找不到 csc.exe：$Csc" }
  $candidates = @(
    'C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe',
    'C:\Program Files\Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe',
    'C:\Program Files (x86)\Microsoft Visual Studio\2022\Community\MSBuild\Current\Bin\Roslyn\csc.exe',
    'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
  )
  foreach ($p in $candidates) { if (Test-Path -LiteralPath $p) { return $p } }
  $cmd = Get-Command csc.exe -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  throw '找不到 C# 编译器。请安装 Visual Studio Build Tools（含 Roslyn csc.exe），或用 -Csc 指定路径。'
}

function Find-SignTool {
  if ($SignTool) { if (Test-Path -LiteralPath $SignTool) { return (Resolve-Path -LiteralPath $SignTool).Path }; throw "找不到 signtool.exe：$SignTool" }
  $kits = 'C:\Program Files (x86)\Windows Kits\10\bin'
  if (Test-Path -LiteralPath $kits) {
    $p = Get-ChildItem $kits -Filter signtool.exe -Recurse -ErrorAction SilentlyContinue |
      Where-Object { $_.FullName -match '\\x64\\signtool.exe$' } |
      Sort-Object FullName -Descending | Select-Object -First 1
    if ($p) { return $p.FullName }
  }
  $cmd = Get-Command signtool.exe -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  throw '找不到 signtool.exe。请安装 Windows SDK，或用 -SignTool 指定路径；也可以加 -SkipSign 产出未签名包。'
}

$cscPath = Find-Csc
$root = (Resolve-Path -LiteralPath $Root).Path
$src = Join-Path $root 'src'
$out = Join-Path $root 'build'
$releaseDir = Join-Path $root 'release'
$logo = Join-Path $root 'assets\logo.ico'
$configTemplate = Join-Path $root 'config.example.json'
$camera = Join-Path $root 'bin\ScreenAutoBrightness.Camera.exe'
$cameraSha = Join-Path $root 'bin\ScreenAutoBrightness.Camera.sha256'

if (-not (Test-Path -LiteralPath $configTemplate)) { throw "缺少 config.example.json：$configTemplate" }
if (-not (Test-Path -LiteralPath $camera)) {
  throw "缺少取帧组件 bin\ScreenAutoBrightness.Camera.exe。请先运行 tools\prepare-camera.ps1，或从 Release 安装包中取出该文件放到 bin\。"
}

New-Item -ItemType Directory -Force -Path $out, $releaseDir | Out-Null

Write-Host '── 1. 编译主程序与卸载器' -ForegroundColor Cyan
$mainExe = Join-Path $out 'ScreenAutoBrightness.exe'
& $cscPath /nologo /codepage:65001 /target:winexe /platform:anycpu /out:$mainExe /win32icon:"$logo" `
  /win32manifest:"$(Join-Path $src 'app.manifest')" `
  /r:System.dll /r:System.Core.dll /r:System.Management.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll /r:System.Web.Extensions.dll `
  /r:"$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\System.Xaml.dll" `
  /r:"$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\WPF\WindowsBase.dll" `
  /r:"$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\WPF\PresentationCore.dll" `
  /r:"$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\WPF\PresentationFramework.dll" `
  /r:"$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\WPF\UIAutomationClient.dll" `
  /r:"$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\WPF\UIAutomationTypes.dll" `
  "$(Join-Path $src 'Core.cs')" "$(Join-Path $src 'Ui.cs')"
if ($LASTEXITCODE -ne 0) { throw '主程序编译失败' }

$uninstaller = Join-Path $out '卸载-屏幕自动亮度.exe'
& $cscPath /nologo /codepage:65001 /target:winexe /platform:anycpu /out:$uninstaller /win32icon:"$logo" `
  /win32manifest:"$(Join-Path $src 'app.manifest')" `
  /r:System.dll /r:System.Core.dll /r:System.Management.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll `
  "$(Join-Path $src 'Uninstall.cs')"
if ($LASTEXITCODE -ne 0) { throw '卸载器编译失败' }

$usePfx = $PfxPath -and $PfxPassword -and (Test-Path -LiteralPath $PfxPath)
$useStore = $CertThumbprint -and (Test-Path -LiteralPath ("Cert:\CurrentUser\My\" + $CertThumbprint))
$canSign = (-not $SkipSign) -and ($usePfx -or $useStore)
if ($canSign) {
  $signtoolPath = Find-SignTool
  $cer = Join-Path $out 'sign\ZKStudio.cer'
  if ($useStore -and -not (Test-Path -LiteralPath $cer)) {
    New-Item -ItemType Directory -Force -Path (Join-Path $out 'sign') | Out-Null
    Export-Certificate -Cert (Get-Item ("Cert:\CurrentUser\My\" + $CertThumbprint)) -FilePath $cer | Out-Null
  }
  Write-Host '── 2. 签名主程序与卸载器' -ForegroundColor Cyan
  foreach ($f in @($mainExe, $uninstaller)) {
    if ($usePfx) { & $signtoolPath sign /f $PfxPath /p $PfxPassword /fd SHA256 /a $f | Out-Null }
    else { & $signtoolPath sign /sha1 $CertThumbprint /fd SHA256 /a $f | Out-Null }
    if ($LASTEXITCODE -ne 0) { throw "签名失败：$f" }
  }
} else {
  Write-Host '── 2. 跳过签名（未提供有效 PFX/证书指纹或 -SkipSign）' -ForegroundColor Yellow
}

Write-Host '── 3. 暂存运行时文件' -ForegroundColor Cyan
$stage = Join-Path $out 'payload'
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
New-Item -ItemType Directory -Force -Path $stage, (Join-Path $stage 'lib'), (Join-Path $stage 'bin'), (Join-Path $stage 'assets'), (Join-Path $stage 'sign') | Out-Null

$files = @(
  'AutoBrightness.ps1',
  'launcher.ps1', '注册信任.ps1', '注册信任-火绒与系统.bat',
  '启动-自动亮度.vbs', 'engine-hidden.vbs', 'stop-hidden.vbs',
  '检查-摄像头.ps1', '检查-摄像头.bat', '校验-文件完整性.ps1', '校验-文件完整性.bat',
  'bin\ScreenAutoBrightness.Camera.exe', 'bin\ScreenAutoBrightness.Camera.sha256', 'assets\logo.png'
)
foreach ($f in $files) {
  $s = Join-Path $root $f
  if (-not (Test-Path -LiteralPath $s)) { throw "缺少随包文件：$f" }
  Copy-Item -LiteralPath $s -Destination (Join-Path $stage $f) -Force
}
Copy-Item -LiteralPath $mainExe -Destination (Join-Path $stage 'ScreenAutoBrightness.exe') -Force
Copy-Item -LiteralPath $uninstaller -Destination (Join-Path $stage '卸载-屏幕自动亮度.exe') -Force
Copy-Item -LiteralPath $configTemplate -Destination (Join-Path $stage 'config.json') -Force
Get-ChildItem (Join-Path $root 'lib') -Filter *.psm1 | ForEach-Object {
  Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $stage 'lib') -Force
}
$cer = Join-Path $out 'sign\ZKStudio.cer'
if (Test-Path -LiteralPath $cer) { Copy-Item -LiteralPath $cer -Destination (Join-Path $stage 'sign') -Force }

# 只对实际随包发布的文件生成清单
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $stage '校验-文件完整性.ps1') | Out-Null
if ($LASTEXITCODE -ne 0) { throw '完整性清单生成失败' }

Write-Host '── 4. 打载荷 zip' -ForegroundColor Cyan
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = Join-Path $out 'payload.zip'
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
[IO.Compression.ZipFile]::CreateFromDirectory($stage, $zip, [IO.Compression.CompressionLevel]::Optimal, $false)

Write-Host '── 5. 编译安装包' -ForegroundColor Cyan
$setup = Join-Path $out '安装-屏幕自动亮度.exe'
& $cscPath /nologo /codepage:65001 /target:winexe /platform:anycpu /out:$setup /win32icon:"$logo" `
  /win32manifest:"$(Join-Path $src 'setup.manifest')" `
  /resource:"$zip,payload.zip" `
  /r:System.dll /r:System.Core.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll `
  /r:System.IO.Compression.dll /r:System.IO.Compression.FileSystem.dll `
  "$(Join-Path $src 'Setup.cs')"
if ($LASTEXITCODE -ne 0) { throw '安装包编译失败' }

if ($canSign) {
  Write-Host '── 6. 签名安装包' -ForegroundColor Cyan
  if ($usePfx) { & $signtoolPath sign /f $PfxPath /p $PfxPassword /fd SHA256 /a $setup | Out-Null }
  else { & $signtoolPath sign /sha1 $CertThumbprint /fd SHA256 /a $setup | Out-Null }
  if ($LASTEXITCODE -ne 0) { throw '安装包签名失败' }
} else {
  Write-Host '── 6. 安装包保持未签名' -ForegroundColor Yellow
}

Write-Host '── 7. 输出 Release' -ForegroundColor Cyan
$releaseName = "ScreenAutoBrightness-$Version-setup.exe"
$releaseExe = Join-Path $releaseDir $releaseName
Copy-Item -LiteralPath $setup -Destination $releaseExe -Force
$hash = (Get-FileHash -LiteralPath $releaseExe -Algorithm SHA256).Hash
$sum = "$hash  $releaseName"
[IO.File]::WriteAllText((Join-Path $releaseDir 'SHA256SUMS.txt'), $sum + "`r`n", (New-Object System.Text.UTF8Encoding($false))
)
"  {0}  ({1:N1} MB)" -f $releaseExe, ((Get-Item -LiteralPath $releaseExe).Length / 1MB) | Write-Host
"  SHA256 {0}" -f $hash | Write-Host
Write-Host '构建完成。build\ 是临时目录，可删除；release\ 内是发布产物。' -ForegroundColor Green
