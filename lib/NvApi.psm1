# NvApi.psm1 — NVIDIA NvAPI 桥接层（外接 HDR 屏）
#
# 为什么还需要 NvAPI（本模块存在的理由，但**不再是**"唯一出路"）：
#   1) 外接屏开 HDR 时，WMI 改不了亮度；DDC/CI 改的是**面板自身背光**，与 PC 送 HDR 还是 SDR 正交，
#      所以 DDC/CI 并非"HDR 下失效"，而是**能独立生效**——见下面第 4 条的实测订正。
#      NvAPI 的独特价值是调 **SDR 内容的输出幅度（nits）**，那是背光做不到的事。
#   2) WinRT BrightnessOverride 需要 CoreWindow/UI 宿主线程，控制台进程里 GetDefaultForSystem() 返回 E_FAIL —— 实测不可用
#   3) NVIDIA 控制面板的 "HDR 亮度 / 输出幅度" 滑块只能由驱动侧接口实现，也就是 NvAPI
#
# ⚠ 对本文件旧版第 4 行的订正（2026-11-24 实测，lib\DdcCi.psm1）：
#   旧文写"外接屏开 HDR 时 DDC/CI 改不了亮度 —— 实测 GetMonitorBrightness 失败"，
#   但**没记录是在哪种进程、哪块屏上测的**，属于不可复现的断言。本轮重测的结果是：
#     · 内置面板『内置面板』（\\.\DISPLAY1）：
#       GetPhysicalMonitorsFromHMONITOR **成功**（拿到真实描述，说明有物理监视器句柄），
#       但 GetMonitorCapabilities 返回 0xC0262582 = ERROR_GRAPHICS_I2C_ERROR_TRANSMITTING_DATA
#       （winerror.h:45140）。即失败点在 **I2C/AUX 事务层**，不是权限、不是句柄。
#       笔记本 eDP 面板通常只提供 EDID 而不挂 DDC/CI 从设备，这是货真价实的硬件限制。
#     · 这个结论**不能外推到外接屏**：外接显示器走 DP/HDMI 的 DDC 通道，多数支持 VCP 0x10。
#       本轮测试时外接屏未接，所以外接屏的 DDC/CI 是否可用**仍未实测**，
#       需要接上外接屏后实测才能定论。
#   结论：内置屏亮度只能靠 WMI；外接屏现在有 DDC/CI 这条与 HDR 正交的通道可走，
#   NvAPI 负责的是"输出幅度"这种背光做不到的调节。
#
# 实测事实（2026-11-23/24 实测）：
#   nvapi64.dll 位于 %SystemRoot%\System32，**唯一按名字的导出是 nvapi_QueryInterface(NvU32 id)**，
#   其余函数一律靠 ID 取地址（字符串扫描 0 个 NvAPI_ 导出名）。
#   GPU：NVIDIA 独显；外接屏（HDMI，HDR 已激活，Windows 侧 SDR 白电平）。
#   注：外接屏是否在场每轮都要重新探测 —— 2026-11-24 00:27 的 selftest 就是"未定位到外接屏"。
#
# 所有结构体布局 / 接口 ID / 枚举数值都在 vendor/nvapi_structs.md 里逐条标注了
# 「官方头文件 文件:行号」，来源是本仓库自带的 NVIDIA/nvapi 稀疏克隆 vendor/nvapi/（commit 51e5aae R620-Developer SDK）。
# 两道门禁：
#   STRUCT_LAYOUT_VERIFIED: yes  → 允许 marshal + 只读 GET
#   WRITE_CHANNEL_CONFIRMED: yes → 才允许任何 SET（尚未确认控制面板写哪儿，见 probe-nvapi.ps1）
#
# ⚠ 本模块刻意**只实现读取路径**。写入只有裸原语（SetHdrColorDataRaw），且 PowerShell 层被门禁挡住，
#   因为官方头文件已证明 NV_HDR_COLOR_DATA 里没有亮度字段，盲写只会误改 ST2086 元数据而不自知。

$script:NvApiReady = $false
$script:ModuleRoot = Split-Path -Parent $PSScriptRoot
$script:StructsPath = Join-Path $script:ModuleRoot 'vendor\nvapi_structs.md'
$script:Missing = @()

function Get-NvGateFlags {
  # 从 vendor/nvapi_structs.md 读门禁标记；文件缺失/标记缺失一律按最保守的 no 处理
  $r = @{ Layout = $false; Write = $false; Reason = '' }
  $md = $script:StructsPath
  if (-not (Test-Path -LiteralPath $md)) { $r.Reason = "缺少 $md（NvAPI 结构体核对清单）"; return $r }
  $txt = Get-Content -LiteralPath $md -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
  if (-not $txt) { $r.Reason = 'vendor/nvapi_structs.md 为空或不可读'; return $r }
  $m1 = [regex]::Match($txt, 'STRUCT_LAYOUT_VERIFIED:\s*(yes|no)')
  $m2 = [regex]::Match($txt, 'WRITE_CHANNEL_CONFIRMED:\s*(yes|no)')
  if (-not $m1.Success) { $r.Reason = '缺少 STRUCT_LAYOUT_VERIFIED 标记行'; return $r }
  $r.Layout = ($m1.Groups[1].Value -eq 'yes')
  $r.Write = ($m2.Success -and $m2.Groups[1].Value -eq 'yes')
  if (-not $r.Layout) { $r.Reason = '结构体布局尚未对官方原文核对完毕，拒绝 marshal（避免越界写内存）' }
  elseif (-not $r.Write) { $r.Reason = '写入通道未经实测确认（WRITE_CHANNEL_CONFIRMED: no），只允许只读探测' }
  return $r
}

function Test-NvApiStructsAvailable {
  param([switch]$RequireWrite)
  $g = Get-NvGateFlags
  $ok = if ($RequireWrite) { $g.Layout -and $g.Write } else { $g.Layout }
  return @{ Ok = $ok; LayoutOk = $g.Layout; WriteOk = $g.Write; Reason = $(if (-not $g.Layout) { $g.Reason } elseif ($RequireWrite -and -not $g.Write) { $g.Reason } else { '' }) }
}

# ─────────────── C# 桥接（必须保持 C# 5 语法，Windows PowerShell 5.1 的 CodeDom 才编得过）───────────────
$NvApiCSharp = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class NvApiBridge
{
    // ===== 接口 ID：逐条抄自 vendor/nvapi/nvapi_interface.h（行号见 nvapi_structs.md 第二节）=====
    const uint ID_Initialize                       = 0x0150e828;  // L32
    const uint ID_Unload                           = 0xd22bdd7e;  // L33
    const uint ID_GetInterfaceVersionString        = 0x01053fa5;  // L35
    const uint ID_SYS_GetDriverAndBranchVersion    = 0x2926aaad;  // L40
    const uint ID_EnumPhysicalGPUs                 = 0xe5ac921f;  // L47
    const uint ID_GPU_GetConnectedDisplayIds       = 0x0078dba2;  // L62
    const uint ID_GPU_GetAllDisplayIds             = 0x785210a2;  // L63
    const uint ID_GPU_GetScanoutIntensity          = 0xa57457a4;  // L103
    const uint ID_GPU_GetScanoutIntensityState     = 0xe81ce836;  // L104
    const uint ID_GPU_SetScanoutCompositionParameter = 0xf898247d;// L107
    const uint ID_GPU_GetScanoutCompositionParameter = 0x58fe51e6;// L108
    const uint ID_EnumNvidiaDisplayHandle          = 0x9abdd40d;  // L144
    const uint ID_GetAssociatedNvidiaDisplayName   = 0x22a78b05;  // L149
    const uint ID_Disp_ColorControl                = 0x92f9d80d;  // L160
    const uint ID_Disp_GetHdrCapabilities          = 0x84f2a8df;  // L161
    const uint ID_Disp_HdrColorControl             = 0x351da224;  // L162
    const uint ID_Disp_SetOutputMode               = 0x98e7661a;  // L167
    const uint ID_Disp_GetOutputMode               = 0x81fed88d;  // L168
    const uint ID_Disp_SetHdrToneMapping           = 0xdd6da362;  // L169
    const uint ID_Disp_GetHdrToneMapping           = 0xfbd36e71;  // L170
    const uint ID_Disp_GetColorimetry              = 0x00b421ad;  // L171
    const uint ID_DISP_GetDisplayIdByDisplayName   = 0xae457190;  // L183
    const uint ID_DRS_CreateSession                = 0x0694d52e;  // L510
    const uint ID_DRS_DestroySession               = 0xdad9cff8;  // L511
    const uint ID_DRS_LoadSettings                 = 0x375dbd6b;  // L512
    const uint ID_DRS_SaveSettings                 = 0xfcbc7e14;  // L513
    const uint ID_DRS_SetSetting                   = 0x577dd202;  // L531
    const uint ID_DRS_GetSetting                   = 0x73bf8338;  // L532
    const uint ID_DRS_EnumSettings                 = 0xae3039da;  // L533
    const uint ID_DRS_EnumAvailableSettingIds      = 0xf020614a;  // L534
    const uint ID_DRS_GetSettingNameFromId         = 0xd61cbe6e;  // L537
    const uint ID_DRS_GetBaseProfile               = 0xda8466a0;  // L542
    const uint ID_DRS_GetCurrentGlobalProfile      = 0x617bff9f;  // L519

    // ===== 常量：vendor/nvapi/nvapi_lite_common.h 与 nvapi.h =====
    const int NVAPI_MAX_PHYSICAL_GPUS = 64;          // nvapi_lite_common.h:203
    const int NVAPI_SHORT_STRING_MAX  = 64;          // nvapi_lite_common.h:235
    const int NVAPI_UNICODE_STRING_MAX = 2048;       // nvapi.h:1064
    const int NVAPI_BINARY_DATA_MAX    = 4096;       // nvapi.h:1065
    const int NVAPI_SETTING_MAX_VALUES = 100;        // nvapi.h:24513
    // 结构体尾部余量：驱动若按它自己的（更大的）布局写，多出的字节落在这里而不是堆外，
    // 但正常路径下驱动会先用 version 里的 size 校验并拒绝（返回 -9），不会走到越界。
    const int TAIL_SLACK = 128;

    // ===== 唯一的具名导出 =====
    [DllImport("nvapi64.dll", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    private static extern IntPtr nvapi_QueryInterface(uint id);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr LoadLibraryW(string lpFileName);

    // ===== 委托：签名逐条对照 nvapi.h / nvapi_lite_common.h 的原型 =====
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_Init();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_GetDriverVersion(ref uint version, [Out] StringBuilder branch);      // nvapi_lite_common.h:449
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_EnumPhysGpus([Out] IntPtr[] handles, ref uint count);              // nvapi_lite_common.h:633
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_GetConnectedDisplayIds(IntPtr gpu, IntPtr displayIds, ref uint count, uint flags); // nvapi.h:1996
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_EnumDisplayHandle(uint thisEnum, out IntPtr handle);              // nvapi.h:6808
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_GetAssocDisplayName(IntPtr handle, [Out] StringBuilder name);     // nvapi.h:6920
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_GetDisplayIdByName([In][MarshalAs(UnmanagedType.LPStr)] string name, out uint displayId); // nvapi.h:9026，const char* 是 ANSI
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_ByDispIdBuf(uint displayId, IntPtr buf);                          // GetHdrCapabilities / HdrColorControl / GetColorimetry / Disp_ColorControl
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_ByDispIdInt(uint displayId, ref int value);                       // GetOutputMode / GetHdrToneMapping
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_GetScanoutComp(uint displayId, int parameter, ref int value, ref float container); // nvapi.h:3994
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_DrsCreateSession(out IntPtr session);                              // nvapi.h:24737
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_DrsSession(IntPtr session);                                        // LoadSettings / SaveSettings / DestroySession
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_DrsGetBaseProfile(IntPtr session, out IntPtr profile);            // nvapi.h:25405
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_DrsEnumSettingIds(IntPtr ids, ref uint maxCount);                 // nvapi.h:25243
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_DrsNameFromId(uint settingId, IntPtr name);                       // nvapi.h:25305
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_DrsEnumSettings(IntPtr session, IntPtr profile, uint startIndex, ref uint count, IntPtr settings); // nvapi.h:25223
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_DrsGetSetting(IntPtr session, IntPtr profile, uint settingId, IntPtr setting); // nvapi.h:25199
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int D_DrsSetSetting(IntPtr session, IntPtr profile, IntPtr setting);    // nvapi.h:25178

    static D_Init fInit;
    static D_GetDriverVersion fDriverVersion;
    static D_EnumPhysGpus fEnumPhysGpus;
    static D_GetConnectedDisplayIds fConnectedDisplayIds;
    static D_EnumDisplayHandle fEnumDisplayHandle;
    static D_GetAssocDisplayName fAssocDisplayName;
    static D_GetDisplayIdByName fDisplayIdByName;
    static D_ByDispIdBuf fHdrCapabilities;
    static D_ByDispIdBuf fHdrColorControl;
    static D_ByDispIdBuf fGetColorimetry;
    static D_ByDispIdBuf fColorControl;
    static D_ByDispIdInt fGetOutputMode;
    static D_ByDispIdInt fGetToneMapping;
    static D_GetScanoutComp fGetScanoutComp;
    static D_ByDispIdBuf fGetScanoutIntensityState;
    static D_DrsCreateSession fDrsCreate;
    static D_DrsSession fDrsLoad, fDrsDestroy;
    static D_DrsGetBaseProfile fDrsBase, fDrsCurGlobal;
    static D_DrsEnumSettingIds fDrsEnumIds;
    static D_DrsNameFromId fDrsNameFromId;
    static D_DrsEnumSettings fDrsEnumSettings;
    static D_DrsGetSetting fDrsGetSetting;
    static D_DrsSetSetting fDrsSetSetting;

    public static bool Initialized;
    public static List<string> Missing = new List<string>();

    // ===== 结构体：字段顺序 / 类型严格照 nvapi.h，嵌套结构体保留原样以便逐行审计 =====
    // pack(8) 来自 nvapi_lite_common.h:29；version 一律用 Marshal.SizeOf 现算，绝不硬编码字节数。

    [StructLayout(LayoutKind.Sequential, Pack = 8)]
    public struct NV_GPU_DISPLAYIDS            // nvapi.h:1936-1963，sizeof=16
    {
        public uint version;
        public int connectorType;              // NV_MONITOR_CONN_TYPE；官方注释：reserved，客户端不应依赖
        public uint displayId;
        public uint bitField;                  // 位域合计 7×1+10+1+14=32，用一个 uint 承载后手工取位
    }

    [StructLayout(LayoutKind.Sequential, Pack = 8)]
    public struct NV_ST2086_BLOCK             // Static Metadata Descriptor Type 1（CEA-861.3 / SMPTE ST2086），24 B
    {
        public ushort displayPrimary_x0, displayPrimary_y0;
        public ushort displayPrimary_x1, displayPrimary_y1;
        public ushort displayPrimary_x2, displayPrimary_y2;
        public ushort displayWhitePoint_x, displayWhitePoint_y;
        public ushort max_display_mastering_luminance;   // [1..65535] cd/m²，1 nit 步进
        public ushort min_display_mastering_luminance;   // [1..6.5535] cd/m²，0.0001 cd/m² 步进
        public ushort max_content_light_level;           // MaxCLL，1 cd/m²
        public ushort max_frame_average_light_level;     // MaxFALL，1 cd/m²
    }

    [StructLayout(LayoutKind.Sequential, Pack = 8)]
    public struct NV_HDR_COLOR_DATA_V2        // nvapi.h:8191-8225，sizeof=52
    {
        public uint version;
        public int cmd;                                  // NV_HDR_CMD：GET=0 / SET=1
        public int hdrMode;                              // NV_HDR_MODE：OFF=0 UHDA=2 EDR=3 SDR=4 PASSTHROUGH=5 NB=6 DV=7
        public int static_metadata_descriptor_id;        // 0 = Type 1
        public NV_ST2086_BLOCK mastering_display_data;
        public int hdrColorFormat;                       // 官方注释：HDR mode 下被忽略
        public int hdrDynamicRange;
        public int hdrBpc;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 8)]
    public struct NV_DISPLAY_COLORIMETRY_V1   // nvapi.h:8469-8887，sizeof=52 —— 滑块物理量在这里
    {
        public uint version;
        public float min_luminance;
        public float max_full_frame_luminance;
        public float max_luminance;
        public float hdrBrightnessLuminanceScalingFactor;  // ★ GPU 作用在输出像素上的亮度缩放因子
        public float red_primary_x, red_primary_y;
        public float green_primary_x, green_primary_y;
        public float blue_primary_x, blue_primary_y;
        public float white_point_x, white_point_y;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 8)]
    public struct NV_HDR_CAPS_DISPLAY_DATA    // 11 个 NvU16 = 22 B，对齐 2
    {
        public ushort displayPrimary_x0, displayPrimary_y0;
        public ushort displayPrimary_x1, displayPrimary_y1;
        public ushort displayPrimary_x2, displayPrimary_y2;
        public ushort displayWhitePoint_x, displayWhitePoint_y;
        public ushort desired_content_max_luminance;
        public ushort desired_content_min_luminance;
        public ushort desired_content_max_frame_average_luminance;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 8)]
    public struct NV_HDR_CAPS_DV              // Dolby Vision 静态元数据，24 B，对齐 4
    {
        public uint bits;                     // 3+8+1+1+1+1+2+2+2+2+1+8 = 32
        public ushort target_min_luminance, target_max_luminance;
        public ushort cc_red_x, cc_red_y, cc_green_x, cc_green_y, cc_blue_x, cc_blue_y, cc_white_x, cc_white_y;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 8)]
    public struct NV_HDR_CAPS_V3              // nvapi.h:8034-8107，sizeof=64（62 向上补到 4 的倍数）
    {
        public uint version;
        public uint flags;                    // 9 个支持位 + reserved:23
        public int static_metadata_descriptor_id;
        public NV_HDR_CAPS_DISPLAY_DATA display_data;
        public NV_HDR_CAPS_DV dv_static_metadata;
        public ushort hdr10plus_vsvdb_bits;   // NvU16 位域 2+2+4+8 = 16
    }

    [StructLayout(LayoutKind.Sequential, Pack = 8)]
    public struct NV_HDR_CAPS_V2              // nvapi.h:7969-8032，sizeof=60
    {
        public uint version;
        public uint flags;
        public int static_metadata_descriptor_id;
        public NV_HDR_CAPS_DISPLAY_DATA display_data;
        public NV_HDR_CAPS_DV dv_static_metadata;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 8)]
    public struct NV_HDR_CAPS_V1              // nvapi.h:7938-7967 起，sizeof=36（34 向上补到 4 的倍数）
    {
        public uint version;
        public uint flags;
        public int static_metadata_descriptor_id;
        public NV_HDR_CAPS_DISPLAY_DATA display_data;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 8)]
    public struct NV_COLOR_DATA_INNER         // nvapi.h:7908-7916，3×NvU8 + 填充 + 3×enum = 16 B
    {
        public byte colorFormat;
        public byte colorimetry;
        public byte dynamicRange;
        public int bpc;                       // NV_BPC 是 4 字节 enum
        public int colorSelectionPolicy;
        public int depth;                     // NV_DESKTOP_COLOR_DEPTH
    }

    [StructLayout(LayoutKind.Sequential, Pack = 8)]
    public struct NV_COLOR_DATA_V5            // nvapi.h:7903-7917，sizeof=24
    {
        public uint version;
        public ushort size;                   // ★ 必须填 sizeof(NV_COLOR_DATA)，ColorControl 独有
        public byte cmd;                      // NV_COLOR_CMD：GET=1 SET=2 IS_SUPPORTED=3 GET_DEFAULT=4
        public NV_COLOR_DATA_INNER data;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 8)]
    public struct NV_SCANOUT_INTENSITY_STATE  // nvapi.h:3797-3801，sizeof=8
    {
        public uint version;
        public uint bEnabled;
    }

    // ===== 统一的返回容器（PowerShell 直接取字段，不用解析字符串）=====
    public class NvOut
    {
        public int Status = int.MinValue;     // NvAPI_Status；int.MinValue 表示根本没调到驱动
        public bool Available = true;         // false = 接口 ID 没解析到（驱动太老 / 该平台无此调用）
        public string Message = "";           // 托管侧说明或异常文本
        public object Data;                   // 装箱的结构体 / 列表 / 整数
        public string Text;                   // 附加可读信息
        public int SizeUsed = -1;             // 本次实际使用的结构体字节数，用于和手算值对账
    }

    static T Bind<T>(uint id, string name) where T : class
    {
        IntPtr p = nvapi_QueryInterface(id);
        if (p == IntPtr.Zero) { Missing.Add(name + "(0x" + id.ToString("x8") + ")"); return null; }
        return Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T;
    }

    static uint Ver<T>(int n) { return (uint)(Marshal.SizeOf(typeof(T)) | (n << 16)); }  // 等价于 MAKE_NVAPI_VERSION

    static string ReadUniBounded(IntPtr p, int maxChars)
    {
        StringBuilder sb = new StringBuilder(maxChars);
        for (int i = 0; i < maxChars; i++)
        {
            char c = (char)Marshal.ReadInt16(p, i * 2);
            if (c == '\0') break;
            sb.Append(c);
        }
        return sb.ToString();
    }

    static float RdF(IntPtr p, int offset)
    {
        byte[] b = new byte[4];
        for (int i = 0; i < 4; i++) b[i] = Marshal.ReadByte(p, offset + i);
        return BitConverter.ToSingle(b, 0);
    }
    static float RdF(IntPtr p) { return RdF(p, 0); }

    static uint Rd32(IntPtr p) { return unchecked((uint)Marshal.ReadInt32(p)); }
    static uint Rd32(IntPtr p, int offset) { return unchecked((uint)Marshal.ReadInt32(p, offset)); }

    static string ReadAnsiBounded(IntPtr p, int maxBytes)
    {
        StringBuilder sb = new StringBuilder(maxBytes);
        for (int i = 0; i < maxBytes; i++)
        {
            byte b = Marshal.ReadByte(p, i);
            if (b == 0) break;
            sb.Append((char)b);
        }
        return sb.ToString();
    }

    // ===== 生命周期 =====
    public static NvOut Init(string dllPath)
    {
        NvOut o = new NvOut();
        try
        {
            if (!string.IsNullOrEmpty(dllPath))
            {
                IntPtr h = LoadLibraryW(dllPath);
                if (h == IntPtr.Zero) { o.Message = "LoadLibraryW 失败（Win32Error=" + Marshal.GetLastWin32Error() + "）：" + dllPath; return o; }
            }
            fInit = Bind<D_Init>(ID_Initialize, "NvAPI_Initialize");
            fDriverVersion = Bind<D_GetDriverVersion>(ID_SYS_GetDriverAndBranchVersion, "NvAPI_SYS_GetDriverAndBranchVersion");
            fEnumPhysGpus = Bind<D_EnumPhysGpus>(ID_EnumPhysicalGPUs, "NvAPI_EnumPhysicalGPUs");
            fConnectedDisplayIds = Bind<D_GetConnectedDisplayIds>(ID_GPU_GetConnectedDisplayIds, "NvAPI_GPU_GetConnectedDisplayIds");
            fEnumDisplayHandle = Bind<D_EnumDisplayHandle>(ID_EnumNvidiaDisplayHandle, "NvAPI_EnumNvidiaDisplayHandle");
            fAssocDisplayName = Bind<D_GetAssocDisplayName>(ID_GetAssociatedNvidiaDisplayName, "NvAPI_GetAssociatedNvidiaDisplayName");
            fDisplayIdByName = Bind<D_GetDisplayIdByName>(ID_DISP_GetDisplayIdByDisplayName, "NvAPI_DISP_GetDisplayIdByDisplayName");
            fHdrCapabilities = Bind<D_ByDispIdBuf>(ID_Disp_GetHdrCapabilities, "NvAPI_Disp_GetHdrCapabilities");
            fHdrColorControl = Bind<D_ByDispIdBuf>(ID_Disp_HdrColorControl, "NvAPI_Disp_HdrColorControl");
            fGetColorimetry = Bind<D_ByDispIdBuf>(ID_Disp_GetColorimetry, "NvAPI_Disp_GetColorimetry");
            fColorControl = Bind<D_ByDispIdBuf>(ID_Disp_ColorControl, "NvAPI_Disp_ColorControl");
            fGetOutputMode = Bind<D_ByDispIdInt>(ID_Disp_GetOutputMode, "NvAPI_Disp_GetOutputMode");
            fGetToneMapping = Bind<D_ByDispIdInt>(ID_Disp_GetHdrToneMapping, "NvAPI_Disp_GetHdrToneMapping");
            fGetScanoutComp = Bind<D_GetScanoutComp>(ID_GPU_GetScanoutCompositionParameter, "NvAPI_GPU_GetScanoutCompositionParameter");
            fGetScanoutIntensityState = Bind<D_ByDispIdBuf>(ID_GPU_GetScanoutIntensityState, "NvAPI_GPU_GetScanoutIntensityState");
            fDrsCreate = Bind<D_DrsCreateSession>(ID_DRS_CreateSession, "NvAPI_DRS_CreateSession");
            fDrsLoad = Bind<D_DrsSession>(ID_DRS_LoadSettings, "NvAPI_DRS_LoadSettings");
            fDrsDestroy = Bind<D_DrsSession>(ID_DRS_DestroySession, "NvAPI_DRS_DestroySession");
            fDrsBase = Bind<D_DrsGetBaseProfile>(ID_DRS_GetBaseProfile, "NvAPI_DRS_GetBaseProfile");
            fDrsCurGlobal = Bind<D_DrsGetBaseProfile>(ID_DRS_GetCurrentGlobalProfile, "NvAPI_DRS_GetCurrentGlobalProfile");
            fDrsEnumIds = Bind<D_DrsEnumSettingIds>(ID_DRS_EnumAvailableSettingIds, "NvAPI_DRS_EnumAvailableSettingIds");
            fDrsNameFromId = Bind<D_DrsNameFromId>(ID_DRS_GetSettingNameFromId, "NvAPI_DRS_GetSettingNameFromId");
            fDrsEnumSettings = Bind<D_DrsEnumSettings>(ID_DRS_EnumSettings, "NvAPI_DRS_EnumSettings");
            fDrsGetSetting = Bind<D_DrsGetSetting>(ID_DRS_GetSetting, "NvAPI_DRS_GetSetting");
            fDrsSetSetting = Bind<D_DrsSetSetting>(ID_DRS_SetSetting, "NvAPI_DRS_SetSetting");

            if (fInit == null) { o.Message = "nvapi_QueryInterface 取不到 NvAPI_Initialize，nvapi64.dll 可能不是驱动版本"; return o; }
            int st = fInit();
            o.Status = st;
            if (st != 0) { o.Message = "NvAPI_Initialize 返回 " + st; return o; }
            Initialized = true;

            if (fDriverVersion != null)
            {
                uint dv = 0; StringBuilder br = new StringBuilder(NVAPI_SHORT_STRING_MAX);
                int s2 = fDriverVersion(ref dv, br);
                o.Text = (s2 == 0) ? (dv.ToString() + "|" + br.ToString()) : ("驱动版本查询失败 status=" + s2);
            }
            o.Message = o.Message ?? "";
        }
        catch (Exception ex) { o.Message = "初始化异常：" + ex.GetType().Name + " " + ex.Message; }
        return o;
    }

    public static string[] MissingInterfaces() { return Missing.ToArray(); }

    // ===== 布局自检：把 Marshal.SizeOf 的结果交出来和 nvapi_structs.md 的手算值对账 =====
    public static string[] SelfCheckSizes()
    {
        return new string[] {
            "NV_GPU_DISPLAYIDS=" + Marshal.SizeOf(typeof(NV_GPU_DISPLAYIDS)) + "|expect=16",
            "NV_HDR_COLOR_DATA_V2=" + Marshal.SizeOf(typeof(NV_HDR_COLOR_DATA_V2)) + "|expect=52",
            "NV_DISPLAY_COLORIMETRY_V1=" + Marshal.SizeOf(typeof(NV_DISPLAY_COLORIMETRY_V1)) + "|expect=52",
            "NV_HDR_CAPS_V3=" + Marshal.SizeOf(typeof(NV_HDR_CAPS_V3)) + "|expect=64",
            "NV_HDR_CAPS_V2=" + Marshal.SizeOf(typeof(NV_HDR_CAPS_V2)) + "|expect=60",
            "NV_HDR_CAPS_V1=" + Marshal.SizeOf(typeof(NV_HDR_CAPS_V1)) + "|expect=36",
            "NV_COLOR_DATA_V5=" + Marshal.SizeOf(typeof(NV_COLOR_DATA_V5)) + "|expect=24",
            "NV_COLOR_DATA_INNER=" + Marshal.SizeOf(typeof(NV_COLOR_DATA_INNER)) + "|expect=16",
            "NV_ST2086_BLOCK=" + Marshal.SizeOf(typeof(NV_ST2086_BLOCK)) + "|expect=24",
            "NV_HDR_CAPS_DISPLAY_DATA=" + Marshal.SizeOf(typeof(NV_HDR_CAPS_DISPLAY_DATA)) + "|expect=22",
            "NV_HDR_CAPS_DV=" + Marshal.SizeOf(typeof(NV_HDR_CAPS_DV)) + "|expect=24",
            "NV_SCANOUT_INTENSITY_STATE=" + Marshal.SizeOf(typeof(NV_SCANOUT_INTENSITY_STATE)) + "|expect=8",
            // DRS 结构体不走 StructToPtr，但偏移常量表必须自证：OFF_DRS_CURRENT + 4100 应等于 12320
            "DRS_SETTING_SIZE=" + DRS_SETTING_SIZE + "|expect=12320",
            "DRS_OFF_CURRENT=" + OFF_DRS_CURRENT + "|expect=8220",
            "DRS_OFF_ID=" + OFF_DRS_ID + "|expect=4100"
        };
    }

    // ===== 枚举 displayId =====
    public class DispInfo
    {
        public uint DisplayId;
        public string Name = "";
        public int ConnectorType;
        public bool IsConnected, IsActive, IsOSVisible, IsPhysicallyConnected, IsMultiStreamRootNode, IsCluster, IsDynamic;
        public IntPtr GpuHandle;
    }

    public static NvOut EnumDisplays()
    {
        NvOut o = new NvOut();
        if (fEnumPhysGpus == null || fConnectedDisplayIds == null) { o.Available = false; o.Message = "枚举接口未解析到"; return o; }
        try
        {
            IntPtr[] gpus = new IntPtr[NVAPI_MAX_PHYSICAL_GPUS];
            uint cnt = 0;
            int st = fEnumPhysGpus(gpus, ref cnt);
            o.Status = st;
            if (st != 0) { o.Message = "NvAPI_EnumPhysicalGPUs status=" + st; return o; }
            List<DispInfo> list = new List<DispInfo>();
            for (int g = 0; g < cnt; g++)
            {
                if (gpus[g] == IntPtr.Zero) continue;
                uint n = 0;
                int s1 = fConnectedDisplayIds(gpus[g], IntPtr.Zero, ref n, 0);   // 第一次：取数量
                if (s1 != 0 && s1 != -174) { continue; }                        // -174 INSUFFICIENT_BUFFER 是这类接口的正常信号
                if (n == 0) continue;                                           // 官方文档：count==0 就不要发第二次
                int size = Marshal.SizeOf(typeof(NV_GPU_DISPLAYIDS));
                IntPtr buf = Marshal.AllocHGlobal((int)n * size + TAIL_SLACK);
                try
                {
                    for (uint i = 0; i < n; i++)
                    {
                        NV_GPU_DISPLAYIDS d = new NV_GPU_DISPLAYIDS();
                        d.version = Ver<NV_GPU_DISPLAYIDS>(3);                  // ★ 宏名叫 VER2 但版本号是 3（nvapi.h:1961）
                        Marshal.StructureToPtr(d, IntPtr.Add(buf, (int)i * size), false);
                    }
                    int s2 = fConnectedDisplayIds(gpus[g], buf, ref n, 0);       // 第二次：填数据
                    if (s2 != 0) { o.Message = "GetConnectedDisplayIds status=" + s2; continue; }
                    for (uint i = 0; i < n; i++)
                    {
                        NV_GPU_DISPLAYIDS d = (NV_GPU_DISPLAYIDS)Marshal.PtrToStructure(IntPtr.Add(buf, (int)i * size), typeof(NV_GPU_DISPLAYIDS));
                        DispInfo info = new DispInfo();
                        info.DisplayId = d.displayId;
                        info.ConnectorType = d.connectorType;
                        info.GpuHandle = gpus[g];
                        uint b = d.bitField;
                        info.IsDynamic = (b & 1u) != 0;
                        info.IsMultiStreamRootNode = ((b >> 1) & 1u) != 0;
                        info.IsActive = ((b >> 2) & 1u) != 0;
                        info.IsCluster = ((b >> 3) & 1u) != 0;
                        info.IsOSVisible = ((b >> 4) & 1u) != 0;
                        info.IsConnected = ((b >> 6) & 1u) != 0;
                        info.IsPhysicallyConnected = ((b >> 17) & 1u) != 0;
                        list.Add(info);
                    }
                }
                finally { Marshal.FreeHGlobal(buf); }
            }
            // 补名字：句柄枚举 → GetAssociatedNvidiaDisplayName，再用 GetDisplayIdByDisplayName 反查 displayId 交叉核对
            if (fEnumDisplayHandle != null && fAssocDisplayName != null)
            {
                for (uint k = 0; k < 16; k++)
                {
                    IntPtr dh;
                    int s3 = fEnumDisplayHandle(k, out dh);
                    if (s3 != 0) break;                                          // -7 END_ENUMERATION 或句柄耗尽
                    StringBuilder nm = new StringBuilder(NVAPI_SHORT_STRING_MAX);
                    int s4 = fAssocDisplayName(dh, nm);
                    if (s4 != 0) continue;
                    string name = nm.ToString();
                    uint id = 0;
                    if (fDisplayIdByName != null) { int s5 = fDisplayIdByName(name, out id); if (s5 != 0) id = 0; }
                    bool matched = false;
                    foreach (DispInfo di in list)
                    {
                        if (di.DisplayId == id && id != 0) { di.Name = name; matched = true; break; }
                    }
                    if (!matched && id != 0)
                    {
                        DispInfo extra = new DispInfo();
                        extra.DisplayId = id; extra.Name = name; extra.IsOSVisible = true;
                        list.Add(extra);
                    }
                }
            }
            o.Data = list;
        }
        catch (Exception ex) { o.Message = "枚举异常：" + ex.GetType().Name + " " + ex.Message; }
        return o;
    }

    // ===== 只读探测 =====
    public static NvOut GetColorimetry(uint displayId)
    {
        NvOut o = new NvOut();
        if (fGetColorimetry == null) { o.Available = false; o.Message = "NvAPI_Disp_GetColorimetry 未解析到（该接口自 R580 起才有）"; return o; }
        int size = Marshal.SizeOf(typeof(NV_DISPLAY_COLORIMETRY_V1));
        IntPtr buf = Marshal.AllocHGlobal(size + TAIL_SLACK);
        try
        {
            for (int i = 0; i < size + TAIL_SLACK; i++) Marshal.WriteByte(buf, i, 0);
            NV_DISPLAY_COLORIMETRY_V1 c = new NV_DISPLAY_COLORIMETRY_V1();
            c.version = Ver<NV_DISPLAY_COLORIMETRY_V1>(1);
            Marshal.StructureToPtr(c, buf, false);
            o.Status = fGetColorimetry(displayId, buf);
            o.SizeUsed = size;
            if (o.Status == 0)
                o.Data = (NV_DISPLAY_COLORIMETRY_V1)Marshal.PtrToStructure(buf, typeof(NV_DISPLAY_COLORIMETRY_V1));
        }
        catch (Exception ex) { o.Message = ex.GetType().Name + " " + ex.Message; }
        finally { Marshal.FreeHGlobal(buf); }
        return o;
    }

    public static NvOut GetHdrCapabilities(uint displayId)
    {
        NvOut o = new NvOut();
        if (fHdrCapabilities == null) { o.Available = false; o.Message = "NvAPI_Disp_GetHdrCapabilities 未解析到"; return o; }
        // 版本降级：V3 → V2 → V1。驱动不认会返 -9 INCOMPATIBLE_STRUCT_VERSION，不会写坏内存。
        Type[] types = new Type[] { typeof(NV_HDR_CAPS_V3), typeof(NV_HDR_CAPS_V2), typeof(NV_HDR_CAPS_V1) };
        int[] vers = new int[] { 3, 2, 1 };
        for (int t = 0; t < types.Length; t++)
        {
            int size = Marshal.SizeOf(types[t]);
            IntPtr buf = Marshal.AllocHGlobal(size + TAIL_SLACK);
            try
            {
                for (int i = 0; i < size + TAIL_SLACK; i++) Marshal.WriteByte(buf, i, 0);
                object z = Activator.CreateInstance(types[t]);
                uint ver = (uint)(size | (vers[t] << 16));
                Marshal.StructureToPtr(z, buf, false);
                int off = 0;
                Marshal.WriteInt32(buf, off, unchecked((int)ver));
                int st = fHdrCapabilities(displayId, buf);
                o.Status = st;
                if (st == 0)
                {
                    o.SizeUsed = size; o.Text = "V" + vers[t];
                    o.Data = Marshal.PtrToStructure(buf, types[t]);
                    return o;
                }
                if (st != -9 && st != -5) return o;      // 只有版本/参数问题才降级重试
            }
            catch (Exception ex) { o.Message = ex.GetType().Name + " " + ex.Message; return o; }
            finally { Marshal.FreeHGlobal(buf); }
        }
        o.Message = "V3/V2/V1 全部被驱动拒绝（最后一次 status=" + o.Status + "）";
        return o;
    }

    public static NvOut GetHdrColorData(uint displayId)
    {
        NvOut o = new NvOut();
        if (fHdrColorControl == null) { o.Available = false; o.Message = "NvAPI_Disp_HdrColorControl 未解析到"; return o; }
        int size = Marshal.SizeOf(typeof(NV_HDR_COLOR_DATA_V2));
        IntPtr buf = Marshal.AllocHGlobal(size + TAIL_SLACK);
        try
        {
            for (int i = 0; i < size + TAIL_SLACK; i++) Marshal.WriteByte(buf, i, 0);
            NV_HDR_COLOR_DATA_V2 h = new NV_HDR_COLOR_DATA_V2();
            h.version = Ver<NV_HDR_COLOR_DATA_V2>(2);
            h.cmd = 0;                                     // NV_HDR_CMD_GET
            Marshal.StructureToPtr(h, buf, false);
            o.Status = fHdrColorControl(displayId, buf);
            o.SizeUsed = size;
            if (o.Status == 0)
                o.Data = (NV_HDR_COLOR_DATA_V2)Marshal.PtrToStructure(buf, typeof(NV_HDR_COLOR_DATA_V2));
        }
        catch (Exception ex) { o.Message = ex.GetType().Name + " " + ex.Message; }
        finally { Marshal.FreeHGlobal(buf); }
        return o;
    }

    // 写入原语：把整个结构体原样交给驱动。调用方负责门禁与恢复，本函数不做任何策略判断。
    public static NvOut SetHdrColorDataRaw(uint displayId, object boxed)
    {
        NvOut o = new NvOut();
        if (fHdrColorControl == null) { o.Available = false; o.Message = "NvAPI_Disp_HdrColorControl 未解析到"; return o; }
        NV_HDR_COLOR_DATA_V2 h = (NV_HDR_COLOR_DATA_V2)boxed;
        int size = Marshal.SizeOf(typeof(NV_HDR_COLOR_DATA_V2));
        IntPtr buf = Marshal.AllocHGlobal(size + TAIL_SLACK);
        try
        {
            for (int i = 0; i < size + TAIL_SLACK; i++) Marshal.WriteByte(buf, i, 0);
            h.version = Ver<NV_HDR_COLOR_DATA_V2>(2);
            h.cmd = 1;                                     // NV_HDR_CMD_SET
            Marshal.StructureToPtr(h, buf, false);
            o.Status = fHdrColorControl(displayId, buf);
            o.SizeUsed = size;
            // 回读，让调用方能自证“写进去的确实是这个值”
            NvOut back = GetHdrColorData(displayId);
            o.Data = back.Data;
            if (back.Status != 0) o.Message = "SET 后回读失败 status=" + back.Status;
        }
        catch (Exception ex) { o.Message = ex.GetType().Name + " " + ex.Message; }
        finally { Marshal.FreeHGlobal(buf); }
        return o;
    }

    public static NvOut GetColorData(uint displayId)
    {
        NvOut o = new NvOut();
        if (fColorControl == null) { o.Available = false; o.Message = "NvAPI_Disp_ColorControl 未解析到"; return o; }
        int size = Marshal.SizeOf(typeof(NV_COLOR_DATA_V5));
        IntPtr buf = Marshal.AllocHGlobal(size + TAIL_SLACK);
        try
        {
            for (int i = 0; i < size + TAIL_SLACK; i++) Marshal.WriteByte(buf, i, 0);
            NV_COLOR_DATA_V5 c = new NV_COLOR_DATA_V5();
            c.version = Ver<NV_COLOR_DATA_V5>(5);
            c.size = (ushort)size;                          // ★ 官方样例要求填 sizeof
            c.cmd = 1;                                      // NV_COLOR_CMD_GET
            Marshal.StructureToPtr(c, buf, false);
            o.Status = fColorControl(displayId, buf);
            o.SizeUsed = size;
            if (o.Status == 0)
                o.Data = (NV_COLOR_DATA_V5)Marshal.PtrToStructure(buf, typeof(NV_COLOR_DATA_V5));
        }
        catch (Exception ex) { o.Message = ex.GetType().Name + " " + ex.Message; }
        finally { Marshal.FreeHGlobal(buf); }
        return o;
    }

    public static NvOut GetOutputMode(uint displayId)
    {
        NvOut o = new NvOut();
        if (fGetOutputMode == null) { o.Available = false; o.Message = "NvAPI_Disp_GetOutputMode 未解析到"; return o; }
        int v = 0;
        try { o.Status = fGetOutputMode(displayId, ref v); o.Data = v; }
        catch (Exception ex) { o.Message = ex.GetType().Name + " " + ex.Message; }
        return o;
    }

    public static NvOut GetToneMapping(uint displayId)
    {
        NvOut o = new NvOut();
        if (fGetToneMapping == null) { o.Available = false; o.Message = "NvAPI_Disp_GetHdrToneMapping 未解析到"; return o; }
        int v = 0;
        try { o.Status = fGetToneMapping(displayId, ref v); o.Data = v; }
        catch (Exception ex) { o.Message = ex.GetType().Name + " " + ex.Message; }
        return o;
    }

    // Scanout 系接口官方注释明写 “or only supported on selected GPUs”，先 GET 探测再谈可用性
    public static NvOut ProbeScanout(uint displayId)
    {
        NvOut o = new NvOut();
        Dictionary<string, object> r = new Dictionary<string, object>();
        if (fGetScanoutComp != null)
        {
            int val = 0; float gamma = 0f;
            try
            {
                int st = fGetScanoutComp(displayId, 1 /*SCANOUT_INTENSITY_METHOD*/, ref val, ref gamma);
                r["CompStatus"] = st; r["CompValue"] = val; r["Gamma"] = gamma;
                o.Status = st;
            }
            catch (Exception ex) { r["CompError"] = ex.Message; }
        }
        else { r["CompAvailable"] = false; o.Available = false; }
        if (fGetScanoutIntensityState != null)
        {
            int size = Marshal.SizeOf(typeof(NV_SCANOUT_INTENSITY_STATE));
            IntPtr buf = Marshal.AllocHGlobal(size + TAIL_SLACK);
            try
            {
                for (int i = 0; i < size + TAIL_SLACK; i++) Marshal.WriteByte(buf, i, 0);
                NV_SCANOUT_INTENSITY_STATE s = new NV_SCANOUT_INTENSITY_STATE();
                s.version = Ver<NV_SCANOUT_INTENSITY_STATE>(1);
                Marshal.StructureToPtr(s, buf, false);
                int st = fGetScanoutIntensityState(displayId, buf);
                NV_SCANOUT_INTENSITY_STATE back = (NV_SCANOUT_INTENSITY_STATE)Marshal.PtrToStructure(buf, typeof(NV_SCANOUT_INTENSITY_STATE));
                r["IntensityStatus"] = st; r["IntensityEnabled"] = back.bEnabled; r["IntensitySize"] = size;
            }
            catch (Exception ex) { r["IntensityError"] = ex.Message; }
            finally { Marshal.FreeHGlobal(buf); }
        }
        else { r["IntensityAvailable"] = false; }
        o.Data = r;
        return o;
    }

    // ===== DRS：驱动实际暴露的 setting 可运行时自枚举（开源头文件里没有的私有项也会列出来）=====
    // NVDRS_SETTING_V1 是 pack(4) 的 12320 字节巨结构，含两个 4100 字节的 union。
    // 这里刻意**手工按偏移读写**，不用 StructureToPtr：union 的托管映射容易在尺寸上出错，
    // 而偏移量是从 nvapi.h:24606-24638 逐字段算出来的，出错只会读到错值，不会写坏结构体。
    const int DRS_NAME_BYTES = NVAPI_UNICODE_STRING_MAX * 2;         // 4096
    const int DRS_UNION_BYTES = 4 + NVAPI_BINARY_DATA_MAX;           // 4100
    const int OFF_DRS_VERSION = 0;
    const int OFF_DRS_NAME = 4;
    const int OFF_DRS_ID = OFF_DRS_NAME + DRS_NAME_BYTES;            // 4100
    const int OFF_DRS_TYPE = OFF_DRS_ID + 4;                         // 4104
    const int OFF_DRS_LOCATION = OFF_DRS_TYPE + 4;                   // 4108
    const int OFF_DRS_IS_PREDEF = OFF_DRS_LOCATION + 4;              // 4112
    const int OFF_DRS_PREDEF_VALID = OFF_DRS_IS_PREDEF + 4;          // 4116
    const int OFF_DRS_PREDEF = OFF_DRS_PREDEF_VALID + 4;             // 4120
    const int OFF_DRS_CURRENT = OFF_DRS_PREDEF + DRS_UNION_BYTES;    // 8220
    public static readonly int DRS_SETTING_SIZE = OFF_DRS_CURRENT + DRS_UNION_BYTES;  // 12320

    public class DrsInfo
    {
        public uint Id;
        public string Name = "";
        public int Type;
        public string TypeName = "";
        public int Location;
        public string LocationName = "";
        public bool IsUserValue;
        public string Value = "";
        public string Predefined = "";
    }

    static string DrsTypeName(int t)
    {
        switch (t)
        {
            case 0: return "DWORD";
            case 1: return "BINARY";
            case 2: return "STRING";
            case 3: return "WSTRING";
            case 4: return "QWORD";
            case 5: return "FLOAT";
            default: return "?" + t;
        }
    }
    static string DrsLocName(int l)
    {
        switch (l)
        {
            case 0: return "当前profile";
            case 1: return "全局profile";
            case 2: return "基础profile";
            case 3: return "默认profile";
            default: return "?" + l;
        }
    }
    static string DrsReadValue(IntPtr base_, int offset, int type)
    {
        IntPtr p = IntPtr.Add(base_, offset);
        try
        {
            switch (type)
            {
                case 0: return Rd32(p).ToString() + " (0x" + Rd32(p).ToString("X8") + ")";
                case 1:
                    uint len = Rd32(p);
                    if (len > NVAPI_BINARY_DATA_MAX) len = NVAPI_BINARY_DATA_MAX;
                    byte[] b = new byte[len];
                    Marshal.Copy(IntPtr.Add(p, 4), b, 0, (int)len);
                    StringBuilder hex = new StringBuilder((int)len * 3);
                    for (int i = 0; i < b.Length; i++) { hex.Append(b[i].ToString("X2")); hex.Append(' '); }
                    return "len=" + len + " " + hex.ToString().Trim();
                case 2: return "\"" + ReadAnsiBounded(p, NVAPI_BINARY_DATA_MAX) + "\"";
                case 3: return "\"" + ReadUniBounded(p, NVAPI_UNICODE_STRING_MAX) + "\"";
                case 4: return Marshal.ReadInt64(p).ToString();
                case 5: return RdF(p).ToString("R");
                default: return "?";
            }
        }
        catch (Exception ex) { return "读取失败:" + ex.Message; }
    }

    static IntPtr DrsOpen(out NvOut err)
    {
        err = new NvOut();
        if (fDrsCreate == null || fDrsLoad == null || fDrsBase == null)
        { err.Message = "DRS 会话接口未解析到"; return IntPtr.Zero; }
        IntPtr sess = IntPtr.Zero;
        int st = fDrsCreate(out sess);
        if (st != 0 || sess == IntPtr.Zero) { err.Message = "DRS_CreateSession status=" + st; return IntPtr.Zero; }
        st = fDrsLoad(sess);
        if (st != 0) { fDrsDestroy(sess); err.Message = "DRS_LoadSettings status=" + st; return IntPtr.Zero; }
        return sess;
    }

    public static NvOut DrsEnumSettingIds()
    {
        NvOut o = new NvOut();
        if (fDrsEnumIds == null) { o.Available = false; o.Message = "NvAPI_DRS_EnumAvailableSettingIds 未解析到"; return o; }
        uint cap = 4096;
        IntPtr buf = Marshal.AllocHGlobal((int)cap * 4);
        try
        {
            uint n = cap;
            int st = fDrsEnumIds(buf, ref n);
            o.Status = st;
            if (st != 0 && st != -7) { o.Message = "EnumAvailableSettingIds status=" + st; return o; }
            // -7 END_ENUMERATION 表示容量不够（官方 25239），翻倍重试一次
            if (st == -7)
            {
                cap = 16384;
                Marshal.FreeHGlobal(buf); buf = Marshal.AllocHGlobal((int)cap * 4);
                n = cap;
                st = fDrsEnumIds(buf, ref n);
                o.Status = st;
                if (st != 0) { o.Message = "重试后 status=" + st; return o; }
            }
            List<uint> ids = new List<uint>();
            for (uint i = 0; i < n; i++) ids.Add(Rd32(buf, (int)i * 4));
            o.Data = ids;
            o.Text = "共 " + ids.Count + " 项";
        }
        catch (Exception ex) { o.Message = ex.GetType().Name + " " + ex.Message; }
        finally { Marshal.FreeHGlobal(buf); }
        return o;
    }

    public static NvOut DrsNameFromId(uint settingId)
    {
        NvOut o = new NvOut();
        if (fDrsNameFromId == null) { o.Available = false; o.Message = "NvAPI_DRS_GetSettingNameFromId 未解析到"; return o; }
        IntPtr buf = Marshal.AllocHGlobal(DRS_NAME_BYTES + 4);
        try
        {
            for (int i = 0; i < DRS_NAME_BYTES + 4; i++) Marshal.WriteByte(buf, i, 0);
            o.Status = fDrsNameFromId(settingId, buf);
            if (o.Status == 0) o.Data = ReadUniBounded(buf, NVAPI_UNICODE_STRING_MAX);
        }
        catch (Exception ex) { o.Message = ex.GetType().Name + " " + ex.Message; }
        finally { Marshal.FreeHGlobal(buf); }
        return o;
    }

    // 列出驱动暴露的全部 settingId 及名字。这条路**不依赖任何 profile，也不依赖外接屏在位**，
    // 所以它是断屏时唯一能推进取证的线索。
    public static NvOut DrsAllNames()
    {
        NvOut o = new NvOut();
        NvOut ids = DrsEnumSettingIds();
        o.Status = ids.Status;
        if (ids.Status != 0 || ids.Data == null) { o.Message = "settingId 枚举失败：" + ids.Message; return o; }
        List<uint> idList = (List<uint>)ids.Data;
        List<DrsInfo> list = new List<DrsInfo>();
        int named = 0;
        foreach (uint id in idList)
        {
            DrsInfo d = new DrsInfo();
            d.Id = id;
            NvOut nm = DrsNameFromId(id);
            if (nm.Status == 0 && nm.Data != null) { d.Name = nm.Data.ToString(); named++; }
            else { d.Name = "(取名字失败 status=" + nm.Status + ")"; }
            list.Add(d);
        }
        o.Data = list;
        o.Text = "共 " + list.Count + " 个 settingId，其中 " + named + " 个取到名字";
        return o;
    }

    // EnumSettings 是批量式：count 入=数组容量，出=实际条数。
    // profileKind：0=基础 profile（驱动预定义的默认值都在这）1=当前全局 profile
    // 不提供 kind=2：NVAPI_DRS_GLOBAL_PROFILE 是 (NvDRSProfileHandle)-1 伪句柄，
    // 只对部分 DRS 调用合法；喂给 EnumSettings 会让驱动解引用无效指针 → AccessViolation（实测崩过）。
    public static NvOut DrsSnapshot(int profileKind)
    {
        NvOut o = new NvOut();
        if (profileKind != 0 && profileKind != 1) { o.Message = "profileKind 只接受 0 或 1（收到 " + profileKind + "）"; return o; }
        NvOut err;
        IntPtr sess = DrsOpen(out err);
        if (sess == IntPtr.Zero) { o.Message = err.Message; return o; }
        try
        {
            IntPtr profile = IntPtr.Zero;
            int st = 0;
            if (profileKind == 0) { st = fDrsBase(sess, out profile); }
            else
            {
                if (fDrsCurGlobal == null) { o.Message = "NvAPI_DRS_GetCurrentGlobalProfile 未解析到"; return o; }
                st = fDrsCurGlobal(sess, out profile);
            }
            o.Status = st;
            if (st != 0) { o.Message = "取 profile 句柄失败(kind=" + profileKind + ") status=" + st; return o; }
            if (profile == IntPtr.Zero) { o.Message = "profile 句柄为空(kind=" + profileKind + ")"; return o; }
            int size = DRS_SETTING_SIZE;
            uint cap = 64;
            // 余量：万一驱动的布局比头文件算的大，多写的字节落在这里而不是堆外（宁可读到错值也不能踩堆）
            IntPtr buf = Marshal.AllocHGlobal((int)cap * size + 65536);
            List<DrsInfo> list = new List<DrsInfo>();
            uint start = 0;
            uint ver = (uint)(size | (1 << 16));
            int lastStatus = 0;
            try
            {
                while (true)
                {
                    for (int i = 0; i < (int)cap * size + 65536; i++) Marshal.WriteByte(buf, i, 0);
                    // 每个数组元素的 version 必须先填好驱动才认；漏填是“返回 0 条”最常见的原因
                    for (uint i = 0; i < cap; i++) Marshal.WriteInt32(buf, (int)i * size + OFF_DRS_VERSION, unchecked((int)ver));
                    uint n = cap;
                    int s = fDrsEnumSettings(sess, profile, start, ref n, buf);
                    lastStatus = s;
                    if (s == -7) break;                       // END_ENUMERATION：startIndex 越界，正常终止
                    if (s != 0) { o.Message = "EnumSettings status=" + s + " at startIndex=" + start; o.Status = s; break; }
                    if (n == 0) break;
                    for (uint i = 0; i < n; i++)
                    {
                        IntPtr e = IntPtr.Add(buf, (int)i * size);
                        DrsInfo d = new DrsInfo();
                        d.Id = Rd32(e, OFF_DRS_ID);
                        d.Name = ReadUniBounded(IntPtr.Add(e, OFF_DRS_NAME), NVAPI_UNICODE_STRING_MAX);
                        if (d.Name == "") { NvOut nm = DrsNameFromId(d.Id); d.Name = (nm.Status == 0 && nm.Data != null) ? nm.Data.ToString() : ""; }
                        d.Type = Marshal.ReadInt32(e, OFF_DRS_TYPE);
                        d.TypeName = DrsTypeName(d.Type);
                        d.Location = Marshal.ReadInt32(e, OFF_DRS_LOCATION);
                        d.LocationName = DrsLocName(d.Location);
                        d.IsUserValue = Rd32(e, OFF_DRS_IS_PREDEF) == 0;
                        d.Value = DrsReadValue(e, OFF_DRS_CURRENT, d.Type);
                        if (Rd32(e, OFF_DRS_PREDEF_VALID) != 0)
                            d.Predefined = DrsReadValue(e, OFF_DRS_PREDEF, d.Type);
                        list.Add(d);
                    }
                    start += n;
                }
            }
            finally { Marshal.FreeHGlobal(buf); }
            o.Data = list;
            string kindName = (profileKind == 0 ? "基础profile" : "当前全局profile");
            if (list.Count == 0)
                o.Text = kindName + " 枚举到 0 条（最后一次 EnumSettings status=" + lastStatus + "，startIndex=" + start + "）";
            else
                o.Text = kindName + " 共 " + list.Count + " 条，结构体 " + size + " 字节";
        }
        catch (Exception ex) { o.Message = ex.GetType().Name + " " + ex.Message; }
        finally { fDrsDestroy(sess); }
        return o;
    }

    static DrsInfo ParseDrsEntry(IntPtr buf)
    {
        DrsInfo d = new DrsInfo();
        d.Id = Rd32(buf, OFF_DRS_ID);
        d.Name = ReadUniBounded(IntPtr.Add(buf, OFF_DRS_NAME), NVAPI_UNICODE_STRING_MAX);
        if (d.Name == "") { NvOut nm = DrsNameFromId(d.Id); d.Name = (nm.Status == 0 && nm.Data != null) ? nm.Data.ToString() : ""; }
        d.Type = Marshal.ReadInt32(buf, OFF_DRS_TYPE);
        d.TypeName = DrsTypeName(d.Type);
        d.Location = Marshal.ReadInt32(buf, OFF_DRS_LOCATION);
        d.LocationName = DrsLocName(d.Location);
        d.IsUserValue = Rd32(buf, OFF_DRS_IS_PREDEF) == 0;
        d.Value = DrsReadValue(buf, OFF_DRS_CURRENT, d.Type);
        if (Rd32(buf, OFF_DRS_PREDEF_VALID) != 0) d.Predefined = DrsReadValue(buf, OFF_DRS_PREDEF, d.Type);
        return d;
    }

    // 按 settingId 逐个精确读：EnumSettings 在驱动只返回 1 条，怀疑驱动未完全实现批量枚举。
    // GetSetting 是点查，用它把驱动暴露的全部 ID 过一遍，才能对 DRS 通道下最终结论。
    // 整个过程只开一次会话（每次 CreateSession+LoadSettings 都要读一遍设置库，点查 128 次会很慢）。
    public static NvOut DrsSweep(int profileKind)
    {
        NvOut o = new NvOut();
        if (profileKind != 0 && profileKind != 1) { o.Message = "profileKind 只接受 0 或 1"; return o; }
        NvOut ids = DrsEnumSettingIds();
        if (ids.Status != 0 || ids.Data == null) { o.Message = "settingId 枚举失败：" + ids.Message; return o; }
        List<uint> idList = (List<uint>)ids.Data;
        NvOut err;
        IntPtr sess = DrsOpen(out err);
        if (sess == IntPtr.Zero) { o.Message = err.Message; return o; }
        try
        {
            IntPtr profile = IntPtr.Zero;
            int st = (profileKind == 0) ? fDrsBase(sess, out profile) : fDrsCurGlobal(sess, out profile);
            if (st != 0 || profile == IntPtr.Zero) { o.Message = "取 profile 句柄失败 status=" + st; return o; }
            int size = DRS_SETTING_SIZE;
            IntPtr buf = Marshal.AllocHGlobal(size + 65536);
            List<DrsInfo> list = new List<DrsInfo>();
            uint ver = (uint)(size | (1 << 16));
            int okCount = 0, errCount = 0;
            int firstErr = 0; bool hasErr = false;
            try
            {
                foreach (uint id in idList)
                {
                    for (int i = 0; i < size; i++) Marshal.WriteByte(buf, i, 0);
                    Marshal.WriteInt32(buf, OFF_DRS_VERSION, unchecked((int)ver));
                    Marshal.WriteInt32(buf, OFF_DRS_ID, unchecked((int)id));
                    int s = fDrsGetSetting(sess, profile, id, buf);
                    if (s != 0) { errCount++; if (!hasErr) { firstErr = s; hasErr = true; } continue; }
                    list.Add(ParseDrsEntry(buf));
                    okCount++;
                }
            }
            finally { Marshal.FreeHGlobal(buf); }
            o.Data = list;
            o.Text = "点查 " + idList.Count + " 个 ID，读到 " + okCount + " 条，失败 " + errCount + " 条" +
                     (hasErr ? ("（首个失败 status=" + firstErr + "，多为该 profile 未定义此项）") : "");
        }
        catch (Exception ex) { o.Message = ex.GetType().Name + " " + ex.Message; }
        finally { fDrsDestroy(sess); }
        return o;
    }

    public static NvOut DrsGetSetting(uint settingId)
    {
        NvOut o = new NvOut();
        NvOut err;
        IntPtr sess = DrsOpen(out err);
        if (sess == IntPtr.Zero) { o.Message = err.Message; return o; }
        try
        {
            IntPtr profile = IntPtr.Zero;
            int st = fDrsBase(sess, out profile);
            if (st != 0) { o.Message = "GetBaseProfile status=" + st; return o; }
            IntPtr buf = Marshal.AllocHGlobal(DRS_SETTING_SIZE);
            try
            {
                for (int i = 0; i < DRS_SETTING_SIZE; i++) Marshal.WriteByte(buf, i, 0);
                Marshal.WriteInt32(buf, OFF_DRS_VERSION, DRS_SETTING_SIZE | (1 << 16));
                Marshal.WriteInt32(buf, OFF_DRS_ID, unchecked((int)settingId));
                int s = fDrsGetSetting(sess, profile, settingId, buf);
                o.Status = s;
                if (s != 0) return o;
                DrsInfo d = new DrsInfo();
                d.Id = settingId;
                d.Name = ReadUniBounded(IntPtr.Add(buf, OFF_DRS_NAME), NVAPI_UNICODE_STRING_MAX);
                if (d.Name == "") { NvOut nm = DrsNameFromId(settingId); d.Name = (nm.Status == 0 && nm.Data != null) ? nm.Data.ToString() : ""; }
                d.Type = Marshal.ReadInt32(buf, OFF_DRS_TYPE);
                d.TypeName = DrsTypeName(d.Type);
                d.Location = Marshal.ReadInt32(buf, OFF_DRS_LOCATION);
                d.LocationName = DrsLocName(d.Location);
                d.IsUserValue = Rd32(buf, OFF_DRS_IS_PREDEF) == 0;
                d.Value = DrsReadValue(buf, OFF_DRS_CURRENT, d.Type);
                if (Rd32(buf, OFF_DRS_PREDEF_VALID) != 0)
                    d.Predefined = DrsReadValue(buf, OFF_DRS_PREDEF, d.Type);
                o.Data = d;
            }
            finally { Marshal.FreeHGlobal(buf); }
        }
        catch (Exception ex) { o.Message = ex.GetType().Name + " " + ex.Message; }
        finally { fDrsDestroy(sess); }
        return o;
    }
}
'@

function Initialize-NvApi {
  <# 加载 nvapi64.dll、按 ID 解析函数指针、初始化 NvAPI。返回 @{Ok; Detail; DriverVersion; Branch; Missing} #>
  if ($script:NvApiReady) { return @{ Ok = $true; Detail = '已初始化'; DriverVersion = $script:DriverVersion; Branch = $script:Branch; Missing = @() } }
  $gate = Get-NvGateFlags
  if (-not $gate.Layout) { return @{ Ok = $false; Detail = "结构体门禁未通过：$($gate.Reason)。内置屏 WMI 不受影响，外接 HDR 屏暂时只能靠手动。"; Missing = @() } }
  $dll = Join-Path $env:SystemRoot 'System32\nvapi64.dll'
  if (-not (Test-Path -LiteralPath $dll)) { return @{ Ok = $false; Detail = '找不到 nvapi64.dll（System32）。确认 NVIDIA 驱动已安装。'; Missing = @() } }
  if (-not $script:TypeAdded) {
    try {
      Add-Type -TypeDefinition $NvApiCSharp -ReferencedAssemblies @('System', 'System.Core') -ErrorAction Stop
      $script:TypeAdded = $true
    } catch {
      return @{ Ok = $false; Detail = "编译 NvAPI 绑定失败：$($_.Exception.Message)"; Missing = @() }
    }
  }
  try {
    $o = [NvApiBridge]::Init($dll)
  } catch { return @{ Ok = $false; Detail = "Init 调用异常：$($_.Exception.Message)"; Missing = @() } }
  if ($o.Status -ne 0) {
    $why = Get-NvApiStatusText $o.Status
    if ($o.Message) { $why += " — $($o.Message)" }
    return @{ Ok = $false; Detail = "NvAPI_Initialize 失败：$why"; Missing = @() }
  }
  $script:NvApiReady = $true
  $script:DriverVersion = $null; $script:Branch = $null
  if ($o.Text) {
    $parts = "$($o.Text)".Split('|')
    if ($parts.Count -ge 1 -and $parts[0] -match '^\d+$') { $script:DriverVersion = [uint32]$parts[0] }
    if ($parts.Count -ge 2) { $script:Branch = $parts[1] }
  }
  $script:Missing = @([NvApiBridge]::MissingInterfaces())
  return @{ Ok = $true; Detail = "NvAPI 初始化成功（驱动版本 $script:DriverVersion，分支 $script:Branch）"; DriverVersion = $script:DriverVersion; Branch = $script:Branch; Missing = $script:Missing }
}

function Get-NvApiStatusText {
  param([int]$Code)
  # 数值逐条抄自 vendor/nvapi/nvapi_lite_common.h:264-428（已核对，非推测）
  $map = @{
    0     = 'NVAPI_OK 成功'
    -1    = 'NVAPI_ERROR 通用错误'
    -2    = 'NVAPI_LIBRARY_NOT_FOUND 加载不到 NVAPI 支持库'
    -3    = 'NVAPI_NO_IMPLEMENTATION 当前驱动未实现该调用'
    -4    = 'NVAPI_API_NOT_INITIALIZED 未成功调用 NvAPI_Initialize'
    -5    = 'NVAPI_INVALID_ARGUMENT 参数非法或为空'
    -6    = 'NVAPI_NVIDIA_DEVICE_NOT_FOUND 未发现驱动显示的 NVIDIA GPU'
    -7    = 'NVAPI_END_ENUMERATION 枚举结束（正常终止信号，不是错误）'
    -8    = 'NVAPI_INVALID_HANDLE 句柄无效'
    -9    = 'NVAPI_INCOMPATIBLE_STRUCT_VERSION 结构体版本不支持（version 字段的 size 或版本号错）'
    -10   = 'NVAPI_HANDLE_INVALIDATED 句柄失效（显示重配后需重新枚举）'
    -14   = 'NVAPI_INVALID_POINTER 无效指针'
    -100  = 'NVAPI_EXPECTED_LOGICAL_GPU_HANDLE 需要逻辑 GPU 句柄'
    -101  = 'NVAPI_EXPECTED_PHYSICAL_GPU_HANDLE 需要物理 GPU 句柄'
    -102  = 'NVAPI_EXPECTED_DISPLAY_HANDLE 需要显示句柄而非 displayId'
    -103  = 'NVAPI_INVALID_COMBINATION 参数组合无效'
    -104  = 'NVAPI_NOT_SUPPORTED GPU/驱动不支持该特性'
    -107  = 'NVAPI_INVALID_PERF_LEVEL 性能等级无效'
    -108  = 'NVAPI_DEVICE_BUSY 设备忙'
    -116  = 'NVAPI_ARGUMENT_EXCEED_MAX_SIZE 参数超出预期大小'
    -121  = 'NVAPI_DATA_NOT_FOUND 请求的数据不存在'
    -124  = 'NVAPI_REQUIRES_REBOOT 需重启生效'
    -134  = 'NVAPI_INVALID_CALL 调用无效（参数可能不是有效指针）'
    -136  = 'NVAPI_FUNCTION_NOT_FOUND 找不到该函数'
    -137  = 'NVAPI_INVALID_USER_PRIVILEGE 需要管理员权限'
    -150  = 'NVAPI_MODE_CHANGE_FAILED 模式切换失败'
    -158  = 'NVAPI_SET_NOT_ALLOWED 该设置不允许修改'
    -159  = 'NVAPI_ADVANCED_DISPLAY_TOPOLOGY_REQUIRED 高级显示拓扑下无法返回信息'
    -160  = 'NVAPI_SETTING_NOT_FOUND 找不到该 DRS 设置'
    -172  = 'NVAPI_DISPLAYCONFIG_VALIDATION_FAILED 显示拓扑无效'
    -174  = 'NVAPI_INSUFFICIENT_BUFFER 缓冲区不足'
    -175  = 'NVAPI_ACCESS_DENIED 无访问权限'
    -180  = 'NVAPI_INVALID_CONFIGURATION 当前状态下无法执行'
    -187  = 'NVAPI_INVALID_DISPLAY_ID displayId 无效或该显示器不支持当前操作'
    -204  = 'NVAPI_TIMING_NOT_SUPPORTED 时序不受支持'
    -207  = 'NVAPI_NO_CONNECTOR_FOUND GPU 上找不到连接器'
    -210  = 'NVAPI_NVIDIA_DISPLAY_NOT_FOUND NVIDIA GPU 上找不到该显示器'
    -231  = 'NVAPI_RESOURCE_IN_USE 资源被占用（SetOutputMode 的单应用独占限制）'
    -243  = 'NVAPI_INVALID_OUTPUT_WIRE_FORMAT 输出线格式无效（枚举最后一项）'
  }
  if ($null -eq $Code) { return '状态未知（接口未被调用）' }
  if ($Code -eq [int]::MinValue) { return '未调用到驱动' }
  if ($map.ContainsKey($Code)) { return $map[$Code] }
  return "未知状态码 $Code"
}

function Get-NvApiStructSelfCheck {
  <# 打印每个结构体的 Marshal.SizeOf 与手算期望值对账。布局错没错，这一步直接给证据。 #>
  if (-not $script:TypeAdded) { return @() }
  return @([NvApiBridge]::SelfCheckSizes())
}

function Get-NvApiDisplayInventory {
  <# 枚举 NvAPI 侧全部 displayId + 名字 + 连接位。返回数组 @{DisplayId;Name;IsConnected;IsActive;IsOSVisible;IsPhysicallyConnected;ConnectorType;ConnectorTypeName} #>
  if (-not $script:NvApiReady) { return @() }
  $o = [NvApiBridge]::EnumDisplays()
  if ($o.Status -ne 0 -or -not $o.Data) { Write-Verbose "EnumDisplays $($o.Status) $($o.Message)"; return @() }
  $connNames = @{ 0 = 'UNINITIALIZED'; 1 = 'VGA'; 2 = 'COMPONENT'; 3 = 'SVIDEO'; 4 = 'HDMI'; 5 = 'DVI'; 6 = 'LVDS'; 7 = 'DP'; 8 = 'COMPOSITE'; -1 = 'UNKNOWN' }
  $list = @()
  foreach ($d in $o.Data) {
    $ct = [int]$d.ConnectorType
    $list += [pscustomobject]@{
      DisplayId             = [uint32]$d.DisplayId
      Name                  = [string]$d.Name
      IsConnected           = [bool]$d.IsConnected
      IsActive              = [bool]$d.IsActive
      IsOSVisible           = [bool]$d.IsOSVisible
      IsPhysicallyConnected = [bool]$d.IsPhysicallyConnected
      ConnectorType         = $ct
      ConnectorTypeName     = $(if ($connNames.ContainsKey($ct)) { $connNames[$ct] } else { "?$ct" })
    }
  }
  # 一元逗号强制返回数组：PowerShell 会把单元素数组解包成裸对象，
  # 于是调用方 `$x.Count` 拿到的是**哈希表的键数**而不是元素数（实测踩过）。
  return ,$list
}

function Get-NvColorimetry {
  param([uint32]$DisplayId)
  <# 读 NV_DISPLAY_COLORIMETRY_V1 —— 含滑块的物理量 hdrBrightnessLuminanceScalingFactor。纯只读。 #>
  if (-not $script:NvApiReady) { return @{ Ok = $false; Detail = 'NvAPI 未初始化' } }
  $o = [NvApiBridge]::GetColorimetry($DisplayId)
  if (-not $o.Available) { return @{ Ok = $false; Detail = "接口不可用：$($o.Message)" } }
  if ($o.Status -ne 0) { return @{ Ok = $false; Detail = "GetColorimetry $(Get-NvApiStatusText $o.Status)"; Status = $o.Status } }
  $c = $o.Data
  return @{
    Ok = $true; Status = 0; Size = $o.SizeUsed
    MinLuminance = [double]$c.min_luminance
    MaxFullFrameLuminance = [double]$c.max_full_frame_luminance
    MaxLuminance = [double]$c.max_luminance
    ScalingFactor = [double]$c.hdrBrightnessLuminanceScalingFactor
    RedX = [double]$c.red_primary_x; RedY = [double]$c.red_primary_y
    GreenX = [double]$c.green_primary_x; GreenY = [double]$c.green_primary_y
    BlueX = [double]$c.blue_primary_x; BlueY = [double]$c.blue_primary_y
    WhiteX = [double]$c.white_point_x; WhiteY = [double]$c.white_point_y
    Detail = "scalingFactor=$($c.hdrBrightnessLuminanceScalingFactor) 峰值=$($c.max_luminance) nits 满窗=$($c.max_full_frame_luminance) nits"
  }
}

function Get-NvHdrCapabilities {
  param([uint32]$DisplayId)
  if (-not $script:NvApiReady) { return @{ Ok = $false; Detail = 'NvAPI 未初始化' } }
  $o = [NvApiBridge]::GetHdrCapabilities($DisplayId)
  if (-not $o.Available) { return @{ Ok = $false; Detail = "接口不可用：$($o.Message)" } }
  if ($o.Status -ne 0) { return @{ Ok = $false; Status = $o.Status; Detail = "GetHdrCapabilities $(Get-NvApiStatusText $o.Status)" } }
  $c = $o.Data
  $dd = $c.display_data
  $bits = [uint32]$c.flags
  return @{
    Ok = $true; Status = 0; Version = $o.Text; Size = $o.SizeUsed
    isST2084EotfSupported        = [bool]($bits -band 1)
    isTraditionalHdrGammaSupported = [bool](($bits -shr 1) -band 1)
    isEdrSupported               = [bool](($bits -shr 2) -band 1)
    driverExpandDefaultHdrParameters = [bool](($bits -shr 3) -band 1)
    isTraditionalSdrGammaSupported = [bool](($bits -shr 4) -band 1)
    isDolbyVisionSupported       = [bool](($bits -shr 5) -band 1)
    isHdr10PlusSupported         = [bool](($bits -shr 6) -band 1)
    isHdr10PlusGamingSupported   = [bool](($bits -shr 7) -band 1)
    isNvidiaCertifiedDisplay     = [bool](($bits -shr 8) -band 1)
    ContentMaxLuminance = [int]$dd.desired_content_max_luminance
    ContentMinLuminance = [double]$dd.desired_content_min_luminance / 10000.0
    ContentMaxFall      = [int]$dd.desired_content_max_frame_average_luminance
    Prims = @([int]$dd.displayPrimary_x0, [int]$dd.displayPrimary_y0, [int]$dd.displayPrimary_x1, [int]$dd.displayPrimary_y1,
              [int]$dd.displayPrimary_x2, [int]$dd.displayPrimary_y2, [int]$dd.displayWhitePoint_x, [int]$dd.displayWhitePoint_y)
    Detail = "能力 $o.Text（$o.SizeUsed 字节）"
  }
}

function Get-NvHdrColorData {
  param([uint32]$DisplayId)
  if (-not $script:NvApiReady) { return @{ Ok = $false; Detail = 'NvAPI 未初始化' } }
  $o = [NvApiBridge]::GetHdrColorData($DisplayId)
  if (-not $o.Available) { return @{ Ok = $false; Detail = "接口不可用：$($o.Message)" } }
  if ($o.Status -ne 0) { return @{ Ok = $false; Status = $o.Status; Detail = "HdrColorControl(GET) $(Get-NvApiStatusText $o.Status)" } }
  $h = $o.Data; $m = $h.mastering_display_data
  return @{
    Ok = $true; Status = 0; Size = $o.SizeUsed; Raw = $h
    HdrMode = [int]$h.hdrMode
    DescriptorId = [int]$h.static_metadata_descriptor_id
    MaxMasteringLuminance = [int]$m.max_display_mastering_luminance
    MinMasteringLuminance = [double]$m.min_display_mastering_luminance / 10000.0
    MaxCLL = [int]$m.max_content_light_level
    MaxFALL = [int]$m.max_frame_average_light_level
    PrimX0 = [int]$m.displayPrimary_x0; PrimY0 = [int]$m.displayPrimary_y0
    PrimX1 = [int]$m.displayPrimary_x1; PrimY1 = [int]$m.displayPrimary_y1
    PrimX2 = [int]$m.displayPrimary_x2; PrimY2 = [int]$m.displayPrimary_y2
    WhiteX = [int]$m.displayWhitePoint_x; WhiteY = [int]$m.displayWhitePoint_y
    ColorFormat = [int]$h.hdrColorFormat; DynamicRange = [int]$h.hdrDynamicRange; Bpc = [int]$h.hdrBpc
    Detail = "hdrMode=$($h.hdrMode) mastering峰值=$($m.max_display_mastering_luminance) nits CLL=$($m.max_content_light_level) FALL=$($m.max_frame_average_light_level)"
  }
}

function Get-NvColorData {
  param([uint32]$DisplayId)
  if (-not $script:NvApiReady) { return @{ Ok = $false; Detail = 'NvAPI 未初始化' } }
  $o = [NvApiBridge]::GetColorData($DisplayId)
  if (-not $o.Available) { return @{ Ok = $false; Detail = "接口不可用：$($o.Message)" } }
  if ($o.Status -ne 0) { return @{ Ok = $false; Status = $o.Status; Detail = "Disp_ColorControl(GET) $(Get-NvApiStatusText $o.Status)" } }
  $c = $o.Data; $d = $c.data
  return @{
    Ok = $true; Status = 0; Size = $o.SizeUsed; Raw = $c
    ColorFormat = [int]$d.colorFormat; Colorimetry = [int]$d.colorimetry; DynamicRange = [int]$d.dynamicRange
    Bpc = [int]$d.bpc; SelectionPolicy = [int]$d.colorSelectionPolicy; Depth = [int]$d.depth
    Detail = "format=$($d.colorFormat) colorimetry=$($d.colorimetry) range=$($d.dynamicRange) bpc=$($d.bpc) policy=$($d.colorSelectionPolicy) depth=$($d.depth)"
  }
}

function Get-NvOutputMode {
  param([uint32]$DisplayId)
  if (-not $script:NvApiReady) { return @{ Ok = $false; Detail = 'NvAPI 未初始化' } }
  $o = [NvApiBridge]::GetOutputMode($DisplayId)
  if (-not $o.Available) { return @{ Ok = $false; Detail = "接口不可用：$($o.Message)" } }
  if ($o.Status -ne 0) { return @{ Ok = $false; Status = $o.Status; Detail = "GetOutputMode $(Get-NvApiStatusText $o.Status)" } }
  $mode = [int]$o.Data
  $names = @{ 0 = 'SDR'; 1 = 'HDR10'; 2 = 'HDR10PLUS_GAMING' }
  return @{ Ok = $true; Status = 0; Mode = $mode; ModeName = $(if ($names.ContainsKey($mode)) { $names[$mode] } else { "?$mode" }); Detail = "输出模式 $mode" }
}

function Get-NvHdrToneMapping {
  param([uint32]$DisplayId)
  if (-not $script:NvApiReady) { return @{ Ok = $false; Detail = 'NvAPI 未初始化' } }
  $o = [NvApiBridge]::GetToneMapping($DisplayId)
  if (-not $o.Available) { return @{ Ok = $false; Detail = "接口不可用：$($o.Message)" } }
  if ($o.Status -ne 0) { return @{ Ok = $false; Status = $o.Status; Detail = "GetHdrToneMapping $(Get-NvApiStatusText $o.Status)" } }
  $m = [int]$o.Data
  return @{ Ok = $true; Status = 0; Method = $m; MethodName = $(if ($m -eq 0) { 'APP' } elseif ($m -eq 1) { 'GPU' } else { "?$m" }); Detail = "色调映射方法 $m" }
}

function Get-NvScanoutProbe {
  param([uint32]$DisplayId)
  <# Scanout 系官方注明“仅在部分 GPU 上支持”（大概率 Quadro），这里只判定可用性，不作为写入依据。 #>
  if (-not $script:NvApiReady) { return @{ CompositionOk = $false; IntensityOk = $false; CompositionDetail = 'NvAPI 未初始化'; IntensityDetail = 'NvAPI 未初始化' } }
  $o = [NvApiBridge]::ProbeScanout($DisplayId)
  $r = $o.Data
  $g = Get-NvDictValue $r 'CompStatus'
  $iv = Get-NvDictValue $r 'IntensityStatus'
  return @{
    CompositionOk = ($null -ne $g -and [int]$g -eq 0)
    CompositionStatus = $(if ($null -ne $g) { [int]$g } else { [int]::MinValue })
    CompositionValue = [int](Get-NvDictValue $r 'CompValue')
    Gamma = [double](Get-NvDictValue $r 'Gamma')
    CompositionDetail = $(if ($null -eq $g) { '接口未解析到' } else { Get-NvApiStatusText ([int]$g) })
    IntensityOk = ($null -ne $iv -and [int]$iv -eq 0)
    IntensityStatus = $(if ($null -ne $iv) { [int]$iv } else { [int]::MinValue })
    IntensityEnabled = [int](Get-NvDictValue $r 'IntensityEnabled')
    IntensityDetail = $(if ($null -eq $iv) { '接口未解析到' } else { Get-NvApiStatusText ([int]$iv) })
  }
}

function Get-NvDictValue {
  param($Dict, [string]$Key)
  if ($null -eq $Dict) { return $null }
  if ($Dict -is [System.Collections.IDictionary] -and $Dict.Contains($Key)) { return $Dict[$Key] }
  return $null
}

function Get-NvDrsSettingIds {
  if (-not $script:NvApiReady) { return @() }
  $o = [NvApiBridge]::DrsEnumSettingIds()
  if ($o.Status -ne 0 -or -not $o.Data) { Write-Verbose "DrsEnumSettingIds $($o.Status) $($o.Message)"; return @() }
  return @($o.Data | ForEach-Object { [uint32]$_ })
}

function Get-NvDrsAllNames {
  param([switch]$KeywordFilter)
  <# 列出驱动暴露的全部 settingId + 名字。不依赖 profile、不依赖外接屏在位 —— 断屏时唯一能推进取证的线索。 #>
  $script:DrsDiag = $null
  if (-not $script:NvApiReady) { $script:DrsDiag = 'NvAPI 未初始化'; return @() }
  $o = [NvApiBridge]::DrsAllNames()
  if ($o.Status -ne 0 -or -not $o.Data) {
    $script:DrsDiag = "DrsAllNames 失败 status=$($o.Status)：$($o.Message)"
    Write-Warning $script:DrsDiag
    return @()
  }
  $script:DrsDiag = $o.Text
  $list = @()
  foreach ($d in $o.Data) {
    $name = [string]$d.Name
    if ($KeywordFilter -and $name -notmatch $script:DrsKeywordRegex) { continue }
    $list += [pscustomobject]@{ Id = [uint32]$d.Id; Name = $name }
  }
  # 一元逗号强制返回数组：PowerShell 会把单元素数组解包成裸对象，
  # 于是调用方 `$x.Count` 拿到的是**哈希表的键数**而不是元素数（实测踩过）。
  return ,$list
}

function Get-NvDrsDiag { return $script:DrsDiag }

# 筛 setting 名字用的关键字。刻意放宽：控制面板的显示项在 DRS 里未必带 HDR 字样。
$script:DrsKeywordRegex = 'HDR|BRIGHT|LUMIN|TONE|DIM|WHITE|CONTRAST|GAMMA|DYNAMIC|OUTPUT|COLOR|AMPLITUDE|SDR|NIT|BACKLIGHT|MASTER|DEEP|PQ|EOTF|QUANT'

function Get-NvDrsSnapshot {
  param([ValidateSet(0, 1)][int]$ProfileKind = 0)
  <# 抓某个 profile 的全部 setting。0=基础(驱动默认值) 1=当前全局。
     没有 2：NVAPI_DRS_GLOBAL_PROFILE 是伪句柄，传给 EnumSettings 会 AccessViolation（实测）。 #>
  $script:DrsDiag = $null
  if (-not $script:NvApiReady) { $script:DrsDiag = 'NvAPI 未初始化'; return @() }
  $o = [NvApiBridge]::DrsSnapshot($ProfileKind)
  if ($null -eq $o.Data) {
    $script:DrsDiag = "DrsSnapshot(kind=$ProfileKind) 无数据 status=$($o.Status)：$($o.Message)"
    Write-Warning $script:DrsDiag
    return @()
  }
  $script:DrsDiag = $o.Text
  $list = @()
  foreach ($d in $o.Data) {
    $list += [pscustomobject]@{
      Id = [uint32]$d.Id; Name = [string]$d.Name; Type = [int]$d.Type; TypeName = [string]$d.TypeName
      Location = [int]$d.Location; LocationName = [string]$d.LocationName
      IsUserValue = [bool]$d.IsUserValue; ValueText = [string]$d.Value; PredefinedText = [string]$d.Predefined
    }
  }
  # 一元逗号强制返回数组：PowerShell 会把单元素数组解包成裸对象，
  # 于是调用方 `$x.Count` 拿到的是**哈希表的键数**而不是元素数（实测踩过）。
  return ,$list
}

function Get-NvDrsSweep {
  param([ValidateSet(0, 1)][int]$ProfileKind = 0)
  <# 按驱动暴露的全部 settingId 逐个点查。EnumSettings 在驱动只给 1 条，这才是 DRS 通道的最终结论来源。 #>
  $script:DrsDiag = $null
  if (-not $script:NvApiReady) { $script:DrsDiag = 'NvAPI 未初始化'; return @() }
  $o = [NvApiBridge]::DrsSweep($ProfileKind)
  if ($null -eq $o.Data) {
    $script:DrsDiag = "DrsSweep(kind=$ProfileKind) 无数据：$($o.Message)"
    Write-Warning $script:DrsDiag
    return @()
  }
  $script:DrsDiag = $o.Text
  $list = @()
  foreach ($d in $o.Data) {
    $list += [pscustomobject]@{
      Id = [uint32]$d.Id; Name = [string]$d.Name; Type = [int]$d.Type; TypeName = [string]$d.TypeName
      Location = [int]$d.Location; LocationName = [string]$d.LocationName
      IsUserValue = [bool]$d.IsUserValue; ValueText = [string]$d.Value; PredefinedText = [string]$d.Predefined
      GlobalText = ''
    }
  }
  # 一元逗号强制返回数组：PowerShell 会把单元素数组解包成裸对象，
  # 于是调用方 `$x.Count` 拿到的是**哈希表的键数**而不是元素数（实测踩过）。
  return ,$list
}

function Get-NvDrsSetting {
  param([uint32]$Id)
  if (-not $script:NvApiReady) { return $null }
  $o = [NvApiBridge]::DrsGetSetting($Id)
  if ($o.Status -ne 0 -or -not $o.Data) { return $null }
  $d = $o.Data
  return [pscustomobject]@{
    Id = [uint32]$d.Id; Name = [string]$d.Name; Type = [int]$d.Type; TypeName = [string]$d.TypeName
    Location = [int]$d.Location; LocationName = [string]$d.LocationName
    IsUserValue = [bool]$d.IsUserValue; ValueText = [string]$d.Value; PredefinedText = [string]$d.Predefined
  }
}

function Get-NvSliderState {
  param([uint32]$DisplayId)
  <# 把滑块可能牵动的全部可观测量打包成一个快照，供 -WatchSlider 差分。 #>
  return @{
    Colorimetry = (Get-NvColorimetry -DisplayId $DisplayId)
    HdrColor    = (Get-NvHdrColorData -DisplayId $DisplayId)
    ColorData   = (Get-NvColorData -DisplayId $DisplayId)
    OutputMode  = (Get-NvOutputMode -DisplayId $DisplayId)
    ToneMapping = (Get-NvHdrToneMapping -DisplayId $DisplayId)
    Caps        = (Get-NvHdrCapabilities -DisplayId $DisplayId)
    TakenAt     = Get-Date
  }
}

# ── 写入路径：全部被 WRITE_CHANNEL_CONFIRMED 门禁挡住。取证确认前一律拒绝 ──
function Set-ExternalHdrMasteringLuminance {
  param([uint32]$DisplayId, [int]$MaxNits, [double]$MinNits, [switch]$Force)
  <# 改 ST2086 mastering 元数据（送往 sink 的声明）。注意：这不是官方承诺的“输出幅度滑块”，
     效果取决于显示器如何用这份元数据做 tone mapping。写入前必须先取当前值以便恢复。 #>
  $gate = Test-NvApiStructsAvailable -RequireWrite
  if (-not $gate.Ok -and -not $Force) { return @{ Ok = $false; Detail = "写入被门禁拒绝：$($gate.Reason)。用 probe-nvapi.ps1 -WatchSlider 确认后把 vendor/nvapi_structs.md 的 WRITE_CHANNEL_CONFIRMED 改 yes。" } }
  if (-not $script:NvApiReady) { return @{ Ok = $false; Detail = 'NvAPI 未初始化' } }
  $cur = Get-NvHdrColorData -DisplayId $DisplayId
  if (-not $cur.Ok) { return @{ Ok = $false; Detail = "写入前回读失败：$($cur.Detail)" } }
  $h = $cur.Raw
  $h.cmd = 1                                                   # NV_HDR_CMD_SET
  $h.mastering_display_data.max_display_mastering_luminance = [ushort][Math]::Max(1, [Math]::Min(65535, $MaxNits))
  if ($PSBoundParameters.ContainsKey('MinNits')) {
    $h.mastering_display_data.min_display_mastering_luminance = [ushort][Math]::Max(1, [Math]::Min(65535, [int]([Math]::Round($MinNits * 10000))))
  }
  $o = [NvApiBridge]::SetHdrColorDataRaw($DisplayId, $h)
  if ($o.Status -ne 0) { return @{ Ok = $false; Detail = "HdrColorControl(SET) $(Get-NvApiStatusText $o.Status)"; Previous = $cur } }
  return @{ Ok = $true; Detail = "mastering 峰值已写为 $MaxNits nits（原值 $($cur.MaxMasteringLuminance)）"; Previous = $cur; ReadBack = $(if ($o.Data) { Get-NvHdrColorData -DisplayId $DisplayId } else { $null }) }
}

function Resolve-NvDisplayId {
  param($QdcDisplay)
  <# 把 QDC（DisplayConfig）的显示对象映射到 NvAPI displayId。
     两套编号互不相干：实测 QDC targetId 与 NvAPI displayId 是两套编号。
     直接把 TargetId 当 displayId 传给 NvAPI，轻则 INVALID_DISPLAY_ID(-187)，
     重则打到别的屏上去 —— 而调用方 Set-StrictMode -Off，失败还是静默的。
     唯一可靠的对账键是 GDI 设备路径：QDC 的 SourceGdi ↔ NvAPI 清单的 Name（形如 \\.\DISPLAY2）。 #>
  if (-not $script:NvApiReady) { return @{ Ok = $false; Detail = 'NvAPI 未初始化' } }
  if (-not $QdcDisplay) { return @{ Ok = $false; Detail = '没有传入 QDC 显示对象' } }
  $gdi = $null
  if ($QdcDisplay -is [hashtable]) { $gdi = $QdcDisplay['SourceGdi'] } else { $gdi = $QdcDisplay.SourceGdi }
  if (-not $gdi) { return @{ Ok = $false; Detail = 'QDC 对象里没有 SourceGdi（GDI 设备路径），无法对账' } }
  $inv = Get-NvApiDisplayInventory
  if (-not $inv -or -not @($inv).Count) { return @{ Ok = $false; Detail = 'NvAPI 枚举不到任何 displayId' } }
  $hit = @($inv | Where-Object { "$($_.Name)".Trim() -eq "$gdi".Trim() -and $_.Name }) | Select-Object -First 1
  if (-not $hit) {
    $nvNames = (@($inv | ForEach-Object { $_.Name }) -join ', ')
    return @{ Ok = $false; Detail = "GDI 路径『$gdi』在 NvAPI 清单里找不到。NvAPI 侧现有：$nvNames（拔插或切模式后需重举）" }
  }
  $om = Get-NvOutputMode -DisplayId ([uint32]$hit.DisplayId)
  return @{
    Ok = $true; DisplayId = [uint32]$hit.DisplayId; Name = $hit.Name; GdiPath = "$gdi"
    HdrOutput = $(if ($om.Ok) { [int]$om.Mode -eq 1 } else { $null })
    Detail = "『$gdi』→ displayId=$($hit.DisplayId)$(if ($om.Ok) { "，输出模式=$(if ([int]$om.Mode -eq 1) {'HDR'} else {'SDR/' + [int]$om.Mode})" } else { "，输出模式读取失败：$($om.Detail)" })"
  }
}

function Get-ExternalHdrSdrWhiteLevel {
  param([uint32]$DisplayId)
  <# 只读回读：把 NV_DISPLAY_COLORIMETRY 的四个亮度量原样交回。
     哪个量真正对应配置里的“SDR 白电平 nits”**尚未实测确定** —— 这正是 probe -WatchSlider 要回答的问题，
     所以这里不替调用方挑，全部返回；Nits 只是给主循环做死区比对的一个标量。 #>
  $cm = Get-NvColorimetry -DisplayId $DisplayId
  if (-not $cm.Ok) { return @{ Ok = $false; Detail = "GetColorimetry 失败：$($cm.Detail)" } }
  return @{
    Ok = $true; Status = 0
    Nits = [double]$cm.MaxLuminance                 # 10% 窗口峰值，仅作死区标量，不代表语义已确认
    ScalingFactor = [double]$cm.ScalingFactor       # ★ 滑块物理量（GPU 作用在输出像素上的缩放因子）
    MaxLuminance = [double]$cm.MaxLuminance
    MaxFullFrameLuminance = [double]$cm.MaxFullFrameLuminance
    MinLuminance = [double]$cm.MinLuminance
    Detail = $cm.Detail
    Raw = $cm
  }
}

function Set-ExternalHdrSdrWhiteLevel {
  param([uint32]$DisplayId, [double]$Nits, [switch]$Force)
  <# 写 HDR 输出幅度。目前唯一实现的机制是改 ST2086 mastering 峰值（Set-ExternalHdrMasteringLuminance），
     它的语义是“送往显示器的声明”，效果取决于 sink 怎么做 tone mapping，
     **不是**官方承诺的输出幅度滑块。必须等 -WatchSlider 实测确认滑块到底动哪个量，
     才能判断这条路径是否等价；在那之前门禁（WRITE_CHANNEL_CONFIRMED）保持 no，任何 SET 一律拒绝。
     注意：本函数此前根本不存在，而调用方 Set-StrictMode -Off —— 失败是静默的，
     只会不停写“外接屏调节失败”，看起来像驱动问题，实际是代码没写完。 #>
  $gate = Test-NvApiStructsAvailable -RequireWrite
  if (-not $gate.Ok -and -not $Force) {
    return @{ Ok = $false; Refused = $true; Detail = "$($gate.Reason)。已拒绝执行任何 SET；用 probe-nvapi.ps1 -WatchSlider 抓到手后，再把 vendor/nvapi_structs.md 的 WRITE_CHANNEL_CONFIRMED 改 yes。" }
  }
  $before = Get-ExternalHdrSdrWhiteLevel -DisplayId $DisplayId
  $r = Set-ExternalHdrMasteringLuminance -DisplayId $DisplayId -MaxNits ([int][Math]::Round($Nits)) -Force:$Force
  if (-not $r.Ok) { return $r }
  $after = Get-ExternalHdrSdrWhiteLevel -DisplayId $DisplayId
  $moved = $null
  if ($before.Ok -and $after.Ok) {
    $moved = @{
      ScalingFactor = [double]$after.ScalingFactor - [double]$before.ScalingFactor
      MaxLuminance  = [double]$after.MaxLuminance - [double]$before.MaxLuminance
    }
  }
  return @{ Ok = $true; Detail = $r.Detail; Before = $before; After = $after; Delta = $moved; Previous = $r.Previous }
}

$script:TypeAdded = $false
$script:DriverVersion = $null
$script:Branch = $null
$script:DrsDiag = $null

Export-ModuleMember -Function Initialize-NvApi, Test-NvApiStructsAvailable, Get-NvApiStatusText, Get-NvApiStructSelfCheck,
  Get-NvApiDisplayInventory, Get-NvColorimetry, Get-NvHdrCapabilities, Get-NvHdrColorData, Get-NvColorData,
  Get-NvOutputMode, Get-NvHdrToneMapping, Get-NvScanoutProbe, Get-NvDrsSettingIds, Get-NvDrsSnapshot, Get-NvDrsSetting,
  Get-NvDrsAllNames, Get-NvDrsDiag, Get-NvDrsSweep,
  Get-NvSliderState, Set-ExternalHdrMasteringLuminance, Get-NvDictValue,
  Get-ExternalHdrSdrWhiteLevel, Set-ExternalHdrSdrWhiteLevel, Resolve-NvDisplayId
