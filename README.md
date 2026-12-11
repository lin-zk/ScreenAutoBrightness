# 屏幕自动亮度 · ScreenAutoBrightness

用摄像头当“测光表”，根据环境光自动调节 **内置屏** 与 **外接屏** 亮度。完全离线，适合没有环境光传感器的台式机、笔记本和外接显示器。

## 特性

- **内置屏**：通过 Windows WMI 背光（`WmiMonitorBrightness`）调光，兼容大多数笔记本。
- **外接 HDR 屏**：通过 CCD `SET_SDR_WHITE_LEVEL` 调整 SDR 内容亮度，支持 80–480 nits。
- **外接 SDR 屏**：通过 DDC/CI 调光；`auto` 模式会按屏幕能力自动选择通道。部分屏幕固件的 `GetMonitorCapabilities` 会失败或能力位不含亮度，但 VCP `0x10` 读写正常，程序以实测为准，不因此判死。
- **逐屏卡片**：每块屏幕独立显示、独立开关、独立滑杆；外接屏热插拔自动接管。
- **摄像头测光**：每 5 秒取一帧，缩到 32×24 灰度图，只用内存中的亮度统计值，不保存画面。
- **托盘常驻**：左键单击托盘图标打开主界面；右键菜单可暂停/恢复；滚轮可直接调亮度。
- **夜间护眼**：按时间段压低亮度上限。
- **离线与完整性校验**：安装时给主程序和取帧组件添加出站阻断防火墙规则；启动前用 `scripts.manifest` 校验脚本与二进制哈希。
- **无 IPC**：界面与引擎只通过本目录内的 `status.json`、`ui.json`、`pause.flag`、`override.json` 交换状态，不监听端口、不注册 COM。

## 安装（Release）

从 GitHub Releases 下载 `ScreenAutoBrightness-1.1.0-setup.exe`，双击安装：

1. 选择安装位置，建议保留“开机自动启动”。
2. 安装程序会复制文件、注册开机自启计划任务、添加防火墙出站阻断、建立快捷方式与卸载项。
3. 第一次使用摄像头时，Windows/安全软件可能弹出隐私提示；请求摄像头的程序是安装目录下的 `ScreenAutoBrightness.Camera.exe`，请允许。

> 当前发布包使用自签证书 `CN=ZK Studio` 签名，安装时会将该证书导入“受信任的根证书颁发机构”。如果不想改系统信任区，可以直接运行安装目录中的 `ScreenAutoBrightness.exe`。校验安装包：

```powershell
Get-FileHash .\ScreenAutoBrightness-1.1.0-setup.exe -Algorithm SHA256
# 与 GitHub Releases 里的 SHA256SUMS.txt 对照
```

卸载：Windows 设置 → 应用 → 屏幕自动亮度；或运行安装目录下的 `卸载-屏幕自动亮度.exe`。

## 从源码构建

### 环境

- Windows 10/11 x64
- .NET Framework 4.8（Windows 10/11 自带）
- Visual Studio 2022 Build Tools（需要 Roslyn `csc.exe`；安装 “.NET Framework 4.x 开发工具” 与 Windows SDK 的 `signtool.exe` 可选）
- PowerShell 5.1 或 PowerShell 7

### 1. 准备取帧组件

仓库不收录 87 MB 的 FFmpeg 二进制。二选一：

```powershell
# A. 从 Release 安装包中解出 bin\ScreenAutoBrightness.Camera.exe 放到 bin\
# B. 自己准备静态 FFmpeg
pwsh -File tools\prepare-camera.ps1 -FfmpegPath C:\ffmpeg\bin\ffmpeg.exe
```

### 2. 构建

```powershell
pwsh -File tools\build.ps1
```

本地构建产物（`release/` 已被 `.gitignore` 忽略，不进入 Git；发布时上传到 GitHub Releases）：

```text
build\安装-屏幕自动亮度.exe          # 中间产物
release\ScreenAutoBrightness-1.1.0-setup.exe
release\SHA256SUMS.txt
```

签名是可选的，私钥和 PFX 密码不要提交进仓库。支持两种方式：

```powershell
# 方式一：使用当前用户证书库里的代码签名证书（推荐，私钥不出证书库）
$env:SAB_CERT_THUMBPRINT = '<你的代码签名证书指纹>'
pwsh -File tools\build.ps1

# 方式二：临时传入 PFX（构建结束即丢弃）
$env:SAB_PFX = 'C:\path\code-signing.pfx'
$env:SAB_PFX_PASSWORD = '***'
pwsh -File tools\build.ps1
```

也可以显式关闭签名：

```powershell
pwsh -File tools\build.ps1 -SkipSign
```

构建脚本使用相对仓库根目录的路径；如果 `csc.exe`/`signtool.exe` 不在默认位置，可用 `-Csc`、`-SignTool` 指定。

## 配置

首次安装会把 `config.example.json` 复制为安装目录下的 `config.json`。图形界面的“高级设置”会覆盖常用项；需要精调时可直接编辑 `config.json`，保存后重启引擎生效。

示例配置是**脱敏模板**：摄像头设备名与 EDID 留空，程序会自动选择第一块可用摄像头/第一块外接屏。多屏或摄像头较多的机器，建议在“高级设置”里点“检查”选择具体设备。

主要配置块：

| 块 | 作用 |
| --- | --- |
| `采样.间隔秒` | 环境光采样周期，默认 5 秒 |
| `摄像头.设备名 / 设备ID` | 摄像头选择；留空自动选择 |
| `环境光曲线.points` | 灰度值 → 目标亮度（0–1）的映射控制点 |
| `外接屏.控制通道` | `auto` / `sdrwhite` / `ddc` / `off` |
| `外接屏.标识` | EDID 厂商/产品号或友好名；留空匹配任意外接屏 |
| `夜间护眼` | 起止时间与亮度上限 |
| `日志` | 日志文件与 10 MB 上限 |

## 架构

```text
ScreenAutoBrightness/
├─ src/
│  ├─ Core.cs          路径、配置、JSON、进程与计划任务等基础设施
│  ├─ Ui.cs            WPF 主界面、设置页、托盘、滚轮调光
│  ├─ Setup.cs         单文件安装包：解包 payload、注册系统项
│  └─ Uninstall.cs     独立卸载器
├─ lib/
│  ├─ Brightness.psm1  内置屏 WMI 背光
│  ├─ Displays.psm1    屏幕快照、EDID、内置/外接判定
│  ├─ Camera.psm1      调用取帧组件并计算灰度统计
│  ├─ SdrWhite.psm1    外接 HDR 屏 SDR 白电平
│  ├─ DdcCi.psm1       外接 SDR 屏 DDC/CI
│  ├─ NvApi.psm1       NvAPI 拓扑对账
│  └─ Util.psm1        日志、配置、文件工具
├─ AutoBrightness.ps1  调光引擎主循环
├─ launcher.ps1        注册/注销开机自启
├─ config.example.json 脱敏配置模板
├─ bin/                取帧组件（Release 提供，源码仓库不含大二进制）
└─ tools/              构建与取帧组件准备脚本
```

数据流：

```text
摄像头帧 → 32×24 灰度 → 均值/中位数 → 环境光曲线 → 目标亮度
                                                   ├→ WMI 内置屏
                                                   ├→ CCD SDR white（HDR 外接）
                                                   └→ DDC/CI（SDR 外接）
```

界面与引擎通过安装目录里的文件通信：

- `status.json`：引擎每轮写入当前亮度、环境判断、屏幕信息
- `ui.json`：界面保存的用户覆盖设置
- `pause.flag`：暂停自动调光
- `override.json`：手动拖动后的一次性目标值

## 隐私与安全

- **完全离线**：程序没有联网代码；安装时对 `ScreenAutoBrightness.exe` 与 `bin\ScreenAutoBrightness.Camera.exe` 添加出站阻断规则。
- **摄像头画面不落盘**：每帧只在内存中缩放并计算灰度统计，不保存、不上传。
- **完整性校验**：`scripts.manifest` 覆盖随包脚本与取帧组件；哈希不符时拒绝拉起引擎。
- **无 IPC 服务**：不监听端口、不注册 COM、不开命名管道。

## 已知限制

- 仅支持 Windows 10/11 x64；WPF 界面需要 .NET Framework 4.8。
- 内置屏调光依赖厂商 WMI 背光实现；少数机型不暴露 `WmiMonitorBrightness`。
- 外接 HDR 通道依赖显卡驱动与屏幕对 `SET_SDR_WHITE_LEVEL` 的支持；不支持的屏幕请改用 `ddc`。
- 摄像头被其他程序占用、或被安全软件拦截时，引擎会保持当前亮度并在状态栏提示。
- 开机自启通过当前用户的登录计划任务实现；`pause.flag` 存在时开机只启动托盘，自动调光仍保持暂停。

## 许可证

本项目源码采用 [MIT License](LICENSE)。

Release 安装包内嵌的取帧组件是 **FFmpeg 7.1.1 essentials build（gyan.dev，GPLv3 构建）**，其许可证与源码获取方式见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。如果你重新构建并分发安装包，请保留该说明并遵守 FFmpeg 的 GPL 条款。

