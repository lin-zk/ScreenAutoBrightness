@echo off
chcp 65001 >nul
rem 让系统与火绒不再拦截：Defender 排除 + 防火墙出站阻断 + 火绒信任区三步指引（会弹 UAC）
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0注册信任.ps1"
echo.
pause