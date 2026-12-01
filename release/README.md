# Release

| 文件 | 说明 |
| --- | --- |
| `ScreenAutoBrightness-1.1.0-setup.exe` | Windows 10/11 x64 安装包，SHA256 见 `SHA256SUMS.txt` |
| `SHA256SUMS.txt` | 安装包校验值 |

当前安装包 SHA256：

```text
D722598CC66EAC2694CF4D0BDE114E84FCE2D571F57B8A593696BF88B92F4E90
```

安装包使用自签证书 `CN=ZK Studio` 做 SHA256 签名。安装时会把随包的公开证书
`sign\ZKStudio.cer` 导入当前用户的“受信任的根证书颁发机构”，以便资源管理器显示发布者；
私钥不随包、不在仓库中。如果不需要这个信任，可直接运行安装目录中的 `ScreenAutoBrightness.exe`。

安装包内包含 FFmpeg 7.1.1 取帧组件，许可证说明见仓库根目录 `THIRD_PARTY_NOTICES.md`。
