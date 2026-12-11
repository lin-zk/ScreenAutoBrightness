
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Management;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Markup;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace ScreenAutoBrightness
{
    // 引擎状态里的逐屏快照，界面据此决定生成几张卡片、每张卡片的调光方式。
    public class DisplayRow
    {
        public string Key, Name, Kind, Method, SourceGdi;
        public bool Enabled, Hdr;
        public int? Pct, Nits, BasePct, BaseNits;
        public uint LuidLow, TargetId;
        public int LuidHigh;

        public static List<DisplayRow> Parse(Dictionary<string, object> st)
        {
            List<DisplayRow> list = new List<DisplayRow>();
            try
            {
                object raw;
                if (st == null || !st.TryGetValue("displays", out raw) || raw == null) return list;
                System.Collections.IEnumerable arr = raw as System.Collections.IEnumerable;
                if (arr == null) return list;
                foreach (object one in arr)
                {
                    Dictionary<string, object> d = one as Dictionary<string, object>;
                    if (d == null) continue;
                    DisplayRow r = new DisplayRow
                    {
                        Key = S(d, "key"), Name = S(d, "name"), Kind = S(d, "kind"), Method = S(d, "method"),
                        SourceGdi = S(d, "sourceGdi"), Enabled = B(d, "enabled"), Hdr = B(d, "hdr"),
                        Pct = I(d, "pct"), Nits = I(d, "nits"), BasePct = I(d, "basePct"), BaseNits = I(d, "baseNits"),
                        LuidLow = U(d, "luidLow"), LuidHigh = (int)(I(d, "luidHigh") ?? 0), TargetId = U(d, "targetId")
                    };
                    if (r.Key.Length > 0) list.Add(r);
                }
            }
            catch { }
            return list;
        }

        static string S(Dictionary<string, object> d, string k)
        { object v; return d.TryGetValue(k, out v) && v != null ? Convert.ToString(v) : ""; }
        static bool B(Dictionary<string, object> d, string k)
        { object v; return d.TryGetValue(k, out v) && v != null && Convert.ToBoolean(v); }
        static int? I(Dictionary<string, object> d, string k)
        { object v; if (!d.TryGetValue(k, out v) || v == null) return null; int n; return int.TryParse(Convert.ToString(v), out n) ? (int?)n : null; }
        static uint U(Dictionary<string, object> d, string k)
        { object v; if (!d.TryGetValue(k, out v) || v == null) return 0; uint n; return uint.TryParse(Convert.ToString(v), out n) ? n : 0; }
    }

    public partial class MainWindow : Window
    {
        Tray _tray;
        UiCfg _cfg;
        Grid _root;

        PercentEditor _inValue, _exValue;
        TextBlock _statusText, _exSub;
        TextBlock _inMode, _exMode;
        Border _inModeBadge, _exModeBadge;
        System.Windows.Shapes.Ellipse _statusDot;
        System.Windows.Controls.Slider _inSlider, _exSlider;
        int _extPeakNits;          // EDID 里读到的面板峰值，仅用于展示；可调上限仍是 Windows 的 480 nits
        bool _extDdc;              // 当前外接屏走 DDC/CI（非 HDR）
        string _extGdi = "";       // 主外接屏的 GDI 设备名，DDC 直写用
        bool _extDdcLast;
        string _extGdiLast = "";
        static readonly Dictionary<string, bool> _ddcProbe = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
        static readonly Dictionary<string, DateTime> _ddcProbeAt = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);
        bool _extPeakAsked;
        ToggleButton _autoToggle, _startupToggle, _nightToggle;
        TextBlock _restoreLink;
        Border _exCard, _inCard;
        StackPanel _extHost;
        string _primaryExtKey = "";
        List<DisplayRow> _displayRows = new List<DisplayRow>();
        readonly Dictionary<string, ExtraScreenCard> _extraCards = new Dictionary<string, ExtraScreenCard>();
        DispatcherTimer _timer;
        Window _autoToast;
        DispatcherTimer _autoToastTimer;

        bool _loading;
        bool _dragging;
        bool _engineHeld;      // 拖动/关闭自动期间引擎被主动终止，松手且自动开启时才重启
        DateTime _lastCommit = DateTime.MinValue;
        DateTime _lastInteract = DateTime.MinValue;
        internal bool AllowClose;

        IntPtr _hwnd;
        HwndSource _hwSrc;
        readonly List<int> _hotkeyIds = new List<int>();
        IntPtr _mouseHook;               // WH_MOUSE_LL：托盘图标没有滚轮事件，只能从全局鼠标消息里取
        Rect _taskbarButtonRect = Rect.Empty;
        DispatcherTimer _taskbarRectTimer;
        bool _taskbarRectBusy;
        DateTime _wheelAt = DateTime.MinValue;
        bool _cameraManual;              // 因摄像头被遮挡自动转手动
        int _camBlockedTicks;
        bool _cameraKeepAuto;             // 用户选择“被挡也保持自动”
        bool _cameraPromptedForBlock;     // 这次遮挡已经问过用户，不再每轮弹
        bool _cameraRecoveryAsked;        // 已经问过“是否恢复自动”，用户选否则本次不再问
        bool _cameraPromptOpen;           // 弹窗打开期间禁止重入
        DateTime _cameraIgnoreUntil = DateTime.MinValue;   // 用户刚重新开自动时，旧的黑帧状态还没被新引擎覆盖，先别据此再切手动

        public static void RoundCorners(Window w)
        {
            try
            {
                IntPtr h = new WindowInteropHelper(w).Handle;
                DwmSetWindowAttribute(h, 33, 1);   // 不再让系统画圆角/边框，圆角由根 Border 自己画，避免白边
            }
            catch { }
        }

        [System.Runtime.InteropServices.DllImport("dwmapi.dll")]
        static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, int val);

        const string Accent = "#3B6EF6";

        public MainWindow()
        {
            _cfg = Json.LoadUi();
            Title = AppInfo.Product;
            Width = 420; Height = 600;
            WindowStyle = WindowStyle.None;
            ResizeMode = ResizeMode.NoResize;
            AllowsTransparency = true;
            Background = System.Windows.Media.Brushes.Transparent;
            SourceInitialized += delegate
            {
                _hwnd = new WindowInteropHelper(this).Handle;
                _hwSrc = HwndSource.FromHwnd(_hwnd);
                _hwSrc.AddHook(WndProc);
                ApplyHotkeys(false);
                RegisterWheelRawInput();
                InstallMouseHook();
                StartTaskbarButtonWatch();
            };
            WindowStartupLocation = WindowStartupLocation.CenterScreen;
            FontFamily = new FontFamily("Microsoft YaHei UI");
            UseLayoutRounding = true;
            SnapsToDevicePixels = true;
            TextOptions.SetTextFormattingMode(this, TextFormattingMode.Ideal);

            _root = (Grid)XamlReader.Parse(Ui.Main);
            Content = _root;

            _statusDot = (System.Windows.Shapes.Ellipse)_root.FindName("StatusDot");
            _statusText = (TextBlock)_root.FindName("StatusText");
            _inValue = InstallPercentEditor((TextBlock)_root.FindName("InValue"), delegate (int v) { CommitEditorInternal(v); });
            _exValue = InstallPercentEditor((TextBlock)_root.FindName("ExValue"), delegate (int v) { CommitEditorExternal(v); });
            _exSub = (TextBlock)_root.FindName("ExSub");
            _inMode = (TextBlock)_root.FindName("InMode");
            _exMode = (TextBlock)_root.FindName("ExMode");
            _inModeBadge = (Border)_root.FindName("InModeBadge");
            _exModeBadge = (Border)_root.FindName("ExModeBadge");
            _extHost = (StackPanel)_root.FindName("ExtHost");
            _inSlider = (System.Windows.Controls.Slider)_root.FindName("InSlider");
            _exSlider = (System.Windows.Controls.Slider)_root.FindName("ExSlider");
            _autoToggle = (ToggleButton)_root.FindName("AutoToggle");
            _startupToggle = (ToggleButton)_root.FindName("StartupToggle");
            _nightToggle = (ToggleButton)_root.FindName("NightToggle");
            _restoreLink = (TextBlock)_root.FindName("RestoreLink");
            _exCard = (Border)_root.FindName("ExtCard");
            _inCard = (Border)_root.FindName("InCard");

            Border header = (Border)_root.FindName("Header");
            header.MouseLeftButtonDown += delegate { try { DragMove(); } catch { } };

            Border gear = (Border)_root.FindName("GearBtn");
            gear.MouseLeftButtonDown += delegate(object s, MouseButtonEventArgs e) { e.Handled = true; OpenAdvanced(); };
            Border min = (Border)_root.FindName("MinBtn");
            min.MouseLeftButtonDown += delegate(object s, MouseButtonEventArgs e) { e.Handled = true; WindowState = WindowState.Minimized; };
            Border close = (Border)_root.FindName("CloseBtn");
            close.MouseLeftButtonDown += delegate(object s, MouseButtonEventArgs e) { e.Handled = true; HideToTray(); };

            System.Windows.Controls.Image logo = (System.Windows.Controls.Image)_root.FindName("Logo");
            try { logo.Source = IconSource(); } catch { }

            _restoreLink.MouseLeftButtonUp += delegate { RestoreAuto(); };
            _restoreLink.MouseEnter += delegate { _restoreLink.TextDecorations = TextDecorations.Underline; };
            _restoreLink.MouseLeave += delegate { _restoreLink.TextDecorations = null; };

            TextBlock fix = (TextBlock)_root.FindName("FixLink");
            fix.MouseLeftButtonUp += delegate { ShowCameraFix(); };
            fix.Visibility = Visibility.Collapsed;

            RoutedEventHandler autoChanged = delegate { if (!_loading) { TouchUi(); ApplyAutoSwitch(); } };
            _autoToggle.Checked += autoChanged;
            _autoToggle.Unchecked += autoChanged;
            _startupToggle.Click += delegate { if (!_loading) { TouchUi(); ApplyStartup(); } };
            _nightToggle.Click += delegate { if (!_loading) { TouchUi(); ApplyNight(); } };

            _inSlider.PreviewMouseLeftButtonDown += delegate { if (!_loading) BeginDragAdjust(); };
            _inSlider.ValueChanged += delegate
            {
                if (_loading) return;
                TouchUi();
                if (!_dragging) BeginDragAdjust();
                int v = (int)Math.Round(_inSlider.Value);
                _inValue.Text = v + "%";
                PreviewInternal(v);
            };
            _inSlider.AddHandler(Thumb.DragCompletedEvent, new DragCompletedEventHandler(delegate { if (!_loading) CommitInternal(); }));
            _inSlider.PreviewMouseLeftButtonUp += delegate { if (!_loading) CommitInternal(); };
            _inSlider.LostMouseCapture += delegate { if (!_loading) CommitInternal(); };

            _exSlider.PreviewMouseLeftButtonDown += delegate { if (!_loading) BeginDragAdjust(); };
            _exSlider.ValueChanged += delegate
            {
                if (_loading) return;
                TouchUi();
                if (!_dragging) BeginDragAdjust();
                int pct = (int)Math.Round(_exSlider.Value);
                _exValue.Text = pct + "%";
                if (_extDdc) PreviewExternalPct(pct); else PreviewExternal(ExtPctToNits(pct));
            };
            _exSlider.AddHandler(Thumb.DragCompletedEvent, new DragCompletedEventHandler(delegate { if (!_loading) CommitExternal(); }));
            _exSlider.PreviewMouseLeftButtonUp += delegate { if (!_loading) CommitExternal(); };
            _exSlider.LostMouseCapture += delegate { if (!_loading) CommitExternal(); };

            AttachCardInteraction(_inCard, delegate (int delta) { NudgeInternal(delta); });
            AttachCardInteraction(_exCard, delegate (int delta) { NudgeExternal(delta); });
            _inModeBadge.MouseLeftButtonUp += delegate(object s, MouseButtonEventArgs e) { e.Handled = true; ToggleInternalScreen(); };
            _exModeBadge.MouseLeftButtonUp += delegate(object s, MouseButtonEventArgs e) { e.Handled = true; ToggleExternalScreen(); };

            UpdateCardPresence();
            try { Microsoft.Win32.SystemEvents.DisplaySettingsChanged += OnDisplaySettingsChanged; } catch { }
            Closing += OnClosing;
            // 托盘启动时主窗口是隐藏的，Loaded 不会触发；必须在构造阶段处理“上次摄像头遮挡转手动”，
            // 否则重启后引擎会一直看到 pause.flag，表现成“开机就手动”。
            NormalizePauseOnStart();
            Loaded += delegate { LoadToUi(); };

            _timer = new DispatcherTimer();
            _timer.Interval = TimeSpan.FromSeconds(2);
            _timer.Tick += delegate { Poll(); };
            _timer.Start();

            // 托盘常驻时不弹主窗，但全局热键必须现在就生效：先强制建句柄，触发 SourceInitialized 注册
            try { new WindowInteropHelper(this).EnsureHandle(); } catch { }
            // 托盘启动（不弹窗）时 Loaded 不会触发，滑杆若停在默认 50，热键就会按 50 起算，必须先把真实状态灌进界面
            try { LoadToUi(); } catch { }
        }


        public UiCfg Cfg { get { return _cfg; } }

        public void AttachTray(Tray t)
        {
            _tray = t;
            Poll();
        }

        static BitmapSource IconSource()
        {
            using (System.Drawing.Icon ic = System.Drawing.Icon.ExtractAssociatedIcon(ApplicationStartup.ExePath))
            using (System.Drawing.Bitmap bmp = ic.ToBitmap())
            {
                IntPtr h = bmp.GetHbitmap();
                try
                {
                    return Imaging.CreateBitmapSourceFromHBitmap(h, IntPtr.Zero, Int32Rect.Empty, BitmapSizeOptions.FromEmptyOptions());
                }
                finally { DeleteObject(h); }
            }
        }

        [System.Runtime.InteropServices.DllImport("gdi32.dll")]
        static extern bool DeleteObject(IntPtr h);

        void Poll()
        {
            if (Interlocked.CompareExchange(ref _pollBusy, 1, 0) != 0) return;
            Task.Run(delegate
            {
                Dictionary<string, object> st = null;
                bool paused = false, showFlag = false, stale = false;
                try
                {
                    paused = File.Exists(Paths.Pause);
                    showFlag = File.Exists(Paths.ShowFlag);
                    if (showFlag) { try { File.Delete(Paths.ShowFlag); } catch { } }
                    st = Json.ReadStatus();
                    stale = !paused && (st == null || (File.Exists(Paths.Status) &&
                        (DateTime.Now - File.GetLastWriteTime(Paths.Status)).TotalSeconds >= 90));
                }
                catch { }

                if (stale && !_engineHeld && !_dragging) RestartEngineAsync(60);

                Dispatcher.BeginInvoke(new Action(delegate
                {
                    Interlocked.Exchange(ref _pollBusy, 0);
                    _lastStatus = st;
                    if (showFlag) ShowFromTray();
                    CheckCameraBlocked(st, paused);

                    string mode = st == null ? "" : Convert.ToString(st["mode"]);
                    string text = _cameraManual ? "手动亮度（摄像头被遮挡）" :
                        (_cameraKeepAuto ? "摄像头被遮挡 · 保持自动" :
                        (_dragging ? "自动调节中 · 调整亮度" :
                        (paused ? "已暂停" :
                        (st == null ? "未运行" : (mode == "auto" || mode == "manual" ? "自动调节中 · " + Sys.AgeText() : (mode == "error" ? "读不到摄像头" : mode))))));

                    if (_tray != null) _tray.Update(text);
                    if (IsVisible) RefreshStatus(st, UserBusy());
                }));
            });
        }

        bool InNightWindow()
        {
            try
            {
                if (!_cfg.night.enabled) return false;
                int sh = int.Parse((_cfg.night.start ?? "23:00").Split(':')[0]);
                int eh = int.Parse((_cfg.night.end ?? "07:00").Split(':')[0]);
                int h = DateTime.Now.Hour;
                return sh <= eh ? (h >= sh && h < eh) : (h >= sh || h < eh);
            }
            catch { return false; }
        }

        // 摄像头被物理遮挡（快门/挡板）时先问用户要不要关自动；摄像头恢复后再问要不要恢复自动。
        // 全程绝不直接改亮度：关自动只是终止引擎，亮度停在当前值。
        void CheckCameraBlocked(Dictionary<string, object> st, bool paused)
        {
            if (st == null) return;
            if (DateTime.Now < _cameraIgnoreUntil) return;
            try
            {
                if (!File.Exists(Paths.Status)) return;
                if ((DateTime.Now - File.GetLastWriteTime(Paths.Status)).TotalSeconds > 20) return;
            }
            catch { return; }

            bool blocked = false;
            string cam = "";
            double mean = -1, std = -1, range = -1;
            try
            {
                string err = Convert.ToString(st["error"]);
                string note = Convert.ToString(st["note"]);
                cam = Convert.ToString(st["camState"]);
                mean = st["camMean"] == null ? -1 : Convert.ToDouble(st["camMean"]);
                std = st["camStd"] == null ? -1 : Convert.ToDouble(st["camStd"]);
                range = st["camRange"] == null ? -1 : Convert.ToDouble(st["camRange"]);
                blocked = err.IndexOf("BLOCKED", StringComparison.OrdinalIgnoreCase) >= 0 ||
                          err.IndexOf("镜头被遮挡", StringComparison.Ordinal) >= 0 ||
                          note.IndexOf("镜头被遮挡", StringComparison.Ordinal) >= 0;
                // 快门是“整帧单一像素状态”；半合屏幕/暗房间也有低均值，但必有亮度梯度，不触发。
                if (!blocked && cam == "OK" && mean >= 0 && mean <= 20 && std >= 0 && std <= 5 && range >= 0 && range <= 2) blocked = true;
                if (blocked && InNightWindow()) blocked = false;
            }
            catch { }

            if (blocked)
            {
                _cameraRecoveryAsked = false;
                if (paused || _autoToggle.IsChecked != true) { _camBlockedTicks = 0; return; }
                _camBlockedTicks++;
                if (_camBlockedTicks < 2 || _cameraPromptedForBlock || _cameraPromptOpen) return;
                _cameraPromptedForBlock = true;
                _cameraPromptOpen = true;
                MessageBoxResult r = MessageBoxResult.No;
                try
                {
                    r = MessageBox.Show(
                        "检测到内置摄像头被遮挡（防窥快门或遮挡片）。\n\n" +
                        "要关闭自动调光吗？关闭后亮度保持在当前值，不会再随环境光变化。\n" +
                        "选“否”则继续自动调光，但摄像头看不到光，亮度也不会再变化。",
                        AppInfo.Product, MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No);
                }
                finally { _cameraPromptOpen = false; }

                if (r == MessageBoxResult.Yes) ForceManualByCamera();
                else
                {
                    _camBlockedTicks = 0;
                    _cameraKeepAuto = true;
                    Sys.Log("摄像头被遮挡：用户选择保持自动");
                    RefreshStatus(_lastStatus, true);
                }
                return;
            }

            // 未遮挡：如果之前是遮挡转手动，等连续两帧 OK 再问是否恢复自动
            _cameraPromptedForBlock = false;
            _cameraKeepAuto = false;
            if (!_cameraManual) { _camBlockedTicks = 0; _cameraRecoveryAsked = false; return; }
            if (cam != "OK" || mean <= 20) return;
            _camBlockedTicks++;
            if (_camBlockedTicks < 2 || _cameraRecoveryAsked || _cameraPromptOpen) return;

            _cameraRecoveryAsked = true;
            _cameraPromptOpen = true;
            MessageBoxResult again = MessageBoxResult.Yes;
            try
            {
                again = MessageBox.Show(
                    "内置摄像头已恢复，不再被遮挡。\n\n是否恢复自动调光？",
                    AppInfo.Product, MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.Yes);
            }
            finally { _cameraPromptOpen = false; }

            if (again == MessageBoxResult.Yes)
            {
                _cameraManual = false;
                _loading = true; _autoToggle.IsChecked = true; _loading = false;
                ApplyAutoSwitch();
                if (_tray != null) _tray.Update("自动调节中");
            }
            else
            {
                _cameraManual = false;   // 不再显示“被挡”，保持手动亮度
                _camBlockedTicks = 0;
                RefreshStatus(_lastStatus, true);
                if (_tray != null) _tray.Update("手动亮度");
                Sys.Log("摄像头已恢复：用户选择保持手动");
            }
        }

        void ForceManualByCamera()
        {
            _cameraManual = true;
            _cameraKeepAuto = false;
            try { WritePauseFlag(PauseCamera); } catch { }
            _loading = true; _autoToggle.IsChecked = false; _loading = false;
            HoldEngine();                     // 只终止，不改亮度
            ShowActualSliders();              // 面板开着就立刻显示真实值
            RefreshStatus(_lastStatus, true);
            if (_tray != null)
            {
                _tray.Update("手动亮度（摄像头被遮挡）");
                _tray.Balloon("已按你的选择关闭自动调光；当前亮度保持不变。", System.Windows.Forms.ToolTipIcon.Info);
            }
            Sys.Log("摄像头被遮挡：用户选择关闭自动，亮度保持不变");
        }

        int _pollBusy;
        volatile Dictionary<string, object> _lastStatus;
        readonly object _engineLock = new object();
        DateTime _lastRestart = DateTime.MinValue;

        // 用户手指落到界面上就记一筆：轮询回来的旧状态在 1 秒内不得回写控件，
        // 否则刚拖到的值会被引擎快照拽回去，看起来就像"卡住/不跟手"。
        void TouchUi() { _lastInteract = DateTime.Now; }
        bool UserBusy() { return _dragging || (DateTime.Now - _lastInteract).TotalSeconds < 1.0; }

        // 手指一落杆就终止引擎：先写 stop.flag 让它自己退出，再按任务/进程兜底；
        // 期间界面用进程内直写通道改亮度，不再有"等引擎下一拍"的延迟。
        void BeginDragAdjust()
        {
            TouchUi();
            if (_dragging) return;
            _dragging = true;
            if (_autoToggle.IsChecked == true)
            {
                _statusText.Text = "自动调节中 · 调整亮度";
                _statusDot.Fill = new SolidColorBrush(System.Windows.Media.Color.FromRgb(52, 176, 116));
            }
            // 刚启动/刚唤醒时轮询可能还没拿到快照：这里补读一次，保证换算 bias 有 basePct/baseNits，
            // 否则松手后会按 0 偏移重启，亮度会从手指停下的位置跳走。
            if (_lastStatus == null) { try { _lastStatus = Json.ReadStatus(); } catch { } }
            try { if (File.Exists(Paths.Override)) File.Delete(Paths.Override); } catch { }
            HoldEngine();
            Direct.SetHold(true);   // 拖动期间持续钉住滑杆值，抵消引擎退出前可能写下的最后一帧
        }

        void HoldEngine()
        {
            if (_engineHeld) return;
            _engineHeld = true;
            Task.Run(new Action(delegate
            {
                try { lock (_engineLock) { Sys.EngineStop(); } }
                catch (Exception ex) { Sys.Log("暂停引擎失败：" + ex.Message); }
            }));
        }

        // 拖动/快捷键时进程内直写：内置屏 WMI、外接 HDR 屏 CCD 白电平。
        // 与引擎的 override 文件通道彻底解耦，所以不会出现"写了值还要等采样"。
        void PreviewInternal(int v) { Preview(v, null); }
        void PreviewExternal(int n) { Preview(null, n); }
        void PreviewExternalPct(int pct)
        {
            TouchUi();
            Direct.SetDdcTarget(_extGdi);
            Direct.Push(null, null, pct);
        }
        void Preview(int? pct, int? nits)
        {
            TouchUi();
            var st = _lastStatus;
            if (st != null) Direct.SetTarget(st);
            Direct.Push(pct, nits);
        }

        void RestartEngineAsync(int minSeconds)
        {
            if ((DateTime.Now - _lastRestart).TotalSeconds < minSeconds) return;
            _lastRestart = DateTime.Now;
            Task.Run(new Action(delegate
            {
                try { lock (_engineLock) { Sys.EngineRestart(); } }
                catch (Exception ex) { Sys.Log("重启引擎失败：" + ex.Message); }
            }));
        }

        public void ShowFromTray()
        {
            if (!IsVisible) Show();
            WindowState = WindowState.Normal;
            Activate();
            RefreshTaskbarButtonRect();
            // 手动模式（含摄像头遮挡转手动）每次打开都对齐真实亮度；自动模式保持参考值，不跟真实值跑
            if (_autoToggle.IsChecked != true) ShowActualSliders();
        }

        public const string PauseUser = "user";
        public const string PauseCamera = "camera";

        public static string ReadPauseReason()
        {
            try
            {
                if (!File.Exists(Paths.Pause)) return "";
                string s = File.ReadAllText(Paths.Pause, Encoding.UTF8).Trim();
                int bar = s.IndexOf('|');
                return bar >= 0 ? s.Substring(0, bar).ToLowerInvariant() : "legacy";
            }
            catch { return ""; }
        }

        public static void WritePauseFlag(string reason)
        {
            try { File.WriteAllText(Paths.Pause, reason + "|" + DateTime.Now.ToString("s"), new UTF8Encoding(true)); } catch { }
        }

        void NormalizePauseOnStart()
        {
            try { File.Delete(Path.Combine(Paths.Root, "camera.check.flag")); } catch { }
            try
            {
                if (!File.Exists(Paths.Pause)) return;
                if (ReadPauseReason() == PauseCamera)
                {
                    // 摄像头遮挡导致的手动不跨重启：重启后先恢复自动，再由摄像头逻辑重新询问。
                    File.Delete(Paths.Pause);
                    Sys.Log("上次手动由摄像头遮挡触发，重启后恢复自动并重新检测摄像头");
                }
            }
            catch { }
        }

        void UpdateCardPresence()
        {
            try
            {
                bool anyExt = System.Windows.Forms.Screen.AllScreens.Length > 1;
                _exCard.Visibility = anyExt ? Visibility.Visible : Visibility.Collapsed;
                _extHost.Visibility = anyExt ? Visibility.Visible : Visibility.Collapsed;
                if (!anyExt && _extHost != null)
                {
                    _extHost.Children.Clear();
                    _extraCards.Clear();
                    _primaryExtKey = "";
                }
            }
            catch { }
        }

        void OnDisplaySettingsChanged(object sender, EventArgs e)
        {
            Dispatcher.BeginInvoke(new Action(delegate
            {
                UpdateCardPresence();
                if (_lastStatus != null) RefreshStatus(_lastStatus, true);
            }));
        }

        void HideToTray()
        {
            _taskbarButtonRect = Rect.Empty;
            Hide();
            if (_tray != null) _tray.NotifyHidden();
        }

        void OnClosing(object sender, System.ComponentModel.CancelEventArgs e)
        {
            if (!AllowClose)
            {
                e.Cancel = true;
                HideToTray();
            }
            else { UnregisterHotkeys(); UninstallMouseHook(); try { Microsoft.Win32.SystemEvents.DisplaySettingsChanged -= OnDisplaySettingsChanged; } catch { } }
        }

        void LoadToUi()
        {
            _loading = true;
            try
            {
                _autoToggle.IsChecked = !File.Exists(Paths.Pause);
                _startupToggle.IsChecked = false;
                _nightToggle.IsChecked = _cfg.night.enabled;
            }
            finally { _loading = false; }

            DateTime started = DateTime.Now;
            Task.Run(delegate
            {
                bool has = Sys.TaskExists(Paths.EngineTask);
                Dispatcher.BeginInvoke(new Action(delegate
                {
                    // 后台查询期间用户若自己动过开关，就以用户为准，不再把旧值写回去
                    if (_lastInteract > started) return;
                    _loading = true; _startupToggle.IsChecked = has; _loading = false;
                }));
            });
            if (_lastStatus == null) { try { _lastStatus = Json.ReadStatus(); } catch { } }
            RefreshStatus(_lastStatus);
            // 打开面板时：自动模式显示“参考点”，手动模式必须显示此刻真实亮度
            if (_autoToggle.IsChecked == true) SyncPreferenceSliders(); else ShowActualSliders();
        }

        void SyncPreferenceSliders()
        {
            var st = _lastStatus;
            try
            {
                int basePct = StatusInt(st, "basePct") ?? StatusInt(st, "internalPct") ?? 50;
                int pct = Math.Max(1, Math.Min(100, basePct + (int)Math.Round(_cfg.internalBias)));
                int baseNits = StatusInt(st, "baseNits") ?? StatusInt(st, "extNits") ?? 200;
                int extPct;
                if (_extDdc)
                {
                    int bDdc = StatusInt(st, "baseExtPct") ?? StatusInt(st, "extPct") ?? 50;
                    extPct = Math.Max(0, Math.Min(100, bDdc));
                }
                else
                {
                    int nits = Math.Max(ExtNitsMin, Math.Min(ExtNitsMax, baseNits + (int)Math.Round(ExternalBiasValue())));
                    extPct = ExtNitsToPct(nits);
                }
                _loading = true;
                _inSlider.Value = pct; _inValue.Text = pct + "%";
                _exSlider.Value = extPct; _exValue.Text = extPct + "%";
                _loading = false;
            }
            catch { _loading = false; }
        }

        // 手动（含摄像头遮挡转手动）时，slider 必须显示真实值，不能沿用自动模式下的参考值
        void ShowActualSliders()
        {
            if (_dragging) return;
            try
            {
                int? ip = Bright.GetInternal();
                if (ip.HasValue)
                {
                    int pct = Math.Max(1, Math.Min(100, ip.Value));
                    _loading = true; _inSlider.Value = pct; _inValue.Text = pct + "%"; _loading = false;
                }
                var st = _lastStatus;
                bool present = false;
                try { if (st != null && st["extPresent"] != null) present = Convert.ToBoolean(st["extPresent"]); } catch { }
                if (present && st != null)
                {
                    if (_extDdc)
                    {
                        int? dp = StatusInt(st, "extPct");
                        if (dp.HasValue)
                        {
                            int ep = Math.Max(0, Math.Min(100, dp.Value));
                            _loading = true; _exSlider.Value = ep; _exValue.Text = ep + "%"; _loading = false;
                        }
                        return;
                    }
                    uint low = st.ContainsKey("extLuidLow") ? Convert.ToUInt32(st["extLuidLow"]) : 0;
                    int high = st.ContainsKey("extLuidHigh") ? Convert.ToInt32(st["extLuidHigh"]) : 0;
                    uint tid = st.ContainsKey("extTargetId") ? Convert.ToUInt32(st["extTargetId"]) : 0;
                    if (tid != 0)
                    {
                        int err;
                        uint raw = Bright.GetWhiteRaw(low, high, tid, out err);
                        if (err == 0)
                        {
                            int n = Math.Max(ExtNitsMin, Math.Min(ExtNitsMax, (int)Math.Round(raw / 1000.0 * 80.0)));
                            int ep = ExtNitsToPct(n);
                            _loading = true; _exSlider.Value = ep; _exValue.Text = ep + "%"; _loading = false;
                        }
                    }
                }
            }
            catch { _loading = false; }
        }

        const int ExtNitsMin = 80, ExtNitsMax = 480;

        // 外接屏滑杆统一成百分比：1% = 驱动下限 80 nits，100% = Windows HDR SDR 白电平上限 480 nits。
        // 面板自身峰值（EDID 里的 1015 nits 之类）是 HDR 高光能力，不等于 SDR 白电平可写上限。
        static int ExtNitsToPct(int nits)
        {
            if (nits <= ExtNitsMin) return 1;
            if (nits >= ExtNitsMax) return 100;
            return (int)Math.Round(1 + (nits - ExtNitsMin) / 400.0 * 99.0);
        }

        static int ExtPctToNits(int pct)
        {
            if (pct < 1) pct = 1;
            if (pct > 100) pct = 100;
            return (int)Math.Round(ExtNitsMin + (pct - 1) / 99.0 * 400.0);
        }

        // 从 EDID 的 CTA-861 HDR Static Metadata 块读面板峰值：
        // L = 50 × 2^(CV/32)。示例：CV=0x8B(139) → 约 1015 nits。
        public static int ReadPanelPeakNits(string wantName)
        {
            try
            {
                using (var searcher = new ManagementObjectSearcher(@"root\wmi", "SELECT * FROM WmiMonitorID"))
                using (var all = searcher.Get())
                {
                    foreach (ManagementObject mo in all)
                    {
                        string inst = Convert.ToString(mo["InstanceName"]);
                        ushort[] fn = mo["UserFriendlyName"] as ushort[];
                        StringBuilder nm = new StringBuilder();
                        if (fn != null) foreach (ushort c in fn) { if (c != 0) nm.Append((char)c); }
                        string friendly = nm.ToString().Trim();
                        if (friendly.Length == 0) continue;
                        if (wantName.Length > 0 && !friendly.Contains(wantName) && !wantName.Contains(friendly)) continue;

                        if (inst.Length < 3 || !inst.EndsWith("_0")) continue;
                        string keyPath = @"SYSTEM\CurrentControlSet\Enum\" + inst.Substring(0, inst.Length - 2) + @"\Device Parameters";
                        using (var k = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(keyPath))
                        {
                            if (k == null) continue;
                            byte[] edid = k.GetValue("EDID") as byte[];
                            if (edid == null || edid.Length < 256) continue;
                            for (int b = 128; b + 128 <= edid.Length; b += 128)
                            {
                                if (edid[b] != 0x02) continue;          // CTA-861 扩展块
                                int dtd = edid[b + 2];
                                int end = dtd > 4 ? Math.Min(b + dtd, edid.Length) : b + 127;
                                for (int p = b + 4; p + 1 < end;)
                                {
                                    byte head = edid[p];
                                    int len = head & 0x1F;
                                    int tag = head >> 5;
                                    if (tag == 7 && len >= 4 && edid[p + 1] == 0x06)
                                    {
                                        byte cv = edid[p + 4];           // Desired Content Max Luminance
                                        if (cv > 0) return (int)Math.Round(50.0 * Math.Pow(2.0, cv / 32.0));
                                    }
                                    if (len == 0) break;
                                    p += 1 + len;
                                }
                            }
                        }
                    }
                }
            }
            catch { }
            return 0;
        }

        int? StatusInt(Dictionary<string, object> st, string key)
        {
            try
            {
                if (st == null) return null;
                object v;
                if (!st.TryGetValue(key, out v) || v == null) return null;
                return (int)Math.Round(Convert.ToDouble(v));
            }
            catch { return null; }
        }

        public void RefreshStatus(Dictionary<string, object> st) { RefreshStatus(st, false); }

        public void RefreshStatus(Dictionary<string, object> st, bool quiet)
        {
            if (st == null)
            {
                if (_dragging && _autoToggle.IsChecked == true)
                {
                    _statusText.Text = "自动调节中 · 调整亮度";
                    _statusDot.Fill = new SolidColorBrush(System.Windows.Media.Color.FromRgb(52, 176, 116));
                }
                else
                {
                    _statusText.Text = "正在启动调光引擎…";
                    _statusDot.Fill = new SolidColorBrush(System.Windows.Media.Color.FromRgb(214, 160, 43));
                }
                return;
            }

            string mode = Convert.ToString(st["mode"]);
            _displayRows = DisplayRow.Parse(st);
            bool manual = File.Exists(Paths.Override);
            DateTime stTime = DateTime.MinValue;
            try { if (st["time"] != null) stTime = DateTime.Parse(Convert.ToString(st["time"])); } catch { }
            bool fresh = (stTime == DateTime.MinValue) || (stTime >= _lastCommit);

            string word = "";
            if (Math.Abs(_cfg.internalBias) >= 1) word = "  " + (_cfg.internalBias > 0 ? "+" : "−") + ((int)Math.Round(Math.Abs(_cfg.internalBias))) + "%";

            TextBlock fix = (TextBlock)_root.FindName("FixLink");
            bool pausedNow = File.Exists(Paths.Pause);
            if (_cameraManual)
            {
                _statusText.Text = "摄像头被遮挡 · 手动亮度";
                _statusDot.Fill = new SolidColorBrush(System.Windows.Media.Color.FromRgb(226, 160, 60));
            }
            else if (_cameraKeepAuto)
            {
                _statusText.Text = "摄像头被遮挡 · 保持自动";
                _statusDot.Fill = new SolidColorBrush(System.Windows.Media.Color.FromRgb(226, 160, 60));
            }
            else if (_dragging && !pausedNow)
            {
                // 临时终止自动调光不能显示成 manual，否则用户会以为自动被关掉了
                _statusText.Text = "自动调节中 · 调整亮度";
                _statusDot.Fill = new SolidColorBrush(System.Windows.Media.Color.FromRgb(52, 176, 116));
            }
            else if (pausedNow) { _statusText.Text = "手动亮度"; _statusDot.Fill = new SolidColorBrush(System.Windows.Media.Color.FromRgb(160, 170, 186)); }
            else if (mode == "auto" || mode == "manual") { _statusText.Text = "自动调节中" + word; _statusDot.Fill = new SolidColorBrush(System.Windows.Media.Color.FromRgb(52, 176, 116)); }
            else if (mode == "paused") { _statusText.Text = "已暂停"; _statusDot.Fill = new SolidColorBrush(System.Windows.Media.Color.FromRgb(160, 170, 186)); }
            else if (mode == "error") { _statusText.Text = "读不到摄像头"; _statusDot.Fill = new SolidColorBrush(System.Windows.Media.Color.FromRgb(226, 92, 92)); }
            else { _statusText.Text = mode; _statusDot.Fill = new SolidColorBrush(System.Windows.Media.Color.FromRgb(160, 170, 186)); }
            fix.Visibility = (mode == "error" && !_dragging && !pausedNow && !_cameraManual) ? Visibility.Visible : Visibility.Collapsed;

            bool autoOn = _autoToggle.IsChecked == true;
            UpdateCardPresence();
            RefreshExternalRows(st, autoOn, fresh);
            ApplyCardVisuals();

            if (quiet) return;   // 用户正在拖动/刚点过：只更新状态行与卡片集合，其余控件一律不回写
            int pct = -1;
            int? ip = StatusInt(st, "internalPct");
            if (ip.HasValue) pct = Math.Max(1, Math.Min(100, ip.Value));
            if (!autoOn && pct >= 0)
            {
                if (!_dragging && fresh && Math.Abs(_inSlider.Value - pct) >= 1)
                {
                    _loading = true; _inSlider.Value = pct; _loading = false;
                }
                if (fresh) _inValue.Text = pct + "%";
            }

            bool hasBias = Math.Abs(_cfg.internalBias) >= 1 || Math.Abs(_cfg.externalBias) >= 1;
            try { foreach (double b in _cfg.displayBias.Values) if (Math.Abs(b) >= 1) hasBias = true; } catch { }
            _restoreLink.Visibility = (hasBias || File.Exists(Paths.Override)) && !File.Exists(Paths.Pause) ? Visibility.Visible : Visibility.Collapsed;

            bool paused = File.Exists(Paths.Pause);
            if (paused == _autoToggle.IsChecked)
            {
                _loading = true; _autoToggle.IsChecked = !paused; _loading = false;
            }
        }

        public Style GetUiStyle(string key) { return (Style)_root.TryFindResource(key); }

        bool EffectiveEnabled(DisplayRow row)
        {
            try
            {
                if (row.Kind == "internal") return _cfg.internalEnabled;
                bool v;
                if (_cfg.displayEnabled.TryGetValue(row.Key, out v)) return v;
            }
            catch { }
            return row.Enabled;
        }

        void RefreshExternalRows(Dictionary<string, object> st, bool autoOn, bool fresh)
        {
            List<DisplayRow> ext = _displayRows.Where(r => r.Kind == "ext").ToList();
            bool presentOld = false;
            try { if (st["extPresent"] != null) presentOld = Convert.ToBoolean(st["extPresent"]); } catch { }
            if (ext.Count == 0 && presentOld)
            {
                // 兼容旧引擎：没有 displays 数组时仍显示主外接卡
                ext.Add(new DisplayRow
                {
                    Key = "__primary__", Name = Convert.ToString(st["extName"]), Kind = "ext",
                    Method = Convert.ToString(st["extMode"]), Hdr = string.Equals(Convert.ToString(st["extMode"]), "hdr", StringComparison.OrdinalIgnoreCase),
                    Enabled = true, Nits = StatusInt(st, "extNits"), Pct = StatusInt(st, "extPct"), BasePct = StatusInt(st, "baseExtPct")
                });
            }

            // 用系统实时拓扑校正 status.json 的滞后：拔掉的屏立刻移除，插上的屏先给“检测中”占位卡。
            HashSet<string> actual = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            try { foreach (System.Windows.Forms.Screen s in System.Windows.Forms.Screen.AllScreens) actual.Add(s.DeviceName); } catch { }
            HashSet<string> known = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            string internalGdi = "";
            foreach (DisplayRow r in _displayRows)
            {
                if (r.Kind == "internal") internalGdi = r.SourceGdi ?? "";
                if (!string.IsNullOrEmpty(r.SourceGdi)) known.Add(r.SourceGdi);
            }
            if (actual.Count > 0 && internalGdi.Length > 0)
            {
                foreach (string gdi in actual)
                {
                    if (known.Contains(gdi) || string.Equals(gdi, internalGdi, StringComparison.OrdinalIgnoreCase)) continue;
                    if (ext.Any(r => string.Equals(r.SourceGdi, gdi, StringComparison.OrdinalIgnoreCase))) continue;
                    ext.Add(new DisplayRow
                    {
                        Key = "ext:" + gdi, Name = "检测中…", Kind = "ext", Method = "", SourceGdi = gdi,
                        Enabled = false, Hdr = false, Pct = null, Nits = null
                    });
                }
            }
            if (actual.Count > 0)
                ext = ext.Where(r => r.Key == "__primary__" || string.IsNullOrEmpty(r.SourceGdi) || actual.Contains(r.SourceGdi)).ToList();
            if (ext.Count == 0)
            {
                _primaryExtKey = "";
                _exCard.Visibility = Visibility.Collapsed;
                _extHost.Visibility = Visibility.Collapsed;
                _extHost.Children.Clear();
                _extraCards.Clear();
                _exSub.Text = "未连接";
                return;
            }

            _extHost.Visibility = Visibility.Visible;
            DisplayRow first = ext[0];
            _primaryExtKey = first.Key;
            _exCard.Visibility = Visibility.Visible;
            _extGdi = first.SourceGdi ?? "";
            if (_extGdi.Length == 0) _extGdi = GuessExternalGdi();
            _extDdc = string.Equals(first.Method, "ddc", StringComparison.OrdinalIgnoreCase);
            // 引擎没跑时 status 里没有 method，不能因为“不知道”就把非 HDR 屏按白电平处理：
            // 直接探一次 VCP 0x10，读得到亮度就按 DDC/CI 走。
            if (!_extDdc && !string.Equals(first.Method, "hdr", StringComparison.OrdinalIgnoreCase) && _extGdi.Length > 0)
                _extDdc = ExtSupportsDdc(_extGdi);
            if (_extDdc != _extDdcLast || _extGdi != _extGdiLast)
            {
                Sys.Log("外接屏通道：" + (_extDdc ? "DDC/CI 直写" : "HDR 白电平") + "（" + _extGdi + "）");
                _extDdcLast = _extDdc;
                _extGdiLast = _extGdi;
            }
            string sub = (first.Name.Length > 0 ? first.Name : "外接屏") + (first.Method == "hdr" ? " · HDR" : _extDdc ? " · DDC" : "");
            _exSub.Text = sub;
            if (_extPeakNits == 0 && !_extPeakAsked && first.Name.Length > 0)
            {
                _extPeakAsked = true;
                string want = first.Name;
                Task.Run(delegate
                {
                    int peak = ReadPanelPeakNits(want);
                    if (peak > 0) Dispatcher.BeginInvoke(new Action(delegate { _extPeakNits = peak; }));
                });
            }
            _exSlider.IsEnabled = true;
            if (!autoOn && !_dragging && fresh)
            {
                int? showPct = first.Pct;
                if (!showPct.HasValue && first.Nits.HasValue) showPct = ExtNitsToPct(first.Nits.Value);
                if (showPct.HasValue)
                {
                    int ep = Math.Max(1, Math.Min(100, showPct.Value));
                    _exValue.Text = ep + "%";
                    if (Math.Abs(_exSlider.Value - ep) >= 1) { _loading = true; _exSlider.Value = ep; _loading = false; }
                }
            }

            HashSet<string> alive = new HashSet<string>();
            for (int i = 1; i < ext.Count; i++)
            {
                DisplayRow row = ext[i]; row.Enabled = EffectiveEnabled(row);
                alive.Add(row.Key);
                ExtraScreenCard card;
                if (!_extraCards.TryGetValue(row.Key, out card))
                {
                    card = new ExtraScreenCard(this, row, ToggleExtraScreen, CommitExtraScreen);
                    _extraCards[row.Key] = card;
                    _extHost.Children.Add(card.Card);
                }
                card.Update(row);
            }
            List<string> dead = new List<string>();
            foreach (string k in _extraCards.Keys) if (!alive.Contains(k)) dead.Add(k);
            foreach (string k in dead)
            {
                ExtraScreenCard c = _extraCards[k];
                _extHost.Children.Remove(c.Card);
                _extraCards.Remove(k);
            }
        }

        // 只探 VCP 0x10，结果按设备名缓存：读得到亮度就说明这块屏支持 DDC/CI。
        // 失败结果只缓存 20 秒——屏幕休眠/拔插后会短暂读不到，不能一次失败就永久降级成白电平屏。
        bool ExtSupportsDdc(string gdi)
        {
            bool hit;
            DateTime at;
            lock (_ddcProbe)
            {
                if (_ddcProbe.TryGetValue(gdi, out hit))
                {
                    if (hit) return true;
                    if (_ddcProbeAt.TryGetValue(gdi, out at) && (DateTime.Now - at).TotalSeconds < 20) return false;
                }
            }
            int cur, max;
            bool ok = Bright.DdcRead(gdi, out cur, out max);
            lock (_ddcProbe) { _ddcProbe[gdi] = ok; _ddcProbeAt[gdi] = DateTime.Now; }
            Sys.Log("外接屏 DDC 探测 " + gdi + "：" + (ok ? "可用（亮度 " + cur + "/" + max + "）" : "不可用"));
            return ok;
        }

        // status 缺失时推断主外接屏的 GDI 名：排除已知的内置屏，优先非主屏。
        string GuessExternalGdi()
        {
            try
            {
                string internalGdi = "";
                foreach (DisplayRow r in _displayRows) if (r.Kind == "internal") internalGdi = r.SourceGdi ?? "";
                System.Windows.Forms.Screen other = null;
                foreach (System.Windows.Forms.Screen s in System.Windows.Forms.Screen.AllScreens)
                {
                    if (internalGdi.Length > 0 && string.Equals(s.DeviceName, internalGdi, StringComparison.OrdinalIgnoreCase)) continue;
                    if (s.Primary && internalGdi.Length == 0) continue;
                    if (other == null) other = s;
                }
                return other != null ? other.DeviceName : "";
            }
            catch { return ""; }
        }

        PercentEditor InstallPercentEditor(TextBlock old, Action<int> commit)
        {
            Panel parent = old.Parent as Panel;
            if (parent == null) return null;
            int col = Grid.GetColumn(old);
            int row = Grid.GetRow(old);
            parent.Children.Remove(old);
            PercentEditor ed = new PercentEditor(1, 100, commit);
            Grid.SetColumn(ed, col); Grid.SetRow(ed, row);
            ed.VerticalAlignment = VerticalAlignment.Center;
            ed.HorizontalAlignment = HorizontalAlignment.Right;
            parent.Children.Add(ed);
            return ed;
        }

        void CommitEditorInternal(int v)
        {
            if (_loading) return;
            TouchUi();
            _loading = true; _inSlider.Value = v; _loading = false;
            _inValue.Text = v + "%";
            ApplyUserValue(v, null);
        }

        void CommitEditorExternal(int v)
        {
            if (_loading) return;
            TouchUi();
            _loading = true; _exSlider.Value = v; _loading = false;
            _exValue.Text = v + "%";
            if (_extDdc) ApplyUserValue(null, null, v); else ApplyUserValue(null, ExtPctToNits(v));
        }

        void AttachCardInteraction(Border card, Action<int> nudge)
        {
            if (card == null) return;
            Brush normal = card.BorderBrush;
            Thickness thick = card.BorderThickness;
            card.MouseEnter += delegate
            {
                card.BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(59, 110, 246));
                card.BorderThickness = new Thickness(2);
            };
            card.MouseLeave += delegate
            {
                card.BorderBrush = normal;
                card.BorderThickness = thick;
            };
            card.PreviewMouseWheel += delegate(object s, MouseWheelEventArgs e)
            {
                if (card.Visibility != Visibility.Visible) return;
                int delta = e.Delta > 0 ? 2 : -2;
                if ((Keyboard.Modifiers & ModifierKeys.Shift) != 0) delta *= 3;
                nudge(delta);
                e.Handled = true;
            };
        }


        void NudgeInternal(int delta)
        {
            if (_loading || _dragging) return;
            TouchUi();
            int pct = Math.Max(1, Math.Min(100, (int)Math.Round(_inSlider.Value) + delta));
            _loading = true; _inSlider.Value = pct; _inValue.Text = pct + "%"; _loading = false;
            ApplyUserValue(pct, null);
        }

        void NudgeExternal(int delta)
        {
            if (_loading || _dragging) return;
            TouchUi();
            int pct = Math.Max(1, Math.Min(100, (int)Math.Round(_exSlider.Value) + delta));
            int nits = ExtPctToNits(pct);
            _loading = true; _exSlider.Value = pct; _exValue.Text = pct + "%"; _loading = false;
            if (_extDdc) ApplyUserValue(null, null, pct); else ApplyUserValue(null, nits);
        }

        void CommitInternal()
        {
            if (!_dragging) return;
            _dragging = false;
            Direct.SetHold(false);
            int v = Math.Max(1, Math.Min(100, (int)Math.Round(_inSlider.Value)));
            _inValue.Text = v + "%";
            ApplyUserValue(v, null);
        }

        void CommitExternal()
        {
            if (!_dragging) return;
            _dragging = false;
            Direct.SetHold(false);
            int pct = Math.Max(1, Math.Min(100, (int)Math.Round(_exSlider.Value)));
            int n = ExtPctToNits(pct);
            _exValue.Text = pct + "%";
            if (_extDdc) ApplyUserValue(null, null, pct);
            else ApplyUserValue(null, n);
        }

        // 松手：把松手值换算成自动工作点的偏好偏移并落盘，然后按自动开关决定是否重启引擎。
        // 自动关闭时不重启，保持在进程内直写出来的手动亮度。
        void ApplyUserValue(int? pct, int? nits, int? extPct = null)
        {
            TouchUi();
            var st = _lastStatus;
            Sys.Log("应用亮度偏好 pct=" + (pct.HasValue ? pct.Value.ToString() : "-") + " nits=" + (nits.HasValue ? nits.Value.ToString() : "-") +
                    " basePct=" + (StatusInt(st, "basePct").HasValue ? StatusInt(st, "basePct").Value.ToString() : "-") +
                    " baseNits=" + (StatusInt(st, "baseNits").HasValue ? StatusInt(st, "baseNits").Value.ToString() : "-") +
                    " dragging=" + _dragging);
            if (pct.HasValue)
                _cfg.internalBias = BiasFor(pct.Value, StatusInt(st, "basePct"), StatusInt(st, "internalPct"), _cfg.internalBias, 80);
            if (nits.HasValue)
            {
                _cfg.externalBias = BiasFor(nits.Value, StatusInt(st, "baseNits"), StatusInt(st, "extNits"), _cfg.externalBias, 400);
                if (_primaryExtKey.Length > 0) _cfg.displayBias[_primaryExtKey] = _cfg.externalBias;
            }
            if (extPct.HasValue)
            {
                // DDC 屏没有 HDR 的 nits 语义，手动值用百分比一次性交给引擎写入。
                try { File.WriteAllText(Paths.Override, "{\"extPct\":" + extPct.Value + "}", new UTF8Encoding(true)); } catch { }
                // 引擎被拖动终止时没人读 override，这里必须同时进程内直写一块，手动调节才真正跟手。
                if (extPct.Value >= 0 && _extGdi.Length > 0)
                {
                    Direct.SetDdcTarget(_extGdi);
                    Direct.Push(null, null, extPct.Value);
                }
            }

            _lastCommit = DateTime.Now;
            UiCfg cfg = _cfg;
            Task.Run(delegate { try { Json.SaveUi(cfg); } catch (Exception ex) { Sys.Log("保存偏好失败：" + ex.Message); } });

            if (st != null) Direct.SetTarget(st);
            Direct.Push(pct, nits);

            bool autoOn = _autoToggle.IsChecked == true;
            if (autoOn)
            {
                if (_engineHeld)
                {
                    _engineHeld = false;
                    _lastRestart = DateTime.MinValue;
                    RestartEngineAsync(1);
                }
                // 引擎本来就在跑（快捷键调光）：ui.json 时间戳变化会让它立刻进入下一拍，无需重启
            }
            else
            {
                _engineHeld = true;   // 自动关闭 = 保持终止，按手动值走
            }
        }

        public static double BiasFor(int value, int? baseVal, int? curVal, double oldBias, int limit)
        {
            double anchor = value;
            if (baseVal.HasValue) anchor = baseVal.Value;
            else if (curVal.HasValue) anchor = curVal.Value - oldBias;
            double b = value - anchor;
            if (b > limit) b = limit;
            if (b < -limit) b = -limit;
            return b;
        }

        void ApplyAutoSwitch()
        {
            try
            {
                if (_autoToggle.IsChecked == true)
                {
                    if (File.Exists(Paths.Pause)) File.Delete(Paths.Pause);
                    _cameraManual = false; _camBlockedTicks = 0;
                    _cameraKeepAuto = false;
                    _cameraPromptedForBlock = false; _cameraRecoveryAsked = false;
                    _cameraIgnoreUntil = DateTime.Now.AddSeconds(15);
                    // 手动→自动时，滑块当前指的是“绝对亮度”；把这个位置原样变成新的参考点：
                    // 用 当前值 - 引擎基准 反算偏好偏移，滑块不跳、屏幕亮度也不跳。
                    if (_lastStatus == null) { try { _lastStatus = Json.ReadStatus(); } catch { } }
                    var st0 = _lastStatus;
                    bool hasExt0 = false;
                    try { if (st0 != null && st0["extPresent"] != null) hasExt0 = Convert.ToBoolean(st0["extPresent"]); } catch { }
                    int curPct0 = Math.Max(1, Math.Min(100, (int)Math.Round(_inSlider.Value)));
                    int curExtPct0 = Math.Max(1, Math.Min(100, (int)Math.Round(_exSlider.Value)));
                    int curNits0 = ExtPctToNits(curExtPct0);
                    _cfg.internalBias = BiasFor(curPct0, StatusInt(st0, "basePct"), StatusInt(st0, "internalPct"), _cfg.internalBias, 80);
                    if (hasExt0)
                    {
                        _cfg.externalBias = _extDdc
                            ? BiasFor(curExtPct0, StatusInt(st0, "baseExtPct"), StatusInt(st0, "extPct"), _cfg.externalBias, 100)
                            : BiasFor(curNits0, StatusInt(st0, "baseNits"), StatusInt(st0, "extNits"), _cfg.externalBias, 400);
                        if (_primaryExtKey.Length > 0) _cfg.displayBias[_primaryExtKey] = _cfg.externalBias;
                    }
                    else _cfg.externalBias = 0;
                    UiCfg cfg0 = _cfg;
                    Task.Run(delegate { try { Json.SaveUi(cfg0); } catch { } });
                    Sys.Log("用户重新开启自动调节，以当前滑块为新参考点 pct=" + curPct0 + " nits=" + curNits0);
                    _engineHeld = false;
                    _lastRestart = DateTime.MinValue;
                    RestartEngineAsync(1);
                    SyncPreferenceSliders();
                }
                else
                {
                    _cameraManual = false;
                    _cameraKeepAuto = false;
                    _cameraPromptedForBlock = false; _cameraRecoveryAsked = false;
                    MainWindow.WritePauseFlag(MainWindow.PauseUser);
                    HoldEngine();   // 关闭自动 = 终止引擎，不改写亮度
                    // 关闭自动：从“参考点”切到“绝对亮度”，滑块回到此刻真实亮度；
                    // 绝不把参考值再写一遍，否则亮度会跟着参考点跳。
                    ShowActualSliders();
                    Sys.Log("用户关闭自动调节，滑块切到当前真实亮度");
                }
            }
            catch (Exception ex) { Sys.Log("切换自动失败：" + ex.Message); }
            ApplyCardVisuals();
        }

        void SetScreenEnabled(bool internalScreen, bool enabled)
        {
            TouchUi();
            if (internalScreen)
            {
                _cfg.internalEnabled = enabled;
                _cfg.displayEnabled["internal"] = enabled;
            }
            else
            {
                _cfg.externalEnabled = enabled;
                if (_primaryExtKey.Length > 0) _cfg.displayEnabled[_primaryExtKey] = enabled;
            }
            UiCfg cfg = _cfg;
            Task.Run(delegate { try { Json.SaveUi(cfg); } catch { } });
            if (_autoToggle.IsChecked == true && !_engineHeld && !_cameraManual)
            {
                _lastRestart = DateTime.MinValue;
                RestartEngineAsync(1);
            }
            ApplyCardVisuals();
            Sys.Log((internalScreen ? "内置屏" : "外接屏") + "参与自动调光：" + (enabled ? "是" : "否"));
        }

        void ToggleInternalScreen()
        {
            if (_loading || _autoToggle.IsChecked != true) return;
            SetScreenEnabled(true, !_cfg.internalEnabled);
        }

        void ToggleExternalScreen()
        {
            if (_loading || _autoToggle.IsChecked != true || _primaryExtKey.Length == 0) return;
            bool cur;
            if (!_cfg.displayEnabled.TryGetValue(_primaryExtKey, out cur)) cur = _cfg.externalEnabled;
            SetScreenEnabled(false, !cur);
        }

        // 状态按钮：自动调光用流动的炫彩渐变胶囊；手动调光用浅灰胶囊。卡片本身保持普通白卡。
        static readonly Color[] Spectrum = new Color[]
        {
            Color.FromRgb(59, 110, 246), Color.FromRgb(0, 198, 255), Color.FromRgb(139, 92, 246),
            Color.FromRgb(255, 95, 162), Color.FromRgb(59, 110, 246)
        };

        static LinearGradientBrush MakeSpectrumBrush(bool animate)
        {
            var stops = new GradientStopCollection();
            for (int i = 0; i < Spectrum.Length; i++)
                stops.Add(new GradientStop(Spectrum[i], i / (double)(Spectrum.Length - 1)));
            var brush = new LinearGradientBrush(stops, new Point(0, 0), new Point(1, 1));
            brush.StartPoint = new Point(0, 0);
            brush.EndPoint = new Point(1, 1);
            if (animate)
            {
                var rot = new RotateTransform(0);
                var spin = new DoubleAnimation(0, 360, TimeSpan.FromSeconds(4.2)) { RepeatBehavior = RepeatBehavior.Forever };
                Timeline.SetDesiredFrameRate(spin, 30);
                rot.BeginAnimation(RotateTransform.AngleProperty, spin);
                brush.RelativeTransform = rot;
                var pulse = new DoubleAnimation(0.78, 1.0, TimeSpan.FromSeconds(1.5)) { AutoReverse = true, RepeatBehavior = RepeatBehavior.Forever };
                Timeline.SetDesiredFrameRate(pulse, 30);
                brush.BeginAnimation(Brush.OpacityProperty, pulse);
            }
            return brush;
        }

        public static void SetModeBadge(Border badge, TextBlock text, bool auto)
        {
            if (badge == null || text == null) return;
            if (badge.Tag is bool && (bool)badge.Tag == auto) return;
            badge.Tag = auto;
            text.Text = auto ? "自动调光" : "手动调光";
            text.FontWeight = auto ? FontWeights.SemiBold : FontWeights.Normal;
            text.Foreground = auto ? Brushes.White : new SolidColorBrush(Color.FromRgb(126, 140, 163));
            badge.Background = auto ? (Brush)MakeSpectrumBrush(true) : new SolidColorBrush(Color.FromRgb(238, 243, 252));
            badge.BorderBrush = auto ? null : new SolidColorBrush(Color.FromRgb(224, 232, 245));
            badge.Cursor = Cursors.Hand;
            badge.ToolTip = auto ? "当前自动调光，单击切换到手动" : "当前手动调光，单击恢复自动";
        }

        void ApplyCardVisual(Border card, bool active, string offHint)
        {
            if (card == null) return;
            card.Opacity = 1.0;
            if (card == _inCard) SetModeBadge(_inModeBadge, _inMode, active);
            else if (card == _exCard) SetModeBadge(_exModeBadge, _exMode, active);
            string tip = active ? "当前自动调光；点击标题旁按钮切到手动，亮度仍可手动调"
                : (offHint ?? "当前手动调光；点击标题旁按钮恢复自动");
            if (card == _exCard && _extPeakNits > 0)
                tip = "面板峰值 " + _extPeakNits + " nits（EDID 读取）；可调 100% = 480 nits；" + tip;
            card.ToolTip = tip;
        }

        void ApplyCardVisuals()
        {
            bool autoOn = _autoToggle.IsChecked == true;
            ApplyCardVisual(_inCard, autoOn && _cfg.internalEnabled, null);
            bool extActive;
            if (_primaryExtKey.Length > 0 && _cfg.displayEnabled.TryGetValue(_primaryExtKey, out extActive)) { }
            else extActive = _cfg.externalEnabled;
            ApplyCardVisual(_exCard, autoOn && extActive, autoOn ? "当前手动调光；双击恢复自动" : "自动调光已全局关闭，当前手动调光");
            foreach (ExtraScreenCard c in _extraCards.Values)
                c.SetVisual(autoOn && EffectiveEnabled(c.Row), autoOn);
        }

        double ExternalBiasValue()
        {
            if (_primaryExtKey.Length > 0)
            {
                double v;
                if (_cfg.displayBias.TryGetValue(_primaryExtKey, out v)) return v;
            }
            return _cfg.externalBias;
        }

        void ToggleExtraScreen(ExtraScreenCard card)
        {
            if (_loading || _autoToggle.IsChecked != true) return;
            bool cur = EffectiveEnabled(card.Row);
            TouchUi();
            _cfg.displayEnabled[card.Key] = !cur;
            UiCfg cfg = _cfg;
            Task.Run(delegate { try { Json.SaveUi(cfg); } catch { } });
            if (!_engineHeld && !_cameraManual)
            {
                _lastRestart = DateTime.MinValue;
                RestartEngineAsync(1);
            }
            ApplyCardVisuals();
            Sys.Log("外接屏参与自动调光：" + card.Key + "=" + (!cur ? "是" : "否"));
        }

        void CommitExtraScreen(ExtraScreenCard card, int pct)
        {
            DisplayRow row = card.Row;
            if (row == null) return;
            TouchUi();
            double bias;
            object val;
            if (row.Hdr)
            {
                int nits = ExtPctToNits(pct);
                bias = nits - (row.BaseNits ?? nits);
                val = nits;
                try { Bright.SetWhite(nits, row.LuidLow, row.LuidHigh, row.TargetId); } catch { }
            }
            else
            {
                bias = pct - (row.BasePct ?? pct);
                val = pct;
                // 非 HDR 的第二块外接屏同样进程内直写，不等引擎
                if (!string.IsNullOrEmpty(row.SourceGdi))
                {
                    int b0, a0;
                    if (!Bright.DdcWrite(row.SourceGdi, pct, out b0, out a0))
                        Sys.Log("逐屏 DDC 直写失败：" + row.SourceGdi + " → " + pct + "%（回读 " + (a0 >= 0 ? a0.ToString() : "读不到") + "）");
                }
            }
            _cfg.displayBias[row.Key] = bias;
            if (row.Key == _primaryExtKey) _cfg.externalBias = bias;
            UiCfg cfg = _cfg;
            Task.Run(delegate { try { Json.SaveUi(cfg); } catch { } });
            try
            {
                var ser = new System.Web.Script.Serialization.JavaScriptSerializer();
                var payload = new Dictionary<string, object>();
                var screens = new Dictionary<string, object>();
                screens[row.Key] = val;
                payload["screens"] = screens;
                File.WriteAllText(Paths.Override, ser.Serialize(payload), new UTF8Encoding(true));
            }
            catch { }
            Sys.Log("逐屏手动：" + row.Key + " → " + pct + "%");
        }

        void ApplyStartup()
        {
            bool on = _startupToggle.IsChecked == true;
            Task.Run(delegate
            {
                try
                {
                    if (on)
                        Sys.Run("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + Path.Combine(Paths.Root, "launcher.ps1") + "\" install", 60000);
                    else
                    {
                        Sys.Run("schtasks.exe", "/delete /tn \"" + Paths.EngineTask + "\" /f", 20000);
                        Sys.Run("schtasks.exe", "/delete /tn \"" + Paths.TrayTask + "\" /f", 20000);
                    }
                }
                catch (Exception ex) { Sys.Log("开机自启切换失败：" + ex.Message); }
            });
        }

        void ApplyNight()
        {
            _cfg.night.enabled = _nightToggle.IsChecked == true;
            UiCfg cfg = _cfg;
            Task.Run(delegate { try { Json.SaveUi(cfg); } catch { } });
            RestartEngineAsync(1);
        }

        public void RestoreAuto()
        {
            try
            {
                if (File.Exists(Paths.Pause)) File.Delete(Paths.Pause);
                if (File.Exists(Paths.Override)) File.Delete(Paths.Override);
            }
            catch { }
            _cfg.internalBias = 0; _cfg.externalBias = 0;
            _cfg.displayBias.Clear();
            if (_cfg.displayEnabled == null) _cfg.displayEnabled = new Dictionary<string, bool>();
            _engineHeld = false;
            UiCfg cfg = _cfg;
            Task.Run(delegate { try { Json.SaveUi(cfg); } catch { } });
            _lastCommit = DateTime.MinValue;
            _cameraManual = false; _camBlockedTicks = 0;
            _lastRestart = DateTime.MinValue;
            RestartEngineAsync(1);
            if (_autoToggle.IsChecked != true) { _loading = true; _autoToggle.IsChecked = true; _loading = false; }
            SyncPreferenceSliders();
            RefreshStatus(_lastStatus);
        }

        public void SyncFromTray(bool paused)
        {
            if (paused == _autoToggle.IsChecked) { _loading = true; _autoToggle.IsChecked = !paused; _loading = false; }
            if (paused) ShowActualSliders(); else SyncPreferenceSliders();
        }

        // ---- 全局快捷键：RegisterHotKey 挂在主窗口句柄上，窗口隐藏到托盘也照样收消息 ----
        const int WM_HOTKEY = 0x0312;
        const uint MOD_ALT = 1, MOD_CTRL = 2, MOD_SHIFT = 4, MOD_WIN = 8, MOD_NOREPEAT = 0x4000;

        [System.Runtime.InteropServices.DllImport("user32.dll")]
        static extern bool RegisterHotKey(IntPtr hwnd, int id, uint mods, uint vk);
        [System.Runtime.InteropServices.DllImport("user32.dll")]
        static extern bool UnregisterHotKey(IntPtr hwnd, int id);

        IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
        {
            if (msg == WM_HOTKEY)
            {
                handled = true;
                HandleHotkey(wParam.ToInt32());
            }
            else if (msg == WM_INPUT)
            {
                handled = true;
                HandleRawInput(lParam);
            }
            return IntPtr.Zero;
        }

        void UnregisterHotkeys()
        {
            foreach (int id in _hotkeyIds) { try { UnregisterHotKey(_hwnd, id); } catch { } }
            _hotkeyIds.Clear();
        }

        void ApplyHotkeys(bool notify)
        {
            UnregisterHotkeys();
            if (_hwnd == IntPtr.Zero) return;
            var fails = new List<string>();
            string[] specs = { _cfg.hotkeyToggle };
            int[] ids = { 0x512 };
            for (int i = 0; i < specs.Length; i++)
            {
                string s = (specs[i] ?? "").Trim();
                if (s.Length == 0) continue;
                uint mods, vk;
                if (!ParseHotkey(s, out mods, out vk)) { fails.Add(s + "（格式无法识别）"); continue; }
                int id = ids[i];
                if (!RegisterHotKey(_hwnd, id, mods | MOD_NOREPEAT, vk)) { fails.Add(s + "（已被其他程序占用）"); Sys.Log("全局快捷键注册失败：" + s); continue; }
                _hotkeyIds.Add(id);
                Sys.Log("全局快捷键已注册：" + s);
            }
            if (notify && fails.Count > 0)
                MessageBox.Show(this, "以下快捷键没能注册：\n\n" + string.Join("\n", fails.ToArray()) + "\n\n可在高级设置里换一组。",
                    AppInfo.Product, MessageBoxButton.OK, MessageBoxImage.Warning);
        }

        public static bool ParseHotkey(string s, out uint mods, out uint vk)
        {
            mods = 0; vk = 0;
            if (string.IsNullOrEmpty(s)) return false;
            foreach (string raw in s.Split('+'))
            {
                string t = raw.Trim();
                if (t.Length == 0) continue;
                string l = t.ToLowerInvariant();
                if (l == "ctrl" || l == "control") { mods |= MOD_CTRL; continue; }
                if (l == "alt") { mods |= MOD_ALT; continue; }
                if (l == "shift") { mods |= MOD_SHIFT; continue; }
                if (l == "win" || l == "windows") { mods |= MOD_WIN; continue; }
                Key key;
                if (l.Length == 1 && l[0] >= '0' && l[0] <= '9') key = (Key)((int)Key.D0 + (l[0] - '0'));
                else if (l == "space") key = Key.Space;
                else if (!Enum.TryParse<Key>(t, true, out key)) return false;
                vk = (uint)KeyInterop.VirtualKeyFromKey(key);
            }
            return vk != 0 && mods != 0;
        }

        // ---- 托盘/任务栏图标滚轮：原始输入（WM_INPUT）在窗口隐藏、失焦时也能收到 ----
        const int WM_INPUT = 0x00FF, RIDEV_INPUTSINK = 0x00000100, RID_INPUT = 0x10000003;
        [StructLayout(LayoutKind.Sequential)]
        struct RawInputDevice { public ushort UsagePage, Usage; public uint Flags; public IntPtr Target; }
        [StructLayout(LayoutKind.Sequential)]
        struct RawInputHeader { public int Type, Size; public IntPtr Device, WParam; }
        [StructLayout(LayoutKind.Sequential)]
        struct RawMouse
        {
            public ushort Flags, ButtonFlags, ButtonData;
            public uint RawButtons;
            public int LastX, LastY;
            public uint Extra;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct RawInput { public RawInputHeader Header; public RawMouse Mouse; }
        [StructLayout(LayoutKind.Sequential)]
        struct NativePoint { public int X, Y; }
        [DllImport("user32.dll")]
        static extern bool RegisterRawInputDevices(RawInputDevice[] devices, uint count, uint size);
        [DllImport("user32.dll")]
        static extern int GetRawInputData(IntPtr raw, uint command, out RawInput data, ref uint size, ref uint headerSize);
        [DllImport("user32.dll")]
        static extern bool GetCursorPos(out NativePoint p);

        void RegisterWheelRawInput()
        {
            try
            {
                RawInputDevice d = new RawInputDevice
                {
                    UsagePage = 1, Usage = 2, Flags = RIDEV_INPUTSINK, Target = _hwnd
                };
                bool ok = RegisterRawInputDevices(new RawInputDevice[] { d }, 1, (uint)Marshal.SizeOf(typeof(RawInputDevice)));
                Sys.Log(ok ? "任务栏/托盘滚轮原始输入已注册" : "原始输入注册失败：" + Marshal.GetLastWin32Error());
            }
            catch (Exception ex) { Sys.Log("原始输入异常：" + ex.Message); }
        }

        void HandleRawInput(IntPtr lParam)
        {
            try
            {
                uint size = (uint)Marshal.SizeOf(typeof(RawInput));
                uint header = (uint)Marshal.SizeOf(typeof(RawInputHeader));
                RawInput data;
                if (GetRawInputData(lParam, RID_INPUT, out data, ref size, ref header) < 0) return;
                if (data.Header.Type != 0) return; // RIM_TYPEMOUSE
                if ((data.Mouse.ButtonFlags & 0x0400) == 0) return; // RI_MOUSE_WHEEL
                int delta = (short)data.Mouse.ButtonData;
                if (delta == 0) return;
                NativePoint p;
                if (!GetCursorPos(out p)) return;
                bool onTray = _tray != null && _tray.HitTest(p.X, p.Y);
                bool onTask = HitTaskbarButton(p.X, p.Y);
                if (onTray || onTask)
                {
                    if ((DateTime.Now - _wheelAt).TotalMilliseconds <= 60) return;
                    _wheelAt = DateTime.Now;
                    int dir = delta > 0 ? 1 : -1;
                    Sys.Log((onTray ? "托盘滚轮" : "任务栏按钮滚轮") + (dir > 0 ? "调亮" : "调暗") + " @" + p.X + "," + p.Y);
                    Dispatcher.BeginInvoke(new Action(delegate { AdjustBrightness(dir); }));
                }
            }
            catch { }
        }

        bool HitTaskbarButton(int x, int y)
        {
            Rect r = _taskbarButtonRect;
            return !r.IsEmpty && r.Contains(new Point(x, y));
        }

        void StartTaskbarButtonWatch()
        {
            if (_taskbarRectTimer != null) return;
            _taskbarRectTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
            _taskbarRectTimer.Tick += delegate
            {
                if (Visibility == Visibility.Visible && IsVisible) RefreshTaskbarButtonRect();
                else _taskbarButtonRect = Rect.Empty;
            };
            _taskbarRectTimer.Start();
        }

        void RefreshTaskbarButtonRect()
        {
            if (_taskbarRectBusy) return;
            _taskbarRectBusy = true;
            Task.Run(delegate
            {
                Rect found = Rect.Empty;
                try
                {
                    foreach (IntPtr h in TaskbarWindows())
                    {
                        try
                        {
                            AutomationElement root = AutomationElement.FromHandle(h);
                            AutomationElementCollection buttons = root.FindAll(TreeScope.Descendants,
                                new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Button));
                            foreach (AutomationElement b in buttons)
                            {
                                string name = b.Current.Name ?? "";
                                Rect r = b.Current.BoundingRectangle;
                                if (r.IsEmpty) continue;
                                if (name.IndexOf(AppInfo.Product, StringComparison.OrdinalIgnoreCase) >= 0 ||
                                    name.IndexOf("屏幕自动亮度", StringComparison.Ordinal) >= 0)
                                {
                                    found = r;
                                    break;
                                }
                            }
                        }
                        catch { }
                        if (!found.IsEmpty) break;
                    }
                }
                catch { }
                Dispatcher.BeginInvoke(new Action(delegate
                {
                    if (_taskbarButtonRect != found)
                        Sys.Log("任务栏按钮区域：" + (found.IsEmpty ? "未找到" : found.X + "," + found.Y + "," + found.Width + "x" + found.Height));
                    _taskbarButtonRect = found;
                    _taskbarRectBusy = false;
                }));
            });
        }

        delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr lParam);
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
        [DllImport("user32.dll", CharSet = CharSet.Auto)] static extern int GetClassName(IntPtr hwnd, StringBuilder name, int max);
        [DllImport("user32.dll", CharSet = CharSet.Auto)] static extern IntPtr FindWindow(string cls, string title);

        static List<IntPtr> TaskbarWindows()
        {
            List<IntPtr> list = new List<IntPtr>();
            EnumWindows(delegate(IntPtr h, IntPtr l)
            {
                StringBuilder sb = new StringBuilder(128);
                GetClassName(h, sb, sb.Capacity);
                string c = sb.ToString();
                if (c == "Shell_TrayWnd" || c == "Shell_SecondaryTrayWnd") list.Add(h);
                return true;
            }, IntPtr.Zero);
            return list;
        }

        // ---- 托盘图标滚轮：WinForms 的 NotifyIcon 没有 Wheel 事件，用低级鼠标钩子 ----
        const int WH_MOUSE_LL = 14, WM_MOUSEWHEEL = 0x020A;
        delegate IntPtr MouseHookProc(int nCode, IntPtr wParam, IntPtr lParam);
        [StructLayout(LayoutKind.Sequential)]
        struct MsllHookStruct { public int x, y; public uint mouseData, flags, time; public IntPtr extraInfo; }
        [DllImport("user32.dll", SetLastError = true)]
        static extern IntPtr SetWindowsHookEx(int idHook, MouseHookProc lpfn, IntPtr hMod, uint dwThreadId);
        [DllImport("user32.dll", SetLastError = true)]
        static extern bool UnhookWindowsHookEx(IntPtr hhk);
        [DllImport("user32.dll")]
        static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
        [DllImport("kernel32.dll", CharSet = CharSet.Auto)]
        static extern IntPtr GetModuleHandle(string lpModuleName);

        static MainWindow _hookOwner;
        static MouseHookProc _hookProc;

        void InstallMouseHook()
        {
            if (_mouseHook != IntPtr.Zero) return;
            try
            {
                _hookOwner = this;
                _hookProc = MouseHook;
                _mouseHook = SetWindowsHookEx(WH_MOUSE_LL, _hookProc, GetModuleHandle(null), 0);
                if (_mouseHook == IntPtr.Zero) Sys.Log("托盘滚轮钩子安装失败：" + Marshal.GetLastWin32Error());
                else Sys.Log("托盘滚轮钩子已安装");
            }
            catch (Exception ex) { Sys.Log("托盘滚轮钩子异常：" + ex.Message); }
        }

        void UninstallMouseHook()
        {
            try { if (_mouseHook != IntPtr.Zero) { UnhookWindowsHookEx(_mouseHook); _mouseHook = IntPtr.Zero; } }
            catch { }
        }

        static IntPtr MouseHook(int nCode, IntPtr wParam, IntPtr lParam)
        {
            try
            {
                if (nCode >= 0 && wParam.ToInt32() == WM_MOUSEWHEEL && _hookOwner != null)
                {
                    MsllHookStruct d = (MsllHookStruct)Marshal.PtrToStructure(lParam, typeof(MsllHookStruct));
                    MainWindow o = _hookOwner;
                    bool onTray = o._tray != null && o._tray.HitTest(d.x, d.y);
                    bool onTask = o.HitTaskbarButton(d.x, d.y);
                    if (onTray || onTask)
                    {
                        int delta = (short)((d.mouseData >> 16) & 0xffff);
                        if (delta != 0 && (DateTime.Now - o._wheelAt).TotalMilliseconds > 60)
                        {
                            o._wheelAt = DateTime.Now;
                            int dir = delta > 0 ? 1 : -1;
                            o.Dispatcher.BeginInvoke(new Action(delegate
                            {
                                Sys.Log((onTray ? "托盘滚轮" : "任务栏按钮滚轮") + (dir > 0 ? "调亮" : "调暗") + " @" + d.x + "," + d.y);
                                o.AdjustBrightness(dir);
                            }));
                        }
                    }
                }
            }
            catch { }
            return CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
        }

        // 快捷键切换自动后的轻提示：右下角浮层，15 秒自动消失，不抢焦点、不需要点确定。
        void ShowAutoToast(bool on)
        {
            try
            {
                if (_autoToastTimer != null) _autoToastTimer.Stop();
                if (_autoToast != null) { try { _autoToast.Close(); } catch { } _autoToast = null; }

                Border card = new Border
                {
                    Width = 370,
                    Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(255, 255, 255)),
                    BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(222, 228, 240)),
                    BorderThickness = new Thickness(1),
                    CornerRadius = new CornerRadius(14),
                    Padding = new Thickness(18, 14, 18, 14)
                };
                StackPanel sp = new StackPanel();
                TextBlock title = new TextBlock
                {
                    Text = on ? "已开启自动调光" : "已关闭自动调光",
                    FontSize = 15,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(32, 50, 86))
                };
                TextBlock body = new TextBlock
                {
                    Text = on ? "当前滑块位置已作为参考点，自动跟随环境光。" : "亮度保持当前值，滑块已切换到绝对亮度。",
                    FontSize = 12.5,
                    Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(105, 118, 140)),
                    TextWrapping = TextWrapping.Wrap,
                    Margin = new Thickness(0, 6, 0, 0)
                };
                sp.Children.Add(title); sp.Children.Add(body);
                card.Child = sp;

                Window w = new Window
                {
                    WindowStyle = WindowStyle.None,
                    AllowsTransparency = true,
                    Background = System.Windows.Media.Brushes.Transparent,
                    ResizeMode = ResizeMode.NoResize,
                    ShowInTaskbar = false,
                    ShowActivated = false,
                    Topmost = true,
                    SizeToContent = SizeToContent.WidthAndHeight,
                    Content = card
                };
                w.Loaded += delegate
                {
                    Rect area = SystemParameters.WorkArea;
                    w.Left = Math.Max(area.Left + 12, area.Right - w.ActualWidth - 20);
                    w.Top = Math.Max(area.Top + 12, area.Bottom - w.ActualHeight - 20);
                };
                w.Closed += delegate
                {
                    if (_autoToastTimer != null) _autoToastTimer.Stop();
                    if (_autoToast == w) _autoToast = null;
                };
                _autoToast = w;
                _autoToastTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(15) };
                _autoToastTimer.Tick += delegate
                {
                    _autoToastTimer.Stop();
                    try { w.Close(); } catch { }
                };
                _autoToastTimer.Start();
                w.Show();
            }
            catch (Exception ex) { Sys.Log("快捷键提示失败：" + ex.Message); }
        }

        void HandleHotkey(int id)
        {
            TouchUi();
            Sys.Log("全局快捷键触发 id=" + id);
            if (id != 0x512) return;
            bool on = !(_autoToggle.IsChecked == true);
            _loading = true; _autoToggle.IsChecked = on; _loading = false;
            ApplyAutoSwitch();
            if (_tray != null)
            {
                _tray.Update(on ? "自动调节中" : "已暂停");
                ShowAutoToast(on);
            }
        }

        // 托盘图标滚轮：按界面当前指示值加减。自动模式下这个值代表“参考亮度”，
        // 手动模式下就是绝对亮度，语义一致，所以走同一套。
        void AdjustBrightness(int dir)
        {
            if (_dragging) return;
            TouchUi();
            if (_lastStatus == null) { try { _lastStatus = Json.ReadStatus(); } catch { } }
            int stepPct = dir > 0 ? 6 : -6;
            bool hasExt = false;
            try { if (_lastStatus != null && _lastStatus["extPresent"] != null) hasExt = Convert.ToBoolean(_lastStatus["extPresent"]); } catch { }

            int curPct = (int)Math.Round(_inSlider.Value);
            int curExtPct = (int)Math.Round(_exSlider.Value);
            int pct = Math.Max(1, Math.Min(100, curPct + stepPct));
            int extPct = Math.Max(1, Math.Min(100, curExtPct + stepPct));
            int nits = ExtPctToNits(extPct);
            _loading = true;
            _inSlider.Value = pct; _inValue.Text = pct + "%";
            if (hasExt) { _exSlider.Value = extPct; _exValue.Text = extPct + "%"; }
            _loading = false;
            // DDC 屏滚轮走百分比，HDR 屏才换算成白电平 nits
            ApplyUserValue(pct, (hasExt && !_extDdc) ? (int?)nits : null, (hasExt && _extDdc) ? (int?)extPct : null);
        }

        public void OpenAdvanced()
        {
            try
            {
                AdvancedWindow f = new AdvancedWindow(_cfg);
                f.Owner = this;
                UnregisterHotkeys();   // 录入新组合键时不要让旧全局热键抢走按键
                if (f.ShowDialog() == true)
                {
                    _cfg = Json.LoadUi();
                    _loading = true; _nightToggle.IsChecked = _cfg.night.enabled; _loading = false;
                    RestartEngineAsync(1);
                }
                ApplyHotkeys(true);
            }
            catch (Exception ex) { Sys.Log("高级设置异常：" + ex); }
        }

        public void ShowAbout()
        {
            MessageBox.Show(
                AppInfo.Product + "  v" + AppInfo.Version + "\r\n构建 " + AppInfo.BuildDate + " · " + AppInfo.Publisher + "\r\n\r\n" +
                "设备没有光线传感器，程序用内置摄像头当测光表：取一帧、算灰度，映射成目标亮度。\r\n" +
                "内置屏走系统背光；外接屏 HDR 时调 Windows「SDR 内容亮度」，非 HDR 时走 DDC/CI 背光。\r\n" +
                "外接屏滑杆用百分比表示这段可调范围：1% ≈ 80 nits，100% = 480 nits；面板峰值从 EDID 读取，仅作参考。\r\n\r\n" +
                "画面只在内存里算一个数值，不保存、不上传；程序没有任何联网代码。",
                "关于 " + AppInfo.Product, MessageBoxButton.OK, MessageBoxImage.Information);
        }

        void ShowCameraFix()
        {
            var r = MessageBox.Show(
                "现在打不开摄像头，亮度会保持不变。\n\n" +
                "1) 先退出正在用摄像头的程序（会议、相机、录屏等）。\n" +
                "2) 若被火绒「摄像头保护」拦下：火绒 → 信任区 → 添加文件，选本目录 bin\\ScreenAutoBrightness.Camera.exe。\n\n" +
                "要现在打开自动排查吗？",
                "摄像头打不开", MessageBoxButton.YesNo, MessageBoxImage.Question);
            if (r == MessageBoxResult.Yes) Open.CameraCheck(this);
        }
    }

    // 拖动时的直写泵：只保留"最新一帧"，WMI/CCD 写不完也不会积压，
    // 滑杆拖多快都只跟最后一格走，不会排队卡住。
    static class Direct
    {
        static readonly object Gate = new object();
        static int _pendingPct = -1, _pendingNits = -1, _pendingExt = -1;
        static uint _luidLow, _targetId;
        static int _luidHigh;
        static bool _hdr, _running;
        static bool _hold;
        static int _lastPct = -1, _lastNits = -1, _lastExt = -1;
        static string _ddcGdi = "";

        public static void SetTarget(Dictionary<string, object> st)
        {
            try
            {
                uint low = st.ContainsKey("extLuidLow") ? Convert.ToUInt32(st["extLuidLow"]) : 0;
                int high = st.ContainsKey("extLuidHigh") ? Convert.ToInt32(st["extLuidHigh"]) : 0;
                uint tid = st.ContainsKey("extTargetId") ? Convert.ToUInt32(st["extTargetId"]) : 0;
                bool hdr = string.Equals(Convert.ToString(st.ContainsKey("extMode") ? st["extMode"] : ""), "hdr", StringComparison.OrdinalIgnoreCase);
                lock (Gate) { _luidLow = low; _luidHigh = high; _targetId = tid; _hdr = hdr; }
            }
            catch { }
        }

        // 非 HDR 外接屏走 DDC 直写：只要知道设备名就能写，引擎在不在都不影响跟手。
        public static void SetDdcTarget(string gdi)
        {
            lock (Gate) { _ddcGdi = gdi ?? ""; }
        }

        public static void Push(int? pct, int? nits, int? extPct = null)
        {
            lock (Gate)
            {
                if (pct.HasValue) { _pendingPct = pct.Value; _lastPct = pct.Value; }
                if (nits.HasValue) { _pendingNits = nits.Value; _lastNits = nits.Value; }
                if (extPct.HasValue) { _pendingExt = extPct.Value; _lastExt = extPct.Value; }
                if (_running) return;
                _running = true;
            }
            Task.Run(new Action(Worker));
        }

        // 拖动期间保持 true：泵会按 150ms 重发最后一组值，保证引擎退出前写下的旧亮度被覆盖。
        public static void SetHold(bool hold)
        {
            lock (Gate) { _hold = hold; }
            if (!hold) return;
            bool start;
            lock (Gate) { start = !_running; if (start) _running = true; }
            if (start) Task.Run(new Action(Worker));
        }

        static void Worker()
        {
            while (true)
            {
                int pct, nits, ext;
                uint low, tid;
                int high;
                bool hdr, hold, repeat;
                string gdi;
                lock (Gate)
                {
                    hold = _hold;
                    repeat = false;
                    if (_pendingPct >= 0 || _pendingNits >= 0 || _pendingExt >= 0)
                    {
                        pct = _pendingPct; nits = _pendingNits; ext = _pendingExt;
                        _pendingPct = -1; _pendingNits = -1; _pendingExt = -1;
                    }
                    else if (hold && (_lastPct >= 0 || _lastNits >= 0 || _lastExt >= 0))
                    {
                        pct = _lastPct; nits = _lastNits; ext = _lastExt;
                        repeat = true;
                    }
                    else { _running = false; return; }
                    low = _luidLow; high = _luidHigh; tid = _targetId; hdr = _hdr; gdi = _ddcGdi;
                }
                bool ok = true;
                if (pct >= 0) ok &= Bright.SetInternal(pct);
                if (nits >= 0 && hdr && tid != 0) ok &= Bright.SetWhite(nits, low, high, tid);
                if (ext >= 0 && gdi.Length > 0)
                {
                    int before, after;
                    bool w = Bright.DdcWrite(gdi, ext, out before, out after);
                    ok &= w;
                    if (!w) Sys.Log("DDC 直写失败：" + gdi + " → " + ext + "%，回读 " + (after >= 0 ? after.ToString() : "读不到") + "（写前 " + (before >= 0 ? before.ToString() : "读不到") + "）");
                }
                if (!ok && pct >= 0) Sys.Log("直写亮度失败：pct=" + pct + " nits=" + nits + " ext=" + ext);
                if (repeat) { try { System.Threading.Thread.Sleep(150); } catch { } }
            }
        }
    }

    // 专用时间选择器：小时/分钟两个下拉框，避免让用户手打 “23:00” 这种格式。
    public class TimePickerWindow : Window
    {
        public string Value { get; private set; }
        readonly ComboBox _hh, _mm;

        public TimePickerWindow(Window owner, string current)
        {
            Title = "选择时间";
            Owner = owner;
            Width = 260; Height = 190;
            WindowStartupLocation = WindowStartupLocation.CenterOwner;
            ResizeMode = ResizeMode.NoResize;
            ShowInTaskbar = false;
            FontFamily = new FontFamily("Microsoft YaHei UI");
            Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(248, 250, 254));

            Grid root = new Grid { Margin = new Thickness(18) };
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            TextBlock cap = new TextBlock { Text = "夜间护眼开始/结束时间", FontSize = 12, Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(108, 121, 142)) };
            root.Children.Add(cap);

            StackPanel row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center };
            Grid.SetRow(row, 1);
            _hh = new ComboBox { Width = 72, Height = 32, FontSize = 15 };
            _mm = new ComboBox { Width = 72, Height = 32, FontSize = 15, Margin = new Thickness(10, 0, 0, 0) };
            for (int i = 0; i < 24; i++) _hh.Items.Add(i.ToString("00"));
            for (int i = 0; i < 60; i++) _mm.Items.Add(i.ToString("00"));
            int h = 0, m = 0;
            string[] parts = (current ?? "").Split(':');
            if (parts.Length >= 2) { int.TryParse(parts[0], out h); int.TryParse(parts[1], out m); }
            _hh.SelectedIndex = Math.Max(0, Math.Min(23, h));
            _mm.SelectedIndex = Math.Max(0, Math.Min(59, m));
            row.Children.Add(_hh); row.Children.Add(new TextBlock { Text = ":", FontSize = 18, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(6, 0, 6, 0) }); row.Children.Add(_mm);
            root.Children.Add(row);

            StackPanel btns = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 12, 0, 0) };
            Grid.SetRow(btns, 2);
            Button cancel = new Button { Content = "取消", Width = 74, Height = 30, Margin = new Thickness(0, 0, 8, 0) };
            Button ok = new Button { Content = "确定", Width = 74, Height = 30, IsDefault = true };
            cancel.Click += delegate { DialogResult = false; };
            ok.Click += delegate
            {
                Value = _hh.SelectedItem + ":" + _mm.SelectedItem;
                DialogResult = true;
            };
            btns.Children.Add(cancel); btns.Children.Add(ok);
            root.Children.Add(btns);
            Content = root;
            Loaded += delegate { _hh.Focus(); };
        }
    }

    public class AdvancedWindow : Window
    {
        UiCfg _cfg;
        Grid _root;
        TextBox _interval, _intDead, _extDead, _dark, _mid, _bright, _nightPct, _t1, _t2, _camera;
        TextBox _hotToggle;
        ComboBox _channel;
        CheckBox _chkInt, _chkExt;
        Popup _timePopup;
        TextBox _timeTarget;
        ListBox _timeHours, _timeMinutes;
        bool _timeSync;

        Style SlimScrollStyle()
        {
            return (Style)XamlReader.Parse(@"
              <Style xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation'
                     xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' TargetType='ScrollBar'>
                <Setter Property='Width' Value='3'/>
                <Setter Property='Background' Value='Transparent'/>
                <Setter Property='Template'>
                  <Setter.Value>
                    <ControlTemplate TargetType='ScrollBar'>
                      <Grid Background='Transparent' Margin='0,6,0,6'>
                        <Track x:Name='PART_Track' Orientation='Vertical' IsDirectionReversed='true'>
                          <Track.DecreaseRepeatButton>
                            <RepeatButton Command='ScrollBar.PageUpCommand' Focusable='False'>
                              <RepeatButton.Template><ControlTemplate TargetType='RepeatButton'><Border Background='Transparent'/></ControlTemplate></RepeatButton.Template>
                            </RepeatButton>
                          </Track.DecreaseRepeatButton>
                          <Track.Thumb>
                            <Thumb x:Name='Thumb' Opacity='0.5'>
                              <Thumb.Template><ControlTemplate TargetType='Thumb'><Border CornerRadius='1.5' Background='#B7C6DC'/></ControlTemplate></Thumb.Template>
                            </Thumb>
                          </Track.Thumb>
                          <Track.IncreaseRepeatButton>
                            <RepeatButton Command='ScrollBar.PageDownCommand' Focusable='False'>
                              <RepeatButton.Template><ControlTemplate TargetType='RepeatButton'><Border Background='Transparent'/></ControlTemplate></RepeatButton.Template>
                            </RepeatButton>
                          </Track.IncreaseRepeatButton>
                        </Track>
                      </Grid>
                      <ControlTemplate.Triggers>
                        <Trigger Property='IsMouseOver' Value='True'>
                          <Setter TargetName='Thumb' Property='Opacity' Value='1'/>
                        </Trigger>
                      </ControlTemplate.Triggers>
                    </ControlTemplate>
                  </Setter.Value>
                </Setter>
              </Style>");
        }

        static T FindVisual<T>(System.Windows.DependencyObject root) where T : System.Windows.DependencyObject
        {
            if (root == null) return null;
            int n = System.Windows.Media.VisualTreeHelper.GetChildrenCount(root);
            for (int i = 0; i < n; i++)
            {
                System.Windows.DependencyObject c = System.Windows.Media.VisualTreeHelper.GetChild(root, i);
                if (c is T) return (T)c;
                T r = FindVisual<T>(c);
                if (r != null) return r;
            }
            return null;
        }

        void ScrollTimeList(ListBox lb, int delta)
        {
            if (lb == null) return;
            System.Windows.Controls.ScrollViewer sv = FindVisual<System.Windows.Controls.ScrollViewer>(lb);
            if (sv == null) return;
            double step = Math.Sign(delta) * 3.0;
            sv.ScrollToVerticalOffset(Math.Max(0, sv.VerticalOffset - step));
        }

        void SlimTimeListScroll()
        {
            // ListBox 的 ScrollViewer 模板会把 ScrollBar 的 Width 写死成系统宽度，
            // 只靠隐式 Style 压不细；这里在弹出后直接改实际 ScrollBar。
            foreach (ListBox lb in new ListBox[] { _timeHours, _timeMinutes })
            {
                try
                {
                    System.Windows.Controls.Primitives.ScrollBar sb = FindVisual<System.Windows.Controls.Primitives.ScrollBar>(lb);
                    if (sb != null) { sb.Style = SlimScrollStyle(); sb.Width = 3; }
                }
                catch { }
            }
        }

        public AdvancedWindow(UiCfg cfg)
        {
            _cfg = cfg;
            Title = AppInfo.Product + " · 高级设置";
            Width = 560; Height = 748;
            WindowStyle = WindowStyle.None;
            ResizeMode = ResizeMode.NoResize;
            AllowsTransparency = true;
            Background = System.Windows.Media.Brushes.Transparent;
            SourceInitialized += delegate { MainWindow.RoundCorners(this); };
            WindowStartupLocation = WindowStartupLocation.CenterOwner;
            ShowInTaskbar = false;
            FontFamily = new FontFamily("Microsoft YaHei UI");
            UseLayoutRounding = true;
            SnapsToDevicePixels = true;
            // 系统默认滚动条宽 15px，页面模板会把它写成局部宽度；先在窗口资源里改成 3px。
            Resources[System.Windows.SystemParameters.VerticalScrollBarWidthKey] = 3.0;
            Resources[System.Windows.SystemParameters.HorizontalScrollBarHeightKey] = 3.0;
            // 点设置页里的任何其他控件都先收起时间面板；否则 StaysOpen=false 只在点窗口外才关。
            AddHandler(UIElement.PreviewMouseDownEvent, new MouseButtonEventHandler(delegate
            {
                if (_timePopup != null && _timePopup.IsOpen) _timePopup.IsOpen = false;
            }), true);

            _root = (Grid)XamlReader.Parse(Ui.Schedule);
            Content = _root;

            Loaded += delegate
            {
                try
                {
                    System.Windows.Controls.ScrollViewer sv = (System.Windows.Controls.ScrollViewer)_root.FindName("AdvScroll");
                    if (sv != null)
                    {
                        sv.Resources[System.Windows.SystemParameters.VerticalScrollBarWidthKey] = 3.0;
                        System.Windows.Controls.Primitives.ScrollBar sb = FindVisual<System.Windows.Controls.Primitives.ScrollBar>(sv);
                        if (sb != null) { sb.Style = SlimScrollStyle(); sb.Width = 3; }
                    }
                }
                catch { }
            };

            Border head = (Border)_root.FindName("AdvHeader");
            head.MouseLeftButtonDown += delegate { try { DragMove(); } catch { } };
            Border advClose = (Border)_root.FindName("AdvClose");
            advClose.MouseLeftButtonDown += delegate(object s, MouseButtonEventArgs e) { e.Handled = true; Close(); };

            _interval = (TextBox)_root.FindName("IntervalBox");
            _intDead = (TextBox)_root.FindName("IntDeadBox");
            _extDead = (TextBox)_root.FindName("ExtDeadBox");
            _channel = (ComboBox)_root.FindName("ChannelBox");
            _dark = (TextBox)_root.FindName("DarkBox");
            _mid = (TextBox)_root.FindName("MidBox");
            _bright = (TextBox)_root.FindName("BrightBox");
            _chkInt = (CheckBox)_root.FindName("IntCheck");
            _chkExt = (CheckBox)_root.FindName("ExtCheck");
            _t1 = (TextBox)_root.FindName("T1Box");
            _t2 = (TextBox)_root.FindName("T2Box");
            _nightPct = (TextBox)_root.FindName("NightPctBox");
            _camera = (TextBox)_root.FindName("CameraBox");
            _hotToggle = (TextBox)_root.FindName("HotToggleBox");

            _interval.Text = cfg.intervalSec.ToString();
            _intDead.Text = cfg.internalDeadzonePct.ToString();
            _extDead.Text = cfg.externalDeadzoneNits.ToString();
            _channel.Items.Add("auto"); _channel.Items.Add("sdrwhite"); _channel.Items.Add("ddc"); _channel.Items.Add("off");
            _channel.SelectedItem = cfg.channel;
            if (_channel.SelectedIndex < 0) _channel.SelectedIndex = 0;
            _channel.PreviewMouseWheel += delegate(object s, MouseWheelEventArgs e) { e.Handled = true; };
            // 弹层展开时，指针在页面空白/其他控件上滚轮也不许滚设置页；时间框由自己的处理器接管。
            AddHandler(PreviewMouseWheelEvent, new MouseWheelEventHandler(delegate(object s, MouseWheelEventArgs e)
            {
                if (_timePopup == null || !_timePopup.IsOpen) return;
                if (_t1 != null && _t1.IsMouseOver) return;
                if (_t2 != null && _t2.IsMouseOver) return;
                e.Handled = true;
            }), true);
            _dark.Text = cfg.targets.dark.ToString();
            _mid.Text = cfg.targets.mid.ToString();
            _bright.Text = cfg.targets.bright.ToString();
            _chkInt.IsChecked = cfg.internalEnabled;
            _chkExt.IsChecked = cfg.externalEnabled;
            _t1.Text = cfg.night.start;
            _t2.Text = cfg.night.end;
            BuildTimePopup();
            SetupTimeBox(_t1); SetupTimeBox(_t2);
            _nightPct.Text = cfg.night.maxPct.ToString();
            _camera.Text = cfg.cameraDevice;
            _hotToggle.Text = cfg.hotkeyToggle;
            CaptureHotkey(_hotToggle);

            AttachSpin(_interval, 1, 1, 60);
            AttachSpin(_intDead, 1, 0, 50);
            AttachSpin(_extDead, 1, 0, 200);
            AttachSpin(_dark, 10, 0, 480);
            AttachSpin(_mid, 10, 0, 480);
            AttachSpin(_bright, 10, 0, 480);
            AttachSpin(_nightPct, 5, 1, 100);

            ((TextBlock)_root.FindName("AdvCheck")).MouseLeftButtonUp += delegate
            {
                // 校验要读几十 MB 的取帧程序，绝不能放在 UI 线程：先给反馈，算完再弹结果
                TextBlock link = (TextBlock)_root.FindName("AdvCheck");
                string old = link.Text;
                link.Text = "校验中…"; link.IsEnabled = false;
                Task.Run(delegate
                {
                    string bad;
                    bool ok = Sys.VerifyManifest(out bad);
                    Dispatcher.BeginInvoke(new Action(delegate
                    {
                        link.Text = old; link.IsEnabled = true;
                        if (ok) MessageBox.Show(this, "校验通过：代码与取帧程序都与清单一致。", AppInfo.Product);
                        else MessageBox.Show(this, "校验未通过：" + bad, AppInfo.Product, MessageBoxButton.OK, MessageBoxImage.Warning);
                    }));
                });
            };
            ((TextBlock)_root.FindName("AdvLogs")).MouseLeftButtonUp += delegate { Open.OpenFile(Paths.Log); };
            ((TextBlock)_root.FindName("AdvFolder")).MouseLeftButtonUp += delegate { Process.Start(new ProcessStartInfo(Paths.Root) { UseShellExecute = true }); };
            ((TextBlock)_root.FindName("AdvCamCheck")).MouseLeftButtonUp += delegate
            {
                Open.CameraCheck(this);
            };

            ((Button)_root.FindName("AdvOk")).Click += delegate { Save(); };
            ((Button)_root.FindName("AdvCancel")).Click += delegate { DialogResult = false; Close(); };
        }

        void BuildTimePopup()
        {
            Style itemStyle = (Style)XamlReader.Parse(@"
<Style xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation'
       xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' TargetType='ListBoxItem'>
  <Setter Property='HorizontalContentAlignment' Value='Center'/>
  <Setter Property='FontSize' Value='14'/>
  <Setter Property='Foreground' Value='#46546B'/>
  <Setter Property='Template'>
    <Setter.Value>
      <ControlTemplate TargetType='ListBoxItem'>
        <Border x:Name='Bd' CornerRadius='6' Padding='0,6' Background='Transparent'>
          <ContentPresenter HorizontalAlignment='Center'/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property='IsMouseOver' Value='True'><Setter TargetName='Bd' Property='Background' Value='#F2F6FC'/></Trigger>
          <Trigger Property='IsSelected' Value='True'>
            <Setter TargetName='Bd' Property='Background' Value='#E8F0FF'/>
            <Setter Property='Foreground' Value='#2450A0'/>
          </Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate>
    </Setter.Value>
  </Setter>
</Style>");

            _timeHours = new ListBox { Width = 78, Height = 184, BorderThickness = new Thickness(0), Background = System.Windows.Media.Brushes.Transparent, ItemContainerStyle = itemStyle, Focusable = false };
            _timeMinutes = new ListBox { Width = 78, Height = 184, BorderThickness = new Thickness(0), Background = System.Windows.Media.Brushes.Transparent, ItemContainerStyle = itemStyle, Focusable = false };
            for (int i = 0; i < 24; i++) _timeHours.Items.Add(i.ToString("00"));
            for (int i = 0; i < 60; i += 5) _timeMinutes.Items.Add(i.ToString("00"));
            _timeHours.SelectionChanged += delegate { ApplyTimeSelection(); };
            _timeMinutes.SelectionChanged += delegate { ApplyTimeSelection(); };
            _timeHours.Loaded += delegate { Dispatcher.BeginInvoke(new Action(SlimTimeListScroll), DispatcherPriority.Background); };
            _timeMinutes.Loaded += delegate { Dispatcher.BeginInvoke(new Action(SlimTimeListScroll), DispatcherPriority.Background); };

            StackPanel h = new StackPanel { Width = 78 };
            h.Children.Add(new TextBlock { Text = "小时", FontSize = 11.5, Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(124, 135, 155)), HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 0, 0, 4) });
            h.Children.Add(_timeHours);
            StackPanel m = new StackPanel { Width = 78, Margin = new Thickness(10, 0, 0, 0) };
            m.Children.Add(new TextBlock { Text = "分钟", FontSize = 11.5, Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(124, 135, 155)), HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 0, 0, 4) });
            m.Children.Add(_timeMinutes);
            StackPanel cols = new StackPanel { Orientation = Orientation.Horizontal };
            cols.Children.Add(h); cols.Children.Add(m);

            Border panel = new Border
            {
                Background = System.Windows.Media.Brushes.White,
                BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(226, 233, 244)),
                BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(10), Padding = new Thickness(10),
                Child = cols,
                Effect = new DropShadowEffect { Color = System.Windows.Media.Color.FromRgb(44, 66, 110), BlurRadius = 16, ShadowDepth = 4, Opacity = 0.16 }
            };
            panel.Resources.Add(typeof(System.Windows.Controls.Primitives.ScrollBar), SlimScrollStyle());
            panel.Resources[System.Windows.SystemParameters.VerticalScrollBarWidthKey] = 3.0;
            panel.Resources[System.Windows.SystemParameters.HorizontalScrollBarHeightKey] = 4.0;
            panel.PreviewMouseWheel += delegate(object s, MouseWheelEventArgs e)
            {
                // 按指针落在左/右列决定滚小时还是分钟；整块面板都吃掉滚轮，绝不再滚到后面的设置页。
                RouteTimeWheel(e.GetPosition(panel), e.Delta);
                e.Handled = true;
            };
            _timePopup = new Popup
            {
                Child = panel, Placement = PlacementMode.Bottom, AllowsTransparency = true,
                StaysOpen = false, VerticalOffset = 4
            };
            _timePopup.Closed += delegate { _timeTarget = null; };
            Closed += delegate { if (_timePopup != null) _timePopup.IsOpen = false; };
        }

        void RouteTimeWheel(System.Windows.Point p, int delta)
        {
            if (_timeHours == null || _timeMinutes == null) return;
            double split = 10 + _timeHours.Width + 5; // 面板左内边距 + 小时列 + 列间距
            ListBox target = p.X <= split ? _timeHours : _timeMinutes;
            ScrollTimeList(target, delta);
        }

        void ApplyTimeSelection()
        {
            if (_timeSync || _timeTarget == null) return;
            string h = Convert.ToString(_timeHours.SelectedItem);
            string m = Convert.ToString(_timeMinutes.SelectedItem);
            if (h.Length == 0 || m.Length == 0) return;
            _timeTarget.Text = h + ":" + m;
        }

        void OpenTimePopup(TextBox tb)
        {
            if (_timePopup == null) return;
            if (_timePopup.IsOpen && _timeTarget == tb) { _timePopup.IsOpen = false; return; }
            string s = (tb.Text ?? "00:00").Trim();
            int h = 0, m = 0;
            try { string[] p = s.Split(':'); h = int.Parse(p[0]); m = int.Parse(p[1]); } catch { }
            h = Math.Max(0, Math.Min(23, h));
            m = Math.Max(0, Math.Min(55, (m / 5) * 5));
            _timeTarget = tb;
            _timeSync = true;
            _timeHours.SelectedItem = h.ToString("00");
            _timeMinutes.SelectedItem = m.ToString("00");
            _timeSync = false;
            _timePopup.PlacementTarget = tb;
            _timePopup.IsOpen = true;
            Dispatcher.BeginInvoke(new Action(delegate
            {
                try { SlimTimeListScroll(); } catch { }
                try { _timeHours.ScrollIntoView(_timeHours.SelectedItem); _timeMinutes.ScrollIntoView(_timeMinutes.SelectedItem); } catch { }
            }), DispatcherPriority.Background);
        }

        void SetupTimeBox(TextBox tb)
        {
            tb.IsReadOnly = true;
            tb.Cursor = Cursors.Hand;
            tb.ToolTip = "点击打开时间面板；展开后滚轮只滚动对应的小时/分钟列";
            Panel parent = tb.Parent as Panel;
            if (parent != null)
            {
                int idx = parent.Children.IndexOf(tb);
                parent.Children.Remove(tb);
                Grid g = new Grid { Height = 34 };
                g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(20) });
                tb.Height = 34; tb.Margin = new Thickness(0); tb.HorizontalAlignment = HorizontalAlignment.Stretch;
                g.Children.Add(tb);

                StackPanel arrows = new StackPanel { Width = 20, VerticalAlignment = VerticalAlignment.Center };
                arrows.Children.Add(TimeArrow("▲", 1, tb));
                arrows.Children.Add(TimeArrow("▼", -1, tb));
                Grid.SetColumn(arrows, 1);
                g.Children.Add(arrows);
                parent.Children.Insert(idx, g);
            }
            tb.PreviewMouseLeftButtonUp += delegate(object s, MouseButtonEventArgs e)
            {
                e.Handled = true;
                // 不能在同一次 MouseUp 事件里直接开 Popup：StaysOpen=false 的 Popup 会
                // 把这次抬起当成“点在外面”，刚开就关，表现成必须长按才看得到。
                // 放到 Dispatcher 下一拍，抬起事件彻底结束后再展开。
                Dispatcher.BeginInvoke(new Action(delegate { OpenTimePopup(tb); }), DispatcherPriority.Background);
            };
            tb.PreviewMouseWheel += delegate(object s, MouseWheelEventArgs e)
            {
                // 面板展开时，滚轮只滚小时/分钟列表；指针在文本框左半滚小时，右半滚分钟。
                if (_timePopup != null && _timePopup.IsOpen)
                {
                    ListBox target = e.GetPosition(tb).X < tb.ActualWidth / 2 ? _timeHours : _timeMinutes;
                    ScrollTimeList(target, e.Delta);
                    e.Handled = true;
                    return;
                }
                AddMinutes(tb, e.Delta > 0 ? 5 : -5);
                e.Handled = true;
            };
        }

        RepeatButton TimeArrow(string glyph, int dir, TextBox box)
        {
            RepeatButton b = new RepeatButton
            {
                Content = new TextBlock { Text = glyph, FontSize = 7, Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(120, 140, 175)) },
                Width = 20, Height = 16, Padding = new Thickness(0), BorderThickness = new Thickness(0),
                Background = System.Windows.Media.Brushes.Transparent, Focusable = false
            };
            b.Click += delegate { AddMinutes(box, dir * 5); };
            return b;
        }

        static void AddMinutes(TextBox box, int delta)
        {
            string s = (box.Text ?? "00:00").Trim();
            int h = 0, m = 0;
            try { string[] p = s.Split(':'); h = int.Parse(p[0]); m = int.Parse(p[1]); } catch { }
            int total = (h * 60 + m + delta + 1440) % 1440;
            box.Text = (total / 60).ToString("00") + ":" + (total % 60).ToString("00");
        }


        // 设置里的数字框统一支持：直接输入、鼠标滚轮、右侧上下箭头；步进按量程自动适配。
        void AttachSpin(TextBox box, int step, int min, int max)
        {
            Panel parent = box.Parent as Panel;
            if (parent == null) return;
            int idx = parent.Children.IndexOf(box);
            parent.Children.Remove(box);

            Grid g = new Grid { Height = 34 };
            g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(20) });
            box.Height = 34; box.Margin = new Thickness(0); box.HorizontalAlignment = HorizontalAlignment.Stretch;
            g.Children.Add(box);

            StackPanel arrows = new StackPanel { Width = 20, VerticalAlignment = VerticalAlignment.Center };
            arrows.Children.Add(SpinArrow("▲", 1, box, step, min, max));
            arrows.Children.Add(SpinArrow("▼", -1, box, step, min, max));
            Grid.SetColumn(arrows, 1);
            g.Children.Add(arrows);
            parent.Children.Insert(idx, g);

            box.PreviewMouseWheel += delegate(object s, MouseWheelEventArgs e)
            {
                int d = e.Delta > 0 ? step : -step;
                if ((Keyboard.Modifiers & ModifierKeys.Shift) != 0) d *= 5;
                Bump(box, d, min, max);
                e.Handled = true;
            };
        }

        RepeatButton SpinArrow(string glyph, int dir, TextBox box, int step, int min, int max)
        {
            RepeatButton b = new RepeatButton
            {
                Content = new TextBlock { Text = glyph, FontSize = 7, Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(120, 140, 175)) },
                Width = 20, Height = 16, Padding = new Thickness(0), BorderThickness = new Thickness(0),
                Background = System.Windows.Media.Brushes.Transparent, Focusable = false
            };
            b.Click += delegate { Bump(box, dir * step, min, max); };
            return b;
        }

        static void Bump(TextBox box, int delta, int min, int max)
        {
            int v;
            if (!int.TryParse((box.Text ?? "").Trim(), out v)) return;
            v = Math.Max(min, Math.Min(max, v + delta));
            box.Text = v.ToString();
            box.SelectAll();
        }

        static int Num(TextBox box, int min, int max, int fallback)
        {
            int v;
            if (!int.TryParse(box.Text.Trim(), out v)) v = fallback;
            if (v < min) v = min;
            if (v > max) v = max;
            return v;
        }

        static string Clock(TextBox box, string fallback)
        {
            string s = (box.Text ?? "").Trim();
            try
            {
                string[] p = s.Split(':');
                int h = int.Parse(p[0]), m = int.Parse(p[1]);
                if (h < 0 || h > 23 || m < 0 || m > 59) throw new Exception();
                return h.ToString("00") + ":" + m.ToString("00");
            }
            catch { return fallback; }
        }

        static string Gesture(ModifierKeys m, Key k)
        {
            List<string> parts = new List<string>();
            if ((m & ModifierKeys.Control) != 0) parts.Add("Ctrl");
            if ((m & ModifierKeys.Alt) != 0) parts.Add("Alt");
            if ((m & ModifierKeys.Shift) != 0) parts.Add("Shift");
            if ((m & ModifierKeys.Windows) != 0) parts.Add("Win");
            string key;
            if (k >= Key.D0 && k <= Key.D9) key = ((int)k - (int)Key.D0).ToString();
            else if (k == Key.Space) key = "Space";
            else key = k.ToString();
            if (parts.Count == 0 && !(k >= Key.F1 && k <= Key.F12)) return null;
            parts.Add(key);
            return string.Join("+", parts.ToArray());
        }

        static void CaptureHotkey(TextBox box)
        {
            box.PreviewKeyDown += delegate(object s, KeyEventArgs e)
            {
                Key k = e.Key == Key.System ? e.SystemKey : e.Key;
                if (k == Key.Escape) { box.Text = ""; e.Handled = true; return; }
                if (k == Key.LeftCtrl || k == Key.RightCtrl || k == Key.LeftAlt || k == Key.RightAlt ||
                    k == Key.LeftShift || k == Key.RightShift || k == Key.LWin || k == Key.RWin ||
                    k == Key.Tab) return;
                string g = Gesture(Keyboard.Modifiers, k);
                if (g != null) { box.Text = g; box.CaretIndex = g.Length; }
                e.Handled = true;
            };
            box.GotKeyboardFocus += delegate { box.SelectAll(); };
        }

        void Save()
        {
            _cfg.intervalSec = Num(_interval, 1, 600, _cfg.intervalSec);
            _cfg.internalDeadzonePct = Num(_intDead, 0, 30, _cfg.internalDeadzonePct);
            _cfg.externalDeadzoneNits = Num(_extDead, 0, 80, _cfg.externalDeadzoneNits);
            _cfg.channel = Convert.ToString(_channel.SelectedItem);
            _cfg.targets.dark = Num(_dark, 80, 480, _cfg.targets.dark);
            _cfg.targets.mid = Num(_mid, 80, 480, _cfg.targets.mid);
            _cfg.targets.bright = Num(_bright, 80, 480, _cfg.targets.bright);
            _cfg.internalEnabled = _chkInt.IsChecked == true;
            _cfg.externalEnabled = _chkExt.IsChecked == true;
            _cfg.night.start = Clock(_t1, _cfg.night.start);
            _cfg.night.end = Clock(_t2, _cfg.night.end);
            _cfg.night.maxPct = Num(_nightPct, 1, 100, _cfg.night.maxPct);
            if (_camera.Text.Trim().Length > 0) _cfg.cameraDevice = _camera.Text.Trim();

            string tog = _hotToggle.Text.Trim();
            if (tog.Length > 0 && !MainWindow.ParseHotkey(tog, out uint __m, out uint __v))
            {
                MessageBox.Show(this, "快捷键「" + tog + "」无法识别。\n请点进输入框后直接按组合键（至少要有一个 Ctrl/Alt/Shift/Win 修饰键）。",
                    AppInfo.Product, MessageBoxButton.OK, MessageBoxImage.Warning);
                return;
            }
            _cfg.hotkeyToggle = tog;
            Json.SaveUi(_cfg);
            DialogResult = true;
            Close();
        }
    }


    // 百分比数值编辑器：可直接输入、上下键微调、滚轮微调，右侧还有可点的上下箭头。
    // 第三块及以后的外接屏动态卡片：与内置/首块外接保持同样的悬浮高亮、滚轮、百分比编辑体验。
    public class ExtraScreenCard
    {
        public readonly string Key;
        public readonly Border Card;
        readonly TextBlock _title, _sub;
        readonly TextBlock _mode;
        readonly Border _modeBadge;
        readonly PercentEditor _value;
        readonly Slider _slider;
        readonly Action<ExtraScreenCard> _toggle;
        readonly Action<ExtraScreenCard, int> _commit;
        bool _updating;
        DisplayRow _row;

        public ExtraScreenCard(MainWindow owner, DisplayRow row, Action<ExtraScreenCard> toggle, Action<ExtraScreenCard, int> commit)
        {
            Key = row.Key; _row = row; _toggle = toggle; _commit = commit;
            Card = new Border
            {
                Background = System.Windows.Media.Brushes.White, CornerRadius = new CornerRadius(16),
                BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(235, 239, 247)), BorderThickness = new Thickness(1),
                Margin = new Thickness(20, 0, 20, 10)
            };
            Grid root = new Grid { Margin = new Thickness(18, 12, 18, 12) };
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            root.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            TextBlock icon = new TextBlock
            {
                Text = "\uE7F4", FontFamily = new FontFamily("Segoe Fluent Icons, Segoe MDL2 Assets"),
                FontSize = 18, Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(59, 110, 246)),
                VerticalAlignment = VerticalAlignment.Center
            };
            _title = new TextBlock { Text = row.Name, FontSize = 14.5, FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(30, 43, 72)), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(10, 0, 0, 0) };
            _sub = new TextBlock { Text = "", FontSize = 11.5, Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(139, 150, 168)),
                VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(10, 2, 0, 0) };
            _mode = new TextBlock { Text = "自动调光", FontSize = 10, Foreground = Brushes.White, VerticalAlignment = VerticalAlignment.Center };
            _modeBadge = new Border
            {
                CornerRadius = new CornerRadius(7), Padding = new Thickness(6, 2, 6, 2), Margin = new Thickness(8, 0, 0, 0),
                Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(238, 243, 252)),
                BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(224, 232, 245)), BorderThickness = new Thickness(1),
                VerticalAlignment = VerticalAlignment.Center, Child = _mode
            };
            StackPanel head = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            head.Children.Add(_title); head.Children.Add(_modeBadge);
            _modeBadge.Cursor = Cursors.Hand;
            _modeBadge.MouseLeftButtonUp += delegate
            {
                if (_toggle != null) _toggle(this);
            };
            _value = new PercentEditor(1, 100, delegate (int pct) { if (!_updating) _commit(this, pct); });

            Grid.SetRow(icon, 0); Grid.SetRowSpan(icon, 2); Grid.SetColumn(icon, 0);
            Grid.SetRow(head, 0); Grid.SetColumn(head, 1);
            Grid.SetRow(_sub, 1); Grid.SetColumn(_sub, 1);
            Grid.SetRow(_value, 0); Grid.SetRowSpan(_value, 2); Grid.SetColumn(_value, 2);
            root.Children.Add(icon); root.Children.Add(head); root.Children.Add(_sub); root.Children.Add(_value);

            _slider = new Slider
            {
                Style = owner.GetUiStyle("SlimSlider"),
                Minimum = 1, Maximum = 100, Margin = new Thickness(0, 8, 0, 0),
                IsMoveToPointEnabled = true, VerticalAlignment = VerticalAlignment.Center
            };
            Grid.SetRow(_slider, 2); Grid.SetColumnSpan(_slider, 3);
            root.Children.Add(_slider);
            _slider.ValueChanged += delegate
            {
                if (_updating) return;
                int pct = (int)Math.Round(_slider.Value);
                _value.Text = pct + "%";
            };
            _slider.PreviewMouseLeftButtonUp += delegate
            {
                if (_updating) return;
                _commit(this, Math.Max(1, Math.Min(100, (int)Math.Round(_slider.Value))));
            };
            _slider.LostMouseCapture += delegate
            {
                if (_updating) return;
                _commit(this, Math.Max(1, Math.Min(100, (int)Math.Round(_slider.Value))));
            };

            Card.Child = root;
            AttachHover();
        }

        void AttachHover()
        {
            Brush normal = Card.BorderBrush; Thickness thick = Card.BorderThickness;
            Card.MouseEnter += delegate
            {
                Card.BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(59, 110, 246));
                Card.BorderThickness = new Thickness(2);
            };
            Card.MouseLeave += delegate { Card.BorderBrush = normal; Card.BorderThickness = thick; };
            Card.PreviewMouseWheel += delegate(object s, MouseWheelEventArgs e)
            {
                int delta = e.Delta > 0 ? 2 : -2;
                if ((Keyboard.Modifiers & ModifierKeys.Shift) != 0) delta *= 3;
                int pct = Math.Max(1, Math.Min(100, (int)Math.Round(_slider.Value) + delta));
                _updating = true; _slider.Value = pct; _value.Text = pct + "%"; _updating = false;
                _commit(this, pct);
                e.Handled = true;
            };
        }

        public void Update(DisplayRow row)
        {
            _row = row;
            _updating = true;
            _title.Text = row.Name;
            string method = row.Method == "hdr" ? " · HDR" : row.Method == "ddc" ? " · DDC" : "";
            _sub.Text = method;
            _slider.IsEnabled = true;
            _value.IsEnabled = true;
            int? pct = row.Pct;
            if (!pct.HasValue && row.Nits.HasValue)
                pct = (int)Math.Round(Math.Max(1.0, Math.Min(100.0, ((double)row.Nits.Value - 80.0) / 400.0 * 100.0)));
            if (pct.HasValue)
            {
                _slider.Value = Math.Max(1, Math.Min(100, pct.Value));
                _value.Text = Math.Max(1, Math.Min(100, pct.Value)) + "%";
            }
            else _value.Text = "—";
            _updating = false;
            Card.Visibility = Visibility.Visible;
        }

        public void SetVisual(bool active, bool autoOn)
        {
            Card.Opacity = 1.0;
            MainWindow.SetModeBadge(_modeBadge, _mode, active);
            Card.ToolTip = active
                ? "当前自动调光；点击标题旁按钮切到手动，亮度仍可手动调"
                : (autoOn ? "当前手动调光；点击标题旁按钮恢复自动" : "自动调光已全局关闭，当前手动调光");
        }

        public int CurrentPct { get { return Math.Max(1, Math.Min(100, (int)Math.Round(_slider.Value))); } }
        public DisplayRow Row { get { return _row; } }
    }

    public class PercentEditor : Grid
    {
        readonly TextBox _box;
        readonly int _min, _max;
        readonly Action<int> _commit;
        bool _silent;
        int _last;

        public string Text
        {
            get { return _box.Text; }
            set { _silent = true; _box.Text = value; _silent = false; int v; if (int.TryParse((value ?? "").Replace("%", "").Trim(), out v)) _last = v; }
        }

        public PercentEditor(int min, int max, Action<int> commit)
        {
            _min = min; _max = max; _commit = commit;
            Width = 80; Height = 30;
            ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Auto) });
            ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

            _box = new TextBox
            {
                Text = "—",
                FontSize = 17,
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(59, 110, 246)),
                Background = System.Windows.Media.Brushes.Transparent,
                BorderThickness = new Thickness(0),
                HorizontalContentAlignment = HorizontalAlignment.Right,
                VerticalContentAlignment = VerticalAlignment.Center,
                Padding = new Thickness(0),
                MinWidth = 50
            };
            _box.PreviewMouseLeftButtonDown += delegate { _box.SelectAll(); };
            _box.KeyDown += delegate(object s, KeyEventArgs e)
            {
                if (e.Key == Key.Enter) { Commit(); e.Handled = true; }
                else if (e.Key == Key.Up) { Step(1); e.Handled = true; }
                else if (e.Key == Key.Down) { Step(-1); e.Handled = true; }
                else if (e.Key == Key.Escape) { Text = _last + "%"; e.Handled = true; }
            };
            _box.LostFocus += delegate { Commit(); };
            Grid.SetColumn(_box, 1);
            Children.Add(_box);

            StackPanel arrows = new StackPanel
            {
                Width = 14, Margin = new Thickness(0, 0, 2, 0), VerticalAlignment = VerticalAlignment.Center,
                Visibility = Visibility.Collapsed
            };
            arrows.Children.Add(MakeArrow("▲", 1));
            arrows.Children.Add(MakeArrow("▼", -1));
            Grid.SetColumn(arrows, 0);
            Children.Add(arrows);

            // 箭头只在鼠标靠近数字（或键盘正在编辑）时出现，平时保持简洁。
            MouseEnter += delegate { arrows.Visibility = Visibility.Visible; };
            MouseLeave += delegate { if (!_box.IsKeyboardFocusWithin) arrows.Visibility = Visibility.Collapsed; };
            _box.GotKeyboardFocus += delegate { arrows.Visibility = Visibility.Visible; };
            _box.LostKeyboardFocus += delegate { if (!IsMouseOver) arrows.Visibility = Visibility.Collapsed; };

            PreviewMouseWheel += delegate(object s, MouseWheelEventArgs e)
            {
                Step(e.Delta > 0 ? 1 : -1);
                e.Handled = true;
            };
        }

        RepeatButton MakeArrow(string glyph, int dir)
        {
            RepeatButton b = new RepeatButton
            {
                Content = new TextBlock { Text = glyph, FontSize = 6.5, Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(120, 140, 175)) },
                Height = 17,
                Width = 14,
                Padding = new Thickness(0),
                BorderThickness = new Thickness(0),
                Background = System.Windows.Media.Brushes.Transparent,
                Focusable = false
            };
            b.Click += delegate { Step(dir); };
            return b;
        }

        void Commit()
        {
            if (_silent) return;
            int v;
            if (!int.TryParse((_box.Text ?? "").Replace("%", "").Trim(), out v)) { Text = _last + "%"; return; }
            v = Math.Max(_min, Math.Min(_max, v));
            _last = v;
            Text = v + "%";
            if (_commit != null) _commit(v);
        }

        public void Step(int delta)
        {
            int v;
            if (!int.TryParse((_box.Text ?? "").Replace("%", "").Trim(), out v)) v = _last;
            v = Math.Max(_min, Math.Min(_max, v + delta));
            _last = v;
            Text = v + "%";
            if (_commit != null) _commit(v);
        }
    }

    public class Tray : IDisposable
    {
        System.Windows.Forms.NotifyIcon _icon;
        System.Windows.Forms.ToolStripMenuItem _stateItem, _pauseItem;
        MainWindow _form;
        public Action<bool> HoverChanged;
        IntPtr _iconHwnd;
        uint _iconId;
        int _lastIconL, _lastIconT, _lastIconR, _lastIconB;

        [StructLayout(LayoutKind.Sequential)]
        struct NotifyIconId { public uint cbSize; public IntPtr hWnd; public uint uID; public Guid guid; }
        [StructLayout(LayoutKind.Sequential)]
        struct WinRect { public int Left, Top, Right, Bottom; }
        [DllImport("shell32.dll")]
        static extern int Shell_NotifyIconGetRect(ref NotifyIconId id, out WinRect rect);
        [DllImport("user32.dll", CharSet = CharSet.Auto)]
        static extern IntPtr FindWindow(string cls, string title);
        [DllImport("user32.dll")]
        static extern bool GetWindowRect(IntPtr h, out WinRect r);

        void RefreshIdentity()
        {
            try
            {
                var flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance;
                object nw = typeof(System.Windows.Forms.NotifyIcon).GetField("window", flags).GetValue(_icon);
                _iconHwnd = (IntPtr)nw.GetType().GetProperty("Handle").GetValue(nw);
                _iconId = (uint)(int)typeof(System.Windows.Forms.NotifyIcon).GetField("id", flags).GetValue(_icon);
            }
            catch { }
        }

        public bool HitTest(int x, int y)
        {
            try
            {
                for (int attempt = 0; attempt < 2; attempt++)
                {
                    if (_iconHwnd != IntPtr.Zero)
                    {
                        NotifyIconId n = new NotifyIconId();
                        n.cbSize = (uint)Marshal.SizeOf(typeof(NotifyIconId));
                        n.hWnd = _iconHwnd; n.uID = _iconId;
                        WinRect r;
                        if (Shell_NotifyIconGetRect(ref n, out r) == 0)
                        {
                            _lastIconL = r.Left; _lastIconT = r.Top; _lastIconR = r.Right; _lastIconB = r.Bottom;
                            if (x >= r.Left && x <= r.Right && y >= r.Top && y <= r.Bottom) return true;
                        }
                    }
                    RefreshIdentity();
                }

                // 句柄/位置暂时失效时，只认最近一次成功拿到的图标矩形（外扩 3px），
                // 不再退化成“整条任务栏右端都能滚”——那会和音量、时钟等托盘图标抢滚轮。
                if (_lastIconR > _lastIconL && _lastIconB > _lastIconT)
                    return x >= _lastIconL - 3 && x <= _lastIconR + 3 && y >= _lastIconT - 3 && y <= _lastIconB + 3;
            }
            catch { }
            return false;
        }

        public Tray(MainWindow form)
        {
            _form = form;
            System.Drawing.Icon ic = null;
            try { ic = System.Drawing.Icon.ExtractAssociatedIcon(ApplicationStartup.ExePath); } catch { }
            if (ic == null) ic = System.Drawing.SystemIcons.Application;

            _icon = new System.Windows.Forms.NotifyIcon();
            _icon.Icon = ic;
            _icon.Text = AppInfo.Product;
            _icon.Visible = true;

            var menu = new System.Windows.Forms.ContextMenuStrip();
            _stateItem = new System.Windows.Forms.ToolStripMenuItem("正在读取状态…");
            _stateItem.Enabled = false;
            menu.Items.Add(_stateItem);
            menu.Items.Add(new System.Windows.Forms.ToolStripSeparator());

            var open = new System.Windows.Forms.ToolStripMenuItem("打开主界面");
            open.Font = new System.Drawing.Font(menu.Font, System.Drawing.FontStyle.Bold);
            open.Click += delegate { _form.Dispatcher.Invoke(new Action(_form.ShowFromTray)); };
            menu.Items.Add(open);

            _pauseItem = new System.Windows.Forms.ToolStripMenuItem("暂停自动调节");
            _pauseItem.Click += delegate { _form.Dispatcher.Invoke(new Action(TogglePause)); };
            menu.Items.Add(_pauseItem);

            var restore = new System.Windows.Forms.ToolStripMenuItem("恢复自动调节");
            restore.Click += delegate { _form.Dispatcher.Invoke(new Action(Restore)); };
            menu.Items.Add(restore);

            menu.Items.Add(new System.Windows.Forms.ToolStripSeparator());
            var about = new System.Windows.Forms.ToolStripMenuItem("关于");
            about.Click += delegate { _form.Dispatcher.Invoke(new Action(delegate { _form.ShowFromTray(); _form.ShowAbout(); })); };
            menu.Items.Add(about);

            var exit = new System.Windows.Forms.ToolStripMenuItem("退出");
            exit.Click += delegate { _form.Dispatcher.Invoke(new Action(ExitApp)); };
            menu.Items.Add(exit);

            _icon.ContextMenuStrip = menu;
            _icon.MouseUp += delegate(object s, System.Windows.Forms.MouseEventArgs e)
            {
                if (e.Button == System.Windows.Forms.MouseButtons.Left)
                    _form.Dispatcher.Invoke(new Action(_form.ShowFromTray));
            };

            // NotifyIcon 没有“鼠标离开”事件，也无法直接拿图标矩形；反射出它内部的隐藏窗口和 id，
            // 用 Shell_NotifyIconGetRect 精确判断滚轮是不是落在图标上。
            try
            {
                var flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance;
                object nw = typeof(System.Windows.Forms.NotifyIcon).GetField("window", flags).GetValue(_icon);
                _iconHwnd = (IntPtr)nw.GetType().GetProperty("Handle").GetValue(nw);
                _iconId = (uint)(int)typeof(System.Windows.Forms.NotifyIcon).GetField("id", flags).GetValue(_icon);
                Sys.Log("托盘图标滚轮已就绪：hwnd=" + _iconHwnd + " id=" + _iconId);
            }
            catch (Exception ex) { Sys.Log("读取托盘图标句柄失败：" + ex.Message); }
        }

        public void Update(string text)
        {
            _stateItem.Text = "状态：" + text;
            _pauseItem.Text = File.Exists(Paths.Pause) ? "恢复自动调节" : "暂停自动调节";
            _icon.Text = AppInfo.Product + " — " + text;
        }

        void TogglePause()
        {
            try
            {
                if (File.Exists(Paths.Pause)) Restore();
                else
                {
                    MainWindow.WritePauseFlag(MainWindow.PauseUser);
                    _icon.ShowBalloonTip(1500, AppInfo.Product, "已暂停自动调节，亮度保持不变。", System.Windows.Forms.ToolTipIcon.Info);
                }
            }
            catch (Exception ex) { Sys.Log("暂停失败：" + ex.Message); }
            _form.SyncFromTray(File.Exists(Paths.Pause));
        }

        void Restore()
        {
            _form.RestoreAuto();
            _icon.ShowBalloonTip(1200, AppInfo.Product, "已恢复自动调节。", System.Windows.Forms.ToolTipIcon.Info);
        }

        public void NotifyHidden()
        {
            try { _icon.ShowBalloonTip(1200, AppInfo.Product, "仍在后台运行，单击托盘图标可再打开。", System.Windows.Forms.ToolTipIcon.Info); }
            catch { }
        }

        public void Balloon(string text, System.Windows.Forms.ToolTipIcon kind, int ms = 5000)
        {
            try { _icon.ShowBalloonTip(ms, AppInfo.Product, text, kind); } catch { }
        }

        public void ExitApp()
        {
            _icon.Visible = false;
            _icon.Dispose();
            _form.AllowClose = true;

            Task t = Task.Run(delegate
            {
                try { Sys.EngineStop(); if (File.Exists(Paths.Status)) File.Delete(Paths.Status); } catch { }
            });
            t.ContinueWith(delegate
            {
                _form.Dispatcher.BeginInvoke(new Action(delegate { Application.Current.Shutdown(); }));
            });
        }

        public void Dispose() { if (_icon != null) _icon.Dispose(); }
    }

    static class Open
    {
        public static void OpenFile(string path)
        {
            try
            {
                if (!File.Exists(path)) { MessageBox.Show("日志还没有生成：\n" + path); return; }
                Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
            }
            catch (Exception ex) { MessageBox.Show("打开失败：" + ex.Message); }
        }

        // 摄像头诊断：隐藏进程跑脚本、回收文本，结果异步弹窗；不再拉一个黑框控制台
        public static void CameraCheck(Window owner)
        {
            Task.Run(delegate
            {
                string text;
                string checkFlag = Path.Combine(Paths.Root, "camera.check.flag");
                try
                {
                    File.WriteAllText(checkFlag, DateTime.Now.ToString("s"), new UTF8Encoding(true));
                    Thread.Sleep(1200);   // 让引擎跑完手里这一帧再退出摄像头
                    ProcessStartInfo psi = new ProcessStartInfo("powershell.exe",
                        "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + Path.Combine(Paths.Root, "检查-摄像头.ps1") + "\" -Root \"" + Paths.Root + "\"");
                    psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
                    Process p = Process.Start(psi);
                    text = p.StandardOutput.ReadToEnd() + p.StandardError.ReadToEnd();
                    p.WaitForExit(60000);
                }
                catch (Exception ex) { text = "诊断没跑起来：" + ex.Message; }
                finally { try { File.Delete(checkFlag); } catch { } }
                string body = (text ?? "").Trim();
                if (body.Length == 0) body = "诊断没有输出，可到程序目录查看 log.txt。";
                if (body.Length > 1600) body = body.Substring(body.Length - 1600);
                owner.Dispatcher.BeginInvoke(new Action(delegate { MessageBox.Show(owner, body, "摄像头诊断", MessageBoxButton.OK, MessageBoxImage.Information); }));
            });
        }
    }

    static class ApplicationStartup
    {
        public static string ExePath = System.Reflection.Assembly.GetExecutingAssembly().Location;
    }

    static class Ui
    {
        public const string Main = @"
<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation'
      xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' Width='420' Height='600'>
  <Grid.Resources>
    <Style x:Key='Card' TargetType='Border'>
      <Setter Property='Background' Value='White'/>
      <Setter Property='CornerRadius' Value='16'/>
      <Setter Property='BorderBrush' Value='#EBEFF7'/>
      <Setter Property='BorderThickness' Value='1'/>
      <Setter Property='Margin' Value='20,0,20,10'/>
    </Style>
    <Style x:Key='Icon' TargetType='TextBlock'>
      <Setter Property='FontFamily' Value='Segoe Fluent Icons, Segoe MDL2 Assets'/>
      <Setter Property='FontSize' Value='20'/>
      <Setter Property='Foreground' Value='#3B6EF6'/>
      <Setter Property='VerticalAlignment' Value='Center'/>
    </Style>
    <Style x:Key='Title' TargetType='TextBlock'>
      <Setter Property='FontSize' Value='15'/>
      <Setter Property='FontWeight' Value='SemiBold'/>
      <Setter Property='Foreground' Value='#1F2A3C'/>
      <Setter Property='VerticalAlignment' Value='Center'/>
      <Setter Property='Margin' Value='12,0,0,0'/>
    </Style>
    <Style x:Key='Value' TargetType='TextBlock'>
      <Setter Property='FontSize' Value='19'/>
      <Setter Property='FontWeight' Value='Bold'/>
      <Setter Property='Foreground' Value='#3B6EF6'/>
      <Setter Property='HorizontalAlignment' Value='Right'/>
      <Setter Property='VerticalAlignment' Value='Center'/>
    </Style>
    <Style x:Key='SlimSlider' TargetType='Slider'>
      <Setter Property='Height' Value='28'/>
      <Setter Property='IsMoveToPointEnabled' Value='True'/>
      <Setter Property='Template'>
        <Setter.Value>
          <ControlTemplate TargetType='Slider'>
            <Grid Height='28' VerticalAlignment='Center'>
              <Border Height='6' CornerRadius='3' Background='#E7EBF3' VerticalAlignment='Center'/>
              <Track x:Name='PART_Track' VerticalAlignment='Center' Height='28'>
                <Track.DecreaseRepeatButton>
                  <RepeatButton Command='{x:Static Slider.DecreaseLarge}' Focusable='False'>
                    <RepeatButton.Template>
                      <ControlTemplate TargetType='RepeatButton'>
                        <Border Height='6' CornerRadius='3' Background='#3B6EF6' VerticalAlignment='Center'/>
                      </ControlTemplate>
                    </RepeatButton.Template>
                  </RepeatButton>
                </Track.DecreaseRepeatButton>
                <Track.IncreaseRepeatButton>
                  <RepeatButton Command='{x:Static Slider.IncreaseLarge}' Focusable='False'>
                    <RepeatButton.Template>
                      <ControlTemplate TargetType='RepeatButton'><Border Background='Transparent'/></ControlTemplate>
                    </RepeatButton.Template>
                  </RepeatButton>
                </Track.IncreaseRepeatButton>
                <Track.Thumb>
                  <Thumb Width='20' Height='20'>
                    <Thumb.Template>
                      <ControlTemplate TargetType='Thumb'>
                        <Ellipse Fill='#3B6EF6' Stroke='White' StrokeThickness='2'/>
                      </ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key='Sw' TargetType='ToggleButton'>
      <Setter Property='Width' Value='46'/>
      <Setter Property='Height' Value='26'/>
      <Setter Property='Cursor' Value='Hand'/>
      <Setter Property='Template'>
        <Setter.Value>
          <ControlTemplate TargetType='ToggleButton'>
            <Grid>
              <Border x:Name='Track' CornerRadius='13' Background='#DCE2EC'/>
              <Ellipse x:Name='Knob' Width='20' Height='20' Fill='White' Stroke='#1A000000' StrokeThickness='1' HorizontalAlignment='Left' Margin='3,0,0,0'/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property='IsChecked' Value='True'>
                <Setter TargetName='Track' Property='Background' Value='#3B6EF6'/>
                <Setter TargetName='Knob' Property='HorizontalAlignment' Value='Right'/>
                <Setter TargetName='Knob' Property='Margin' Value='0,0,3,0'/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key='HeaderBtn' TargetType='TextBlock'>
      <Setter Property='FontFamily' Value='Segoe Fluent Icons, Segoe MDL2 Assets'/>
      <Setter Property='FontSize' Value='15'/>
      <Setter Property='Foreground' Value='#E4EEFF'/>
      <Setter Property='Width' Value='30'/>
      <Setter Property='Height' Value='30'/>
      <Setter Property='TextAlignment' Value='Center'/>
      <Setter Property='Padding' Value='0,9,0,0'/>
      <Setter Property='Cursor' Value='Hand'/>
      <Setter Property='VerticalAlignment' Value='Center'/>
    </Style>
    <Style x:Key='HeaderHit' TargetType='Border'>
      <Setter Property='Width' Value='32'/>
      <Setter Property='Height' Value='32'/>
      <Setter Property='Margin' Value='4,0,0,0'/>
      <Setter Property='CornerRadius' Value='7'/>
      <Setter Property='Background' Value='Transparent'/>
      <Setter Property='Cursor' Value='Hand'/>
      <Setter Property='VerticalAlignment' Value='Center'/>
      <Style.Triggers>
        <Trigger Property='IsMouseOver' Value='True'>
          <Setter Property='Background' Value='#33FFFFFF'/>
        </Trigger>
      </Style.Triggers>
    </Style>
  </Grid.Resources>

  <Border CornerRadius='18'>
    <Border.Background>
      <LinearGradientBrush StartPoint='0,0' EndPoint='0,1'>
        <GradientStop Color='#F8FAFE' Offset='0'/>
        <GradientStop Color='#EEF2FA' Offset='1'/>
      </LinearGradientBrush>
    </Border.Background>
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height='92'/>
        <RowDefinition Height='Auto'/>
        <RowDefinition Height='*'/>
        <RowDefinition Height='46'/>
      </Grid.RowDefinitions>

      <Border x:Name='Header' Grid.Row='0' CornerRadius='18,18,0,0'>
        <Border.Background>
          <LinearGradientBrush StartPoint='0,0' EndPoint='0,1'>
            <GradientStop Color='#4C7CFA' Offset='0'/>
            <GradientStop Color='#2A55D8' Offset='1'/>
          </LinearGradientBrush>
        </Border.Background>
        <Grid Margin='24,0,18,0'>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width='Auto'/>
            <ColumnDefinition Width='*'/>
            <ColumnDefinition Width='Auto'/>
            <ColumnDefinition Width='Auto'/>
            <ColumnDefinition Width='Auto'/>
          </Grid.ColumnDefinitions>
          <Border Width='44' Height='44' CornerRadius='12' Background='#26FFFFFF' VerticalAlignment='Center'>
            <Image x:Name='Logo' Width='30' Height='30' Stretch='Uniform'/>
          </Border>
          <TextBlock Grid.Column='1' Text='屏幕自动亮度' Foreground='White' FontSize='20' FontWeight='SemiBold' VerticalAlignment='Center' Margin='14,0,0,0'/>
          <Border x:Name='GearBtn' Grid.Column='2' Style='{StaticResource HeaderHit}'>
            <TextBlock Text='&#xE713;' Style='{StaticResource HeaderBtn}' HorizontalAlignment='Center' VerticalAlignment='Center'/>
          </Border>
          <Border x:Name='MinBtn' Grid.Column='3' Style='{StaticResource HeaderHit}'>
            <TextBlock Text='&#xE921;' Style='{StaticResource HeaderBtn}' FontSize='13' Padding='0,4,0,0' HorizontalAlignment='Center' VerticalAlignment='Center'/>
          </Border>
          <Border x:Name='CloseBtn' Grid.Column='4' Style='{StaticResource HeaderHit}'>
            <TextBlock Text='&#xE8BB;' Style='{StaticResource HeaderBtn}' FontSize='13' HorizontalAlignment='Center' VerticalAlignment='Center'/>
          </Border>
        </Grid>
      </Border>

      <Grid Grid.Row='1' Margin='24,14,24,10'>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width='Auto'/>
          <ColumnDefinition Width='*'/>
          <ColumnDefinition Width='Auto'/>
        </Grid.ColumnDefinitions>
        <Ellipse x:Name='StatusDot' Width='9' Height='9' Fill='#34B074' VerticalAlignment='Center'/>
        <TextBlock x:Name='StatusText' Grid.Column='1' Text='正在读取状态…' FontSize='12.5' Foreground='#6C798E' Margin='9,0,0,0' VerticalAlignment='Center'/>
        <TextBlock x:Name='FixLink' Grid.Column='2' Text='修复' FontSize='12.5' Foreground='#3B6EF6' Cursor='Hand' VerticalAlignment='Center' Visibility='Collapsed'/>
      </Grid>

      <ScrollViewer Grid.Row='2' VerticalScrollBarVisibility='Hidden' HorizontalScrollBarVisibility='Disabled'>
      <StackPanel Margin='0,4,0,0'>
        <Border Style='{StaticResource Card}' Height='64'>
          <Grid Margin='18,0'>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width='Auto'/>
              <ColumnDefinition Width='*'/>
              <ColumnDefinition Width='Auto'/>
            </Grid.ColumnDefinitions>
            <TextBlock Text='&#xE706;' Style='{StaticResource Icon}'/>
            <TextBlock Grid.Column='1' Text='自动调节' Style='{StaticResource Title}'/>
            <ToggleButton x:Name='AutoToggle' Grid.Column='2' Style='{StaticResource Sw}' VerticalAlignment='Center'/>
          </Grid>
        </Border>

        <Border x:Name='InCard' Style='{StaticResource Card}'>
          <Grid Margin='18,16,18,14'>
            <Grid.RowDefinitions>
              <RowDefinition Height='Auto'/>
              <RowDefinition Height='Auto'/>
            </Grid.RowDefinitions>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width='Auto'/>
              <ColumnDefinition Width='*'/>
              <ColumnDefinition Width='Auto'/>
            </Grid.ColumnDefinitions>
            <TextBlock Text='&#xE7F4;' Style='{StaticResource Icon}'/>
            <StackPanel Grid.Column='1' Orientation='Horizontal' VerticalAlignment='Center'>
              <TextBlock Text='内置屏' Style='{StaticResource Title}'/>
              <Border x:Name='InModeBadge' CornerRadius='7' Padding='6,2' Margin='8,0,0,0' Background='#EEF3FC' BorderBrush='#E0E8F5' BorderThickness='1' VerticalAlignment='Center'>
                <TextBlock x:Name='InMode' Text='自动调光' FontSize='10' Foreground='#3B6EF6'/>
              </Border>
            </StackPanel>
            <TextBlock x:Name='InValue' Grid.Column='2' Text='—' Style='{StaticResource Value}'/>
            <Slider x:Name='InSlider' Grid.Row='1' Grid.ColumnSpan='3' Style='{StaticResource SlimSlider}' Minimum='1' Maximum='100' Margin='0,14,0,0'/>
          </Grid>
        </Border>

        <Border x:Name='ExtCard' Style='{StaticResource Card}'>
          <Grid Margin='18,16,18,14'>
            <Grid.RowDefinitions>
              <RowDefinition Height='Auto'/>
              <RowDefinition Height='Auto'/>
            </Grid.RowDefinitions>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width='Auto'/>
              <ColumnDefinition Width='Auto'/>
              <ColumnDefinition Width='*'/>
              <ColumnDefinition Width='Auto'/>
            </Grid.ColumnDefinitions>
            <TextBlock Text='&#xE7F4;' Style='{StaticResource Icon}'/>
            <StackPanel Grid.Column='1' Orientation='Horizontal' VerticalAlignment='Center'>
              <TextBlock Text='外接屏' Style='{StaticResource Title}'/>
              <Border x:Name='ExModeBadge' CornerRadius='7' Padding='6,2' Margin='8,0,0,0' Background='#EEF3FC' BorderBrush='#E0E8F5' BorderThickness='1' VerticalAlignment='Center'>
                <TextBlock x:Name='ExMode' Text='自动调光' FontSize='10' Foreground='#3B6EF6'/>
              </Border>
            </StackPanel>
            <TextBlock x:Name='ExSub' Grid.Column='2' Text='未连接' FontSize='11.5' Foreground='#8B96A8' Margin='10,0,0,0' VerticalAlignment='Center'/>
            <TextBlock x:Name='ExValue' Grid.Column='3' Text='—' Style='{StaticResource Value}'/>
            <Slider x:Name='ExSlider' Grid.Row='1' Grid.ColumnSpan='4' Style='{StaticResource SlimSlider}' Minimum='1' Maximum='100' Margin='0,14,0,0' ToolTip='外接屏亮度百分比：1% ≈ 80 nits，100% = 480 nits'/>
          </Grid>
        </Border>

        <StackPanel x:Name='ExtHost'/>

        <Border Style='{StaticResource Card}'>
          <StackPanel Margin='18,6'>
            <Grid Height='50'>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width='Auto'/>
                <ColumnDefinition Width='*'/>
                <ColumnDefinition Width='Auto'/>
              </Grid.ColumnDefinitions>
              <TextBlock Text='&#xE7E8;' Style='{StaticResource Icon}' FontSize='18'/>
              <TextBlock Grid.Column='1' Text='开机启动' Style='{StaticResource Title}' FontSize='13.5'/>
              <ToggleButton x:Name='StartupToggle' Grid.Column='2' Style='{StaticResource Sw}' VerticalAlignment='Center'/>
            </Grid>
            <Grid Height='50'>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width='Auto'/>
                <ColumnDefinition Width='*'/>
                <ColumnDefinition Width='Auto'/>
              </Grid.ColumnDefinitions>
              <TextBlock Text='&#xE708;' Style='{StaticResource Icon}' FontSize='18'/>
              <TextBlock Grid.Column='1' Text='夜间护眼' Style='{StaticResource Title}' FontSize='13.5'/>
              <ToggleButton x:Name='NightToggle' Grid.Column='2' Style='{StaticResource Sw}' VerticalAlignment='Center'/>
            </Grid>
          </StackPanel>
        </Border>
      </StackPanel>
      </ScrollViewer>

      <Grid Grid.Row='3' Margin='24,0'>
        <TextBlock x:Name='RestoreLink' Text='恢复默认范围' FontSize='12.5' Foreground='#3B6EF6' Cursor='Hand' VerticalAlignment='Center' Visibility='Collapsed'/>
      </Grid>
    </Grid>
  </Border>
</Grid>";

        public const string Schedule = @"
<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation'
      xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' Width='560' Height='748'>
  <Grid.Resources>
    <Style x:Key='Card' TargetType='Border'>
      <Setter Property='Background' Value='White'/>
      <Setter Property='CornerRadius' Value='14'/>
      <Setter Property='BorderBrush' Value='#EBEFF7'/>
      <Setter Property='BorderThickness' Value='1'/>
      <Setter Property='Margin' Value='0,0,0,12'/>
    </Style>
    <Style x:Key='Cap' TargetType='TextBlock'>
      <Setter Property='FontSize' Value='11'/>
      <Setter Property='Foreground' Value='#8391A6'/>
      <Setter Property='Margin' Value='0,0,0,6'/>
    </Style>
    <Style x:Key='In' TargetType='TextBox'>
      <Setter Property='Height' Value='34'/>
      <Setter Property='FontSize' Value='13'/>
      <Setter Property='Padding' Value='9,0'/>
      <Setter Property='VerticalContentAlignment' Value='Center'/>
      <Setter Property='Template'>
        <Setter.Value>
          <ControlTemplate TargetType='TextBox'>
            <Border x:Name='Bd' CornerRadius='8' Background='#F7F9FC' BorderBrush='#E4E9F2' BorderThickness='1'>
              <ScrollViewer x:Name='PART_ContentHost' Margin='9,0' VerticalAlignment='Center'/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property='IsMouseOver' Value='True'>
                <Setter TargetName='Bd' Property='BorderBrush' Value='#9FB6E6'/>
                <Setter TargetName='Bd' Property='Background' Value='#FFFFFF'/>
              </Trigger>
              <Trigger Property='IsKeyboardFocusWithin' Value='True'>
                <Setter TargetName='Bd' Property='BorderBrush' Value='#3B6EF6'/>
                <Setter TargetName='Bd' Property='Background' Value='White'/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key='Section' TargetType='TextBlock'>
      <Setter Property='FontSize' Value='14'/>
      <Setter Property='FontWeight' Value='SemiBold'/>
      <Setter Property='Foreground' Value='#26334A'/>
      <Setter Property='Margin' Value='18,16,0,10'/>
    </Style>
    <Style x:Key='Btn' TargetType='Button'>
      <Setter Property='Height' Value='36'/>
      <Setter Property='Width' Value='104'/>
      <Setter Property='Cursor' Value='Hand'/>
      <Setter Property='FontSize' Value='13'/>
      <Setter Property='Template'>
        <Setter.Value>
          <ControlTemplate TargetType='Button'>
            <Border CornerRadius='8' Background='{TemplateBinding Background}'>
              <ContentPresenter HorizontalAlignment='Center' VerticalAlignment='Center'/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
      <Style x:Key='Cmb' TargetType='ComboBox'>
      <Setter Property='Height' Value='34'/>
      <Setter Property='FontSize' Value='13'/>
      <Setter Property='Template'>
        <Setter.Value>
          <ControlTemplate TargetType='ComboBox'>
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width='*'/>
                <ColumnDefinition Width='20'/>
              </Grid.ColumnDefinitions>
              <ToggleButton Grid.Column='0' Focusable='False' ClickMode='Press' IsChecked='{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}'>
                <ToggleButton.Template>
                  <ControlTemplate TargetType='ToggleButton'>
                    <Border x:Name='Bd' CornerRadius='8' Background='#F7F9FC' BorderBrush='#E4E9F2' BorderThickness='1'/>
                    <ControlTemplate.Triggers>
                      <Trigger Property='IsMouseOver' Value='True'><Setter TargetName='Bd' Property='BorderBrush' Value='#9FB6E6'/><Setter TargetName='Bd' Property='Background' Value='#FFFFFF'/></Trigger>
                    </ControlTemplate.Triggers>
                  </ControlTemplate>
                </ToggleButton.Template>
              </ToggleButton>
              <ContentPresenter Content='{TemplateBinding SelectionBoxItem}' ContentTemplate='{TemplateBinding SelectionBoxItemTemplate}' Margin='12,0,12,0' VerticalAlignment='Center' IsHitTestVisible='False'/>
              <ToggleButton Grid.Column='1' Focusable='False' ClickMode='Press' IsChecked='{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}'>
                <ToggleButton.Template>
                  <ControlTemplate TargetType='ToggleButton'>
                    <Border Background='Transparent'>
                      <Path Data='M0,0 L6,6 L12,0' Stroke='#7C879B' StrokeThickness='1.4' HorizontalAlignment='Center' VerticalAlignment='Center'/>
                    </Border>
                  </ControlTemplate>
                </ToggleButton.Template>
              </ToggleButton>
              <Popup x:Name='PART_Popup' IsOpen='{TemplateBinding IsDropDownOpen}' Placement='Bottom' AllowsTransparency='True' Focusable='False'>
                <Border Background='White' CornerRadius='8' Margin='0,4,0,0' BorderBrush='#E4E9F2' BorderThickness='1' Width='{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}'>
                  <ScrollViewer MaxHeight='210'><ItemsPresenter/></ScrollViewer>
                </Border>
              </Popup>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key='Chk' TargetType='CheckBox'>
      <Setter Property='FontSize' Value='13'/>
      <Setter Property='Foreground' Value='#26334A'/>
      <Setter Property='Template'>
        <Setter.Value>
          <ControlTemplate TargetType='CheckBox'>
            <StackPanel Orientation='Horizontal'>
              <Border x:Name='Box' Width='18' Height='18' CornerRadius='5' Background='#F7F9FC' BorderBrush='#D3DAE6' BorderThickness='1' VerticalAlignment='Center'>
                <Path x:Name='Mark' Data='M2,6 L6.5,10.5 L13,2.5' Stroke='White' StrokeThickness='1.8' Visibility='Collapsed'/>
              </Border>
              <ContentPresenter Margin='9,0,0,0' VerticalAlignment='Center'/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property='IsChecked' Value='True'>
                <Setter TargetName='Box' Property='Background' Value='#3B6EF6'/>
                <Setter TargetName='Box' Property='BorderBrush' Value='#3B6EF6'/>
                <Setter TargetName='Mark' Property='Visibility' Value='Visible'/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key='HeaderHit' TargetType='Border'>
      <Setter Property='Width' Value='32'/>
      <Setter Property='Height' Value='32'/>
      <Setter Property='Margin' Value='4,0,0,0'/>
      <Setter Property='CornerRadius' Value='7'/>
      <Setter Property='Background' Value='Transparent'/>
      <Setter Property='Cursor' Value='Hand'/>
      <Setter Property='VerticalAlignment' Value='Center'/>
      <Style.Triggers>
        <Trigger Property='IsMouseOver' Value='True'>
          <Setter Property='Background' Value='#33FFFFFF'/>
        </Trigger>
      </Style.Triggers>
    </Style>
  </Grid.Resources>

  <Border CornerRadius='18'>
    <Border.Background>
      <LinearGradientBrush StartPoint='0,0' EndPoint='0,1'>
        <GradientStop Color='#F8FAFE' Offset='0'/>
        <GradientStop Color='#EEF2FA' Offset='1'/>
      </LinearGradientBrush>
    </Border.Background>
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height='68'/>
        <RowDefinition Height='*'/>
        <RowDefinition Height='66'/>
      </Grid.RowDefinitions>

      <Border x:Name='AdvHeader' Grid.Row='0' CornerRadius='18,18,0,0'>
        <Border.Background>
          <LinearGradientBrush StartPoint='0,0' EndPoint='0,1'>
            <GradientStop Color='#4C7CFA' Offset='0'/>
            <GradientStop Color='#2A55D8' Offset='1'/>
          </LinearGradientBrush>
        </Border.Background>
        <Grid Margin='24,0,18,0'>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width='*'/>
            <ColumnDefinition Width='Auto'/>
          </Grid.ColumnDefinitions>
          <TextBlock Text='高级设置' Foreground='White' FontSize='19' FontWeight='SemiBold' VerticalAlignment='Center'/>
          <Border x:Name='AdvClose' Grid.Column='1' Style='{StaticResource HeaderHit}'>
            <TextBlock Text='&#xE8BB;' FontFamily='Segoe Fluent Icons, Segoe MDL2 Assets' FontSize='13' Padding='0,8,0,0' Foreground='#E4EEFF' HorizontalAlignment='Center' VerticalAlignment='Center'/>
          </Border>
        </Grid>
      </Border>

      <ScrollViewer x:Name='AdvScroll' Grid.Row='1' VerticalScrollBarVisibility='Auto' HorizontalScrollBarVisibility='Disabled'>
        <ScrollViewer.Resources>
          <Style TargetType='ScrollBar'>
            <Setter Property='Width' Value='3'/>
            <Setter Property='Background' Value='Transparent'/>
            <Setter Property='Template'>
              <Setter.Value>
                <ControlTemplate TargetType='ScrollBar'>
                  <Grid Background='Transparent' Margin='0,6,0,6'>
                    <Track x:Name='PART_Track' IsDirectionReversed='true'>
                      <Track.DecreaseRepeatButton>
                        <RepeatButton Command='ScrollBar.PageUpCommand' Focusable='False'>
                          <RepeatButton.Template><ControlTemplate TargetType='RepeatButton'><Border Background='Transparent'/></ControlTemplate></RepeatButton.Template>
                        </RepeatButton>
                      </Track.DecreaseRepeatButton>
                      <Track.Thumb>
                        <Thumb x:Name='Thumb' Opacity='0.5'>
                          <Thumb.Template><ControlTemplate TargetType='Thumb'><Border CornerRadius='1.5' Background='#B7C6DC'/></ControlTemplate></Thumb.Template>
                        </Thumb>
                      </Track.Thumb>
                      <Track.IncreaseRepeatButton>
                        <RepeatButton Command='ScrollBar.PageDownCommand' Focusable='False'>
                          <RepeatButton.Template><ControlTemplate TargetType='RepeatButton'><Border Background='Transparent'/></ControlTemplate></RepeatButton.Template>
                        </RepeatButton>
                      </Track.IncreaseRepeatButton>
                    </Track>
                  </Grid>
                  <ControlTemplate.Triggers>
                    <Trigger Property='IsMouseOver' Value='True'>
                      <Setter TargetName='Thumb' Property='Opacity' Value='1'/>
                    </Trigger>
                  </ControlTemplate.Triggers>
                </ControlTemplate>
              </Setter.Value>
            </Setter>
          </Style>
        </ScrollViewer.Resources>
        <StackPanel Margin='20,16,20,4'>

          <Border Style='{StaticResource Card}'>
            <StackPanel>
              <TextBlock Text='采样与稳定' Style='{StaticResource Section}'/>
              <Grid Margin='18,0,18,18'>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width='*'/>
                  <ColumnDefinition Width='18'/>
                  <ColumnDefinition Width='*'/>
                </Grid.ColumnDefinitions>
                <Grid.RowDefinitions>
                  <RowDefinition Height='Auto'/>
                  <RowDefinition Height='14'/>
                  <RowDefinition Height='Auto'/>
                </Grid.RowDefinitions>
                <StackPanel>
                  <TextBlock Text='采样间隔（秒）' Style='{StaticResource Cap}'/>
                  <TextBox x:Name='IntervalBox' Style='{StaticResource In}'/>
                </StackPanel>
                <StackPanel Grid.Column='2'>
                  <TextBlock Text='外接屏控制方式' Style='{StaticResource Cap}'/>
                  <ComboBox x:Name='ChannelBox' Style='{StaticResource Cmb}'/>
                </StackPanel>
                <StackPanel Grid.Row='2'>
                  <TextBlock Text='内置屏死区（%）' Style='{StaticResource Cap}'/>
                  <TextBox x:Name='IntDeadBox' Style='{StaticResource In}'/>
                </StackPanel>
                <StackPanel Grid.Row='2' Grid.Column='2'>
                  <TextBlock Text='外接屏死区（nits）' Style='{StaticResource Cap}'/>
                  <TextBox x:Name='ExtDeadBox' Style='{StaticResource In}'/>
                </StackPanel>
              </Grid>
            </StackPanel>
          </Border>

          <Border Style='{StaticResource Card}'>
            <StackPanel>
              <TextBlock Text='外接屏亮度曲线（nits）' Style='{StaticResource Section}'/>
              <Grid Margin='18,0,18,18'>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width='*'/>
                  <ColumnDefinition Width='12'/>
                  <ColumnDefinition Width='*'/>
                  <ColumnDefinition Width='12'/>
                  <ColumnDefinition Width='*'/>
                </Grid.ColumnDefinitions>
                <StackPanel>
                  <TextBlock Text='暗环境' Style='{StaticResource Cap}'/>
                  <TextBox x:Name='DarkBox' Style='{StaticResource In}'/>
                </StackPanel>
                <StackPanel Grid.Column='2'>
                  <TextBlock Text='中等环境' Style='{StaticResource Cap}'/>
                  <TextBox x:Name='MidBox' Style='{StaticResource In}'/>
                </StackPanel>
                <StackPanel Grid.Column='4'>
                  <TextBlock Text='明亮环境' Style='{StaticResource Cap}'/>
                  <TextBox x:Name='BrightBox' Style='{StaticResource In}'/>
                </StackPanel>
              </Grid>
            </StackPanel>
          </Border>

          <Border Style='{StaticResource Card}'>
            <StackPanel>
              <TextBlock Text='屏幕与夜间' Style='{StaticResource Section}'/>
              <StackPanel Orientation='Horizontal' Margin='18,0,18,14'>
                <CheckBox x:Name='IntCheck' Content='调节内置屏' Style='{StaticResource Chk}' Margin='0,0,28,0'/>
                <CheckBox x:Name='ExtCheck' Content='调节外接屏' Style='{StaticResource Chk}'/>
              </StackPanel>
              <Grid Margin='18,0,18,18'>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width='*'/>
                  <ColumnDefinition Width='12'/>
                  <ColumnDefinition Width='*'/>
                  <ColumnDefinition Width='12'/>
                  <ColumnDefinition Width='*'/>
                </Grid.ColumnDefinitions>
                <StackPanel>
                  <TextBlock Text='夜间开始' Style='{StaticResource Cap}'/>
                  <TextBox x:Name='T1Box' Style='{StaticResource In}'/>
                </StackPanel>
                <StackPanel Grid.Column='2'>
                  <TextBlock Text='夜间结束' Style='{StaticResource Cap}'/>
                  <TextBox x:Name='T2Box' Style='{StaticResource In}'/>
                </StackPanel>
                <StackPanel Grid.Column='4'>
                  <TextBlock Text='夜间亮度上限（%）' Style='{StaticResource Cap}'/>
                  <TextBox x:Name='NightPctBox' Style='{StaticResource In}'/>
                </StackPanel>
              </Grid>
            </StackPanel>
          </Border>

          <Border Style='{StaticResource Card}'>
            <StackPanel>
              <TextBlock Text='摄像头' Style='{StaticResource Section}'/>
              <Grid Margin='18,0,18,18'>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width='*'/>
                  <ColumnDefinition Width='10'/>
                  <ColumnDefinition Width='Auto'/>
                </Grid.ColumnDefinitions>
                <TextBox x:Name='CameraBox' Style='{StaticResource In}'/>
                <Border Grid.Column='2' CornerRadius='8' Background='#EDF3FF' Padding='16,0' Height='34'>
                  <TextBlock x:Name='AdvCamCheck' Text='检查' FontSize='13' Foreground='#3660D6' VerticalAlignment='Center' Cursor='Hand'/>
                </Border>
              </Grid>
            </StackPanel>
          </Border>

          <Border Style='{StaticResource Card}'>
            <StackPanel>
              <TextBlock Text='自动调光快捷键' Style='{StaticResource Section}'/>
              <StackPanel Margin='18,0,18,18'>
                <TextBox x:Name='HotToggleBox' Style='{StaticResource In}' ToolTip='点击输入框后直接按组合键；Esc 清空即禁用'/>
              </StackPanel>
            </StackPanel>
          </Border>

        </StackPanel>
      </ScrollViewer>

      <Border Grid.Row='2' Background='White' CornerRadius='0,0,18,18'>
        <Border.BorderBrush>
          <SolidColorBrush Color='#E7EBF3'/>
        </Border.BorderBrush>
        <Grid Margin='20,0'>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width='Auto'/>
            <ColumnDefinition Width='Auto'/>
            <ColumnDefinition Width='Auto'/>
            <ColumnDefinition Width='*'/>
            <ColumnDefinition Width='Auto'/>
            <ColumnDefinition Width='Auto'/>
          </Grid.ColumnDefinitions>
          <TextBlock x:Name='AdvCheck' Text='完整性校验' FontSize='12' Foreground='#7C879B' VerticalAlignment='Center' Cursor='Hand' Margin='0,0,20,0'/>
          <TextBlock Grid.Column='1' x:Name='AdvLogs' Text='运行日志' FontSize='12' Foreground='#7C879B' VerticalAlignment='Center' Cursor='Hand' Margin='0,0,20,0'/>
          <TextBlock Grid.Column='2' x:Name='AdvFolder' Text='程序目录' FontSize='12' Foreground='#7C879B' VerticalAlignment='Center' Cursor='Hand'/>
          <Button Grid.Column='4' x:Name='AdvCancel' Content='取消' Style='{StaticResource Btn}' Background='#EDF0F6' Foreground='#48566E' Margin='0,0,10,0'/>
          <Button Grid.Column='5' x:Name='AdvOk' Content='保存' Style='{StaticResource Btn}' Background='#3B6EF6' Foreground='White' FontWeight='SemiBold'/>
        </Grid>
      </Border>
    </Grid>
  </Border>
</Grid>";
    }




    static class Program
    {
        [STAThread]
        static void Main(string[] args)
        {
            Paths.Root = AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\');
            ApplicationStartup.ExePath = System.Diagnostics.Process.GetCurrentProcess().MainModule.FileName;


            bool created = false;
            System.Threading.Mutex mutex = new System.Threading.Mutex(true, "Local\\ScreenAutoBrightnessApp", out created);
            if (!created)
            {
                try { File.WriteAllText(Paths.ShowFlag, DateTime.Now.ToString("s"), new UTF8Encoding(true)); } catch { }
                return;
            }

            Sys.Log("启动 v" + AppInfo.Version + " @ " + Paths.Root + " args=" + string.Join("|", args));

            var app = new Application();
            app.ShutdownMode = ShutdownMode.OnExplicitShutdown;
            app.DispatcherUnhandledException += delegate (object s, DispatcherUnhandledExceptionEventArgs e)
            {
                Sys.Log("异常：" + e.Exception);
                e.Handled = true;
            };

            MainWindow win = new MainWindow();
            Tray tray = new Tray(win);
            win.AttachTray(tray);


            bool show = false, adv = false;
            foreach (string a in args)
            {
                if (a == "--settings" || a == "-s") show = true;
                if (a == "--advanced") { show = true; adv = true; }
            }
            if (show) win.Show();
            if (adv) win.Dispatcher.BeginInvoke(new Action(delegate { win.OpenAdvanced(); }), DispatcherPriority.ApplicationIdle);

            app.Run();
        }
    }
}