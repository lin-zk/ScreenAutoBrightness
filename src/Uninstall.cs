// 独立卸载程序：放在安装目录里，由「应用和功能」/开始菜单调用。
// 目标：一键卸干净 —— 进程、计划任务、开机自启、防火墙规则、快捷方式、注册表、证书、日志目录、程序文件。
// 需要管理员权限的部分（HKLM、防火墙、证书）在非管理员启动时自动 UAC 提权；/DRYRUN 只体检不改动。
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Management;
using System.Text;
using System.Windows.Forms;
using Microsoft.Win32;

namespace SABUninstall
{
    static class C
    {
        public const string Name = "屏幕自动亮度";
        public const string RegKey = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\ScreenAutoBrightness";
        public const string CertThumb = "5F63C686C86C74BA280DBF6000985317D422457A";
    }

    static class Sys
    {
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
            catch { return -1; }
        }

        public static bool Admin()
        {
            try
            {
                return new System.Security.Principal.WindowsPrincipal(
                    System.Security.Principal.WindowsIdentity.GetCurrent())
                    .IsInRole(System.Security.Principal.WindowsBuiltInRole.Administrator);
            }
            catch { return false; }
        }

        public static void Kill(string name)
        {
            try
            {
                foreach (Process p in Process.GetProcessesByName(name))
                {
                    try { p.Kill(); } catch { }
                }
            }
            catch { }
        }
    }

    static class Uninstaller
    {
        public static string Dir
        {
            get { return AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\'); }
        }

        public static void Run(bool silent, bool force)
        {
            // 删除 HKLM、防火墙规则、根证书需要管理员；非管理员就带参数自提权
            if (!Sys.Admin())
            {
                if (Elevate(silent, force)) return;
                if (!silent) MessageBox.Show("需要管理员权限才能彻底卸载（防火墙规则、根证书、HKLM 卸载项）。", C.Name, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }

            if (!silent && !force)
            {
                DialogResult r = MessageBox.Show(
                    "将停止调光、删除计划任务与开机自启、防火墙规则、程序快捷方式、\r\n" +
                    "卸载项、安装的根证书，并删除整个程序目录：\r\n\r\n" + Dir + "\r\n\r\n确定卸载吗？",
                    "卸载 " + C.Name, MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
                if (r != DialogResult.Yes) return;
            }

            DoWork();
            if (!silent) MessageBox.Show("已卸载完成。计划任务、快捷方式、防火墙规则、证书与程序文件均已清理。",
                C.Name, MessageBoxButtons.OK, MessageBoxIcon.Information);
        }

        static bool Elevate(bool silent, bool force)
        {
            try
            {
                string args = (silent ? "/S " : "") + (force ? "/FORCE " : "");
                ProcessStartInfo psi = new ProcessStartInfo(Application.ExecutablePath, args.Trim());
                psi.UseShellExecute = true;
                psi.Verb = "runas";
                Process.Start(psi);
                return true;
            }
            catch { return false; }
        }

        static void DoWork()
        {
            // 1) 先让引擎自己收尾，再逐层兜底（wscript 拉起的 powershell 与取帧进程都可能变孤儿）
            TryWrite(Path.Combine(Dir, "stop.flag"));
            Sys.Kill("ScreenAutoBrightness");
            Sys.Run("schtasks.exe", "/end /tn \"ScreenAutoBrightness\"", 8000);
            Sys.Run("schtasks.exe", "/end /tn \"ScreenAutoBrightnessTray\"", 8000);
            Sys.Run("schtasks.exe", "/delete /tn \"ScreenAutoBrightness\" /f", 8000);
            Sys.Run("schtasks.exe", "/delete /tn \"ScreenAutoBrightnessTray\" /f", 8000);
            KillPidFromStatus();
            KillEngineByWmi();
            Sys.Run("taskkill.exe", "/F /IM ScreenAutoBrightness.Camera.exe", 5000);

            // 2) 防火墙规则（按显示名匹配，兼容旧版本留下的多条规则）
            Sys.Run("powershell.exe",
                "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command \"" +
                "Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like '屏幕自动亮度*' } | Remove-NetFirewallRule -ErrorAction SilentlyContinue\"", 25000);

            // 3) 安装时写进「受信任的根证书颁发机构」的签名证书
            string cer = Path.Combine(Dir, "sign\\ZKStudio.cer");
            string thumb = C.CertThumb;
            try
            {
                if (File.Exists(cer))
                {
                    var x = new System.Security.Cryptography.X509Certificates.X509Certificate2(cer);
                    if (x.Thumbprint != null) thumb = x.Thumbprint;
                }
            }
            catch { }
            Sys.Run("certutil.exe", "-delstore Root " + thumb, 15000);
            Sys.Run("certutil.exe", "-user -delstore Root " + thumb, 15000);

            // 4) 快捷方式：桌面 + 开始菜单目录（含旧的散装 lnk）
            string desk = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), C.Name + ".lnk");
            Del(desk);
            string prog = Environment.GetFolderPath(Environment.SpecialFolder.Programs);
            string folder = Path.Combine(prog, C.Name);
            try { if (Directory.Exists(folder)) Directory.Delete(folder, true); } catch { }
            Del(Path.Combine(prog, C.Name + ".lnk"));
            Del(Path.Combine(prog, "卸载 " + C.Name + ".lnk"));

            // 5) 卸载登记项（HKLM 与 HKCU 都清；老的 HKCU 脏项也一并处理）
            try { Registry.LocalMachine.DeleteSubKeyTree(C.RegKey, false); } catch { }
            try { Registry.CurrentUser.DeleteSubKeyTree(C.RegKey, false); } catch { }

            // 6) 安装器留下的日志目录、临时日志
            TryDelDir(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ScreenAutoBrightness"));
            Del(Path.Combine(Path.GetTempPath(), "SABSetup.log"));

            // 7) 程序目录：本进程还占着目录里的 exe，交给隐藏的 PowerShell 等进程退出后再删
            ScheduleDirDelete(Dir);
        }

        static void KillPidFromStatus()
        {
            try
            {
                string f = Path.Combine(Dir, "status.json");
                if (!File.Exists(f)) return;
                string s = File.ReadAllText(f, Encoding.UTF8);
                int i = s.IndexOf("\"pid\"");
                if (i < 0) return;
                int colon = s.IndexOf(':', i);
                if (colon < 0) return;
                int j = colon + 1; while (j < s.Length && (s[j] == ' ' || s[j] == '\t')) j++;
                int k = j; while (k < s.Length && char.IsDigit(s[k])) k++;
                int pid;
                if (int.TryParse(s.Substring(j, k - j), out pid))
                {
                    Process p = Process.GetProcessById(pid);
                    if (p.ProcessName.ToLowerInvariant().IndexOf("powershell") >= 0) p.Kill();
                }
            }
            catch { }
        }

        static void KillEngineByWmi()
        {
            try
            {
                using (ManagementObjectSearcher q = new ManagementObjectSearcher(
                    "SELECT ProcessId, CommandLine FROM Win32_Process WHERE Name='powershell.exe'"))
                {
                    foreach (ManagementObject mo in q.Get())
                    {
                        try
                        {
                            string cl = Convert.ToString(mo["CommandLine"]);
                            if (cl == null || cl.IndexOf("AutoBrightness.ps1", StringComparison.OrdinalIgnoreCase) < 0) continue;
                            int pid = Convert.ToInt32(mo["ProcessId"]);
                            Process.GetProcessById(pid).Kill();
                        }
                        catch { }
                    }
                }
            }
            catch { }
        }

        static void ScheduleDirDelete(string dir)
        {
            try
            {
                string ps = "Start-Sleep -Seconds 2; for($i=0;$i -lt 120;$i++){ " +
                            "Remove-Item -LiteralPath '" + dir.Replace("'", "''") + "' -Recurse -Force -ErrorAction SilentlyContinue; " +
                            "if(-not (Test-Path -LiteralPath '" + dir.Replace("'", "''") + "')){ break }; Start-Sleep -Milliseconds 500 }";
                ProcessStartInfo psi = new ProcessStartInfo("powershell.exe",
                    "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command \"" + ps + "\"");
                psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.WindowStyle = ProcessWindowStyle.Hidden;
                Process.Start(psi);
            }
            catch { }
        }

        static void TryWrite(string path) { try { File.WriteAllText(path, DateTime.Now.ToString("s"), new UTF8Encoding(true)); } catch { } }
        static void Del(string path) { try { if (File.Exists(path)) File.Delete(path); } catch { } }
        static void TryDelDir(string path) { try { if (Directory.Exists(path)) Directory.Delete(path, true); } catch { } }

        // /DRYRUN：只体检并输出清单，不删任何东西（用于改完卸载器后回归）
        public static void Report(string outPath)
        {
            StringBuilder sb = new StringBuilder();
            sb.AppendLine("程序目录: " + Dir + "  exists=" + Directory.Exists(Dir));
            sb.AppendLine("管理员: " + Sys.Admin());
            sb.AppendLine("计划任务 ScreenAutoBrightness: " + (Sys.Run("schtasks.exe", "/query /tn \"ScreenAutoBrightness\"", 8000) == 0));
            sb.AppendLine("计划任务 ScreenAutoBrightnessTray: " + (Sys.Run("schtasks.exe", "/query /tn \"ScreenAutoBrightnessTray\"", 8000) == 0));
            sb.AppendLine("防火墙规则(屏幕自动亮度*): " + CountFirewall());
            sb.AppendLine("证书 " + C.CertThumb + " in Root: " + HasCert(false) + " in CurrentUser: " + HasCert(true));
            sb.AppendLine("桌面快捷方式: " + File.Exists(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), C.Name + ".lnk")));
            string prog = Environment.GetFolderPath(Environment.SpecialFolder.Programs);
            sb.AppendLine("开始菜单目录: " + Directory.Exists(Path.Combine(prog, C.Name)));
            sb.AppendLine("卸载项 HKLM: " + HasReg(Registry.LocalMachine) + " HKCU: " + HasReg(Registry.CurrentUser));
            sb.AppendLine("本地日志目录: " + Directory.Exists(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ScreenAutoBrightness")));
            sb.AppendLine("安装器临时日志: " + File.Exists(Path.Combine(Path.GetTempPath(), "SABSetup.log")));
            sb.AppendLine("进程 ScreenAutoBrightness: " + Process.GetProcessesByName("ScreenAutoBrightness").Length);
            sb.AppendLine("进程 ScreenAutoBrightness.Camera: " + Process.GetProcessesByName("ScreenAutoBrightness.Camera").Length);
            try { File.WriteAllText(outPath, sb.ToString(), new UTF8Encoding(true)); } catch { }
        }

        static int CountFirewall()
        {
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo("powershell.exe",
                    "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command \"@(Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like '屏幕自动亮度*' }).Count\"");
                psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.RedirectStandardOutput = true;
                Process p = Process.Start(psi);
                string s = p.StandardOutput.ReadToEnd();
                p.WaitForExit(20000);
                int n; return int.TryParse((s ?? "").Trim(), out n) ? n : -1;
            }
            catch { return -1; }
        }

        static bool HasCert(bool user)
        {
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo("certutil.exe", (user ? "-user " : "") + "-store Root " + C.CertThumb);
                psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
                Process p = Process.Start(psi);
                string s = (p.StandardOutput.ReadToEnd() + p.StandardError.ReadToEnd()).ToLowerInvariant();
                p.WaitForExit(15000);
                return s.IndexOf(C.CertThumb.ToLowerInvariant()) >= 0;
            }
            catch { return false; }
        }

        static bool HasReg(RegistryKey root)
        {
            try { using (RegistryKey k = root.OpenSubKey(C.RegKey)) return k != null; } catch { return false; }
        }
    }

    static class Program
    {
        [STAThread]
        static void Main(string[] args)
        {
            Application.EnableVisualStyles();
            bool silent = false, force = false;
            string dry = null;
            for (int i = 0; i < args.Length; i++)
            {
                string a = args[i].ToLowerInvariant();
                if (a == "/s") silent = true;
                else if (a == "/force") force = true;
                else if (a == "/dryrun" && i + 1 < args.Length) dry = args[++i];
            }
            if (dry != null) { Uninstaller.Report(dry); return; }
            Uninstaller.Run(silent, force);
        }
    }
}
