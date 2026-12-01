<#
.SYNOPSIS
  自动亮度进程的启动 / 停止 / 状态 / 开机自启管理。
.DESCRIPTION
  为什么需要它：WMI 背光写入与 ffmpeg 取摄像头帧都依赖正常的用户进程，
  受限沙箱（命名管道被拦截）下会失败，所以必须用普通 powershell 进程启动。
.PARAMETER Action
  start      后台最小化启动自动亮度主循环（写 running.pid）
  foreground 前台启动，直接在窗口里看日志，Ctrl+C 退出
  stop       停止由本脚本启动的进程（按 pid 文件 + 命令行匹配双重查找）
  status     显示是否在运行、最近 12 行日志
  install    注册“登录时自动启动”计划任务（仅交互式登录，普通权限）
  uninstall  删除该计划任务
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File launcher.ps1 start
  powershell -ExecutionPolicy Bypass -File launcher.ps1 status
  powershell -ExecutionPolicy Bypass -File launcher.ps1 install
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [ValidateSet('start', 'foreground', 'stop', 'status', 'install', 'uninstall')]
  [string]$Action = 'start'
)

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
if (-not $Root) { $Root = Split-Path -Parent $MyInvocation.MyCommand.Path }
$Main = Join-Path $Root 'AutoBrightness.ps1'
$Tray = Join-Path $Root 'ScreenAutoBrightness.exe'
$PidFile = Join-Path $Root 'running.pid'
$LogFile = Join-Path $Root 'log.txt'
$TaskName = 'ScreenAutoBrightness'
$TrayTask = 'ScreenAutoBrightnessTray'

if (-not (Test-Path -LiteralPath $Main)) { Write-Host "[致命] 找不到主脚本 $Main" -ForegroundColor Red; exit 2 }

function Get-RunningProcesses {
  # 既认 pid 文件，也按命令行特征兜底，避免 pid 文件丢失后留下孤儿进程
  $list = New-Object System.Collections.Generic.List[object]
  if (Test-Path -LiteralPath $PidFile) {
    $id = 0
    if ([int]::TryParse((Get-Content -LiteralPath $PidFile -Raw -ErrorAction SilentlyContinue).Trim(), [ref]$id)) {
      $p = Get-Process -Id $id -ErrorAction SilentlyContinue
      if ($p) { $list.Add($p) }
    }
  }
  try {
    $mine = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
      Where-Object { $_.CommandLine -like '*AutoBrightness.ps1*' }
    foreach ($m in $mine) {
      $pp = Get-Process -Id $m.ProcessId -ErrorAction SilentlyContinue
      if ($pp -and -not ($list | Where-Object { $_.Id -eq $pp.Id })) { $list.Add($pp) }
    }
  } catch { Write-Host "  （按命令行兜底查找失败：$($_.Exception.Message)）" -ForegroundColor DarkGray }
  return $list
}

switch ($Action) {
  'foreground' {
    Write-Host "前台启动：$Main" -ForegroundColor Cyan
    & powershell -NoProfile -ExecutionPolicy Bypass -File $Main
    exit $LASTEXITCODE
  }

  'start' {
    # 引擎必须由计划任务直接启动（否则火绒按进程链把摄像头拦掉）；托盘只负责拉起与监控
    schtasks /run /tn $TaskName | Out-Null
    if (Test-Path -LiteralPath $Tray) {
      $tp = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $Tray }
      if (-not $tp) {
        Start-Process -FilePath $Tray -WorkingDirectory $Root | Out-Null
        Write-Host '已启动托盘（右下角图标）。' -ForegroundColor Green
      } else { Write-Host "托盘已在运行（进程 $($tp.Id -join ', ')）。" -ForegroundColor Yellow }
      Write-Host ("  停止：{0}\停止-自动亮度.bat" -f $Root)
      exit 0
    }
    Write-Host "已通过计划任务启动引擎 '$TaskName'（未找到托盘 exe）。" -ForegroundColor Green
    exit 0
  }

  'stop' {
    foreach ($n in @($TrayTask, $TaskName)) { schtasks /end /tn $n | Out-Null }
    Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $Tray } | ForEach-Object {
      try { $_ | Stop-Process -Force -ErrorAction Stop; Write-Host "已停止托盘进程 $($_.Id)" -ForegroundColor Green } catch { }
    }
    $run = Get-RunningProcesses
    if ($run.Count -eq 0) { Write-Host '当前没有运行中的自动亮度进程。' -ForegroundColor Yellow; if (Test-Path -LiteralPath $PidFile) { Remove-Item -LiteralPath $PidFile -Force } ; exit 0 }
    foreach ($p in $run) {
      try { Stop-Process -Id $p.Id -Force -ErrorAction Stop; Write-Host "已停止进程 $($p.Id)" -ForegroundColor Green }
      catch { Write-Host "停止进程 $($p.Id) 失败：$($_.Exception.Message)" -ForegroundColor Red }
    }
    if (Test-Path -LiteralPath $PidFile) { Remove-Item -LiteralPath $PidFile -Force }
  }

  'status' {
    $run = Get-RunningProcesses
    if ($run.Count -gt 0) {
      Write-Host "运行中：进程 $($run.Id -join ', ')，启动时间 $(($run | Select-Object -First 1).StartTime.ToString('yyyy-MM-dd HH:mm:ss'))" -ForegroundColor Green
    } else {
      Write-Host '未运行。' -ForegroundColor Yellow
    }
    foreach ($n in @($TaskName, $TrayTask)) {
      $t = Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue
      if ($t) { Write-Host "开机自启[$n]：已注册（状态 $($t.State)）" -ForegroundColor Green } else { Write-Host "开机自启[$n]：未注册" -ForegroundColor DarkGray }
    }
    if (Test-Path -LiteralPath $LogFile) {
      Write-Host "--- 最近 12 行日志 ---" -ForegroundColor Cyan
      Get-Content -LiteralPath $LogFile -Tail 12 -Encoding UTF8 | ForEach-Object { Write-Host "  $_" }
    } else { Write-Host "（还没有日志文件 $LogFile）" -ForegroundColor DarkGray }
  }

  'install' {
    # 两个任务，不是一个：引擎与托盘必须各自由任务计划程序「直接」启动。
    # 实测（2026-11-30）：火绒摄像头保护按进程链放行，任务计划程序直接启动的 powershell
    # 能枚举物理摄像头；而“托盘 exe → powershell → ffmpeg”会被拦成只剩虚拟摄像头。
    # 所以托盘不 spawn 引擎，只用 schtasks 拉起引擎任务。
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
      -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
    $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited

    $engAction = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\wscript.exe') `
      -Argument "`"$Root\engine-hidden.vbs`"" -WorkingDirectory $Root
    Register-ScheduledTask -TaskName $TaskName -Action $engAction -Trigger $trigger -Settings $settings `
      -Principal $principal -Description '屏幕自动亮度·引擎：摄像头感光 → 内置屏 WMI 背光 + 外接 HDR 屏 CCD 白电平' -Force | Out-Null

    if (Test-Path -LiteralPath $Tray) {
      $trayAction = New-ScheduledTaskAction -Execute $Tray -WorkingDirectory $Root
      Register-ScheduledTask -TaskName $TrayTask -Action $trayAction -Trigger $trigger -Settings $settings `
        -Principal $principal -Description '屏幕自动亮度·托盘：状态/暂停/手动亮度，并看护引擎任务' -Force | Out-Null
      Write-Host "已注册开机自启：引擎任务 '$TaskName' + 托盘任务 '$TrayTask'（登录时启动，普通权限）。" -ForegroundColor Green
    } else {
      Write-Host "已注册开机自启引擎任务 '$TaskName'（未找到托盘 exe，仅引擎自启）。" -ForegroundColor Yellow
    }
    Write-Host "  取消：powershell -ExecutionPolicy Bypass -File `"$Root\launcher.ps1`" uninstall"
    Write-Host '  注意：合盖/睡眠唤醒后计划任务不会重复触发，主循环自带 StartWhenAvailable 会补一次。'
  }

  'uninstall' {
    foreach ($n in @($TaskName, $TrayTask)) {
      $t = Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue
      if ($t) { Unregister-ScheduledTask -TaskName $n -Confirm:$false; Write-Host "已删除计划任务 '$n'。" -ForegroundColor Green }
      else { Write-Host "计划任务 '$n' 本来就不存在。" -ForegroundColor DarkGray }
    }
  }
}
