# 校验-文件完整性：重建 scripts.manifest（脚本与取帧组件的 SHA256 白名单）
# 用途：你自己修改过脚本、或更新了 bin\ScreenAutoBrightness.Camera.exe 之后，用它刷新清单。
# 托盘与引擎启动时都会核对清单；不匹配则拒绝启动（防止脚本被注入/替换）。
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$manifest = Join-Path $Root 'scripts.manifest'
$targets = @()
$targets += (Get-ChildItem -LiteralPath (Join-Path $Root 'lib') -Filter '*.psm1' -File)
$targets += (Get-ChildItem -LiteralPath $Root -Filter '*.ps1' -File | Where-Object { $_.Name -notlike '校验-*' })
$targets += (Get-Item -LiteralPath (Join-Path $Root 'bin\ScreenAutoBrightness.Camera.exe'))

$lines = New-Object System.Collections.Generic.List[string]
$lines.Add('# 屏幕自动亮度 完整性清单（SHA256，两空格分隔）。由 校验-文件完整性.bat 生成。')
foreach ($f in $targets) {
  $h = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
  $rel = $f.FullName.Substring($Root.Length).TrimStart('\')
  $lines.Add("$h  $rel")
  Write-Host ("  {0}  {1}" -f $h.Substring(0, 12), $rel)
}
[IO.File]::WriteAllLines($manifest, $lines, (New-Object System.Text.UTF8Encoding($true)))

# 取帧组件专用清单（Camera.psm1 读取它做二次校验）
$ff = Join-Path $Root 'bin\ScreenAutoBrightness.Camera.exe'
$ffh = (Get-FileHash -LiteralPath $ff -Algorithm SHA256).Hash
[IO.File]::WriteAllText((Join-Path $Root 'bin\ScreenAutoBrightness.Camera.sha256'), "$ffh  ScreenAutoBrightness.Camera.exe`r`n", (New-Object System.Text.UTF8Encoding($false)))

Write-Host ''
Write-Host ("已重建清单：{0} 个文件 → {1}" -f $targets.Count, $manifest) -ForegroundColor Green
Write-Host '提示：清单只覆盖代码与取帧程序，不覆盖 config.json（那是你随时要改的配置）。' -ForegroundColor DarkGray