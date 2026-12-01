# bin 目录

本目录存放**取帧组件**：

```text
ScreenAutoBrightness.Camera.exe
ScreenAutoBrightness.Camera.sha256
```

它不是本项目的 C# 源码，而是一个静态 FFmpeg CLI 可执行文件，仅被改名为
`ScreenAutoBrightness.Camera.exe`。`lib\Camera.psm1` 以子进程方式调用它：

```text
-f dshow -i video="<camera>" -frames:v 1 -vf scale=32:24:flags=area -pix_fmt gray ...
```

## 源码仓库为什么没有这个文件

该二进制约 87 MB，GitHub 源码仓库不收录大二进制。获取方式二选一：

1. 从 GitHub Releases 页面下载安装包
   `ScreenAutoBrightness-*-setup.exe` 中解出 `bin\ScreenAutoBrightness.Camera.exe`；
2. 自己下载静态 FFmpeg（Windows x64），然后执行：

   ```powershell
   pwsh -File tools\prepare-camera.ps1 -FfmpegPath C:\ffmpeg\bin\ffmpeg.exe
   ```

## 许可证

Release 安装包中的该文件来自 FFmpeg 7.1.1 essentials build（gyan.dev，GPLv3 构建）。
再分发时必须保留其许可证与来源说明，详见仓库根目录 `THIRD_PARTY_NOTICES.md`。
