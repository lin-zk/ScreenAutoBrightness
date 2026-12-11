# DdcCi.psm1 — DDC/CI 显示器亮度通道（外接屏的第二条候选路径）
#
# 为什么要有这个模块（上一轮结论的直接后果）：
#   逐条核对官方头文件后可以确定：**公开 NVAPI 没有 HDR 亮度滑块的写入入口**。
#     - NvAPI_Disp_GetColorimetry（nvapi.h:8511）只读；接口表里不存在对应的 SetColorimetry
#     - hdrBrightnessLuminanceScalingFactor（nvapi.h:8477，注释原话 "HDR brightness luminance
#       scaling factor applied by GPU on output pixels"）就是控制面板滑块的物理量，但只有 GET
#     - NvAPI_Disp_HdrColorControl 的 NV_HDR_COLOR_DATA 只有 V1/V2（nvapi.h:8162-8225），
#       可写的亮度相关字段仅 ST2086 mastering 峰值（那是"送往显示器的声明"，不是输出幅度）
#     - NvAPI_Disp_ColorControl 的 NV_COLOR_DATA_V5（nvapi.h:7903-7917）只有
#       colorFormat/colorimetry/dynamicRange/bpc/selectionPolicy/depth，没有任何亮度量
#     - DRS 全量自枚举 123 条（实测）里没有任何 HDR/亮度/亮度声明项
#   所以控制面板必然走了未公开入口。与其赌私有 ID，不如先试**与 GPU 厂商无关的标准通道**：
#   DDC/CI 直接操作显示器固件自身的背光，与 PC 送的是 HDR 还是 SDR 信号无关。
#
# ⚠ 早前 NvApi.psm1 第 4 行写着"DDC/CI 实测 GetMonitorBrightness 失败"，
#   但**没记录是在哪种进程里测的**。受限沙箱会把这类调用一并拦住（同一类错误本轮刚修过：
#   沙箱限制被当成硬件故障）。该结论在普通用户进程里重测之前不可信，故本模块照建。
#   另外那条实测很可能只是**内置屏（eDP）**的结果：笔记本内置面板通常不提供 DDC/CI，
#   而外接屏走 DP/HDMI 的 DDC 通道，两者能不能用是完全独立的两件事。
#
# 权威依据（全部来自Windows SDK 10.0.26100.0，不是凭记忆）：
#   physicalmonitorenumerationapi.h:37-41   PHYSICAL_MONITOR（处于 #pragma pack(push,1) 内！）
#   physicalmonitorenumerationapi.h:46-75   GetNumberOfPhysicalMonitorsFromHMONITOR /
#                                           GetPhysicalMonitorsFromHMONITOR / DestroyPhysicalMonitors
#   highlevelmonitorconfigurationapi.h:24-34  MC_CAPS_* 位；MC_CAPS_BRIGHTNESS = 0x00000002
#   highlevelmonitorconfigurationapi.h:112   GetMonitorCapabilities(h, OUT caps, OUT colorTemps)
#   highlevelmonitorconfigurationapi.h:132-138 GetMonitorBrightness(h, OUT min, OUT current, OUT max)
#                                            ↑ 顺序是 (最小, 当前, 最大)，**当前值在第三位**，极易写错
#   highlevelmonitorconfigurationapi.h:164   SetMonitorBrightness(h, DWORD newValue)
#   highlevelmonitorconfigurationapi.h:127   GetMonitorTechnologyType
#   lowlevelmonitorconfigurationapi.h:35-44  GetVCPFeatureAndVCPFeatureReply / SetVCPFeature
#   lowlevelmonitorconfigurationapi.h:48-55  GetCapabilitiesStringLength /
#                                            CapabilitiesRequestAndCapabilitiesReply（回 ASCII 能力串）
#   winerror.h                               5=ACCESS_DENIED 6=INVALID_HANDLE 31=GEN_FAILURE
#                                            50=NOT_SUPPORTED 120=CALL_NOT_IMPLEMENTED
#   VCP 码 0x10=Brightness 来自 MCC 标准（CEA-866-D / VESA "Monitor Control Command Set"），
#   **SDK 头文件里没有这个常量**（已确认：SDK 内无 MC_VCP_CODE_ 定义），故在此单独注明出处。
#
# 错误码分类是本模块的重点（吸取摄像头 ABSENT 假结论的教训）：
#   显示器固件不提供  与  当前进程被拦  与  该屏根本没有 DDC 通路，三者处置完全不同：
#     caps 位没置     → 真的不能用 DDC/CI 调亮度（换 NVAPI 或显示器 OSD）
#     ACCESS_DENIED   → 环境限制，去普通进程重跑，**不许**报"显示器不支持"
#     INVALID_HANDLE  → 这块屏没有物理监视器句柄（内置 eDP / 远程会话 / 某些扩展坞）
#     GEN_FAILURE     → DDC 事务失败（线材/hub/显示器未响应），可重试
#
# State 取值：OK / UNSUPPORTED / DENIED / NO_DDC_PATH / TRANSPORT_FAIL / PROTOCOL_FAIL / NO_MONITOR / ERROR / UNVERIFIED
#   PROTOCOL_FAIL 是本轮外接屏实测新增的一层（示例外接屏 五层全败在 0xC0262589）：
#   总线有应答但回复不合 MCC 规范。它和 UNSUPPORTED 的差别是**用户还能做点什么**：
#   前者先去显示器 OSD 找 DDC/CI 开关（不少型号默认关）、换线、绕开扩展坞；
#   后者是固件真的没实现亮度 VCP，只能换 NvAPI 或手动调。混为一谈就会让人放弃一条其实能通的通道。

$script:DllOk = $null
$script:DllErr = ''   # 桥接层编译失败时的原始诊断；不保存的话，整条通道消失却无从追查

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class DdcCiBridge {

    // ---- 常量：逐个标注出处，严禁凭记忆 ----
    public const uint MC_CAPS_MONITOR_TECHNOLOGY_TYPE = 0x00000001;  // highlevelmonitorconfigurationapi.h:25
    public const uint MC_CAPS_BRIGHTNESS              = 0x00000002;  // 同上 :26 —— 能不能调亮度的唯一判据
    public const uint MC_CAPS_CONTRAST                = 0x00000004;  // 同上 :27

    public const byte VCP_BRIGHTNESS = 0x10;   // MCC/CEA-866-D 标准；SDK 头文件里没有此常量，出处已在上层注释标明
    public const byte VCP_INPUT_SOURCE = 0x60; // 同上，用于顺带确认 DDC 写通道是否可用（只读不写）

    public const int ERROR_ACCESS_DENIED        = 5;    // winerror.h
    public const int ERROR_INVALID_HANDLE       = 6;    // winerror.h
    public const int ERROR_GEN_FAILURE          = 31;   // winerror.h
    public const int ERROR_NOT_SUPPORTED        = 50;   // winerror.h
    public const int ERROR_CALL_NOT_IMPLEMENTED = 120;  // winerror.h

    // ---- DDC/CI 的物理传输层错误（winerror.h，逐条抄行号）----
    // dp aux / I2C 是 DDC 的实际载体，所以这几个码直接说明“总线层面发生了什么”。
    public const int ERROR_GRAPHICS_I2C_NOT_SUPPORTED          = unchecked((int)0xC0262580);  // winerror.h:45134 附近
    public const int ERROR_GRAPHICS_I2C_DEVICE_DOES_NOT_EXIST  = unchecked((int)0xC0262581);  // 同上
    public const int ERROR_GRAPHICS_I2C_ERROR_TRANSMITTING_DATA = unchecked((int)0xC0262582); // winerror.h:45140（内置屏实测命中这个）
    public const int ERROR_GRAPHICS_I2C_ERROR_RECEIVING_DATA    = unchecked((int)0xC0262583);  // 同上家族

    // ---- DDCCI / MCA 协议层错误（winerror.h，行号逐条抄，两份 SDK 一致）----
    // 与上面 I2C 家族的分工完全不同：I2C 码说明“总线没送到/没收回”，
    // 这几个码说明“**收到了合法长度的回复，但内容不合 MCC 规范**”。
    // 实测外接屏 示例外接屏 实测命中 0xC0262589（INVALID_MESSAGE_COMMAND），
    // 且 caps / brightness / technology / VCP0x10 / 能力串**五层全败在同一个码** ——
    // 这就排除了“单个 VCP 码不支持”，指向整块屏的 DDC/CI 应答不合规范或未开启。
    public const int ERROR_GRAPHICS_DDCCI_VCP_NOT_SUPPORTED      = unchecked((int)0xC0262584);  // winerror.h:45158
    public const int ERROR_GRAPHICS_DDCCI_INVALID_DATA           = unchecked((int)0xC0262585);  // :45167
    public const int ERROR_GRAPHICS_DDCCI_MONITOR_RETURNED_INVALID_TIMING_STATUS_BYTE = unchecked((int)0xC0262586); // :45176
    public const int ERROR_GRAPHICS_MCA_INVALID_CAPABILITIES_STRING = unchecked((int)0xC0262587); // :45185
    public const int ERROR_GRAPHICS_MCA_INTERNAL_ERROR           = unchecked((int)0xC0262588);  // :45194
    public const int ERROR_GRAPHICS_DDCCI_INVALID_MESSAGE_COMMAND = unchecked((int)0xC0262589);  // :45203 ← 实测外接屏实测命中
    public const int ERROR_GRAPHICS_DDCCI_INVALID_MESSAGE_LENGTH  = unchecked((int)0xC026258A);  // :45212
    public const int ERROR_GRAPHICS_DDCCI_INVALID_MESSAGE_CHECKSUM = unchecked((int)0xC026258B); // :45221
    public const int ERROR_GRAPHICS_INVALID_PHYSICAL_MONITOR_HANDLE = unchecked((int)0xC026258C); // :45230
    public const int ERROR_GRAPHICS_MONITOR_NO_LONGER_EXISTS      = unchecked((int)0xC026258D);  // :45239
    public const int ERROR_GRAPHICS_MCA_INVALID_VCP_VERSION       = unchecked((int)0xC02625D9);  // :45257
    public const int ERROR_GRAPHICS_MCA_MONITOR_VIOLATES_MCCS_SPECIFICATION = unchecked((int)0xC02625DA); // :45266
    public const int ERROR_GRAPHICS_MCA_MCCS_VERSION_MISMATCH     = unchecked((int)0xC02625DB);  // :45275
    public const int ERROR_GRAPHICS_MCA_UNSUPPORTED_MCCS_VERSION  = unchecked((int)0xC02625DC);  // :45284
    public const int ERROR_GRAPHICS_MCA_INVALID_TECHNOLOGY_TYPE_RETURNED = unchecked((int)0xC02625DE); // :45293
    public const int ERROR_GRAPHICS_MCA_UNSUPPORTED_COLOR_TEMPERATURE = unchecked((int)0xC02625DF); // :45302

    // 错误码 → 人话。必须给名字和十六进制：Marshal.GetLastWin32Error() 返回的是**带符号 int**，
    // 直接打印会得到 -1071241854 这种没人看得懂的数，而 [uint32] 强转负数还会抛
    // “值对于 UInt32 太大或太小”（本轮实测），所以一律走 unchecked + X8 格式化。
    public static string ErrName(int rc) {
        switch (rc) {
            case 0:                              return "无错误";
            case ERROR_ACCESS_DENIED:            return "ERROR_ACCESS_DENIED(5)";
            case ERROR_INVALID_HANDLE:           return "ERROR_INVALID_HANDLE(6)";
            case ERROR_GEN_FAILURE:              return "ERROR_GEN_FAILURE(31)";
            case ERROR_NOT_SUPPORTED:            return "ERROR_NOT_SUPPORTED(50)";
            case ERROR_CALL_NOT_IMPLEMENTED:     return "ERROR_CALL_NOT_IMPLEMENTED(120)";
            case ERROR_GRAPHICS_I2C_NOT_SUPPORTED:           return "ERROR_GRAPHICS_I2C_NOT_SUPPORTED(0xC0262580)";
            case ERROR_GRAPHICS_I2C_DEVICE_DOES_NOT_EXIST:   return "ERROR_GRAPHICS_I2C_DEVICE_DOES_NOT_EXIST(0xC0262581)";
            case ERROR_GRAPHICS_I2C_ERROR_TRANSMITTING_DATA: return "ERROR_GRAPHICS_I2C_ERROR_TRANSMITTING_DATA(0xC0262582)";
            case ERROR_GRAPHICS_I2C_ERROR_RECEIVING_DATA:    return "ERROR_GRAPHICS_I2C_ERROR_RECEIVING_DATA(0xC0262583)";
            case ERROR_GRAPHICS_DDCCI_VCP_NOT_SUPPORTED:      return "ERROR_GRAPHICS_DDCCI_VCP_NOT_SUPPORTED(0xC0262584)";
            case ERROR_GRAPHICS_DDCCI_INVALID_DATA:           return "ERROR_GRAPHICS_DDCCI_INVALID_DATA(0xC0262585)";
            case ERROR_GRAPHICS_DDCCI_MONITOR_RETURNED_INVALID_TIMING_STATUS_BYTE: return "ERROR_GRAPHICS_DDCCI_MONITOR_RETURNED_INVALID_TIMING_STATUS_BYTE(0xC0262586)";
            case ERROR_GRAPHICS_MCA_INVALID_CAPABILITIES_STRING: return "ERROR_GRAPHICS_MCA_INVALID_CAPABILITIES_STRING(0xC0262587)";
            case ERROR_GRAPHICS_MCA_INTERNAL_ERROR:           return "ERROR_GRAPHICS_MCA_INTERNAL_ERROR(0xC0262588)";
            case ERROR_GRAPHICS_DDCCI_INVALID_MESSAGE_COMMAND: return "ERROR_GRAPHICS_DDCCI_INVALID_MESSAGE_COMMAND(0xC0262589)";
            case ERROR_GRAPHICS_DDCCI_INVALID_MESSAGE_LENGTH:  return "ERROR_GRAPHICS_DDCCI_INVALID_MESSAGE_LENGTH(0xC026258A)";
            case ERROR_GRAPHICS_DDCCI_INVALID_MESSAGE_CHECKSUM: return "ERROR_GRAPHICS_DDCCI_INVALID_MESSAGE_CHECKSUM(0xC026258B)";
            case ERROR_GRAPHICS_INVALID_PHYSICAL_MONITOR_HANDLE: return "ERROR_GRAPHICS_INVALID_PHYSICAL_MONITOR_HANDLE(0xC026258C)";
            case ERROR_GRAPHICS_MONITOR_NO_LONGER_EXISTS:      return "ERROR_GRAPHICS_MONITOR_NO_LONGER_EXISTS(0xC026258D)";
            case ERROR_GRAPHICS_MCA_INVALID_VCP_VERSION:       return "ERROR_GRAPHICS_MCA_INVALID_VCP_VERSION(0xC02625D9)";
            case ERROR_GRAPHICS_MCA_MONITOR_VIOLATES_MCCS_SPECIFICATION: return "ERROR_GRAPHICS_MCA_MONITOR_VIOLATES_MCCS_SPECIFICATION(0xC02625DA)";
            case ERROR_GRAPHICS_MCA_MCCS_VERSION_MISMATCH:     return "ERROR_GRAPHICS_MCA_MCCS_VERSION_MISMATCH(0xC02625DB)";
            case ERROR_GRAPHICS_MCA_UNSUPPORTED_MCCS_VERSION:  return "ERROR_GRAPHICS_MCA_UNSUPPORTED_MCCS_VERSION(0xC02625DC)";
            case ERROR_GRAPHICS_MCA_INVALID_TECHNOLOGY_TYPE_RETURNED: return "ERROR_GRAPHICS_MCA_INVALID_TECHNOLOGY_TYPE_RETURNED(0xC02625DE)";
            case ERROR_GRAPHICS_MCA_UNSUPPORTED_COLOR_TEMPERATURE: return "ERROR_GRAPHICS_MCA_UNSUPPORTED_COLOR_TEMPERATURE(0xC02625DF)";
            default:                             return "0x" + ((uint)rc).ToString("X8");
        }
    }

    // 协议层失败的码族：总线有应答，只是回复内容不合 MCC 规范。
    // 分类器要靠它把“固件不合规/DDC-CI 未开启”和“物理上不通”分开——
    // 两者的补救动作完全不同（前者去显示器 OSD 里开 DDC/CI 或换线，后者多半是面板压根没做）。
    public static bool IsProtocolError(int rc) {
        return rc == ERROR_GRAPHICS_DDCCI_VCP_NOT_SUPPORTED
            || rc == ERROR_GRAPHICS_DDCCI_INVALID_DATA
            || rc == ERROR_GRAPHICS_DDCCI_MONITOR_RETURNED_INVALID_TIMING_STATUS_BYTE
            || rc == ERROR_GRAPHICS_MCA_INVALID_CAPABILITIES_STRING
            || rc == ERROR_GRAPHICS_MCA_INTERNAL_ERROR
            || rc == ERROR_GRAPHICS_DDCCI_INVALID_MESSAGE_COMMAND
            || rc == ERROR_GRAPHICS_DDCCI_INVALID_MESSAGE_LENGTH
            || rc == ERROR_GRAPHICS_DDCCI_INVALID_MESSAGE_CHECKSUM
            || rc == ERROR_GRAPHICS_MCA_INVALID_VCP_VERSION
            || rc == ERROR_GRAPHICS_MCA_MONITOR_VIOLATES_MCCS_SPECIFICATION
            || rc == ERROR_GRAPHICS_MCA_MCCS_VERSION_MISMATCH
            || rc == ERROR_GRAPHICS_MCA_UNSUPPORTED_MCCS_VERSION
            || rc == ERROR_GRAPHICS_MCA_INVALID_TECHNOLOGY_TYPE_RETURNED
            || rc == ERROR_GRAPHICS_MCA_UNSUPPORTED_COLOR_TEMPERATURE;
    }

    // ---- 结构体：字段顺序与打包完全照抄 SDK ----

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int left, top, right, bottom; }

    // MONITORINFOEXW（winuser.h）：cbSize + 两个 RECT + flags + szDevice[32]
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct MONITORINFOEX {
        public uint cbSize;
        public RECT rcMonitor;
        public RECT rcWork;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string szDevice;
    }

    // PHYSICAL_MONITOR：SDK 里处于 #pragma pack(push,1) 内
    // （physicalmonitorenumerationapi.h:18 打开、:77 关闭），所以必须显式 Pack=1。
    // x64 下 Pack=1 时 8 + 128*2 = 264；若漏掉 Pack=1，自然对齐同样是 264，
    // 但**不能靠巧合**：一旦字段变动就会静默错位，故照抄头文件的打包声明。
    [StructLayout(LayoutKind.Sequential, Pack = 1, CharSet = CharSet.Unicode)]
    public struct PHYSICAL_MONITOR {
        public IntPtr hPhysicalMonitor;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string szPhysicalMonitorDescription;
    }

    public delegate bool MONITORENUMPROC(IntPtr hMonitor, IntPtr hdcMonitor, ref RECT lprcMonitor, IntPtr dwData);

    [DllImport("user32.dll")]
    static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr lprcClip, MONITORENUMPROC lpfnEnum, IntPtr dwData);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFOEX lpmi);

    [DllImport("dxva2.dll", SetLastError = true)]
    static extern bool GetNumberOfPhysicalMonitorsFromHMONITOR(IntPtr hMonitor, out uint pdwNumberOfPhysicalMonitors);

    [DllImport("dxva2.dll", SetLastError = true)]
    static extern bool GetPhysicalMonitorsFromHMONITOR(IntPtr hMonitor, uint dwPhysicalMonitorArraySize,
                                                        [Out] PHYSICAL_MONITOR[] pPhysicalMonitorArray);

    [DllImport("dxva2.dll", SetLastError = true)]
    static extern bool DestroyPhysicalMonitors(uint dwPhysicalMonitorArraySize, PHYSICAL_MONITOR[] pPhysicalMonitorArray);

    [DllImport("dxva2.dll", SetLastError = true)]
    static extern bool GetMonitorCapabilities(IntPtr hMonitor, out uint pdwMonitorCapabilities, out uint pdwSupportedColorTemperatures);

    [DllImport("dxva2.dll", SetLastError = true)]
    static extern bool GetMonitorBrightness(IntPtr hMonitor, out uint pdwMinimumBrightness,
                                            out uint pdwCurrentBrightness, out uint pdwMaximumBrightness);

    [DllImport("dxva2.dll", SetLastError = true)]
    static extern bool SetMonitorBrightness(IntPtr hMonitor, uint dwNewBrightness);

    [DllImport("dxva2.dll", SetLastError = true)]
    static extern bool GetMonitorTechnologyType(IntPtr hMonitor, out uint pdtyDisplayTechnologyType);

    [DllImport("dxva2.dll", SetLastError = true)]
    static extern bool GetVCPFeatureAndVCPFeatureReply(IntPtr hMonitor, byte bVCPCode,
                                                      out uint pvct, out uint pdwCurrentValue, out uint pdwMaximumValue);

    [DllImport("dxva2.dll", SetLastError = true)]
    static extern bool SetVCPFeature(IntPtr hMonitor, byte bVCPCode, uint dwNewValue);

    [DllImport("dxva2.dll", SetLastError = true)]
    static extern bool GetCapabilitiesStringLength(IntPtr hMonitor, out uint pdwCapabilitiesStringLengthInCharacters);

    [DllImport("dxva2.dll", CharSet = CharSet.Ansi, SetLastError = true)]
    static extern bool CapabilitiesRequestAndCapabilitiesReply(IntPtr hMonitor,
                                                              System.Text.StringBuilder pszASCIICapabilitiesString,
                                                              uint dwCapabilitiesStringLengthInCharacters);

    public class MonInfo {
        public string GdiPath = "";
        public string Description = "";
        public bool EnumOk = false;      // 能否拿到物理监视器句柄
        public int EnumErr = 0;
        public uint PhysCount = 0;
        public bool CapsOk = false;
        public uint Caps = 0;
        public uint ColorTemps = 0;
        public int CapsErr = 0;
        public bool BrightOk = false;
        public uint Min = 0, Current = 0, Max = 0;
        public int BrightErr = 0;
        public bool TechOk = false;
        public uint Tech = 0;
        public int TechErr = 0;
        public bool VcpOk = false;
        public uint VcpType = 0, VcpCurrent = 0, VcpMax = 0;
        public int VcpErr = 0;
        public bool CapsStrOk = false;
        public string CapsStr = "";
        public int CapsStrErr = 0;
        public bool HasBrightnessCap { get { return (Caps & MC_CAPS_BRIGHTNESS) != 0; } }
    }

    // 只读探测全部显示器。wantCapsString 会额外发一次 DDC 事务（较慢，且部分固件不回），按需开启。
    public static List<MonInfo> ProbeAll(bool wantCapsString) {
        var list = new List<MonInfo>();
        MONITORENUMPROC proc = delegate (IntPtr hMon, IntPtr hdc, ref RECT rc, IntPtr data) {
            var mi = new MonInfo();
            try {
                var info = new MONITORINFOEX();
                info.cbSize = (uint)Marshal.SizeOf(typeof(MONITORINFOEX));
                if (GetMonitorInfo(hMon, ref info)) mi.GdiPath = info.szDevice;

                uint n;
                if (!GetNumberOfPhysicalMonitorsFromHMONITOR(hMon, out n)) {
                    mi.EnumErr = Marshal.GetLastWin32Error();
                    list.Add(mi); return true;
                }
                mi.PhysCount = n;
                if (n == 0) { mi.EnumOk = false; mi.EnumErr = 0; list.Add(mi); return true; }

                var arr = new PHYSICAL_MONITOR[n];
                if (!GetPhysicalMonitorsFromHMONITOR(hMon, n, arr)) {
                    mi.EnumErr = Marshal.GetLastWin32Error();
                    list.Add(mi); return true;
                }
                mi.EnumOk = true;
                try {
                    if (arr.Length > 0) {
                        mi.Description = arr[0].szPhysicalMonitorDescription ?? "";
                        IntPtr h = arr[0].hPhysicalMonitor;

                        uint caps, temps;
                        mi.CapsOk = GetMonitorCapabilities(h, out caps, out temps);
                        if (mi.CapsOk) { mi.Caps = caps; mi.ColorTemps = temps; }
                        else mi.CapsErr = Marshal.GetLastWin32Error();

                        uint mn, cur, mx;
                        // 出参顺序严格按 highlevelmonitorconfigurationapi.h:132-138：min, current, max
                        mi.BrightOk = GetMonitorBrightness(h, out mn, out cur, out mx);
                        if (mi.BrightOk) { mi.Min = mn; mi.Current = cur; mi.Max = mx; }
                        else mi.BrightErr = Marshal.GetLastWin32Error();

                        uint tech;
                        mi.TechOk = GetMonitorTechnologyType(h, out tech);
                        if (mi.TechOk) mi.Tech = tech; else mi.TechErr = Marshal.GetLastWin32Error();

                        uint vt, vc, vm;
                        mi.VcpOk = GetVCPFeatureAndVCPFeatureReply(h, VCP_BRIGHTNESS, out vt, out vc, out vm);
                        if (mi.VcpOk) { mi.VcpType = vt; mi.VcpCurrent = vc; mi.VcpMax = vm; }
                        else mi.VcpErr = Marshal.GetLastWin32Error();

                        if (wantCapsString) {
                            uint len;
                            if (GetCapabilitiesStringLength(h, out len) && len > 1) {
                                var sb = new System.Text.StringBuilder((int)len + 1);
                                if (CapabilitiesRequestAndCapabilitiesReply(h, sb, len)) { mi.CapsStrOk = true; mi.CapsStr = sb.ToString(); }
                                else mi.CapsStrErr = Marshal.GetLastWin32Error();
                            } else mi.CapsStrErr = Marshal.GetLastWin32Error();
                        }
                    }
                } finally {
                    // 句柄必须释放：每次探测泄漏 n 个内核句柄，长跑几小时就会耗尽
                    DestroyPhysicalMonitors(n, arr);
                }
            } catch (Exception e) { mi.EnumErr = -1; mi.Description = "EX:" + e.Message; }
            list.Add(mi);
            return true;
        };
        try { EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, proc, IntPtr.Zero); }
        catch (Exception) { }
        return list;
    }

    // 写入亮度：先用 caps 位自检，不提供就绝不盲写（写坏固件设置比不写更糟）。
    // 写完立即回读，把 before/after 一起交回，调用方得以自证"真的改变了"。
    public static Dictionary<string, object> SetBrightness(string gdiPath, uint value) {
        var r = new Dictionary<string, object>();
        // 键一次性全就位：早期失败路径（NO_DDC_PATH / CAPS_FAIL / READ_FAIL）不会写 Min/Max，
        // 不在这里初始化，调用方取 $r['Min'] 得到 null，[uint32] 转换就会抛异常。
        r["Ok"] = false; r["Written"] = false;
        r["Before"] = 0u; r["After"] = 0u; r["Min"] = 0u; r["Max"] = 0u; r["Clamped"] = 0u;
        r["Err"] = 0; r["Why"] = ""; r["Matched"] = false;
        MONITORENUMPROC proc = delegate (IntPtr hMon, IntPtr hdc, ref RECT rc, IntPtr data) {
            var info = new MONITORINFOEX();
            info.cbSize = (uint)Marshal.SizeOf(typeof(MONITORINFOEX));
            if (!GetMonitorInfo(hMon, ref info)) return true;
            if (!string.Equals((info.szDevice ?? "").Trim(), (gdiPath ?? "").Trim(), StringComparison.OrdinalIgnoreCase)) return true;
            r["Matched"] = true;   // 区分“没找到这块屏”与“找到了但这条通路不通”，否则失败原因会被误报
            uint n;
            if (!GetNumberOfPhysicalMonitorsFromHMONITOR(hMon, out n) || n == 0) {
                r["Why"] = "NO_DDC_PATH"; r["Err"] = Marshal.GetLastWin32Error(); return true;
            }
            var arr = new PHYSICAL_MONITOR[n];
            if (!GetPhysicalMonitorsFromHMONITOR(hMon, n, arr)) {
                r["Why"] = "NO_DDC_PATH"; r["Err"] = Marshal.GetLastWin32Error(); return true;
            }
            try {
                IntPtr h = arr[0].hPhysicalMonitor;
                // 能力位只是判据之一，不能一票否决。不少廉价 HDMI 屏对 GetMonitorCapabilities
                // 直接失败（或返回 caps=0，能力串也读不出来），但 VCP 0x10 读写完全正常；
                // 以 caps 为准会把这类屏整条 DDC 通道判死，用户看到的就是"这块屏不支持 DDC"。
                // 改为：caps 不成时用"亮度能否读到"决定能不能写，写入仍由回读一致验收，
                // 写不进去必然报 READBACK_MISMATCH，不存在把失败当成功的盲写。
                uint caps, temps;
                bool capsOk = GetMonitorCapabilities(h, out caps, out temps);
                r["CapsResolved"] = capsOk ? ((caps & MC_CAPS_BRIGHTNESS) != 0 ? "CAPS_OK" : "CAPS_NO_BRIGHTNESS_BIT") : "CAPS_FAIL_BUT_VCP_READ";
                uint mn, cur, mx;
                if (!GetMonitorBrightness(h, out mn, out cur, out mx)) {
                    r["Why"] = capsOk ? ((caps & MC_CAPS_BRIGHTNESS) == 0 ? "UNSUPPORTED" : "READ_FAIL") : "CAPS_FAIL";
                    r["Err"] = capsOk ? Marshal.GetLastWin32Error() : ERROR_NOT_SUPPORTED;
                    return true;
                }
                r["Before"] = cur; r["Min"] = mn; r["Max"] = mx;
                uint clamped = value;
                if (clamped < mn) clamped = mn;
                if (clamped > mx) clamped = mx;                  // 夹到显示器自报的范围
                r["Clamped"] = clamped;
                bool ok = SetMonitorBrightness(h, clamped);
                r["Written"] = ok;
                if (!ok) { r["Err"] = Marshal.GetLastWin32Error(); r["Why"] = "WRITE_FAIL"; return true; }
                // ⚠ 不能写完就立刻回读比较：VCP 指令走 DDC 线，不少固件会**先应答后生效**，
                //    还有的带亮度渐变（背光爬坡），几十毫秒内读回来的仍是旧值。
                //    早前的写法在这里会把一次成功的写入误判成 READBACK_MISMATCH，
                //    进而让主循环以为 DDC 通道不可用而白白退回 NvAPI —— 一个假阴性造成的
                //    不是报错，而是整条通道被弃用。所以这里轮询等待，最多约 800ms。
                // 必须给初值：C# 的确定性赋值分析不认为 for 循环体一定会执行，
                // 而 out 参数是唯一赋值来源。早前这两行在 if 块内（块内即已赋值），
                // 移到循环后不给初值就是 CS0165 "use of unassigned local variable"，
                // 表现是整个桥接层 Add-Type 编译失败 → DDC/CI 通道直接消失。
                uint mn2 = 0, cur2 = 0, mx2 = 0;
                int attempt = 0; bool settled = false;
                for (attempt = 0; attempt < 16; attempt++) {
                    if (!GetMonitorBrightness(h, out mn2, out cur2, out mx2)) {
                        r["Why"] = "READBACK_FAIL"; r["Err"] = Marshal.GetLastWin32Error();
                        r["Attempts"] = attempt + 1; return true;
                    }
                    if (cur2 == clamped) { settled = true; break; }
                    System.Threading.Thread.Sleep(50);
                }
                r["After"] = cur2;
                r["Attempts"] = attempt + 1;
                // 比较基准是"夹值后的实际写入量"，不是用户传入的原值：
                // 固件会自行收窄范围，拿原值比较会把一次成功的写入误判成失败。
                r["Ok"] = settled;
                if (!settled) r["Why"] = "READBACK_MISMATCH";
            } finally { DestroyPhysicalMonitors(n, arr); }
            return true;
        };
        EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, proc, IntPtr.Zero);
        // 只有“回调从未命中这块 GDI 路径”才报 NO_SUCH_MONITOR。
        // 早前写成「Why 为空且 !Ok 就报 NO_SUCH_MONITOR」，会把 READBACK_MISMATCH 这类
        // 已经定位到屏的失败一并覆盖掉，让人去查一个根本不存在的“找不到屏幕”问题。
        if (!(bool)r["Matched"]) r["Why"] = "NO_SUCH_MONITOR";
        return r;
    }
}
'@ -ErrorAction SilentlyContinue -ErrorVariable script:TxtErr

# 编译失败必须留下诊断。早前这里是 SilentlyContinue 且不保存错误，
# 结果 C# 报 CS0165 时表现仅为"DDC/CI 通道不可用"，真实原因（哪个变量未赋值）完全看不见，
# 只能靠推断 —— 一个模块级的静默失败比功能缺失更难查，因为它让整条通道凭空消失。
if ($?) { $script:DllOk = $true; $script:DllErr = '' }
else {
  $script:DllOk = $false
  $msgs = @($TxtErr | ForEach-Object { "$($_.Exception.Message)" }) -join ' | '
  if (-not $msgs) { $msgs = 'Add-Type 返回失败，但没有错误记录' }
  $script:DllErr = $msgs
  # Write-Log 来自 Util；模块不该依赖导入顺序，单独导入时这里没有该命令，
  # 若无守卫就会在导入期再抛一个错，把真正的编译诊断盖掉。
  if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log "DdcCiBridge 编译失败：$msgs" -Level error }
}

# 把"失败"归到正确的类别 —— 这是本模块存在的意义，否则又会重演"环境限制伪装成硬件故障"
function Get-DdcCiErrorName {
  param([int]$Code)
  # 统一出口：任何地方要显示 dxva2 的错误码都必须走这里。
  # GetLastWin32Error 返回**带符号 int**，直接打印会得到 -1071241854 这种没人看得懂的数；
  # 而 [uint32] 强转负数会抛“值对于 UInt32 太大或太小”（本轮实测踩过）。
  if (-not $script:DllOk) { return "0x{0:X8}（桥接层未编译，无法取名）" -f ($Code -band 0xFFFFFFFF) }
  return [DdcCiBridge]::ErrName($Code)
}

function Get-DdcCiClassification {
  param($M)
  <# 返回 @{ State=...; Reason=... }

     分类原则（本轮内置屏实测的直接产物）：
       dxva2 的失败分三层，处置完全不同，绝不能一律当"显示器不支持"：
         句柄层   —— 枚举不到物理监视器：这条输出通路压根没有 DDC 从设备
         总线层   —— I2C/AUX 事务失败（0xC026258x）：有句柄但通信不通
         权限层   —— ACCESS_DENIED(5)：**当前进程**被拦，换普通进程就好
       实测：内置『内置面板』面板枚举成功（拿到真实描述），
       但 GetMonitorCapabilities 返回 0xC0262582 = I2C_ERROR_TRANSMITTING_DATA。
       笔记本内置 eDP 面板通常只有 EDID、不提供 DDC/CI 从设备，所以这是真限制；
       但它**不等于**外接屏也不行 —— 外接显示器走 DP/HDMI 的 DDC 通道，多数支持 VCP 0x10。
       两件事必须分开报告，不能拿内置屏的结果去推断外接屏。 #>
  $name = { param($v) [DdcCiBridge]::ErrName([int]$v) }

  if (-not $M.EnumOk) {
    $e = [int]$M.EnumErr
    $n = & $name $e
    switch ($e) {
      5   { return @{ State='DENIED';         Reason="$n：当前进程无权访问物理监视器 —— 环境限制，不是显示器不支持，请在普通进程里重跑" } }
      6   { return @{ State='NO_DDC_PATH';    Reason="$n：该屏没有物理监视器句柄（内置 eDP / 远程会话 / 某些扩展坞常见）" } }
      50  { return @{ State='NO_DDC_PATH';    Reason="$n：这条输出通路不提供 DDC 通道" } }
      120 { return @{ State='NO_DDC_PATH';    Reason="$n：显示驱动未实现 dxva2 监视器配置" } }
      31  { return @{ State='TRANSPORT_FAIL'; Reason="$n：DDC 事务失败（线材/Hub/显示器未响应），可重试" } }
      0   { return @{ State='NO_DDC_PATH';    Reason='该 HMONITOR 下物理监视器数为 0' } }
      default { return @{ State='ERROR';      Reason="枚举物理监视器失败：$n" } }
    }
  }
  # ── 先汇总五层独立证据 ────────────────────────────────────────
  # ProbeAll 对每块屏独立调用 5 件事：能力位 / 亮度 / 技术类型 / VCP0x10 直读 / ASCII 能力串。
  # 早前分类器在 caps 失败时就 return，把后四层的实测结果整叠丢掉 ——
  # 而实测外接屏 示例外接屏 恰恰要靠这四层：五层全败在同一个码，
  # 才能区分“单个 VCP 码不支持”与“整块屏 DDC/CI 不应答或未开启”（补救动作完全不同）。
  $layers = @(
    @{ Name = '能力位';   Ok = [bool]$M.CapsOk;    Err = [int]$M.CapsErr }
    @{ Name = '亮度';     Ok = [bool]$M.BrightOk;  Err = [int]$M.BrightErr }
    @{ Name = '技术类型'; Ok = [bool]$M.TechOk;    Err = [int]$M.TechErr }
    @{ Name = 'VCP0x10';  Ok = [bool]$M.VcpOk;     Err = [int]$M.VcpErr }
    @{ Name = '能力串';   Ok = [bool]$M.CapsStrOk; Err = [int]$M.CapsStrErr }
  )
  $okLayers   = @($layers | Where-Object { $_.Ok })
  $failLayers = @($layers | Where-Object { -not $_.Ok })

  if (-not $M.CapsOk) {
    $e = [int]$M.CapsErr
    $n = & $name $e
    # ⚠ caps 查询失败**不等于**亮度 VCP 失败。只要亮度或 VCP0x10 真拿到了数据，
    #   就以实测数据为准继续往下走，绝不拿一次不合规的能力串查询判整条通道死刑。
    #   （非规范的固件常常拒绝 CapabilitiesRequest 却照常应答 VCP 0x10。）
    if ($M.BrightOk -or $M.VcpOk) {
      # 不 return：跳到下面的亮度判定
    } else {
      # 四层全灭时，看它们是不是败在同一个码上 —— 同码 ⇒ 屏级问题，异码 ⇒ 逐层问题
      $uniq = @($failLayers | ForEach-Object { $_.Err } | Sort-Object -Unique)
      $allSame = ($uniq.Count -eq 1)
      $sameTxt = ($failLayers | ForEach-Object { $_.Name }) -join '/'
      if ([DdcCiBridge]::IsProtocolError($e)) {
        # 协议层失败：总线**有应答**，只是回复内容不合 MCC 规范。和 I2C 的“发不出去”性质不同，
        # 所以绝不能归成 UNSUPPORTED（那会让人以为换显示器才行），也不能归成 TRANSPORT_FAIL。
        # 最常见的真因是显示器 OSD 里的 DDC/CI 选项被关掉（不少型号默认关），其次是 hub/扩展坞。
        $scope = if ($allSame) { "$sameTxt 五层实测全部败在同一个码" } else { "多层失败，码不完全一致（$($uniq.Count) 种码）" }
        return @{ State='PROTOCOL_FAIL'; Reason=(
          "$n：DDC 总线有应答，但回复不合 MCC 规范（$scope）。" +
          '这不是"显示器不支持 DDC/CI"—— 是应答内容被判非法。先查显示器 OSD 里的 DDC/CI 开关（不少型号默认关闭），' +
          '再试直连/换线/绕开扩展坞；开启后本通道即可用。' +
          "各层明细：$(($failLayers | ForEach-Object { "$($_.Name)=$(& $name $_.Err)" }) -join '｜')") }
      }
      # I2C 家族按“总线存不存在”与“事务通不通”二分：
      #   NOT_SUPPORTED / DEVICE_DOES_NOT_EXIST = 确定性结论，重试没有意义
      #   TRANSMITTING / RECEIVING              = 事务级失败，可重试，也可能是面板压根没有 DDC 从设备
      switch ($e) {
        ([DdcCiBridge]::ERROR_GRAPHICS_I2C_NOT_SUPPORTED)         { return @{ State='NO_DDC_PATH';    Reason="$n：显卡适配层不为该目标提供 I2C/DDC 总线（内置面板典型）" } }
        ([DdcCiBridge]::ERROR_GRAPHICS_I2C_DEVICE_DOES_NOT_EXIST) { return @{ State='NO_DDC_PATH';    Reason="$n：DDC 地址上没有设备应答（该面板不提供 DDC/CI 从设备）" } }
        ([DdcCiBridge]::ERROR_GRAPHICS_I2C_ERROR_TRANSMITTING_DATA) { return @{ State='TRANSPORT_FAIL'; Reason="$n：I2C 发送阶段失败 —— 总线在，但事务没送出去。内置 eDP 面板通常不提供 DDC/CI；外接屏需单独测，不可由此推断" } }
        ([DdcCiBridge]::ERROR_GRAPHICS_I2C_ERROR_RECEIVING_DATA)   { return @{ State='TRANSPORT_FAIL'; Reason="$n：I2C 收到坏数据 —— 事务可重试（线材/Hub 干扰常见）" } }
        5   { return @{ State='DENIED';         Reason="$n：读能力位被拒 —— 环境限制，请在普通进程里重跑" } }
        31  { return @{ State='TRANSPORT_FAIL'; Reason="$n：能力位读取的 DDC 事务失败" } }
        6   { return @{ State='NO_DDC_PATH';    Reason="$n" } }
        default {
          # 未知码也要带上其它层的实测，否则又变成一句空头的“失败”
          $det = ($failLayers | ForEach-Object { "$($_.Name)=$(& $name $_.Err)" }) -join '｜'
          return @{ State='ERROR'; Reason="GetMonitorCapabilities 失败：$n（各层明细：$det）" }
        }
      }
    }
  }
  # caps 位是权威判据，但**不再是唯一判据**：caps 查得到却不含亮度位时，
  # 若 VCP0x10 直读其实成功，说明固件自报的能力位不可信 —— 以实测为准。
  if (-not $M.HasBrightnessCap -and -not $M.BrightOk -and -not $M.VcpOk) {
    # 用 -f 格式化：`0x$(...).ToString('X8')` 会把 .ToString 当字面量原样打印出来（本轮已踩过三次）
    $capsHex = '0x{0:X8}' -f [uint32]$M.Caps
    return @{ State='UNSUPPORTED'; Reason="能力位不含 MC_CAPS_BRIGHTNESS(0x2)（caps=$capsHex），且亮度/VCP0x10 也没读到：该显示器固件不通过 DDC/CI 提供亮度调节" }
  }
  if (-not $M.HasBrightnessCap) {
    # 走到这里 = 能力位没置位，但亮度 VCP 实测成功。这种固件自相矛盾要以实测数据为准，
    # 并把矛盾如实报出来 —— 悄悄按 caps 判“不支持”会错过一块其实能调的屏。
    $capsHex = '0x{0:X8}' -f [uint32]$M.Caps
    # Write-Log 来自 Util：本模块单独导入时没有它，若无守卫就会在判定路径上抛错，
    # 把一次本来成功的探测搞成失败（模块级静默失败比功能缺失更难查，同 DllOk 那条教训）。
    # 只在首次进入这个分支时记一条：拓扑每轮都会重探，重复写同一句会把日志淹掉，
    # 反而看不出亮度何时真正开始变化。
    if (-not $script:CapsMismatchLogged -and (Get-Command Write-Log -ErrorAction SilentlyContinue)) {
      Write-Log "DDC/CI：能力位不含 MC_CAPS_BRIGHTNESS(caps=$capsHex) 但亮度 VCP 实测成功，以实测为准" -Level warn
      $script:CapsMismatchLogged = $true
    }
  }
  if (-not $M.BrightOk) {
    # ⚠ 先给底层 VCP 0x10 直读一次机会：早前这里直接落进错误分支，
    #   于是“高层 API 拒绝但底层 VCP 其实读到了亮度”的屏被误判成整条通道不可用。
    #   两层是独立事务，谁实测成功就以谁为准，并在理由里写明来自哪一层。
    if ($M.VcpOk) {
      return @{ State='OK'; Reason=(
        "GetMonitorBrightness 失败，但 VCP 0x10 直读成功：当前 $($M.VcpCurrent)/$($M.VcpMax)" +
        '（以底层实测为准；高层实现与该固件不兼容）') }
    }
    $e = [int]$M.BrightErr
    $n = & $name $e
    switch ($e) {
      5   { return @{ State='DENIED';         Reason="$n：读亮度被拒 —— 环境限制，请在普通进程里重跑" } }
      31  { return @{ State='TRANSPORT_FAIL'; Reason="$n：读亮度的 DDC 事务失败" } }
      50  { return @{ State='UNSUPPORTED';    Reason="$n：caps 有位但亮度调用不被支持（固件自相矛盾）" } }
      default {
        if ([DdcCiBridge]::IsProtocolError($e)) {
          $capsNote = if ($M.CapsOk) { '能力位查询正常，只有亮度事务不合规' } else { '能力位查询同样失败' }
          return @{ State='PROTOCOL_FAIL'; Reason=(
            "$n：亮度 VCP 的回复不合 MCC 规范（$capsNote）。" +
            '先查显示器 OSD 里的 DDC/CI 开关（不少型号默认关闭），再试换线/绕开扩展坞。') }
        }
        if ($e -in @([DdcCiBridge]::ERROR_GRAPHICS_I2C_ERROR_TRANSMITTING_DATA, [DdcCiBridge]::ERROR_GRAPHICS_I2C_ERROR_RECEIVING_DATA)) {
          return @{ State='TRANSPORT_FAIL'; Reason="$n：亮度读取的 I2C 事务失败，可重试" }
        }
        return @{ State='ERROR'; Reason="GetMonitorBrightness 失败：$n" }
      }
    }
  }
  return @{ State='OK'; Reason="亮度 $($M.Current)/$($M.Max)（下限 $($M.Min)）" }
}

function Get-DdcCiTopology {
  param([switch]$WithCapsString)
  <# 只读探测所有显示器的 DDC/CI 能力。
     WithCapsString 额外拉取显示器自报的 ASCII 能力串（MCC 能力表）：
     能直接看出固件在某个工作模式下暴露了哪些 VCP 码及其范围，是判断
     “HDR 模式下亮度是否仍可 DDC/CI 调节”的最硬证据。代价是一次额外 DDC 事务。 #>
  if (-not $script:DllOk) {
    # 把原始编译诊断带上：只说"编译失败"等于什么都没说，
    # 而这条通道一旦编译失败就会**整条消失**，用户看到的只是"不支持 DDC"。
    return @(@{ State='ERROR'; GdiPath=''; Description=''; CapsHex=''; CanWrite=$false
               Reason="Add-Type 编译 DdcCiBridge 失败，DDC/CI 通道不可用 —— $($script:DllErr)" })
  }
  $raw = [DdcCiBridge]::ProbeAll([bool]$WithCapsString)
  $list = New-Object System.Collections.ArrayList
  foreach ($m in $raw) {
    $c = Get-DdcCiClassification -M $m
    [void]$list.Add(@{
      State = $c.State; Reason = $c.Reason
      GdiPath = "$($m.GdiPath)"; Description = "$($m.Description)"
      Caps = [uint32]$m.Caps; CapsHex = '0x{0:X8}' -f [uint32]$m.Caps
      HasBrightness = [bool]$m.HasBrightnessCap
      Min = [uint32]$m.Min; Current = [uint32]$m.Current; Max = [uint32]$m.Max
      Tech = [uint32]$m.Tech; TechOk = [bool]$m.TechOk
      VcpOk = [bool]$m.VcpOk; VcpCurrent = [uint32]$m.VcpCurrent; VcpMax = [uint32]$m.VcpMax; VcpErr = [int]$m.VcpErr
      CapsString = "$($m.CapsStr)"; CapsStringOk = [bool]$m.CapsStrOk; CapsStringErr = [int]$m.CapsStrErr
      # CanWrite 不能只看 State='OK'，也不能只看 caps：
      #   caps 查询失败、但 VCP 0x10 亮度确实读到（Max>0）的屏，写入路径已改为
      #   "读得到就允许写、写完回读验收"，这类屏必须标成可写，否则整条 DDC 通道会被静默跳过，
      #   用户看到的就是"这块屏不支持 DDC/CI"，而其实是可以调的。
      CanWrite = (($c.State -eq 'OK') -and ([bool]$m.CapsOk -or ([bool]$m.VcpOk -and [uint32]$m.VcpMax -gt 0)))
      # 五层独立证据一并带出：分类只有一个 State，但"哪几层通"才是可行动的信息。
      # 例如 caps 查询不合规而亮度 VCP 其实能读写的屏，只看 State 会误判成整条通道死了。
      # ⚠ 必须在这里统一构造，不能在分类器的各个 return 里附带：
      #   分类器有十几个 return，漏掉任何一个调用方就会拿到 $null 而静默出错。
      Layers = @(
        @{ Name = '能力位';   Ok = [bool]$m.CapsOk;    Err = [int]$m.CapsErr }
        @{ Name = '亮度';     Ok = [bool]$m.BrightOk;  Err = [int]$m.BrightErr }
        @{ Name = '技术类型'; Ok = [bool]$m.TechOk;    Err = [int]$m.TechErr }
        @{ Name = 'VCP0x10';  Ok = [bool]$m.VcpOk;     Err = [int]$m.VcpErr }
        @{ Name = '能力串';   Ok = [bool]$m.CapsStrOk; Err = [int]$m.CapsStrErr }
      )
      Raw = $m
    })
  }
  return ,$list
}

function Set-DdcCiBrightness {
  param([Parameter(Mandatory)][string]$GdiPath, [Parameter(Mandatory)][uint32]$Value)
  # 写入 + 立即回读自证。回读值不等于夹值后目标时 Ok=false（有些固件会自行夹值或拒绝）。
  # 注意：PowerShell 没有 C# 的 `0u` 字面量后缀，写了会被当成命令名而在运行时抛错。
  if (-not $script:DllOk) { return @{ Ok=$false; Written=$false; Why='BRIDGE_FAIL'; Detail='DDC/CI 桥接层未能编译'; Err=0; Before=[uint32]0; After=[uint32]0; Min=[uint32]0; Max=[uint32]0; Clamped=[uint32]0; Target=$Value; Attempts=0; EnvironmentLimited=$false } }
  $r = [DdcCiBridge]::SetBrightness($GdiPath, $Value)
  $why = "$($r['Why'])"
  $txt = switch ($why) {
    ''                  { "已写入并回读确认：$($r['Before']) → $($r['After'])（范围 $($r['Min'])-$($r['Max'])）" }
    'UNSUPPORTED'       { '显示器固件不提供 DDC/CI 亮度（能力位无 MC_CAPS_BRIGHTNESS）' }
    'NO_DDC_PATH'       { "该屏没有可用的 DDC 通路（错误码 $($r['Err'])）" }
    'NO_SUCH_MONITOR'   { "找不到 GDI 路径为『$GdiPath』的显示器（可能已拔掉或 GDI 名变了）" }
    'CAPS_FAIL'         { "读能力位失败（错误码 $($r['Err'])）" }
    'READ_FAIL'         { "读当前亮度失败（错误码 $($r['Err'])）" }
    'WRITE_FAIL'        { "SetMonitorBrightness 返回 FALSE（错误码 $($r['Err'])）" }
    'READBACK_FAIL'     { '写入成功但回读失败，无法确认真的改变了' }
    # 这条消息必须写明"已经等过 800ms"：否则看到 mismatch 的人第一反应是代码没等，
    # 会去改一个其实正确的时序参数，而真因通常是固件把亮度锁在了某个值上（比如 OSD 正在被操作）。
    'READBACK_MISMATCH' { "写入后轮询 $($r['Attempts']) 次（约 800ms）回读仍为 $($r['After'])，与目标 $($r['Clamped']) 不符 —— 固件忽略了该指令" }
    default             { $why }
  }
  return @{
    Ok=[bool]$r['Ok']; Written=[bool]$r['Written']; Why=$why; Detail=$txt
    Err=[int]$r['Err']; Before=[uint32]$r['Before']; After=[uint32]$r['After']
    Min=[uint32]$r['Min']; Max=[uint32]$r['Max']; Clamped=[uint32]$r['Clamped']; Target=$Value
    # 回读轮询次数：诊断"生效慢"与"根本不认"的区别，只看最终值分不出这两种
    Attempts=[int]$r['Attempts']
    # ACCESS_DENIED 一律标成环境限制：这是本轮反复踩的坑——沙箱拒绝不能被说成显示器坏了
    EnvironmentLimited = ([int]$r['Err'] -eq 5)
  }
}

function Convert-NormToDdcValue {
  param([double]$Norm, [uint32]$Min, [uint32]$Max, [int]$FloorPct = 0, [int]$CeilPct = 100)
  <# 归一化亮度(0..1，曲线可给到 1.15) → 显示器自报范围内的**绝对档位**。

     关键：Min/Max 是 GetMonitorBrightness 自报的值，**不是** 0-100。
     实测常见 0-100、1-100，也有固件自报 0-255 或 0-99。若假设 Max=100，
     在自报 0-255 的屏上永远只能调到 39%，在自报 1-100 的屏上会把 0 写成非法值。
     所以这里一律以自报范围做线性映射，配置里的『DDC下限/上限』是**百分比**，
     作用在这段范围上再收窄（不是绝对值），避免用户把配置数字和屏幕数字混起来。

     Max -le Min 时返回 Valid=$false：固件自报 0/0 或范围倒挂，此时**绝不写入**，
     否则会往一个含义不明的档位里塞数（本轮反复强调的“宁可不写也不瞎写”）。 #>
  # 同上：PowerShell 无 `0u` 后缀，这里必须是 [uint32] 强转而非字面量后缀
  $r = @{ Valid = $false; Value = [uint32]0; Min = $Min; Max = $Max; Percent = $null; Reason = '' }
  if ($Max -le $Min) {
    $r.Reason = "显示器自报范围无效（min=$Min max=$Max），拒绝写入"
    return $r
  }
  $n = $Norm
  if ($n -lt 0) { $n = 0 }
  if ($n -gt 1) { $n = 1 }        # 曲线的 1.15 端在这里收掉：DDC 档位没有“超过面板上限”的概念
  # 先算百分比再收窄，最后换算成绝对档位
  $pct = $n * 100.0
  if ($FloorPct -gt 0) { $pct = [Math]::Max($pct, $FloorPct) }
  if ($CeilPct -lt 100 -and $CeilPct -gt 0) { $pct = [Math]::Min($pct, $CeilPct) }
  $pct = [Math]::Max(0.0, [Math]::Min(100.0, $pct))
  $abs = [double]$Min + ($pct / 100.0) * ([double]$Max - [double]$Min)
  $v = [int][Math]::Round($abs)
  if ($v -lt [int]$Min) { $v = [int]$Min }
  if ($v -gt [int]$Max) { $v = [int]$Max }
  $r.Valid = $true; $r.Value = [uint32]$v; $r.Percent = $pct
  return $r
}

function Invoke-DdcAdjust {
  param(
    [Parameter(Mandatory)][string]$GdiPath,     # 目标屏的 GDI 设备路径（QDC 的 SourceGdi）
    [Parameter(Mandatory)]$Topo,                # Get-DdcCiTopology 的结果
    [Parameter(Mandatory)][double]$Norm,        # 归一化环境光亮度 0..1
    [double]$DeadZonePct = 3,
    [int]$FloorPct = 0,
    [int]$CeilPct = 100,
    [switch]$DryRun,
    [string]$Label = '',                      # 日志前缀（如“外接屏”），由调用方给，
                                              # 因为屏的友好名来自 QDC 拓扑，不属于本通道的判断
    [hashtable]$State                           # 运行期状态（引用传递）：DdcState / ExtDdcValue
  )
  <# 外接屏 DDC/CI 调节的**完整决策 + 执行**，从主循环里抽出来是为了能在沙箱内用合成拓扑单测：
     主循环那段依赖“摄像头采样 OK”，而受限进程里摄像头永远是 UNVERIFIED，
     于是这条通道在开发期一行都不会跑到 —— 那正是本轮之前 Set-ExternalHdrSdrWhiteLevel
     根本没写过却没人发现的成因。逻辑必须能在没有真屏、没有摄像头的情况下被验证。

     返回（不自己弹通知，由调用方决定怎么呈现）：
       @{ Handled = $true  → 本通道已接管，调用方不该再走 NvAPI
           NeedNvApi = $false/$true → 需要回退到 NvAPI
           Log / Level / Toast / Value / State }
     Handled 与 NeedNvApi 是两个独立维度，早期版本把它们塞进一个布尔量，
     结果“DDC 不可用要回退”和“DDC 已搞定别多事”无法区分。 #>
  $r = @{ Handled = $false; NeedNvApi = $false; Log = ''; Level = 'info'; Toast = $null; Value = $null; State = $null; Entry = $null }
  $st = if ($State) { $State } else { @{ DdcState = $null; ExtDdcValue = $null } }
  # 日志前缀统一在这里拼一次。早前让调用方去拼，写成了
  #   Write-Log "外接屏(...) $($_ -replace '^外接屏[^：:]*','')"
  # —— $_ 在那里没有管道上下文，永远是空串，日志会静默变成“外接屏() ”加半句话。
  # 所以前缀必须由本函数自己负责，调用方只传 Label。
  # 注意 $p **不带**尾随空格：插值里写的是 "$p DDC/CI …"，带空格会变成双空格。
  $p = if ($Label) { "$Label" } else { '外接屏' }

  $entry = @($Topo | Where-Object { "$($_.GdiPath)".Trim() -eq $GdiPath.Trim() -and $_.GdiPath }) | Select-Object -First 1
  if (-not $entry) {
    # 桥接层编译失败时，Get-DdcCiTopology 只返回一条 GdiPath 为空的 ERROR 哨兵条目。
    # 若不做前置判别就会落到下面的 NOT_FOUND，报成"探测结果里没有『\\.\DISPLAY2』（现有：）"——
    # 括号里空空如也，用户会去折腾线和屏，而真因是本模块的 C# 没编出来。
    # 这种情况必须单独分类，因为它的补救办法是改代码，不是改硬件。
    $sentinel = @($Topo | Where-Object { -not "$($_.GdiPath)".Trim() -and $_.State -eq 'ERROR' })
    if ($sentinel.Count) {
      $r.State = 'BRIDGE_FAIL'
      if ($st.DdcState -ne 'BRIDGE_FAIL') {
        $r.Log = "$p DDC/CI 桥接层未能编译，整条通道不可用 —— $($sentinel[0].Reason)"
        $r.Level = 'error'
        $r.Toast = @{ Title = 'DDC/CI 组件编译失败'; Message = "$($sentinel[0].Reason)。这不是显示器故障，请反馈该日志。"; Kind = 'warning' }
        $st.DdcState = 'BRIDGE_FAIL'
      }
      $r.NeedNvApi = $true
      return $r
    }
    # 按 GDI 路径找不到 ≠ 该屏不支持：也可能这块 HMONITOR 下没有物理监视器，枚举阶段就没出现。
    # 两种情况给用户的动作完全不同，所以分开报。
    $r.State = 'NOT_FOUND'
    if ($st.DdcState -ne 'NOT_FOUND') {
      $seen = (@($Topo | ForEach-Object { "$($_.GdiPath)" }) -join ', ')
      $r.Log = "$p DDC/CI 探测结果里没有『$GdiPath』（现有：$seen）。可能是该屏未出现在 EnumDisplayMonitors 回调里，或 GDI 名在拔插后变了。"
      $r.Level = 'warn'
      $st.DdcState = 'NOT_FOUND'
    }
    $r.NeedNvApi = $true
    return $r
  }
  $r.Entry = $entry

  if (-not $entry.CanWrite) {
    $r.State = "$($entry.State)"
    # 只在分类**发生变化**时刷屏：DENIED / TRANSPORT_FAIL 会随进程与线材变化，
    # 每轮重复同一条日志会把 log.txt 淹掉，用户反而看不出何时开始变化。
    if ($st.DdcState -ne $r.State) {
      $r.Log = "$p DDC/CI 不可用 [$($entry.State)]：$($entry.Reason)"
      $r.Level = $(if ($entry.State -eq 'DENIED') { 'warn' } else { 'info' })
      if ($entry.State -eq 'DENIED') {
        # 环境限制必须给出**可执行的下一步**，否则用户会以为是显示器坏了
        $r.Toast = @{ Title = 'DDC/CI 被当前进程拦截'; Message = "$($entry.Reason)。请用普通终端运行，或双击 launcher.ps1。"; Kind = 'warning' }
      } elseif ($entry.State -eq 'PROTOCOL_FAIL') {
        # 唯一一类"用户自己动手就能修好"的失败：多数情况是显示器 OSD 里的 DDC/CI 开关没开。
        # 不进通知的话，用户只会看到外接屏亮度不动、然后被告知"走 NvAPI 回退"，
        # 永远不知道有一条更直接的通道只差一个菜单项。
        # 通知只在本段（状态发生变化时）触发，不会每轮刷屏。
        $r.Toast = @{ Title = '外接屏 DDC/CI 没有应答'; Message = '屏幕总线有回应，但回复不合规范 —— 多半是显示器 OSD 菜单里的 DDC/CI 开关没开（不少型号默认关闭）。打开后亮度即可自动调节。'; Kind = 'warning' }
      }
      $st.DdcState = $r.State
    }
    $r.NeedNvApi = $true
    return $r
  }

  $map = Convert-NormToDdcValue -Norm $Norm -Min $entry.Min -Max $entry.Max -FloorPct $FloorPct -CeilPct $CeilPct
  if (-not $map.Valid) {
    $r.State = 'BAD_RANGE'
    if ($st.DdcState -ne 'BAD_RANGE') {
      $r.Log = "$p DDC/CI 拒绝写入：$($map.Reason)"
      $r.Level = 'error'
      $st.DdcState = 'BAD_RANGE'
    }
    $r.NeedNvApi = $true
    return $r
  }

  # 死区按自报范围宽度折算成**绝对档位数**：
  # 0-255 的屏若沿用固定 3 档，等效精度只有 0-100 屏的 1/2.5，会高频写固件（每次都是 DDC 事务）。
  $width = [double]$entry.Max - [double]$entry.Min
  $deadAbs = [Math]::Max(1, [int][Math]::Round($width * $DeadZonePct / 100.0))
  $r.State = 'OK'

  if ($null -ne $st.ExtDdcValue -and [Math]::Abs([int]$map.Value - [int]$st.ExtDdcValue) -lt $deadAbs) {
    $r.Log = "$p 跳过 DDC/CI（目标 $([int]$map.Value) 与上次 $([int]$st.ExtDdcValue) 差值 < 死区 $deadAbs 档）"
    $r.Level = 'debug'
    $r.Handled = $true          # 在死区内是正常静默，不是失败，绝不能因此再走 NvAPI
    $r.Value = [uint32]$st.ExtDdcValue
    return $r
  }

  if ($DryRun) {
    $r.Log = "$p [DryRun] DDC/CI 背光 → $([int]$map.Value)（范围 $($entry.Min)-$($entry.Max)，死区 $deadAbs 档）"
    $r.Handled = $true
    $r.Value = [uint32]$map.Value
    return $r
  }

  $wr = Set-DdcCiBrightness -GdiPath $entry.GdiPath -Value $map.Value
  if ($wr.Ok) {
    $r.Log = "$p DDC/CI 背光 → $([int]$map.Value)（$($entry.Min)-$($entry.Max)）；$($wr.Detail)"
    $r.Level = 'info'
    $r.Handled = $true
    $r.Value = [uint32]$map.Value
    $st.ExtDdcValue = [uint32]$map.Value
    $st.DdcState = 'OK'
  } else {
    # 未确认就不算接管：让调用方回退 NvAPI。但环境限制要单独说清，不能和“显示器不支持”混。
    $r.Log = "$p DDC/CI 写入未确认：$($wr.Detail)"
    $r.Level = $(if ($wr.EnvironmentLimited) { 'warn' } else { 'info' })
    $r.State = "WRITE_$($wr.Why)"
    if ($wr.EnvironmentLimited) {
      $r.Toast = @{ Title = 'DDC/CI 写入被当前进程拦截'; Message = "$($wr.Detail)。请用普通终端运行本脚本。"; Kind = 'warning' }
    }
    $r.NeedNvApi = $true
  }
  return $r
}

Export-ModuleMember -Function Get-DdcCiTopology, Set-DdcCiBrightness, Get-DdcCiClassification, Get-DdcCiErrorName, Convert-NormToDdcValue, Invoke-DdcAdjust
