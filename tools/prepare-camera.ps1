# 把一份静态 FFmpeg 可执行文件准备成程序内置的取帧组件。
# 用法：
#   pwsh -File tools\prepare-camera.ps1 -FfmpegPath C:\ffmpeg\bin\ffmpeg.exe
# 说明：
#   程序只需要 ffmpeg CLI（-f dshow / -vf scale / -pix_fmt gray）。
#   仓库不收录 80MB+ 的二进制；Release 安装包中已经带有构建好的同名文件。
#   FFmpeg 的许可证取决于所用构建，分发前请阅读 THIRD_PARTY_NOTICES.md。
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$FfmpegPath,
  [string]$Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $FfmpegPath)) { throw "找不到 FFmpeg：$FfmpegPath" }
$bin = Join-Path $Root 'bin'
New-Item -ItemType Directory -Force -Path $bin | Out-Null
$target = Join-Path $bin 'ScreenAutoBrightness.Camera.exe'
Copy-Item -LiteralPath $FfmpegPath -Destination $target -Force
$hash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
[IO.File]::WriteAllText(
  (Join-Path $bin 'ScreenAutoBrightness.Camera.sha256'),
  "$hash  ScreenAutoBrightness.Camera.exe`r`n",
  (New-Object System.Text.UTF8Encoding($false))
)
Write-Host "已准备：$target"
Write-Host "SHA256：$hash"
Write-Host '提示：请确认该 FFmpeg 构建的许可证允许再分发。'
