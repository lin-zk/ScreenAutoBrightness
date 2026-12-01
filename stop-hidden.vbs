' 屏幕自动亮度 —— 停止引擎与托盘（无控制台窗口）
Dim sh
Set sh = CreateObject("WScript.Shell")
sh.Run "schtasks.exe /end /tn ScreenAutoBrightness", 0, True
sh.Run "schtasks.exe /end /tn ScreenAutoBrightnessTray", 0, True
