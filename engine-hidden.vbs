' 屏幕自动亮度 —— 引擎静默启动（供计划任务调用，不产生任何控制台窗口）
Dim fso, sh, root, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")
root = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & root & "\AutoBrightness.ps1"""
sh.Run cmd, 0, False
