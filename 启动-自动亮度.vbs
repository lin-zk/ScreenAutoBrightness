' 屏幕自动亮度 —— 无控制台启动托盘（双击这个文件即可，不会有黑窗口）
Dim fso, sh, p
Set fso = CreateObject("Scripting.FileSystemObject")
p = fso.GetParentFolderName(WScript.ScriptFullName) & "\ScreenAutoBrightness.exe"
On Error Resume Next
CreateObject("WScript.Shell").Run """" & p & """", 0, False
