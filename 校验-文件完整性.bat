@echo off
chcp 65001 >nul
rem 重建脚本与 ffmpeg 的 SHA256 清单（修改脚本/更新 ffmpeg 后必须跑一次，否则托盘拒绝启动）
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0校验-文件完整性.ps1"
echo.
pause