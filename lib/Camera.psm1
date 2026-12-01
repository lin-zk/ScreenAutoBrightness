# Camera.psm1 — 摄像头环境光采样 + 关闭/禁用/遮挡检测
# 实测结论（测试环境，2026-11-23）：
#   - 无环境光传感器（WinRT LightSensor.GetDefault() => null），用内置摄像头代替
#     2026-11-23 二次确认：WinRT 同样走 RPC/命名管道，沙箱内的 null 不可信，故改用注册表复核。
#     2026-11-24 三次确认（本轮逐条亲测，不转述上一轮数字）：Enum 顶层 20 个枚举器里无 Sensor 类；
#       ACPI 77 + SWD 98 + ROOT 33 + HID 58 + ACPI_HAL 2 = 268 条 devnode 记录，
#       DeviceDesc 非空 268/268（读取有效性自证通过），无一命中 light/ambient/lux/sensor/光/传感。
#       ⚠ 早前头注写"Enum 下 30 个 ACPI 节点"是**凭记忆写的错数**，实测是 77 条记录。
#     附带纠正一处误报：ACPI000C 常被当作传感器 ID，实测它是 ACPI Processor Aggregator（acpipagr）。
#     ⚠ 早前这里写的 Sensor 设备类 GUID `{5175d334-c371-4830-b36c-b36cf9def442}` 是**凭记忆写错的**：
#       注册表实测 Class='Sensor' 的键是 `{5175d334-c371-4806-b3ba-71fd53c9258d}`，且实例数=0。
#       所以下面的 Test-AmbientLightSensor **绝不硬编码 GUID**，而是枚举 Control\Class 根按 Class 值动态找，
#       并先用已知类（Display 等）自证"这次注册表读取有效"——读不到已知类就不下"无传感器"的结论。
#     2026-11-24 三次确认（测试环境仍成立）：Class 根 166 个类全部读到 Class 缩写值（无 MUI 盲区），
#       Sensor 类存在但底下 0 个实例，也无任何 light/ambient/proximity-as-light 旁系光照类
#       ⇒ 未检测到可直读的硬件光照传感器，摄像头是唯一环境光来源。
#   - 常见内置摄像头 = USB VID_xxxx&PID_xxxx&MI_xx；MJPEG 最高 1280x720@30，yuyv422 640x480@30
#   - ffmpeg 640x480 → scale=32:24:flags=area → gray raw = 768 字节，单次约 1.3 秒
#   - 受限沙箱下 ffmpeg 取帧会被 COM 管道拦截，必须在普通用户进程（启动器）里运行
#   - 2026-11-23 复核修正：早前报的 ABSENT 是**假结论**，根因是 config 里的 设备ID 缺实例后缀
#     （`USB\VID_xxxx&PID_xxxx&MI_xx`），而 CM_Locate_DevNodeW 要完整路径
#     （`...\6&13B24C8B&2&0000`），缺后缀时返回 CR_INVALID_DEVICE_ID(0x1E)。注册表证实设备在场、
#     未禁用（ConfigFlags 的 0x10 禁用位未置）、隐私授权 Allow、usbvideo 服务 Start=3(Manual) 正常。
#     现已由 Resolve-CameraInstancePath 用注册表枚举树自动展开（注册表不经 CIM/命名管道，沙箱内可读）。
#   - 同期修正的第二处凭记忆写数字：以为“设备不存在”的 CONFIGRET 是 0x1D，
#     实际 0x1D = CR_REGISTRY_ERROR，CR_NO_SUCH_DEVINST = 0x0D。常量已全部改为具名并附出处。
# 证据冲突时的取舍（重要）：
#   PnP/注册表说「已启用且在场」而 dshow 枚举不列出它 → 不可信的是 dshow（走 COM ICreateDevEnum，
#   受限进程里会被部分拦截；实测只列出一个虚拟摄像头）。此时报 UNVERIFIED 并让用户去普通进程重跑，
#   **绝不**报 ABSENT/DISABLED 把人去拧一个本来就好好的开关。
# 检测优先级（越靠前越权威）：
#   1) PnP 设备状态（CM_Locate_DevNode/CM_Get_DevNode_Status）→ 区分“被禁用/不存在”
#      注册表枚举树是独立第二证据，用来把“我查不了”从“硬件不在”里摘出来
#   2) Windows 隐私同意 → 区分“权限被拒”
#   3) 实际取帧 → 区分“被占用/驱动异常”，并与“ffmpeg 跑不起来”分开
#   4) 画面均匀全黑 → 区分“镜头物理遮挡（滑盖/贴纸）”
# State 取值：OK / DISABLED / ABSENT / DENY / BUSY / BLOCKED / NO_FFMPEG / UNVERIFIED
#   UNVERIFIED = 当前进程无法判定（受限沙箱等），**不是**故障结论，绝不可据此提示硬件损坏

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CfgMgr {
    // CONFIGRET 常量逐个抄自Windows SDK 10.0.26100.0\um\cfgmgr32.h —— 严禁凭记忆写数字。
    // 这里曾犯过实证错误：以为“设备不存在”是 0x1D，实际 0x1D = CR_REGISTRY_ERROR，
    // CR_NO_SUCH_DEVINST 是 0x0D；而系统对不存在的 ID 返回的又是 0x1E(CR_INVALID_DEVICE_ID)。
    // 只认 0x1D 的后果是：真不存在的设备落进“查不了”分支，永远拿不到 ABSENT 结论。
    public const int CR_SUCCESS              = 0x00;
    public const int CR_NO_SUCH_DEVNODE      = 0x0D;   // CR_NO_SUCH_DEVINST 同值
    public const int CR_REGISTRY_ERROR       = 0x1D;
    public const int CR_INVALID_DEVICE_ID    = 0x1E;
    public const int CR_ACCESS_DENIED        = 0x33;   // NT ONLY
    public const int CR_INVALID_DEVNODE      = 0x05;   // CR_INVALID_DEVINST 同值

    [DllImport("cfgmgr32.dll", CharSet=CharSet.Unicode)]
    public static extern int CM_Locate_DevNodeW(out uint pdnDevInst, string pDeviceID, uint ulFlags);
    [DllImport("cfgmgr32.dll")]
    public static extern int CM_Get_DevNode_Status(out uint pulStatus, out uint pulProblem, uint dnDevInst, uint ulFlags);

    // 把 CONFIGRET 翻成人话，输出里带上名字，免得又靠十六进制数字猜
    public static string RcName(int rc) {
        if (rc < 0) return "未调用";          // 哨兵值：那次 P/Invoke 根本没走到（例如 locate 先失败）
        switch (rc) {
            case CR_SUCCESS:           return "CR_SUCCESS";
            case CR_NO_SUCH_DEVNODE:   return "CR_NO_SUCH_DEVINST";
            case CR_INVALID_DEVICE_ID: return "CR_INVALID_DEVICE_ID";
            case CR_REGISTRY_ERROR:    return "CR_REGISTRY_ERROR";
            case CR_ACCESS_DENIED:     return "CR_ACCESS_DENIED";
            case CR_INVALID_DEVNODE:   return "CR_INVALID_DEVNODE";
            default:                   return "0x" + rc.ToString("X2");
        }
    }

    // 返回: 0=找到且已启用  1=找到但被禁用/出错(problem=码)
    //       2=设备确实不在枚举里（CR_NO_SUCH_DEVINST 或 CR_INVALID_DEVICE_ID）
    //       3=查不了（其它错误码 / 环境限制，**不能当成不存在**）
    // 关键区分：受限沙箱里 PnP 相关调用可能整体不可用，此时若一律返 2，就会把“我查不到”误报成“硬件坏了”。
    // locateRc/statusRc 把原始 CONFIGRET 交出来，便于核对到底是哪一种。
    public static int Probe(string instanceId, out uint problem, out uint status, out int locateRc, out int statusRc) {
        problem = 0; status = 0; locateRc = -1; statusRc = -1;
        uint devnode;
        locateRc = CM_Locate_DevNodeW(out devnode, instanceId, 0);
        if (locateRc == CR_NO_SUCH_DEVNODE || locateRc == CR_INVALID_DEVICE_ID) return 2;
        if (locateRc != CR_SUCCESS) return 3;
        statusRc = CM_Get_DevNode_Status(out status, out problem, devnode, 0);
        if (statusRc == CR_NO_SUCH_DEVNODE || statusRc == CR_INVALID_DEVNODE) return 2;
        if (statusRc != CR_SUCCESS) return 3;
        return (problem == 0) ? 0 : 1;
    }
}
'@ -ReferencedAssemblies 'System'

function Get-CameraPrivacyConsent {
  foreach ($k in @(
      'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\webcam',
      'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\webcam')) {
    if (Test-Path $k) {
      $v = (Get-ItemProperty $k -ErrorAction SilentlyContinue).Value
      if ($v -eq 'Deny') { return $false }
    }
  }
  return $true
}

function Resolve-CameraInstancePath {
  param([string]$InstanceId)
  <# 把可能缺实例后缀的 PnP ID 展开成完整实例路径。
     CM_Locate_DevNodeW 要求完整路径（含 \6&13B24C8B&2&0000 这类后缀），只给上层
     『USB\VID_xxxx&PID_xxxx&MI_xx』会直接返回 CR_NO_SUCH_DEVINST —— 于是设备明明在，却被判成“不存在”。
     注册表枚举树是唯一不经 CIM、不经命名管道的可靠来源，受限沙箱里也能读。
     返回 @{ Full; Count; Source } 或 $null（注册表里连父键都没有 = 真不存在）。 #>
  if (-not $InstanceId) { return $null }
  $id = $InstanceId.Trim().ToUpper()
  $baseKey = "HKLM:\SYSTEM\CurrentControlSet\Enum\$id"
  if (Test-Path $baseKey) {
    # 判据必须是“这个键自己就是实例”，而不是“它有没有子键”：
    # 实例键下面天然还有 Device Parameters / Capabilities / Properties 等**值名子键**，
    # 早先用“有子键就再下一层”会把完整路径错拼成 …\0000\Device Parameters（实测踩过）。
    # 实例键的特征是自带 DeviceDesc + Service 值；父键（VID_xxx）没有 DeviceDesc。
    $self = Get-ItemProperty -LiteralPath $baseKey -ErrorAction SilentlyContinue
    if ($self -and $self.DeviceDesc) {
      return @{ Full = $id; Count = 1; Source = '本身就是完整实例路径（键上带 DeviceDesc）' }
    }
    # 否则它是父键：枚举实例子键。真实例号一定含 '&'（如 6&13b24c8b&2&0000）
    $kids = @(Get-ChildItem $baseKey -ErrorAction SilentlyContinue | Where-Object { "$($_.PSChildName)" -match '&' })
    if ($kids.Count) {
      $pick = $kids | Sort-Object PSChildName | Select-Object -First 1
      return @{ Full = "$id\$($pick.PSChildName)"; Count = $kids.Count; Source = '父键下的实例子键' }
    }
    return $null   # 既不是实例、也没有实例子键 → 视为不存在
  }
  # 连父键都不存在：ID 写错了或设备真没了。再试一次“去掉最后一段当兄弟匹配”，
  # 但同样只接受带 '&' 的实例子键，并且必须自带 DeviceDesc。
  $parts = $id -split '\\'
  if ($parts.Count -lt 2) { return $null }
  $parent = ($parts[0..($parts.Count - 2)] -join '\')
  $pk = "HKLM:\SYSTEM\CurrentControlSet\Enum\$parent"
  if (-not (Test-Path $pk)) { return $null }
  $last = $parts[$parts.Count - 1]
  $match = @(Get-ChildItem $pk -ErrorAction SilentlyContinue | Where-Object { "$($_.PSChildName)".ToUpper() -like "$last*" })
  foreach ($m in $match) {
    $mv = Get-ItemProperty -LiteralPath $m.PSPath -ErrorAction SilentlyContinue
    if ($mv -and $mv.DeviceDesc) {
      return @{ Full = "$parent\$($m.PSChildName)"; Count = 1; Source = "兄弟匹配到实例键（自带 DeviceDesc）" }
    }
    $sub = @(Get-ChildItem $m.PSPath -ErrorAction SilentlyContinue | Where-Object { "$($_.PSChildName)" -match '&' })
    if ($sub.Count) {
      $pick = $sub | Sort-Object PSChildName | Select-Object -First 1
      return @{ Full = "$parent\$($m.PSChildName)\$($pick.PSChildName)"; Count = $sub.Count; Source = "由缺后缀 ID 经注册表展开（$($sub.Count) 个实例）" }
    }
  }
  return $null
}

function Test-CameraDeviceState {
  param([string]$InstanceId)
  # 返回 @{ Code; Found; Disabled; Problem; Status; Full; RegistryPresent; Detail }
  #   Code: 0启用 / 1禁用或出错 / 2不存在 / 3查不了（环境限制，**不可当成不存在**）
  $prob = [uint32]0; $stat = [uint32]0; $lrc = -1; $src = -1
  $res = Resolve-CameraInstancePath -InstanceId $InstanceId
  $full = if ($res) { $res.Full } else { $InstanceId }
  $code = [CfgMgr]::Probe($full, [ref]$prob, [ref]$stat, [ref]$lrc, [ref]$src)
  # 注册表在场与否，是独立于 PnP 调用的第二证据：两者不一致就说明是环境限制，不是硬件状态
  $regPresent = $null
  try { $regPresent = [bool](Test-Path "HKLM:\SYSTEM\CurrentControlSet\Enum\$full") } catch { $regPresent = $null }
  return @{
    Code = $code; Found = ($code -ne 2); Disabled = ($code -eq 1 -and $prob -eq 22)
    Problem = $prob; Status = $stat; Full = $full
    LocateRc = $lrc; StatusRc = $src
    # 带名字的返回码：输出里只给十六进制数字，人就得再猜一次它是哪个 CR_
    LocateName = [CfgMgr]::RcName($lrc); StatusName = [CfgMgr]::RcName($src)
    Expanded = $(if ($res -and $res.Source -ne '本身就是完整实例路径（键上带 DeviceDesc）') { $res.Source } else { '' })
    RegistryPresent = $regPresent
    Detail = $(if ($res) { $res.Source } else { '注册表里找不到该 ID（含展开尝试）' })
  }
}

function Test-FfCanBind {
  <# 真去取一帧，判断这份 ffmpeg 是否被允许打开该摄像头。
     只看枚举不可靠：安全软件会允许列出设备、却拒绝 BindToObject（实测）。
     成功返回 @{ Ok; Detail } #>
  param([string]$FfmpegPath, [string]$DevName)
  if (-not $DevName) { return @{ Ok = $true; Detail = '' } }
  $stag = [guid]::NewGuid().ToString('N').Substring(0,8)
  $out = Join-Path $env:TEMP "amb_probe_$stag.jpg"
  $log = Join-Path $env:TEMP "amb_probe_$stag.txt"
  try {
    & $FfmpegPath -hide_banner -loglevel error -f dshow -framerate 30 -i "video=$DevName" -frames:v 1 -y $out 2> $log 1> ($log + '.out')
    $ok = Test-Path -LiteralPath $out
    $txt = ''
    try { if (Test-Path -LiteralPath $log) { $txt = (Get-Content -LiteralPath $log -Raw -ErrorAction SilentlyContinue) } } catch { }
    if ($ok) { return @{ Ok = $true; Detail = '' } }
    $first = (("$txt" -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1) + '').Trim()
    return @{ Ok = $false; Detail = $first }
  } catch {
    return @{ Ok = $false; Detail = $_.Exception.Message }
  } finally {
    Remove-Item -LiteralPath $out, $log, ($log + '.out') -ErrorAction SilentlyContinue
  }
}

function Get-DshowCameras {
  param([string]$FfmpegPath)
  # 宽松解析：不依赖 (video)/(none) 标签，收集所有 “名字 + Alternative name(视频类别 GUID)” 的设备
  # stderr/stdout 都必须重定向到文件，不能出现任何管道：
  # 受限沙箱禁止进程使用命名管道，`2>&1 |` 或 `| Out-Null` 都会让 ffmpeg 直接失败，
  # 于是得到假的“0 个设备”。
  $result = @()
  if (-not (Test-Path $FfmpegPath)) { return $result }
  $stag = [guid]::NewGuid().ToString('N').Substring(0,8)
  $elog = Join-Path $env:TEMP "dshow_err_$stag.txt"
  $eout = Join-Path $env:TEMP "dshow_out_$stag.txt"
  try {
    & $FfmpegPath -hide_banner -loglevel info -f dshow -list_devices true -i dummy 2> $elog 1> $eout
    if (-not (Test-Path $elog)) { return $result }
    $lines = Get-Content $elog -ErrorAction SilentlyContinue | ForEach-Object { "$_" }
  } finally {
    Remove-Item $elog, $eout -ErrorAction SilentlyContinue
  }
  $VideoCatGuid = '65e8773d-8f56-11d0-a3b9-00a0c9223196'
  $cur = $null
  foreach ($ln in $lines) {
    if ($ln -match '\[dshow[^\]]*\]\s*"(.+?)"\s*\((video|none|audio)\)') {
      $cur = @{ Name = $Matches[1]; Kind = $Matches[2]; AltId = '' }
      $result += $cur
      continue
    }
    if ($ln -match 'Alternative name "(@device_pnp_.+?)"') {
      if ($cur) { $cur.AltId = $Matches[1] }
      continue
    }
  }
  # 只保留视频采集设备：Kind=video，或 AltId 命中视频类别 GUID
  $cams = $cur = $null
  $filtered = @()
  foreach ($d in $result) {
    if ($d.Kind -eq 'video' -or $d.AltId -match $VideoCatGuid) { $filtered += $d }
  }
  # 一元逗号强制数组：单元素时 PowerShell 会解包成裸 hashtable，
  # 调用方 `$x.Count` 会得到键数（Name/Kind/AltId = 3），实测踩过。
  # 逐元素输出（不要一元逗号）：调用方统一用 @() 收口，单设备/零设备/多设备三种情形才对得上。
  Write-Output $filtered
}

function Convert-AltIdToInstanceId {
  param([string]$AltId)
  # @device_pnp_\\?\usb#vid_xxxx&pid_xxxx&mi_xx#...#{guid} → USB\VID_xxxx&PID_xxxx&MI_xx\6&13B24C8B&2&0000
  if (-not $AltId) { return $null }
  $s = $AltId -replace '^@device_pnp_', ''
  $s = $s -replace '^\\\\\?\\', ''
  $s = $s -replace '#\{[0-9a-fA-F-]+\}\s*$', ''
  $parts = $s -split '#'
  if ($parts.Count -lt 2) { return $null }
  return ($parts[0].ToUpper() + '\' + $parts[1]).ToUpper()
}

function Get-AmbientSample {
  param($Cfg)
  <#
  单次环境光采样。返回 hashtable：
    State   : OK/DISABLED/ABSENT/DENY/BUSY/BLOCKED/NO_FFMPEG/UNVERIFIED
    Detail  : 中文说明（直接用于提示用户）
    Mean/Median/P90/StdDev/Gray
  #>
  $devName   = $Cfg.'设备名'
  $instance  = $Cfg.'设备ID'
  $res       = $Cfg.'分辨率'; $fps = $Cfg.'帧率'
  $sw        = $Cfg.'降采样宽'; $sh = $Cfg.'降采样高'
  $statMode  = $Cfg.'统计方式'
  $blockMean = $Cfg.'遮挡判定均值'; $blockStd = $Cfg.'遮挡判定标准差'

  $out = @{ State='UNKNOWN'; Detail=''; Mean=$null; Median=$null; P90=$null; StdDev=$null; Gray=$null }

  # 取帧程序解析优先级：只用本程序自带的摄像头组件。
  # 组件随安装包一起装在 bin\ScreenAutoBrightness.Camera.exe，名字与主程序一致，
  # 于是 Windows/火绒的隐私提示里出现的永远是「本程序」，而不是别的路径下的 ffmpeg。
  # 之所以不用「系统里随便找一个 ffmpeg」：固定绝对路径 + SHA256 白名单，
  # 不查 PATH（PATH 可被同用户/恶意程序改写，等于把取帧入口交给别人）。
  $ff = $null
  $hashErr = $null
  $bundled = Join-Path $PSScriptRoot '..\bin\ScreenAutoBrightness.Camera.exe'
  $wantHash = $null
  try { $wantHash = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\bin\ScreenAutoBrightness.Camera.sha256') -Raw -ErrorAction Stop).Trim().Split(' ')[0] } catch { }
  $candidates = @()
  if (Test-Path -LiteralPath $bundled) { $candidates += (Resolve-Path -LiteralPath $bundled).Path }
  # 外部程序默认不启用：只有用户在高级设置里明确打开开关才用，避免弹窗指向陌生路径。
  if ($Cfg.'允许外部程序') {
    $cfgFf = $Cfg.'外部程序路径'
    if (-not $cfgFf) { $cfgFf = $Cfg.'ffmpeg路径' }
    if ($cfgFf -and (Test-Path -LiteralPath $cfgFf)) { $candidates += $cfgFf }
  }
  # 逐个候选实测“能否枚举到目标摄像头”，不能假定第一个可用。
  # 哈希一致不等于被安全软件放行：同一文件换个路径，dshow 可能只列出虚拟摄像头。
  # 所以这里既报 hashErr（真被替换），也单独报“被安全软件拦下”（提示去加信任区），
  # 两者混为一谈会让人去换线换驱动，方向完全错。
  $ff = $null
  $blocked = @()
  foreach ($c in $candidates) {
    if ($wantHash) {
      $h = (Get-FileHash -LiteralPath $c -Algorithm SHA256).Hash
      if ($h -ne $wantHash.ToUpper()) { $hashErr = "$c 的 SHA256 与清单不符（得到 $h），判定被替换/篡改，已拒绝使用"; continue }
    }
    $seen = @(Get-DshowCameras -FfmpegPath $c)
    if (-not $devName) { if ($seen.Count -gt 0) { $ff = $c; break } else { $blocked += $c; continue } }
    $hit = $false
    foreach ($d in $seen) {
      if ($d.Name -eq $devName) { $hit = $true; break }
      if ($instance -and $d.AltId -and (Convert-AltIdToInstanceId $d.AltId) -eq $instance.ToUpper()) { $hit = $true; break }
    }
    if ($hit) {
      # 枚举通过不等于能打开：安全软件常“放行枚举、拦截绑定”。
      # 真正取一帧确认，失败就换下一个候选（例如用户已放行的配置路径）。
      $probe = Test-FfCanBind -FfmpegPath $c -DevName $devName
      if ($probe.Ok) { $ff = $c; break }
      $blocked += "$c（枚举可见但无法打开：$($probe.Detail)）"
      continue
    }
    $blocked += $c
  }
  if (-not $ff -and $blocked.Count -gt 0) {
    $out.State = 'UNVERIFIED'
    $out.Detail = ("本程序的摄像头组件没能打开『$devName』。已试过：{0}。最常见原因是安全软件（火绒/Defender 等）的摄像头保护按程序身份放行：新装的程序第一次用摄像头会被拦下，并弹一个『隐私设备保护』提示 —— 弹窗里显示的程序就是我们自己的组件（ScreenAutoBrightness.Camera.exe），点『允许』并勾选记住即可，之后不会再弹。也可以在火绒信任区里把本程序安装目录加进去。" -f ($blocked -join '、'))
    return $out
  }
  if (-not $ff -and $hashErr) {
    $out.State = 'UNVERIFIED'
    $out.Detail = "摄像头组件完整性校验失败：$hashErr。为防止被替换的组件读取摄像头，本次不采样、不调亮度。用 校验-文件完整性.bat 重建清单，或重新安装本程序。"
    return $out
  }
  if (-not $ff) {
    $out.State='NO_FFMPEG'; $out.Detail="找不到可用的摄像头组件：本程序目录下 bin\ScreenAutoBrightness.Camera.exe 不存在（安装不完整，请重新安装）。"
    return $out
  }

  # 1) PnP 设备状态（最权威的“是否被关闭”信号）
  #    结果留一份给第 3 步用：dshow 与 PnP 冲突时要靠它判定哪一方不可信。
  $pnpState = $null
  if ($instance) {
    $st = Test-CameraDeviceState -InstanceId $instance
    $pnpState = $st
    if ($st.Code -eq 2) {
      # 注册表还在场 → 是“当前进程查不了 PnP”，不是设备坏了
      if ($st.RegistryPresent) {
        $out.State = 'UNVERIFIED'
        $out.Detail = "PnP 说设备不存在，但注册表里『$($st.Full)』的节点还在 —— 这是当前进程查不了 PnP，不是摄像头坏了。请在普通用户进程（launcher.ps1）里重跑。"
        return $out
      }
      # Code=2 有两种成因，处置完全相反，必须按 CONFIGRET 分开说：
      #   CR_INVALID_DEVICE_ID(0x1E) = ID 字符串本身不被接受 → 九成是 config 写错/展开错，不是硬件没了
      #   CR_NO_SUCH_DEVINST(0x0D)   = ID 合法但枚举里没有该节点 → 才是真的“设备不在”
      if ($st.LocateRc -eq [CfgMgr]::CR_INVALID_DEVICE_ID) {
        $out.State = 'ABSENT'
        $out.Detail = "设备 ID『$instance』（展开后：$($st.Full)）被 cfgmgr32 判为无效标识（CR_INVALID_DEVICE_ID），注册表也没有对应节点。这通常是 config.json 的『摄像头.设备ID』写错或展开失败，而不是摄像头被拆了。请在设备管理器 → 照相机/图像设备 → 属性 → 详细信息 → 设备实例路径 里抄出完整路径填入。"
        return $out
      }
      $out.State='ABSENT'; $out.Detail="系统里找不到摄像头『$instance』（展开后：$($st.Full)；CR_NO_SUCH_DEVINST，注册表亦无节点）。可能被卸载、驱动异常，或硬件开关彻底切断了它——请在设备管理器确认，或检查笔记本的摄像头开关（Fn 快捷键 / 联想 Vantage 隐私模式 / 侧面物理开关）。"
      return $out
    }
    if ($st.Code -eq 3) {
      $out.State = 'UNVERIFIED'
      $out.Detail = "当前进程无法查询 PnP 设备状态（cfgmgr32：locate=$($st.LocateName) status=$($st.StatusName)）。注册表证据：$(if ($null -eq $st.RegistryPresent) {'无法读取' } elseif ($st.RegistryPresent) {'设备节点存在'} else {'找不到节点'})。这不是硬件结论，请在普通用户进程（launcher.ps1）里重跑体检。"
      return $out
    }
    if ($st.Code -eq 1) {
      if ($st.Problem -eq 22) {
        $out.State='DISABLED'; $out.Detail="摄像头已被禁用（设备管理器问题码 22 = 设备被停用）。这通常是联想摄像头开关/Fn 快捷键或 Vantage 隐私模式关掉了它。请打开摄像头，脚本会在下一轮自动恢复。"
      } else {
        $out.State='DISABLED'; $out.Detail="摄像头存在但无法工作（问题码 $($st.Problem)）。多半是开关被关闭、驱动错误或资源冲突，请检查摄像头开关与设备管理器。"
      }
      return $out
    }
  }

  # 2) 隐私权限
  if (-not (Get-CameraPrivacyConsent)) {
    $out.State='DENY'; $out.Detail='Windows 隐私设置禁止访问摄像头（设置 → 隐私和安全性 → 相机 → 允许访问）。请开启后重试。'
    return $out
  }

  # 3) 实际取帧
  #    注意：绝不能用 `2>&1 | Out-Null` —— 那是给子进程建管道，受限沙箱下直接 EPERM，
  #    于是 ffmpeg 根本没跑起来却被判成“摄像头被占用”。stderr 一律重定向到临时文件。
  $tmp = Join-Path $env:TEMP ("amb_{0}.raw" -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
  $stag = [guid]::NewGuid().ToString('N').Substring(0,8)
  $elog = Join-Path $env:TEMP "amb_err_$stag.txt"
  $eout = Join-Path $env:TEMP "amb_out_$stag.txt"
  try {
    & $ff -hide_banner -loglevel error -f dshow -video_size $res -framerate $fps -i "video=$devName" `
        -vf "scale=${sw}:${sh}:flags=area" -frames:v 1 -pix_fmt gray -f rawvideo $tmp 2> $elog 1> $eout
    if (-not (Test-Path $tmp)) {
      $errTxt = ''
      try { if (Test-Path $elog) { $errTxt = (Get-Content $elog -Raw -ErrorAction SilentlyContinue) } } catch { $errTxt = '' }
      $firstLine = ''
      if ($errTxt) {
        $lines = "$errTxt" -split "`r?`n" | Where-Object { $_.Trim() }
        if ($lines.Count) { $firstLine = ($lines | Select-Object -First 1).Trim() }
      }
      # 按错误文本归因，三类原因的处理方式完全不同：
      #   a) BindToObject / Could not find video device → COM·dshow 枚举被环境拦住（沙箱禁命名管道）
      #   b) 设备在列但打不开 → 真的被别的程序独占
      #   c) 其它 → 未知，同样不许谎报成占用
      if ($errTxt -match 'BindToObject' -or $errTxt -match 'Could not find video device') {
        # 用独立的设备枚举交叉验证。注意三种情形完全不同，别一概说成“被占用”：
        #   枚举也为空      → 当前进程拿不到 dshow（环境限制）
        #   枚举非空但无目标 → dshow 正常，只是这台设备没暴露给采集 API
        #   枚举里有目标    → 设备可见却绑不上，才可能是被独占
        $seen = @(Get-DshowCameras -FfmpegPath $ff)
        if ($seen.Count -eq 0) {
          $out.State = 'UNVERIFIED'
          $out.Detail = "dshow 无法绑定摄像头（ffmpeg：$firstLine），且设备枚举同样为空 —— 这是当前进程被禁止使用 COM/命名管道，不是摄像头故障。PnP 与注册表证据显示设备在场且已启用。请在普通用户进程（launcher.ps1）里重跑。"
          return $out
        }
        $listed = (@($seen | ForEach-Object { "'$($_.Name)'" }) -join '、')
        $hitTarget = @($seen | Where-Object { "$($_.Name)" -ieq "$devName" })
        if ($hitTarget.Count) {
          $out.State = 'BUSY'
          $out.Detail = "摄像头『$devName』在 dshow 列表里（共 $($seen.Count) 个：$listed），但绑定失败：$firstLine。两种可能：① 被其他程序独占（腾讯会议/Zoom/相机/录像），关掉占用它的程序；② 被安全软件摄像头防护拦截——本程序的取帧组件是 bin\ScreenAutoBrightness.Camera.exe，请在火绒弹出的『隐私设备保护』提示里点『允许』（可勾选记住），或把本程序安装目录加入火绒信任区。"
          return $out
        }
        # 枚举有结果但目标缺席。此时不能直接判 ABSENT —— 要看另一条独立证据怎么说：
        # 走到这里说明第 1 步没提前返回，即 PnP 判定该设备「已启用」。
        # 「PnP+注册表说在场且启用」与「dshow 不列出它」冲突时，不可信的一定是 dshow：
        # dshow 走 ICreateDevEnum/COM 激活，受限进程里常被部分拦截（实测：只列出一个虚拟摄像头，
        # 物理摄像头不见了，而注册表节点完好、ConfigFlags 未置禁用位、隐私授权 Allow）。
        # 拿 dshow 的单方说法去让用户拧固件开关，就是又一次「环境限制伪装成硬件故障」。
        if ($pnpState -and [int]$pnpState.Code -eq 0 -and $pnpState.RegistryPresent) {
          $out.State = 'UNVERIFIED'
          $out.Detail = "dshow 只列出 $($seen.Count) 个设备（$listed），没有『$devName』；但 PnP 判定它已启用、注册表节点也在场、隐私授权 Allow —— 两条证据冲突，不可信的一方是 dshow（当前进程对 COM 设备枚举受限）。这不是摄像头故障。请在普通用户进程（launcher.ps1 或直接双击）里重跑，那里才能得到可用/不可用的真结论。"
          return $out
        }
        # 没有 PnP 反证（config 未填 设备ID）：dshow 是唯一证据，照实报告缺席。
        $out.State = 'ABSENT'
        $out.Detail = "dshow 采集枚举列出 $($seen.Count) 个设备（$listed），其中没有『$devName』。请在设备管理器里核对该摄像头的实际名称与状态；若名称不同，改 config.json 的『摄像头.设备名』。"
        return $out
      }
      if ($errTxt -match 'is busy|being used|Access is denied|拒绝访问') {
        $out.State='BUSY'; $out.Detail="摄像头『$devName』正被其他程序独占（腾讯会议/Zoom/相机/录像）。请关闭占用它的程序，脚本会在下一轮自动恢复。"
        return $out
      }
      $out.State = 'UNVERIFIED'
      $out.Detail = "取帧失败，原因未能归类：$(if ($errTxt) { $errTxt.Trim() } else { 'ffmpeg 无任何输出（可能无法在当前进程执行）'})。这不是已确认的硬件故障。"
      return $out
    }
    $b = [System.IO.File]::ReadAllBytes($tmp)
    $expect = $sw * $sh
    if ($b.Length -ne $expect) {
      $out.State='BUSY'; $out.Detail="取帧尺寸异常（$($b.Length) ≠ $expect 字节），摄像头驱动不稳定，建议重启摄像头或检查驱动。"
      return $out
    }
    $sorted = $b | Sort-Object
    $mean   = [math]::Round(($sorted | Measure-Object -Average).Average, 2)
    $median = $sorted[[int]($sorted.Count / 2)]
    $p90idx = [int](($sorted.Count * 0.9)) - 1; if ($p90idx -lt 0) { $p90idx = 0 }; if ($p90idx -ge $sorted.Count) { $p90idx = $sorted.Count - 1 }
    $p90    = $sorted[$p90idx]
    $sq = 0.0; foreach ($v in $b) { $sq += ($v - $mean) * ($v - $mean) }
    $std = [math]::Round([math]::sqrt($sq / $b.Length), 2)

    $out.Mean=$mean; $out.Median=$median; $out.P90=$p90; $out.StdDev=$std
    $out.Gray = switch ($statMode) { 'mean' {$mean} 'p90' {$p90} default {$median} }

    # 4) 遮挡判定：几乎全黑、无纹理，且整帧只有一个灰度状态。
    #    只看“暗”会把半合的屏幕/极暗房间误判成快门；真正的物理快门是均匀到极致的
    #    （实测 mean≈11、std≈0.28、P90-min≈1），所以再要求动态范围 ≤2。
    $range = $p90 - $sorted[0]
    $out.Range = $range
    if ($mean -lt $blockMean -and $std -lt $blockStd -and $range -le 2) {
      $out.State='BLOCKED'
      $out.Detail="摄像头画面均匀全黑（均值 $mean，标准差 $std，范围 $range）——镜头很可能被物理遮挡（笔记本的防窥滑盖/遮挡片或贴纸）。请露出镜头，否则自动亮度会误判成深夜而把屏幕调到最暗。"
      return $out
    }
    $out.State='OK'
    $out.Detail="环境光灰度 $($out.Gray)（均值 $mean / 中位 $median / P90 $p90 / 标准差 $std）"
    return $out
  } catch {
    # 兜底：本函数内部的任何异常（枚举、解析、统计）都不能让 State 为空逃逸出去 ——
    # 调用方 Set-StrictMode -Off，空 State 会被当成“正常但没数据”，于是亮度悄悄停摆。
    # 实测踩过：一个 `-join` 写法错误就把整个采样吞掉，输出一条空白。
    $out.State = 'UNVERIFIED'
    $out.Detail = "采样过程内部出错：$($_.Exception.Message)。这是脚本自身的问题，不是摄像头故障，请把这一行原样反馈。"
    return $out
  } finally {
    Remove-Item $tmp, $elog, $eout -ErrorAction SilentlyContinue
  }
}

function Test-AmbientLightSensor {
  <# 回答用户原话里的疑问：“我这台机器到底有没有光线传感器？”
     判据分主次，且刻意区分“确认没有”与“当前进程查不了”——这两者对用户动作完全不同：
       确认没有  → 用摄像头（设备就是这种，已三次实测）
       查不了    → 换普通进程重跑，不能据此断定硬件不在

     主判据（沙箱内也可信）：注册表 HKLM\...\Control\Class 下 Class 缩写值为 'Sensor' 的类键，
       看它底下有没有实例。注册表读取不经 CIM/命名管道/RPC，所以不受本 harness 的沙箱拦截。
     辅判据（沙箱内可能假阴性）：WinRT Windows.Devices.Sensors.LightSensor::GetDefault()。
       无硬件时干净返回 null；但受限进程里 RPC 被拦也可能返回 null，故单独一条不足以定论。

     ⚠ 绝不硬编码 Sensor 类 GUID：换机器/换 Windows 版本 GUID 可能不同，
       而且本项目已因“凭记忆写 GUID”翻过车（见文件头注）。这里按 Class 值动态定位。
     ⚠ 必须自证注册表读取有效：先用已知类（Display/HIDClass/USB）试探，
       一个都读不到就说明这次注册表访问本身不可信，此时返回 UNKNOWN 而不是“无传感器”。 #>
  param(
    [hashtable]$ClassMap,                  # 伪造 Class 缩写 → 实例数，如 @{Display=1;HIDClass=1;USB=1;Sensor=3}
    $WinRtDefault = '__PROBE__',           # '__PROBE__' = 真去问 WinRT；$null = 假装没有；字符串 = 假装取到该 Id
    [string]$ClassRootOverride             # 伪造注册表根，用于 读不到/不完整 那两条分支
  )
  # ── 测试注入的动机（Sensor 实例数为 0，使 实例>0 → 保持待定 → 交给 WinRT 定夺 这条
  #    最容易出错的分支永远跑不到；不注入的话针对它的断言会是空过：条件恒真却显示 ✔，
  #    看起来覆盖了，实际一行都没执行 —— 本项目一路在抓的就是这个。生产调用一律省略参数。 ──
  $r = @{ Present = $null; Confidence = 'UNKNOWN'; Registry = ''; WinRt = ''; Sanity = ''; TotalInst = 0; BaseNote = ''; Detail = '' }
  $classRoot = if ($ClassRootOverride) { $ClassRootOverride } else { 'HKLM:\SYSTEM\CurrentControlSet\Control\Class' }
  try {
    # $ClassMap 注入时不查路径：伪造的 Class 表不需要真的注册表根存在
    if (-not $ClassMap -and -not (Test-Path $classRoot)) {
      $r.Detail = "读不到 $classRoot，无法判定有无光照传感器（不是‘没有’，是‘查不了’）。"
      return $r
    }
    # 单遍收集：Class 缩写 → 实例数（同名类可能多个键，累加）。
    # 不硬编码任何 GUID，也不读默认值（默认值是 MUI 间接引用，实测常为空 —— 用它筛选会得到假的“零命中”）。
    $byClass = @{}
    $sensorGuids = @()
    if ($ClassMap) {
      # 测试注入路径：直接用伪造的 Class → 实例数，跳过注册表枚举
      foreach ($k in $ClassMap.Keys) { $byClass[$k] = [int]$ClassMap[$k] }
      if ($byClass.ContainsKey('Sensor')) { $sensorGuids = @('(synthetic)') }
    } else {
      $classes = @(Get-ChildItem $classRoot -ErrorAction Stop)
      foreach ($c in $classes) {
        $cls = "$((Get-Item $c.PSPath -ErrorAction SilentlyContinue).GetValue('Class', $null))"
        if (-not $cls) { continue }
        $inst = @(Get-ChildItem $c.PSPath -ErrorAction SilentlyContinue).Count
        if ($byClass.ContainsKey($cls)) { $byClass[$cls] += $inst } else { $byClass[$cls] = $inst }
        if ($cls -eq 'Sensor') { $sensorGuids += $c.PSChildName }
      }
    }
    # 有效性自证：这几个已知类必须都读得到，否则整次注册表读取不可信（可能权限受限），
    # 此时**绝不下“无传感器”结论** —— 这正是本项目反复强调的“查不了 ≠ 没有”。
    $sanity = @('Display', 'HIDClass', 'USB')
    $sanityOk = @($sanity | Where-Object { $byClass.ContainsKey($_) }).Count
    # 自证明细单独放 Sanity 字段，不与下面的 Sensor 描述混在一个字段里
    $r.Sanity = ($sanity | ForEach-Object { if ($byClass.ContainsKey($_)) { "$_=✔" } else { "$_=✘" } }) -join ' '
    if ($sanityOk -lt $sanity.Count) {
      $r.Confidence = 'LOW'
      $r.Detail = "注册表读取不完整（只自证到 $sanityOk/$($sanity.Count) 个已知类：$($r.Sanity)），无法判定光照传感器有无。请在普通进程重跑。"
      return $r
    }
    $totalInst = if ($byClass.ContainsKey('Sensor')) { [int]$byClass['Sensor'] } else { 0 }
    $r.TotalInst = $totalInst
    # ⚠ 这三条分支**都不 return**：早前“无 Sensor 类 / 0 实例”两条直接返回，
    #   导致下面的 WinRT 辅判据根本没机会跑 —— 一台“传感器不走 Sensor 设备类注册”的机器
    #   会被假阴性报成“没有 ALS”。收敛全部放到 WinRT 之后统一做。
    if (-not $sensorGuids.Count) {
      $r.Registry = '无 Sensor 类'
      $r.Present = $false; $r.BaseNote = '注册表里没有任何 Class=Sensor 的设备类'
    } else {
      # 用重构后的 $sensorGuids（早前这里引用了已删除的 $sensorKeys/$guids，
      # 未定义变量在 PowerShell 里静默为 $null，会产出“Sensor 类 0 个”这种自相矛盾却不报错的消息）
      $r.Registry = "Sensor 类 $($sensorGuids.Count) 个（$($sensorGuids -join ', ')），实例 $totalInst"
      if ($totalInst -eq 0) {
        $r.Present = $false; $r.BaseNote = 'Sensor 类已注册但底下 0 个实例'
      } else {
        # ⚠ 实例 >0 只能证明“设备有传感器”，**不能**证明其中有光照传感器：
        #   Sensor 类涵盖加速度计/陀螺仪/磁力计/接近/光照等全部类型，注册表分不出具体是哪类。
        #   早前这里直接给 Present=$true + Confidence=HIGH，在一台只有加速度计的机器上会谎报
        #   “有光照传感器”，进而让体检建议用户去用一个根本不存在的 ALS。
        #   所以这里保持待定，交给下面的 WinRT 辅判据定夺。
        $r.Present = $null; $r.Confidence = 'PENDING'
        $r.BaseNote = "注册表有 $totalInst 个传感器类实例，但注册表分不出类型"
      }
    }
  } catch {
    $r.Detail = "注册表查询异常：$($_.Exception.Message)（这是‘查不了’，不是‘没有’）"
    return $r
  }
  # 辅判据：WinRT LightSensor —— 唯一能直接回答“有没有可用的光照传感器”的高层 API。
  # 但受限进程里 RPC 被拦会假阴性返回 null，所以它只在“注册表说可能有”时起决定作用，
  # 不能单凭它一条定论“没有”（设备走的是注册表 0 实例那条强负面路径，不依赖这里的 null）。
  $probeWinRt = ($WinRtDefault -eq '__PROBE__')
  try {
    if ($probeWinRt) {
      $null = [Windows.Devices.Sensors.LightSensor, Windows.Devices.Sensors, ContentType=WindowsRuntime]
      $ls = [Windows.Devices.Sensors.LightSensor]::GetDefault()
    } else {
      # 注入：$null = 假装没有；字符串 = 假装取到该 Id（下游只用 $ls.Id，故用哈希表冒充对象即可）
      $ls = if ($null -eq $WinRtDefault) { $null } else { @{ Id = "$WinRtDefault" } }
    }
    if ($null -ne $ls) {
      $r.WinRt = "GetDefault=$($ls.Id)" + $(if ($probeWinRt) { '' } else { '（注入）' })
      # WinRT 明确给出默认光照传感器 ⇒ 正面证据，无论注册表如何都可定论“有”。
      # 这也正是上面三条分支不 return 的意义：覆盖“传感器不走 Sensor 设备类注册”的机器。
      $r.Present = $true; $r.Confidence = 'HIGH'
      $r.Detail = "WinRT 取到默认光照传感器（$($ls.Id)）⇒ 设备有 ALS。" +
                  '可直读 lux，比摄像头准、不占镜头、无需隐私授权，建议作为首选环境光来源。'
      return $r
    }
    $r.WinRt = 'GetDefault=null' + $(if ($probeWinRt) { '' } else { '（注入）' })
    if ($r.Confidence -eq 'PENDING') {
      # 注册表说有传感器、WinRT 却没给默认光照传感器。两种真因在此无法区分：
      #   ① 设备确实只有非光照传感器（加速度计等）→ 这就是真结论
      #   ② 受限进程里 WinRT RPC 被拦 → 假阴性
      # 诚实的结论是“待定”，绝不武断成“没有”（查不了 ≠ 没有）。
      $r.Confidence = 'MEDIUM'
      $r.Detail = "$($r.BaseNote)；WinRT 未返回默认光照传感器。" +
                  '若设备只有加速度计／接近等非光照传感器，这就是真结论；' +
                  '若当前在受限进程里则可能是假阴性 —— 请在普通用户进程重跑本探测。'
    }
  } catch {
    $r.WinRt = "异常:$($_.Exception.Message.Split("`n")[0])"
    if ($r.Confidence -eq 'PENDING') {
      $r.Confidence = 'LOW'
      $r.Detail = "$($r.BaseNote)；WinRT 探测异常（$($r.WinRt)），无法确认其中有无光照传感器。请在普通用户进程重跑。"
    }
  }
  # 负面结论的收敛：只有注册表这条主判据（不经 CIM/RPC，沙箱内也可信）能给 HIGH，
  # WinRT 的 null 单独不足以定论“没有”—— 它走 RPC，受限进程里会假阴性。
  if ($r.Present -eq $false -and -not $r.Detail) {
    $r.Confidence = 'HIGH'
    $r.Detail = "$($r.BaseNote)，且 WinRT 也未返回默认光照传感器 ⇒ 未检测到硬件光照传感器" +
                '（主判据来自注册表，沙箱内也成立）。用内置摄像头作为环境光来源。'
  }
  return $r
}

Export-ModuleMember -Function Get-AmbientSample, Test-CameraDeviceState, Resolve-CameraInstancePath, Get-DshowCameras, Convert-AltIdToInstanceId, Get-CameraPrivacyConsent, Test-AmbientLightSensor
