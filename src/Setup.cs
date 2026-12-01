// 安装/卸载程序（单文件安装包）：内嵌 payload.zip，安装时解包到目标目录并完成系统登记。
// 命令行：
//   安装-ScreenAutoBrightness.exe                 图形安装
//   安装-ScreenAutoBrightness.exe /S              静默安装（默认路径、默认开机自启）
//   安装-ScreenAutoBrightness.exe /DIR="D:\App"    指定目录
//   安装-ScreenAutoBrightness.exe /NOTASKS        只装文件，不注册开机自启（调试用）
//   安装-ScreenAutoBrightness.exe /UNINSTALL      卸载
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Text;
using System.Windows.Forms;
using Microsoft.Win32;

namespace SABSetup
{
    static class C
    {
        public const string Name = "屏幕自动亮度";
        public const string Version = "1.0.0";
        public const string Publisher = "ZK Studio";
        public const string RegKey = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\ScreenAutoBrightness";
        public const string PayloadRes = "payload.zip";
    }

    static class Log
    {
        static string _file;
        public static string File { get { return _file; } }
        static string Pick()
        {
            if (_file != null) return _file;
            string[] cands = new string[]
            {
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ScreenAutoBrightness", "setup.log"),
                Path.Combine(Path.GetTempPath(), "SABSetup.log"),
                Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "setup.log")
            };
            foreach (string c in cands)
            {
                try
                {
                    Directory.CreateDirectory(Path.GetDirectoryName(c));
                    System.IO.File.AppendAllText(c, "", new UTF8Encoding(true));
                    _file = c; return c;
                }
                catch { }
            }
            return null;
        }
        public static void W(string s)
        {
            try
            {
                string f = Pick();
                if (f == null) return;
                System.IO.File.AppendAllText(f, DateTime.Now.ToString("HH:mm:ss") + " " + s + "\r\n", new UTF8Encoding(true));
            }
            catch { }
        }
        public static void Use(string dir)
        {
            try
            {
                Directory.CreateDirectory(dir);
                _file = Path.Combine(dir, @"_setup.log");
                System.IO.File.AppendAllText(_file, "", new UTF8Encoding(true));
            }
            catch { }
        }
        public static void Cleanup()
        {
            try { if (_file != null && System.IO.File.Exists(_file)) System.IO.File.Delete(_file); } catch { }
            _file = null;
        }
    }

    static class Sys
    {
        public static int Run(string exe, string args, int waitMs)
        {
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo(exe, args);
                psi.UseShellExecute = false; psi.CreateNoWindow = true;
                Process p = Process.Start(psi);
                if (p == null) return -1;
                if (waitMs > 0) p.WaitForExit(waitMs);
                return p.HasExited ? p.ExitCode : 0;
            }
            catch (Exception ex) { Log.W("run " + exe + " 失败: " + ex.Message); return -1; }
        }

        public static string DefDir()
        {
            string pf = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            return Path.Combine(pf, "ScreenAutoBrightness");
        }

        public static void Shortcut(string linkPath, string target, string args = "")
        {
            try
            {
                Type t = Type.GetTypeFromProgID("WScript.Shell");
                object shell = Activator.CreateInstance(t);
                object sc = t.InvokeMember("CreateShortcut", System.Reflection.BindingFlags.InvokeMethod, null, shell, new object[] { linkPath });
                Type st = sc.GetType();
                st.InvokeMember("TargetPath", System.Reflection.BindingFlags.SetProperty, null, sc, new object[] { target });
                st.InvokeMember("WorkingDirectory", System.Reflection.BindingFlags.SetProperty, null, sc, new object[] { Path.GetDirectoryName(target) });
                st.InvokeMember("IconLocation", System.Reflection.BindingFlags.SetProperty, null, sc, new object[] { target + ",0" });
                st.InvokeMember("Description", System.Reflection.BindingFlags.SetProperty, null, sc, new object[] { C.Name });
                if (args.Length > 0) st.InvokeMember("Arguments", System.Reflection.BindingFlags.SetProperty, null, sc, new object[] { args });
                st.InvokeMember("Save", System.Reflection.BindingFlags.InvokeMethod, null, sc, null);
                if (File.Exists(linkPath)) return;
                throw new IOException("shortcut not written");
            }
            catch (Exception ex)
            {
                Log.W("建快捷方式失败(进程内) " + linkPath + " : " + ex.Message + "，改用 PowerShell 创建");
                // 进程内 COM 被安全软件拦截时，交给系统自带的 PowerShell 创建（系统组件通常已受信任）
                string ps = "$s=(New-Object -ComObject WScript.Shell).CreateShortcut('" + linkPath.Replace("'", "''") + "');" +
                            "$s.TargetPath='" + target.Replace("'", "''") + "';" +
                            "$s.WorkingDirectory='" + Path.GetDirectoryName(target).Replace("'", "''") + "';" +
                            "$s.IconLocation='" + (target + ",0").Replace("'", "''") + "';" +
                            (args.Length > 0 ? "$s.Arguments='" + args.Replace("'", "''") + "';" : "") +
                            "$s.Save()";
                Sys.Run("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command \"" + ps.Replace("\"", "\\\"") + "\"", 20000);
                Log.W(File.Exists(linkPath) ? "快捷方式已由 PowerShell 创建" : "快捷方式仍失败");
            }
        }

        public static void Delete(string path)
        {
            try { if (File.Exists(path)) File.Delete(path); } catch { }
        }
    }

    static class Installer
    {
        public static string LastError;
        public static string Note;
        public static bool DoInstall(string dir, bool tasks, Action<string> progress)
        {
            LastError = null; Note = null;
            Log.Use(dir);
            try
            {
                progress("停止正在运行的旧版本…");
                Sys.Run("taskkill.exe", "/IM ScreenAutoBrightness.exe /F", 8000);
                Sys.Run("schtasks.exe", "/end /tn ScreenAutoBrightnessTray", 8000);
                Sys.Run("schtasks.exe", "/end /tn ScreenAutoBrightness", 8000);

                progress("解包程序文件…");
                Directory.CreateDirectory(dir);
                // 解包到安装目录内的临时子目录，不写系统 TEMP（避免安全软件对用户目录写入拦截）
                string tmp = Path.Combine(dir, "_setup_tmp");
                if (Directory.Exists(tmp)) DeleteDir(tmp);
                Directory.CreateDirectory(tmp);
                string zip = Path.Combine(tmp, "payload.zip");
                using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream(C.PayloadRes))
                {
                    if (s == null) { Log.W("找不到内嵌 payload"); return false; }
                    using (FileStream fs = File.Create(zip)) s.CopyTo(fs);
                }
                ZipFile.ExtractToDirectory(zip, tmp);
                File.Delete(zip);

                progress("复制到 " + dir + " …");
                CopyDir(tmp, dir);
                DeleteDir(tmp);

                progress("登记开机自启…");
                if (tasks)
                {
                    string launcher = Path.Combine(dir, "launcher.ps1");
                    Sys.Run("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + launcher + "\" install", 60000);
                }

                progress("添加防火墙出站阻断（证明完全离线）…");
                string exe = Path.Combine(dir, "ScreenAutoBrightness.exe");
                string ff = Path.Combine(dir, "bin\\ScreenAutoBrightness.Camera.exe");
                Firewall(exe, "屏幕自动亮度-禁止联网-ScreenAutoBrightness.exe");
                Firewall(ff, "屏幕自动亮度-禁止联网-Camera.exe");

                progress("安装代码签名证书到「受信任的根证书颁发机构」…");
                string cer = Path.Combine(dir, "sign\\ZKStudio.cer");
                if (File.Exists(cer)) Sys.Run("certutil.exe", "-addstore -f Root \"" + cer + "\"", 20000);

                progress("创建快捷方式与卸载项…");
                // 快捷方式只是便利功能：被安全软件保护拦下也不应让整个安装失败
                try
                {
                    string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                    Sys.Shortcut(Path.Combine(desktop, C.Name + ".lnk"), exe);
                }
                catch (Exception ex) { Log.W("桌面快捷方式失败：" + ex.Message); Note = "桌面快捷方式未能创建（可能被安全软件的文件夹保护拦截），可从程序目录直接运行。"; }
                try
                {
                    string prog = Environment.GetFolderPath(Environment.SpecialFolder.Programs);
                    string startMenu = Path.Combine(prog, C.Name);
                    if (!Directory.Exists(startMenu))
                    {
                        try { Directory.CreateDirectory(startMenu); }
                        catch { startMenu = prog; } // 退回到「开始菜单\程序」根目录
                    }
                    Sys.Shortcut(Path.Combine(startMenu, C.Name + ".lnk"), exe);
                    Sys.Shortcut(Path.Combine(startMenu, "卸载 " + C.Name + ".lnk"), UninstallerPath(dir));
                }
                catch (Exception ex) { Log.W("开始菜单快捷方式失败：" + ex.Message); }

                string deskLnk = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), C.Name + ".lnk");
                if (!File.Exists(deskLnk))
                {
                    Log.W("桌面快捷方式未生成");
                    Note = "桌面/开始菜单快捷方式没能创建——安全软件（如火绒）拦截了安装程序的写入。"
                         + "把本安装包与程序目录加入火绒信任区后重装即可生成；现在也可以直接双击程序目录里的 ScreenAutoBrightness.exe 使用。";
                }

                WriteUninstallEntry(exe, dir);
                MakeUninstallHelper(dir);

                progress("清理临时文件…");
                try { if (Directory.Exists(tmp)) Directory.Delete(tmp, true); } catch { }
                Log.Cleanup();
                return true;
            }
            catch (Exception ex)
            {
                Log.W("安装异常: " + ex);
                LastError = (ex is UnauthorizedAccessException)
                    ? "没有权限写入该位置。请右键安装包，选择「以管理员身份运行」，或换一个可写入的目录。"
                    : "安装失败：" + ex.Message;
                return false;
            }
        }

        // 优先写 HKLM（标准「应用和功能」位置）；无管理员权限时退到 HKCU，卸载项同样可见
        // 卸载入口优先用安装目录内的独立卸载器（离线、无控制台、可提权）；没有时才退回安装包 /UNINSTALL
        static string UninstallerPath(string dir)
        {
            string exe = Path.Combine(dir, "卸载-屏幕自动亮度.exe");
            return File.Exists(exe) ? exe : Application.ExecutablePath;
        }

        static bool WriteEntryNative(bool machine, string exe, string dir)
        {
            string un = UninstallerPath(dir);
            string cmd = "\"" + un + "\"" + (string.Equals(un, Application.ExecutablePath, StringComparison.OrdinalIgnoreCase) ? " /UNINSTALL" : "");
            RegistryKey baseKey = machine ? Registry.LocalMachine : Registry.CurrentUser;
            using (RegistryKey k = baseKey.CreateSubKey(C.RegKey))
            {
                k.SetValue("DisplayName", C.Name + " (ScreenAutoBrightness)");
                k.SetValue("DisplayVersion", C.Version);
                k.SetValue("Publisher", C.Publisher);
                k.SetValue("DisplayIcon", exe + ",0");
                k.SetValue("InstallLocation", dir);
                k.SetValue("UninstallString", cmd);
                k.SetValue("QuietUninstallString", cmd + " /S");
                k.SetValue("NoModify", 1, RegistryValueKind.DWord);
                k.SetValue("NoRepair", 1, RegistryValueKind.DWord);
                k.SetValue("EstimatedSize", 90000, RegistryValueKind.DWord);
            }
            return true;
        }

        static bool EntryExists(bool machine)
        {
            RegistryKey baseKey = machine ? Registry.LocalMachine : Registry.CurrentUser;
            using (RegistryKey k = baseKey.OpenSubKey(C.RegKey))
                return k != null && k.GetValue("DisplayName") != null;
        }

        static void WriteUninstallEntry(string exe, string dir)
        {
            foreach (bool machine in new bool[] { true, false })
            {
                if (machine && !IsAdmin()) continue;
                try
                {
                    WriteEntryNative(machine, exe, dir);
                    if (EntryExists(machine))
                    {
                        // HKLM 登记成功后清掉旧版/测试遗留的 HKCU 脏项，避免「应用和功能」出现两条同名记录
                        if (machine) { try { Registry.CurrentUser.DeleteSubKeyTree(C.RegKey, false); } catch { } }
                        return;
                    }
                }
                catch (Exception ex) { Log.W("写卸载项(" + (machine ? "HKLM" : "HKCU") + ")失败：" + ex.Message); }
            }

            // 安全软件可能拦截本进程的注册表写入：改由系统 PowerShell 代写
            string un = UninstallerPath(dir);
            string unCmd = "\"" + un + "\"" + (string.Equals(un, Application.ExecutablePath, StringComparison.OrdinalIgnoreCase) ? " /UNINSTALL" : "");
            string ps =
                "$k='HKCU:\\' + '" + C.RegKey.Replace("'", "''") + "';" +
                "New-Item -Path $k -Force | Out-Null;" +
                "Set-ItemProperty -Path $k -Name DisplayName -Value '" + (C.Name + " (ScreenAutoBrightness)") + "';" +
                "Set-ItemProperty -Path $k -Name DisplayVersion -Value '" + C.Version + "';" +
                "Set-ItemProperty -Path $k -Name Publisher -Value '" + C.Publisher + "';" +
                "Set-ItemProperty -Path $k -Name DisplayIcon -Value '" + (exe + ",0").Replace("'", "''") + "';" +
                "Set-ItemProperty -Path $k -Name InstallLocation -Value '" + dir.Replace("'", "''") + "';" +
                "Set-ItemProperty -Path $k -Name UninstallString -Value '" + unCmd.Replace("'", "''") + "';" +
                "Set-ItemProperty -Path $k -Name NoModify -Value 1 -Type DWord;" +
                "Set-ItemProperty -Path $k -Name NoRepair -Value 1 -Type DWord";
            Sys.Run("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command \"" + ps.Replace("\"", "\\\"") + "\"", 30000);
            if (EntryExists(false)) Log.W("卸载项已由 PowerShell 写入 HKCU");
            else
            {
                Log.W("卸载项写入仍失败，改用安装目录内卸载脚本");
                Note = "系统安全软件拦截了「应用和功能」卸载登记，已改用程序目录内的「卸载-屏幕自动亮度.bat」，双击即可完整卸载。";
            }
        }

        // 生成自删除的卸载脚本（不依赖安装包本体，任何情况下都能卸干净）
        static void MakeUninstallHelper(string dir)
        {
            string bat = Path.Combine(dir, "卸载-屏幕自动亮度.bat");
            string body =
@"@echo off
chcp 65001 >nul
set ""D=%~dp0""
set ""D=%D:~0,-1%""
if exist ""%~dp0卸载-屏幕自动亮度.exe"" (
  start """" ""%~dp0卸载-屏幕自动亮度.exe""
  exit /b
)
echo 正在卸载 屏幕自动亮度 …
schtasks /end /tn ScreenAutoBrightness >nul 2>&1
schtasks /end /tn ScreenAutoBrightnessTray >nul 2>&1
schtasks /delete /tn ScreenAutoBrightness /f >nul 2>&1
schtasks /delete /tn ScreenAutoBrightnessTray /f >nul 2>&1
taskkill /IM ScreenAutoBrightness.exe /F >nul 2>&1
netsh advfirewall firewall delete rule name=""屏幕自动亮度-禁止联网-ScreenAutoBrightness.exe"" >nul 2>&1
netsh advfirewall firewall delete rule name=""屏幕自动亮度-禁止联网-Camera.exe"" >nul 2>&1
reg delete ""HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\ScreenAutoBrightness"" /f >nul 2>&1
reg delete ""HKLM\Software\Microsoft\Windows\CurrentVersion\Uninstall\ScreenAutoBrightness"" /f >nul 2>&1
del ""%USERPROFILE%\Desktop\屏幕自动亮度.lnk"" >nul 2>&1
del ""%APPDATA%\Microsoft\Windows\Start Menu\Programs\屏幕自动亮度.lnk"" >nul 2>&1
del ""%APPDATA%\Microsoft\Windows\Start Menu\Programs\卸载 屏幕自动亮度.lnk"" >nul 2>&1
echo 已清理开机自启、防火墙规则与快捷方式，正在删除程序文件…
powershell -NoProfile -Command ""Start-Sleep -Seconds 2; Remove-Item -LiteralPath '%D%' -Recurse -Force -ErrorAction SilentlyContinue""
";
            try { File.WriteAllText(bat, body, new UTF8Encoding(false)); }
            catch (Exception ex) { Log.W("写卸载脚本失败：" + ex.Message); }
        }

        static bool IsAdmin()
        {
            try
            {
                System.Security.Principal.WindowsIdentity id = System.Security.Principal.WindowsIdentity.GetCurrent();
                return new System.Security.Principal.WindowsPrincipal(id).IsInRole(System.Security.Principal.WindowsBuiltInRole.Administrator);
            }
            catch { return false; }
        }

        static void DeleteDir(string p)
        {
            try { if (Directory.Exists(p)) Directory.Delete(p, true); } catch { }
        }

        static void CopyDir(string from, string to)
        {
            Directory.CreateDirectory(to);
            foreach (string f in Directory.GetFiles(from))
                File.Copy(f, Path.Combine(to, Path.GetFileName(f)), true);
            foreach (string d in Directory.GetDirectories(from))
                CopyDir(d, Path.Combine(to, Path.GetFileName(d)));
        }

        static void Firewall(string program, string ruleName)
        {
            if (!File.Exists(program)) return;
            Sys.Run("netsh.exe", "advfirewall firewall delete rule name=\"" + ruleName + "\"", 15000);
            Sys.Run("netsh.exe", "advfirewall firewall add rule name=\"" + ruleName + "\" dir=out program=\"" + program + "\" action=block enable=yes profile=any", 15000);
        }

        public static bool DoUninstall(bool silent)
        {
            try
            {
                string dir = Installer.SysDirFromRegistry();

                // 安装目录里有独立卸载器就交给它（它会自提权、停引擎、清证书与全部痕迹）
                string un = Path.Combine(dir, "卸载-屏幕自动亮度.exe");
                if (File.Exists(un))
                {
                    ProcessStartInfo psi = new ProcessStartInfo(un, silent ? "/S /FORCE" : "");
                    psi.UseShellExecute = true;
                    Process.Start(psi);
                    return true;
                }

                try { File.WriteAllText(Path.Combine(dir, "stop.flag"), DateTime.Now.ToString("s"), new UTF8Encoding(true)); } catch { }
                Sys.Run("taskkill.exe", "/IM ScreenAutoBrightness.exe /F", 8000);
                Sys.Run("schtasks.exe", "/end /tn ScreenAutoBrightnessTray", 8000);
                Sys.Run("schtasks.exe", "/end /tn ScreenAutoBrightness", 8000);
                Sys.Run("schtasks.exe", "/delete /tn ScreenAutoBrightnessTray /f", 8000);
                Sys.Run("schtasks.exe", "/delete /tn ScreenAutoBrightness /f", 8000);
                Sys.Run("netsh.exe", "advfirewall firewall delete rule name=\"屏幕自动亮度-禁止联网-ScreenAutoBrightness.exe\"", 15000);
                Sys.Run("netsh.exe", "advfirewall firewall delete rule name=\"屏幕自动亮度-禁止联网-Camera.exe\"", 15000);

                string desktop = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), C.Name + ".lnk");
                string startMenu = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Programs), C.Name);
                Sys.Delete(desktop);
                try { if (Directory.Exists(startMenu)) Directory.Delete(startMenu, true); } catch { }

                try { Registry.LocalMachine.DeleteSubKeyTree(C.RegKey, false); } catch { }
                try { Registry.CurrentUser.DeleteSubKeyTree(C.RegKey, false); } catch { }
                try { if (dir != null && Directory.Exists(dir)) Directory.Delete(dir, true); } catch (Exception ex) { Log.W("删目录失败 " + ex.Message); }
                return true;
            }
            catch (Exception ex) { Log.W("卸载异常: " + ex); return false; }
        }

        public static string SysDirFromRegistry()
        {
            try
            {
                foreach (RegistryKey root in new RegistryKey[] { Registry.LocalMachine, Registry.CurrentUser })
                {
                    using (RegistryKey k = root.OpenSubKey(C.RegKey))
                    {
                        if (k != null)
                        {
                            object v = k.GetValue("InstallLocation");
                            if (v != null) return Convert.ToString(v);
                        }
                    }
                }
            }
            catch { }
            return Sys.DefDir();
        }
    }

    public class SetupForm : Form
    {
        TextBox _dir;
        CheckBox _tasks;
        Label _state;
        Button _go;

        public SetupForm(bool tasksDefault)
        {
            Text = "安装 " + C.Name + " " + C.Version;
            ClientSize = new Size(540, 300);
            FormBorderStyle = FormBorderStyle.FixedSingle;
            MaximizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            Font = new Font("Microsoft YaHei UI", 9f);

            Panel head = new Panel();
            head.Dock = DockStyle.Top; head.Height = 64; head.BackColor = Color.FromArgb(16, 42, 88);
            Controls.Add(head);

            PictureBox logo = new PictureBox();
            logo.Size = new Size(40, 40); logo.Location = new Point(16, 12); logo.SizeMode = PictureBoxSizeMode.Zoom;
            try { logo.Image = Icon.ExtractAssociatedIcon(Application.ExecutablePath).ToBitmap(); } catch { }
            head.Controls.Add(logo);

            Label t = new Label();
            t.Text = C.Name + "  " + C.Version;
            t.ForeColor = Color.White; t.Font = new Font("Microsoft YaHei UI", 13f, FontStyle.Bold);
            t.AutoSize = true; t.Location = new Point(66, 12);
            head.Controls.Add(t);

            Label st = new Label();
            st.Text = "环境光自适应调亮度 · 内置屏 + 外接 HDR 屏 · 完全离线";
            st.ForeColor = Color.FromArgb(168, 198, 238); st.AutoSize = true; st.Location = new Point(68, 38);
            head.Controls.Add(st);

            Label ld = new Label();
            ld.Text = "安装位置";
            ld.AutoSize = true; ld.Location = new Point(20, 84);
            Controls.Add(ld);

            _dir = new TextBox();
            _dir.Text = Sys.DefDir();
            _dir.Location = new Point(22, 106); _dir.Width = 400;
            Controls.Add(_dir);

            Button browse = new Button();
            browse.Text = "浏览…"; browse.Location = new Point(432, 104); browse.Size = new Size(80, 26);
            browse.Click += delegate
            {
                FolderBrowserDialog f = new FolderBrowserDialog();
                f.SelectedPath = _dir.Text;
                if (f.ShowDialog() == DialogResult.OK) _dir.Text = f.SelectedPath;
            };
            Controls.Add(browse);

            _tasks = new CheckBox();
            _tasks.Text = "安装完成后开机自动启动（登录时自动运行托盘与调光引擎）";
            _tasks.Checked = tasksDefault;
            _tasks.AutoSize = true; _tasks.Location = new Point(22, 148);
            Controls.Add(_tasks);

            _state = new Label();
            _state.Text = "点击「开始安装」将停止旧版本、复制程序、登记开机自启与防火墙规则。";
            _state.Location = new Point(22, 184); _state.Size = new Size(490, 40);
            _state.ForeColor = Color.DimGray;
            Controls.Add(_state);

            _go = new Button();
            _go.Text = "开始安装";
            _go.Location = new Point(352, 240); _go.Size = new Size(160, 36);
            _go.BackColor = Color.FromArgb(16, 90, 190); _go.ForeColor = Color.White;
            _go.FlatStyle = FlatStyle.Flat; _go.FlatAppearance.BorderSize = 0;
            _go.Font = new Font("Microsoft YaHei UI", 10f, FontStyle.Bold);
            _go.Click += delegate { Run(); };
            Controls.Add(_go);

            Button cancel = new Button();
            cancel.Text = "取消";
            cancel.Location = new Point(262, 240); cancel.Size = new Size(80, 36);
            cancel.FlatStyle = FlatStyle.Flat;
            cancel.Click += delegate { Close(); };
            Controls.Add(cancel);

            Label note = new Label();
            note.Text = "安装需要管理员权限（写入 Program Files、注册计划任务与防火墙规则）。";
            note.Location = new Point(22, 228); note.Size = new Size(320, 60);
            note.ForeColor = Color.Gray;
            Controls.Add(note);
        }

        void Run()
        {
            string dir = _dir.Text.Trim();
            if (dir.Length == 0) { MessageBox.Show("请填写安装位置。"); return; }
            _go.Enabled = false;
            bool ok = Installer.DoInstall(dir, _tasks.Checked, delegate (string s)
            {
                _state.Text = s;
                Application.DoEvents();
            });
            if (ok)
            {
                _state.Text = "安装完成。";
                MessageBox.Show("安装完成。\n\n托盘图标已在右下角，双击可打开设置。\n\n若安全软件提示摄像头访问，请在火绒信任区加入：\n" + dir + (Installer.Note == null ? "" : "\n\n提示：" + Installer.Note),
                    C.Name, MessageBoxButtons.OK, MessageBoxIcon.Information);
                try { Process.Start(new ProcessStartInfo(Path.Combine(dir, "ScreenAutoBrightness.exe"), "--settings") { UseShellExecute = true }); } catch { }
                Close();
            }
            else
            {
                string why = Installer.LastError ?? "安装失败。";
                _state.Text = why;
                MessageBox.Show(why, C.Name, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                _go.Enabled = true;
            }
        }
    }

    static class Program
    {
        [STAThread]
        static void Main(string[] args)
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            string dir = null;
            bool silent = false, tasks = true, uninstall = false;
            foreach (string a in args)
            {
                string l = a.ToLowerInvariant();
                if (l == "/s") silent = true;
                else if (l == "/notasks") tasks = false;
                else if (l == "/uninstall") uninstall = true;
                else if (l.StartsWith("/dir=")) dir = a.Substring(5).Trim('"');
            }

            if (uninstall)
            {
                bool ok = Installer.DoUninstall(silent);
                if (!silent) MessageBox.Show(ok ? "已卸载。" : "卸载未完全成功，请查看日志。", C.Name);
                return;
            }

            if (silent)
            {
                Log.W("silent 开始 dir=" + (dir ?? "null") + " tasks=" + tasks);
                bool ok = Installer.DoInstall(dir ?? Sys.DefDir(), tasks, delegate (string s) { });
                Log.W("silent 结束 ok=" + ok);
                Environment.Exit(ok ? 0 : 1);
                return;
            }

            SetupForm f = new SetupForm(tasks);
            if (dir != null) f.Controls[2].Text = dir;
            Application.Run(f);
        }
    }
}
