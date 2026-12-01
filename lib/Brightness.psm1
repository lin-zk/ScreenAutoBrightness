# Brightness.psm1 — 环境光 → 两块屏的目标亮度
# 说明：config.json 经 ConvertFrom-Json 得到的是 PSCustomObject，不能往 hashtable 上强转，
#       所以这里全部用松散类型 + Get-CfgValue 统一取值。

function Get-CfgValue {
  param($Obj, [string]$Name, $Default = $null)
  if ($null -eq $Obj) { return $Default }
  $v = if ($Obj -is [System.Collections.IDictionary]) { $Obj[$Name] } else { $Obj.$Name }
  if ($null -eq $v) { return $Default }
  return $v
}

# 灰度(0-255) → 归一化亮度(0-1)。控制点线性插值，端点外一律裁剪。
function Convert-GrayToNormalized {
  param([double]$Gray, $Points)
  $gs = New-Object System.Collections.Generic.List[double]
  $bs = New-Object System.Collections.Generic.List[double]
  foreach ($p in $Points) {
    $arr = @($p)
    if ($arr.Count -lt 2) { continue }
    $gs.Add([double]$arr[0]); $bs.Add([double]$arr[1])
  }
  if ($gs.Count -lt 2) { return [Math]::Max(0.0, [Math]::Min(1.0, $Gray / 255.0)) }
  # 同步插入排序，保证按灰度升序
  for ($i = 1; $i -lt $gs.Count; $i++) {
    $kg = $gs[$i]; $kb = $bs[$i]; $j = $i - 1
    while ($j -ge 0 -and $gs[$j] -gt $kg) { $gs[$j + 1] = $gs[$j]; $bs[$j + 1] = $bs[$j]; $j-- }
    $gs[$j + 1] = $kg; $bs[$j + 1] = $kb
  }
  $last = $gs.Count - 1
  if ($Gray -le $gs[0])   { return [Math]::Max(0.0, [Math]::Min(1.0, $bs[0])) }
  if ($Gray -ge $gs[$last]) { return [Math]::Max(0.0, [Math]::Min(1.0, $bs[$last])) }
  for ($i = 0; $i -lt $last; $i++) {
    if ($Gray -ge $gs[$i] -and $Gray -le $gs[$i + 1]) {
      $span = $gs[$i + 1] - $gs[$i]
      if ($span -le 0) { return [Math]::Max(0.0, [Math]::Min(1.0, $bs[$i])) }
      $t = ($Gray - $gs[$i]) / $span
      return [Math]::Max(0.0, [Math]::Min(1.0, $bs[$i] + $t * ($bs[$i + 1] - $bs[$i])))
    }
  }
  return [Math]::Max(0.0, [Math]::Min(1.0, $Gray / 255.0))
}

# 归一化亮度(0-1) → 外接屏 SDR 白电平(nits)。三段控制点：零 / 半 / 一
function Convert-NormalizedToNits {
  param([double]$Norm, $Map, $Range)
  $lo  = [double](Get-CfgValue $Map '零' 60)
  $mid = [double](Get-CfgValue $Map '半' 200)
  $hi  = [double](Get-CfgValue $Map '一' 360)
  $nits = if ($Norm -le 0.5) { $lo + ($Norm / 0.5) * ($mid - $lo) }
          else { $mid + (($Norm - 0.5) / 0.5) * ($hi - $mid) }
  if ($Range) {
    $r = @($Range)
    if ($r.Count -ge 2) { $nits = [Math]::Max([double]$r[0], [Math]::Min([double]$r[1], $nits)) }
  }
  return [Math]::Round($nits, 0)
}

# 归一化亮度 → 内置屏背光百分比（含上下限裁剪）
function Convert-NormalizedToPercent {
  param([double]$Norm, $InternalCfg)
  $minP = [double](Get-CfgValue $InternalCfg '最小百分比' 5)
  $maxP = [double](Get-CfgValue $InternalCfg '最大百分比' 100)
  return [Math]::Round([Math]::Max($minP, [Math]::Min($maxP, $Norm * 100)), 0)
}

# 夜间保护：落在夜间区间时把归一化亮度压到上限以下
function Limit-Night {
  param([double]$Norm, $NightCfg)
  $enabled = Get-CfgValue $NightCfg '启用' $false
  if (-not $enabled) { return @{ Norm = $Norm; InNight = $false; Cap = $null } }
  $cap = [Math]::Max(0.0, [Math]::Min(1.0, [double](Get-CfgValue $NightCfg '上限百分比' 40) / 100.0))
  $startS = [string](Get-CfgValue $NightCfg '起始时间' '23:00')
  $endS   = [string](Get-CfgValue $NightCfg '结束时间' '07:00')
  try {
    $start = [TimeSpan]::ParseExact($startS, 'hh\:mm', [Globalization.CultureInfo]::InvariantCulture)
    $end   = [TimeSpan]::ParseExact($endS,   'hh\:mm', [Globalization.CultureInfo]::InvariantCulture)
  } catch { return @{ Norm = $Norm; InNight = $false; Cap = $null } }
  $cur = (Get-Date).TimeOfDay
  $inNight = if ($start -le $end) { ($cur -ge $start -and $cur -lt $end) } else { ($cur -ge $start -or $cur -lt $end) }
  if (-not $inNight) { return @{ Norm = $Norm; InNight = $false; Cap = $null } }
  return @{ Norm = [Math]::Min($Norm, $cap); InNight = $true; Cap = $cap }
}

# 指数平滑，抑制抖动。$Old 传 $null 表示首轮。
function Update-Smoothed {
  param([double]$New, $Old, [double]$Alpha = 0.4)
  if ($null -eq $Old) { return $New }
  return [Math]::Round($Alpha * $New + (1 - $Alpha) * [double]$Old, 4)
}

Export-ModuleMember -Function Get-CfgValue, Convert-GrayToNormalized, Convert-NormalizedToNits, Convert-NormalizedToPercent, Limit-Night, Update-Smoothed
