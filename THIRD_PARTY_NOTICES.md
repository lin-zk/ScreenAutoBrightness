# 第三方组件说明

## FFmpeg / ScreenAutoBrightness.Camera.exe

Release 安装包内的 `bin\ScreenAutoBrightness.Camera.exe` 是一个重新命名的
**FFmpeg 7.1.1 essentials build** 静态可执行文件，用于通过 DirectShow 从摄像头取一帧。

- 上游项目：FFmpeg — https://ffmpeg.org/
- 构建来源：https://www.gyan.dev/ffmpeg/builds/
- 构建配置：`--enable-gpl --enable-version3 --enable-static`（GPLv3 构建）
- 对应源码：https://ffmpeg.org/download.html 与 https://www.gyan.dev/ffmpeg/builds/#sources
- 许可证：GNU General Public License v3.0 — https://www.gnu.org/licenses/gpl-3.0.html

该二进制不在本仓库的 Git 历史中；它只随 Release 安装包分发。本项目源代码（`src/`、`lib/`、
`*.ps1` 等）仍按根目录 `LICENSE` 的 MIT 许可证授权。再分发包含 FFmpeg 的安装包时，
请保留本说明，并向接收者提供获取对应 FFmpeg 源码的方式；如果修改了 FFmpeg，还需按
GPLv3 提供修改后的源码。

## Windows / .NET

程序使用 Windows 自带的 .NET Framework 4.8、WPF、WMI、CCD、DDC/CI 与 Media Foundation
接口。这些组件不随本仓库分发，使用条款遵循各自的平台许可。
