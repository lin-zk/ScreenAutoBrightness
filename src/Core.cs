
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Management;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace ScreenAutoBrightness
{
    public static class AppInfo
    {
        public const string Product = "屏幕自动亮度";
        public const string Version = "1.1.0";
        public const string BuildDate = "2026-11-30";
        public const string Publisher = "ZK Studio";
    }

    public static class Paths
    {
        public static string Root = ".";
        public static string Status { get { return Path.Combine(Root, "status.json"); } }
        public static string Pause { get { return Path.Combine(Root, "pause.flag"); } }
        public static string Stop { get { return Path.Combine(Root, "stop.flag"); } }
        public static string Override { get { return Path.Combine(Root, "override.json"); } }
        public static string ShowFlag { get { return Path.Combine(Root, "show.flag"); } }
        public static string Ui { get { return Path.Combine(Root, "ui.json"); } }
        public static string Config { get { return Path.Combine(Root, "config.json"); } }
        public static string Log { get { return Path.Combine(Root, "log.txt"); } }
        public static string TrayLog { get { return Path.Combine(Root, "tray.log"); } }
        public static string Manifest { get { return Path.Combine(Root, "scripts.manifest"); } }
        public const string EngineTask = "ScreenAutoBrightness";
        public const string TrayTask = "ScreenAutoBrightnessTray";
    }

    public class Targets { public int dark = 80; public int mid = 200; public int bright = 360; }
    public class Night { public bool enabled = true; public string start = "23:00"; public string end = "07:00"; public int maxPct = 40; }

    public class UiCfg
    {
        public int intervalSec = 5;
        public bool internalEnabled = true;
        public int internalMinPct = 5;
        public int internalMaxPct = 100;
        public int internalDeadzonePct = 3;
        public bool externalEnabled = true;
        public string channel = "auto";
        public int externalDeadzoneNits = 8;
        public Targets targets = new Targets();
        public Night night = new Night();
        public string cameraDevice = "";
        public double internalBias = 0;
        public double externalBias = 0;
        // 逐屏配置：key 为 "internal" 或 "ext:<GDI 路径>"。旧字段保留用于迁移。
        public Dictionary<string, bool> displayEnabled = new Dictionary<string, bool>();
        public Dictionary<string, double> displayBias = new Dictionary<string, double>();
        // 全局快捷键（空字符串=禁用）；格式如 "Ctrl+Alt+Up"
        public string hotkeyUp = "Ctrl+Alt+Shift+Up";
        public string hotkeyDown = "Ctrl+Alt+Shift+Down";
        public string hotkeyToggle = "Ctrl+Alt+Shift+A";
    }

    public static class Json
    {
        static readonly JavaScriptSerializer S = new JavaScriptSerializer();

        public static UiCfg LoadUi()
        {
            try
            {
                if (File.Exists(Paths.Ui))
                {
                    UiCfg c = S.Deserialize<UiCfg>(File.ReadAllText(Paths.Ui, Encoding.UTF8));
                    if (c != null)
                    {
                        if (c.targets == null) c.targets = new Targets();
                        if (c.night == null) c.night = new Night();
                        if (c.displayEnabled == null) c.displayEnabled = new Dictionary<string, bool>();
                        if (c.displayBias == null) c.displayBias = new Dictionary<string, double>();
                        return c;
                    }
                }
            }
            catch { }
            return new UiCfg();
        }

        public static void SaveUi(UiCfg c) { File.WriteAllText(Paths.Ui, S.Serialize(c), new UTF8Encoding(true)); }

        public static Dictionary<string, object> ReadStatus()
        {
            try
            {
                if (!File.Exists(Paths.Status)) return null;
                return S.Deserialize<Dictionary<string, object>>(File.ReadAllText(Paths.Status, Encoding.UTF8));
            }
            catch { return null; }
        }


    }

    // 界面直写通道：拖动/快捷键时 GUI 自己写屏，不再等引擎下一拍，做到真正跟手。
    // 内置屏走 WMI 背光；外接 HDR 屏走 CCD 的 SET_SDR_WHITE_LEVEL（同一未文档化命令，
    // 结构与 lib\SdrWhite.psm1 完全一致：HEADER 20B + uint raw + byte flag，SizeOf=28）。
    public static class Bright
    {
        [StructLayout(LayoutKind.Sequential)]
        struct Header { public int type; public uint size; public uint luidLow; public int luidHigh; public uint id; }

        [StructLayout(LayoutKind.Sequential)]
        struct GetWhiteInfo { public Header header; public uint raw; }

        [StructLayout(LayoutKind.Sequential)]
        struct SetWhiteInfo { public Header header; public uint raw; public byte flag; }

        [DllImport("user32.dll")]
        static extern int DisplayConfigGetDeviceInfo(ref GetWhiteInfo info);
        [DllImport("user32.dll")]
        static extern int DisplayConfigSetDeviceInfo(ref SetWhiteInfo info);

        public static bool SetInternal(int pct)
        {
            try
            {
                if (pct < 1) pct = 1; if (pct > 100) pct = 100;
                using (ManagementObjectSearcher se = new ManagementObjectSearcher(
                    "root\\WMI", "SELECT * FROM WmiMonitorBrightnessMethods"))
                {
                    foreach (ManagementObject mo in se.Get())
                    {
                        using (mo)
                        {
                            mo.InvokeMethod("WmiSetBrightness", new object[] { 1, (byte)pct });
                            return true;
                        }
                    }
                }
            }
            catch { }
            return false;
        }

        public static int? GetInternal()
        {
            try
            {
                using (ManagementObjectSearcher se = new ManagementObjectSearcher(
                    "root\\WMI", "SELECT CurrentBrightness FROM WmiMonitorBrightness"))
                {
                    foreach (ManagementObject mo in se.Get())
                    {
                        using (mo) return Convert.ToInt32(mo["CurrentBrightness"]);
                    }
                }
            }
            catch { }
            return null;
        }

        public static uint GetWhiteRaw(uint luidLow, int luidHigh, uint targetId, out int err)
        {
            GetWhiteInfo g = new GetWhiteInfo();
            g.header.type = 11; // GET_SDR_WHITE_LEVEL
            g.header.size = (uint)Marshal.SizeOf(typeof(GetWhiteInfo));
            g.header.luidLow = luidLow; g.header.luidHigh = luidHigh; g.header.id = targetId;
            err = DisplayConfigGetDeviceInfo(ref g);
            return g.raw;
        }

        public static bool SetWhite(int nits, uint luidLow, int luidHigh, uint targetId)
        {
            if (targetId == 0 || nits <= 0) return false;
            try
            {
                uint raw = (uint)Math.Round(nits / 80.0 * 1000.0, MidpointRounding.AwayFromZero);
                SetWhiteInfo s = new SetWhiteInfo();
                s.header.type = unchecked((int)0xFFFFFFEE); // SET_SDR_WHITE_LEVEL
                s.header.size = (uint)Marshal.SizeOf(typeof(SetWhiteInfo));
                s.header.luidLow = luidLow; s.header.luidHigh = luidHigh; s.header.id = targetId;
                s.raw = raw; s.flag = 1;
                return DisplayConfigSetDeviceInfo(ref s) == 0;
            }
            catch { return false; }
        }

        // ── DDC/CI 通道（非 HDR 外接屏）─────────────────────────────────
        // 与 lib\DdcCi.psm1 走同一套 VCP 0x10，但这里是进程内直写：
        // 引擎被拖动临时终止时，外接屏仍然跟手，不再等引擎下一拍。
        [StructLayout(LayoutKind.Sequential)]
        struct RECT { public int left, top, right, bottom; }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct MONITORINFOEX
        {
            public int cbSize;
            public RECT rcMonitor, rcWork;
            public uint dwFlags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szDevice;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct PHYSICAL_MONITOR
        {
            public IntPtr hPhysicalMonitor;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string szPhysicalMonitorDescription;
        }

        delegate bool MonitorEnumProc(IntPtr hMonitor, IntPtr hdc, IntPtr rect, IntPtr data);

        [DllImport("user32.dll")]
        static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, MonitorEnumProc cb, IntPtr data);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFOEX info);
        [DllImport("dxva2.dll", SetLastError = true)]
        static extern bool GetNumberOfPhysicalMonitorsFromHMONITOR(IntPtr hMonitor, out uint number);
        [DllImport("dxva2.dll", SetLastError = true)]
        static extern bool GetPhysicalMonitorsFromHMONITOR(IntPtr hMonitor, uint arraySize, [Out] PHYSICAL_MONITOR[] array);
        [DllImport("dxva2.dll", SetLastError = true)]
        static extern bool SetVCPFeature(IntPtr hPhysicalMonitor, byte code, uint value);
        [DllImport("dxva2.dll", SetLastError = true)]
        static extern bool GetVCPFeatureAndVCPFeatureReply(IntPtr hPhysicalMonitor, byte code,
            out uint codeType, out uint current, out uint max);
        [DllImport("dxva2.dll")]
        static extern bool DestroyPhysicalMonitors(uint arraySize, [In] PHYSICAL_MONITOR[] array);

        const byte VcpBrightness = 0x10;

        static IntPtr FindHMonitor(string gdi)
        {
            IntPtr found = IntPtr.Zero;
            if (string.IsNullOrEmpty(gdi)) return found;
            try
            {
                EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, delegate(IntPtr h, IntPtr hdc, IntPtr r, IntPtr d)
                {
                    MONITORINFOEX mi = new MONITORINFOEX();
                    mi.cbSize = Marshal.SizeOf(typeof(MONITORINFOEX));
                    mi.szDevice = "";
                    if (GetMonitorInfo(h, ref mi) && string.Equals(mi.szDevice, gdi, StringComparison.OrdinalIgnoreCase))
                    {
                        found = h;
                        return false;
                    }
                    return true;
                }, IntPtr.Zero);
            }
            catch { }
            return found;
        }

        static PHYSICAL_MONITOR[] OpenPhysical(IntPtr hMonitor, out uint count)
        {
            count = 0;
            try
            {
                if (!GetNumberOfPhysicalMonitorsFromHMONITOR(hMonitor, out count) || count == 0) return null;
                PHYSICAL_MONITOR[] arr = new PHYSICAL_MONITOR[count];
                for (int i = 0; i < arr.Length; i++)
                {
                    arr[i].hPhysicalMonitor = IntPtr.Zero;
                    arr[i].szPhysicalMonitorDescription = "";
                }
                if (!GetPhysicalMonitorsFromHMONITOR(hMonitor, count, arr)) { count = 0; return null; }
                return arr;
            }
            catch { count = 0; return null; }
        }

        public static bool DdcRead(string gdi, out int cur, out int max)
        {
            cur = 0; max = 0;
            IntPtr hm = FindHMonitor(gdi);
            if (hm == IntPtr.Zero) return false;
            uint n;
            PHYSICAL_MONITOR[] arr = OpenPhysical(hm, out n);
            if (arr == null) return false;
            try
            {
                uint t, c, m;
                if (!GetVCPFeatureAndVCPFeatureReply(arr[0].hPhysicalMonitor, VcpBrightness, out t, out c, out m)) return false;
                if (m == 0) return false;
                cur = (int)c; max = (int)m;
                return true;
            }
            catch { return false; }
            finally { try { if (n > 0) DestroyPhysicalMonitors(n, arr); } catch { } }
        }

        // 写完必须回读一致才算成功：DDC 写失败时驱动常常照样返回 TRUE，
        // 只信回读结果，避免"界面显示成功、屏幕没动"。
        public static bool DdcWrite(string gdi, int pct, out int before, out int after)
        {
            before = -1; after = -1;
            IntPtr hm = FindHMonitor(gdi);
            if (hm == IntPtr.Zero) return false;
            uint n;
            PHYSICAL_MONITOR[] arr = OpenPhysical(hm, out n);
            if (arr == null) return false;
            try
            {
                uint t, cur, max;
                if (!GetVCPFeatureAndVCPFeatureReply(arr[0].hPhysicalMonitor, VcpBrightness, out t, out cur, out max) || max == 0) return false;
                before = (int)cur;
                if (pct < 0) pct = 0;
                if (pct > 100) pct = 100;
                uint target = (uint)Math.Round(pct / 100.0 * max, MidpointRounding.AwayFromZero);
                if (!SetVCPFeature(arr[0].hPhysicalMonitor, VcpBrightness, target)) return false;
                int tol = Math.Max(1, (int)Math.Round(max * 0.03));
                for (int i = 0; i < 8; i++)
                {
                    try { Thread.Sleep(i == 0 ? 60 : 40); } catch { }
                    uint t2, c2, m2;
                    if (GetVCPFeatureAndVCPFeatureReply(arr[0].hPhysicalMonitor, VcpBrightness, out t2, out c2, out m2))
                    {
                        after = (int)c2;
                        if (Math.Abs(after - (int)target) <= tol) return true;
                    }
                }
                return after >= 0 && Math.Abs(after - (int)target) <= tol;
            }
            catch { return false; }
            finally { try { if (n > 0) DestroyPhysicalMonitors(n, arr); } catch { } }
        }
    }

    public static class Sys
    {
        const long LogMaxBytes = 10L * 1024 * 1024;
        const long LogKeepBytes = 9L * 1024 * 1024;
        static readonly object LogGate = new object();
        static long _logBytes = -1;

        public static void Log(string s)
        {
            try
            {
                string line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " [APP] " + s + "\r\n";
                int bytes = Encoding.UTF8.GetByteCount(line);
                lock (LogGate)
                {
                    if (_logBytes < 0)
                    {
                        try { _logBytes = File.Exists(Paths.TrayLog) ? new FileInfo(Paths.TrayLog).Length : 0; }
                        catch { _logBytes = 0; }
                    }
                    if (_logBytes + bytes > LogMaxBytes) CompactLog();
                    File.AppendAllText(Paths.TrayLog, line, new UTF8Encoding(true));
                    _logBytes += bytes;
                }
            }
            catch { }
        }

        // 日志超过 10MB 时只回退最旧约 1MB，保留最近 9MB；避免长期挂机把盘写满，也不会一次删掉九成。
        static void CompactLog()
        {
            try
            {
                FileInfo fi = new FileInfo(Paths.TrayLog);
                if (!fi.Exists) { _logBytes = 0; return; }
                if (fi.Length <= LogMaxBytes) { _logBytes = fi.Length; return; }
                long keep = Math.Min(LogKeepBytes, fi.Length);
                byte[] buf = new byte[(int)keep];
                int read = 0;
                using (FileStream fs = new FileStream(Paths.TrayLog, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                {
                    fs.Seek(-keep, SeekOrigin.End);
                    while (read < keep)
                    {
                        int n = fs.Read(buf, read, (int)(keep - read));
                        if (n <= 0) break;
                        read += n;
                    }
                }
                string text = Encoding.UTF8.GetString(buf, 0, read);
                int nl = text.IndexOf('\n');
                if (nl >= 0) text = text.Substring(nl + 1);
                string header = "===== 日志超过 10MB，已自动保留最近部分 =====\r\n";
                File.WriteAllText(Paths.TrayLog, header + text, new UTF8Encoding(true));
                _logBytes = Encoding.UTF8.GetByteCount(header + text);
            }
            catch
            {
                try { _logBytes = File.Exists(Paths.TrayLog) ? new FileInfo(Paths.TrayLog).Length : 0; } catch { }
            }
        }

        public static int Run(string exe, string args, int waitMs)
        {
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo(exe, args);
                psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.WindowStyle = ProcessWindowStyle.Hidden;
                Process p = Process.Start(psi);
                if (p == null) return -1;
                if (waitMs > 0) p.WaitForExit(waitMs);
                return p.HasExited ? p.ExitCode : 0;
            }
            catch (Exception ex) { Log("执行失败 " + exe + "：" + ex.Message); return -1; }
        }

        public static bool TaskExists(string name)
        {
            try
            {
                string dir = Path.Combine(Environment.SystemDirectory, "Tasks");
                if (File.Exists(Path.Combine(dir, name))) return true;
                if (Directory.Exists(dir)) return false;
            }
            catch { }
            return Run("schtasks.exe", "/query /tn \"" + name + "\"", 15000) == 0;
        }

        public static void EngineRestart()
        {
            // 必须走完整停止链路：只 /end 会留下孤儿 powershell 占着单实例互斥体，
            // 新实例会被互斥体挡掉，看起来"重启后引擎没了"。
            EngineStop();
            try { if (File.Exists(Paths.Stop)) File.Delete(Paths.Stop); } catch { }
            Thread.Sleep(300);
            Run("schtasks.exe", "/run /tn \"" + Paths.EngineTask + "\"", 15000);
        }

        // schtasks /end 只结束任务实例本身；wscript 拉起的 powershell 与取帧子进程可能变成孤儿，
        // 结果就是关了托盘还在每隔几秒打开摄像头。所以停止必须「文件标志 + 结束任务 + 清残留」三步。
        public static void EngineStop()
        {
            int pid = 0;
            try
            {
                Dictionary<string, object> st = Json.ReadStatus();
                if (st != null && st.ContainsKey("pid")) pid = Convert.ToInt32(st["pid"]);
            }
            catch { }
            try { File.WriteAllText(Paths.Stop, DateTime.Now.ToString("s"), new UTF8Encoding(true)); } catch { }
            Run("schtasks.exe", "/end /tn \"" + Paths.EngineTask + "\"", 8000);
            Thread.Sleep(900);
            int killed = KillLeftoverEngine();
            // status.json 每拍都带引擎自身 PID：直接按它收掉，比按命令行扫更可靠
            if (pid > 0)
            {
                try
                {
                    Process p = Process.GetProcessById(pid);
                    if (p.ProcessName.ToLowerInvariant().IndexOf("powershell") >= 0) { p.Kill(); killed++; }
                }
                catch { }
            }
            Run("taskkill.exe", "/F /IM ScreenAutoBrightness.Camera.exe", 5000);
            Log("停止引擎：pid=" + pid + "，清理残留进程 " + killed + " 个");
        }

        // 用 WMI 直接枚举命令行，避免再起一个 powershell 去杀 powershell（那层本身也可能被拦/拖慢）
        public static int KillLeftoverEngine()
        {
            int n = 0, total = 0, noCmd = 0, match = 0;
            try
            {
                using (ManagementObjectSearcher q = new ManagementObjectSearcher(
                    "SELECT ProcessId, CommandLine FROM Win32_Process WHERE Name='powershell.exe'"))
                {
                    foreach (ManagementObject mo in q.Get())
                    {
                        total++;
                        try
                        {
                            string cl = Convert.ToString(mo["CommandLine"]);
                            if (string.IsNullOrEmpty(cl)) { noCmd++; continue; }
                            if (cl.IndexOf("AutoBrightness.ps1", StringComparison.OrdinalIgnoreCase) < 0) continue;
                            match++;
                            int pid = Convert.ToInt32(mo["ProcessId"]);
                            Process.GetProcessById(pid).Kill();
                            n++;
                        }
                        catch { }
                    }
                }
            }
            catch (Exception ex) { Log("清理残留引擎失败：" + ex.Message); }
            Log("残留扫描：powershell 共 " + total + "，命令行不可读 " + noCmd + "，匹配 " + match + "，已杀 " + n);
            return n;
        }


        public static string AgeText()
        {
            try
            {
                if (!File.Exists(Paths.Status)) return "还没有数据";
                double s = (DateTime.Now - File.GetLastWriteTime(Paths.Status)).TotalSeconds;
                if (s < 8) return "刚刚更新";
                if (s < 60) return ((int)s) + " 秒前更新";
                if (s < 3600) return ((int)(s / 60)) + " 分钟前更新";
                return ((int)(s / 3600)) + " 小时前更新";
            }
            catch { return ""; }
        }

        public static bool VerifyManifest(out string bad)
        {
            bad = "";
            try
            {
                if (!File.Exists(Paths.Manifest)) { bad = "缺少完整性清单"; return false; }
                int n = 0;
                foreach (string raw in File.ReadAllLines(Paths.Manifest, Encoding.UTF8))
                {
                    string line = raw.Trim();
                    if (line.Length == 0 || line.StartsWith("#")) continue;
                    int sp = line.IndexOf(' ');
                    if (sp <= 0) continue;
                    string hash = line.Substring(0, sp).Trim().ToUpperInvariant();
                    string rel = line.Substring(sp + 1).Trim().Trim('"');
                    string full = Path.Combine(Paths.Root, rel);
                    if (!File.Exists(full)) { bad = "缺少文件：" + rel; return false; }
                    if (Hash(full) != hash) { bad = rel + " 已被改动"; return false; }
                    n++;
                }
                if (n == 0) { bad = "清单为空"; return false; }
                return true;
            }
            catch (Exception ex) { bad = "校验异常：" + ex.Message; return false; }
        }

        public static string Hash(string file)
        {
            using (FileStream fs = File.OpenRead(file))
            using (SHA256 sha = SHA256.Create())
            {
                byte[] h = sha.ComputeHash(fs);
                StringBuilder sb = new StringBuilder();
                foreach (byte b in h) sb.Append(b.ToString("X2"));
                return sb.ToString();
            }
        }
    }
}


