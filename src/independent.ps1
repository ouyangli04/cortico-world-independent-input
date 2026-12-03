# Coopanion 独立输入 sidecar
# 移植自 dsh-independent-input（MIT，作者：冬草里的鱼），引擎逻辑基本原样保留。
# Windows PowerShell 5.1, STA。一条 JSON 一行请求/响应。
# 设计目标：默认不碰主人的真实光标和键盘焦点（UIA / 窗口消息），
# 物理输入只作为显式回退，并且主人按 Ctrl+Alt+Q 可以随时暂停。
# 与 DSH 版的差异：
#   - 环境变量名同时认 COOPANION_INPUT_* 和 DSH_INPUT_*；
#   - 光标素材随扩展本地分发：src/assets/cursors 里是那 15 只 24 帧小人光标（第三方素材，
#     版权与许可见 INDEPENDENT-NOTICE.md）；缺素材或读不出时覆盖层退回画圆环；
#   - key 命令支持 chords（每个组合键连同 extended 标志），直接收 Coopanion 解析好的虚拟键；
#   - type / key 不带坐标时优先投给目标窗口所在线程的焦点控件，而不是顶层窗口。

$ErrorActionPreference = 'Stop'
try {
  [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
  [Console]::InputEncoding = New-Object System.Text.UTF8Encoding($false)
  $OutputEncoding = [Console]::OutputEncoding
} catch { }

# AI 光标模式：companion = 一直陪着；clean = 用一下就收。
# 插件 config / 环境变量都可以改，运行中还能用 setCursorMode 切换。
$script:cursorMode = 'companion'
$wantedMode = ''
if ($env:COOPANION_INPUT_CURSOR_MODE) { $wantedMode = ([string]$env:COOPANION_INPUT_CURSOR_MODE).ToLower() }
elseif ($env:DSH_INPUT_CURSOR_MODE) { $wantedMode = ([string]$env:DSH_INPUT_CURSOR_MODE).ToLower() }
if ($wantedMode -eq 'clean' -or $wantedMode -eq 'hidden') { $script:cursorMode = $wantedMode }
$script:cursorHoldMs = 2600
if ($env:COOPANION_INPUT_CURSOR_HOLD_MS) {
  try { $script:cursorHoldMs = [int]$env:COOPANION_INPUT_CURSOR_HOLD_MS } catch { }
} elseif ($env:DSH_INPUT_CURSOR_HOLD_MS) {
  try { $script:cursorHoldMs = [int]$env:DSH_INPUT_CURSOR_HOLD_MS } catch { }
}
# AI 光标大小（像素，24–192）。没有素材时按这个大小画圆环。
$script:cursorSize = 64
if ($env:COOPANION_INPUT_CURSOR_SIZE) {
  try { $script:cursorSize = [int]$env:COOPANION_INPUT_CURSOR_SIZE } catch { }
} elseif ($env:DSH_INPUT_CURSOR_SIZE) {
  try { $script:cursorSize = [int]$env:DSH_INPUT_CURSOR_SIZE } catch { }
}
if ($script:cursorSize -lt 24) { $script:cursorSize = 24 }
if ($script:cursorSize -gt 192) { $script:cursorSize = 192 }
# 自定义素材目录（可选）：扫 *.png（512x192，8 列 x 3 行，每帧 64px），文件名当样式名。
$script:cursorAssetDir = ''
if ($env:COOPANION_INPUT_CURSOR_DIR) { $script:cursorAssetDir = [string]$env:COOPANION_INPUT_CURSOR_DIR }
# 光标移动动画：默认 200ms 从当前位置滑过去；0 = 瞬移。
$script:cursorAnimMs = 200
if ($env:COOPANION_INPUT_CURSOR_ANIM_MS) {
  try { $script:cursorAnimMs = [int]$env:COOPANION_INPUT_CURSOR_ANIM_MS } catch { }
}
if ($env:COOPANION_INPUT_CURSOR_ANIM -eq '0' -or $env:COOPANION_INPUT_CURSOR_ANIM -eq 'false') { $script:cursorAnimMs = 0 }
if ($script:cursorAnimMs -lt 0) { $script:cursorAnimMs = 0 }
if ($script:cursorAnimMs -gt 1000) { $script:cursorAnimMs = 1000 }
# 权限：允许助手修改用户光标（显示/移动/改样式）。0 = 光标完全不出现，输入照常。
$script:allowCursor = $true
if ($env:COOPANION_INPUT_ALLOW_CURSOR -eq '0' -or $env:COOPANION_INPUT_ALLOW_CURSOR -eq 'false') { $script:allowCursor = $false }
# 操作方式：ai = AI 光标覆盖层（不碰真实鼠标）；real = 走真实鼠标/键盘（原来的 physical 方式）。
$script:useReal = ($env:COOPANION_INPUT_OPERATE -eq 'real')
# 前台回退：后台投递（窗口消息）对终端、自绘界面这类窗口无效时，允许把目标窗口切到前台、
# 用真实键盘打一下，打完再切回原来的窗口；不碰真实鼠标指针。默认关。
$script:allowFallback = ($env:COOPANION_INPUT_FALLBACK -eq '1' -or $env:COOPANION_INPUT_FALLBACK -eq 'true')
# 用户显式 overlay show:false 之后才为 true；陪伴模式下内部动作不许把光标收起来。
$script:explicitHidden = $false
# AI 光标样式：主人给的 15 只光标里选一只；自定义目录里的名字在 main 里补进来后再校验。
$script:styleNames = @('pointer','work','unavailiable','link','text','cross','busy','move','vert','horz','help','handwriting','dgn1','dgn2','alternate')
$script:cursorStyle = 'pointer'
$script:envStyle = ''
if ($env:COOPANION_INPUT_CURSOR_STYLE) { $script:envStyle = ([string]$env:COOPANION_INPUT_CURSOR_STYLE).ToLower() }
elseif ($env:DSH_INPUT_CURSOR_STYLE) { $script:envStyle = ([string]$env:DSH_INPUT_CURSOR_STYLE).ToLower() }

# 先声明 DPI 感知，再加载 WinForms / UIA。否则高 DPI 屏上截图坐标和
# UIA FromPoint 会差一个缩放比，点不中目标。
$dpiCode = @'
using System;
using System.Runtime.InteropServices;
public static class DshDpiBootstrap {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  public static void Apply() {
    try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return; } catch { }
    try { SetProcessDPIAware(); } catch { }
  }
}
'@
try { Add-Type -TypeDefinition $dpiCode; [DshDpiBootstrap]::Apply() } catch { }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$script:uia = $true
try {
  Add-Type -AssemblyName WindowsBase
  Add-Type -AssemblyName UIAutomationClient
  Add-Type -AssemblyName UIAutomationTypes
} catch {
  $script:uia = $false
}

$refs = @(
  [System.Windows.Forms.Form].Assembly.Location,
  [System.Drawing.Bitmap].Assembly.Location,
  [System.Drawing.Point].Assembly.Location
)

$cs = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

public static class DshInput
{
    public const int WH_KEYBOARD_LL = 13;
    public const int WH_MOUSE_LL = 14;

    public const int WM_KEYDOWN = 0x0100;
    public const int WM_KEYUP = 0x0101;
    public const int WM_CHAR = 0x0102;
    public const uint WM_SETTEXT = 0x000C;
    public const int WM_SYSKEYDOWN = 0x0104;
    public const int WM_SYSKEYUP = 0x0105;
    public const int WM_MOUSEMOVE = 0x0200;
    public const int WM_LBUTTONDOWN = 0x0201;
    public const int WM_LBUTTONUP = 0x0202;
    public const int WM_LBUTTONDBLCLK = 0x0203;
    public const int WM_RBUTTONDOWN = 0x0204;
    public const int WM_RBUTTONUP = 0x0205;
    public const int WM_RBUTTONDBLCLK = 0x0206;
    public const int WM_MOUSEWHEEL = 0x020A;
    public const int WM_HOTKEY = 0x0312;
    public const int WM_QUIT = 0x0012;

    public const int MK_LBUTTON = 0x0001;
    public const int MK_RBUTTON = 0x0002;

    public const int GW_OWNER = 4;
    public const int GA_ROOT = 2;
    public const int GWL_STYLE = -16;

    public const int SM_XVIRTUALSCREEN = 76;
    public const int SM_YVIRTUALSCREEN = 77;
    public const int SM_CXVIRTUALSCREEN = 78;
    public const int SM_CYVIRTUALSCREEN = 79;

    public const int SW_RESTORE = 9;
    public const int SWP_NOACTIVATE = 0x0010;
    public const int SWP_SHOWWINDOW = 0x0040;
    public static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);

    public const uint INPUT_MOUSE = 0;
    public const uint INPUT_KEYBOARD = 1;

    public const uint KEYEVENTF_EXTENDEDKEY = 0x0001;
    public const uint KEYEVENTF_KEYUP = 0x0002;
    public const uint KEYEVENTF_UNICODE = 0x0004;

    public const uint MOUSEEVENTF_MOVE = 0x0001;
    public const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    public const uint MOUSEEVENTF_LEFTUP = 0x0004;
    public const uint MOUSEEVENTF_RIGHTDOWN = 0x0008;
    public const uint MOUSEEVENTF_RIGHTUP = 0x0010;
    public const uint MOUSEEVENTF_WHEEL = 0x0800;
    public const uint MOUSEEVENTF_ABSOLUTE = 0x8000;
    public const uint MOUSEEVENTF_VIRTUALDESK = 0x4000;

    public const uint LLMHF_INJECTED = 0x00000001;
    public const uint LLKHF_INJECTED = 0x00000010;

    public const int MOD_ALT = 0x0001;
    public const int MOD_CONTROL = 0x0002;
    public const int MOD_NOREPEAT = 0x4000;
    public const int VK_MENU = 0x12;
    public const int VK_Q = 0x51;
    public const int HOTKEY_ID = 0x4453;

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X; public int Y; }

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    public struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }

    [StructLayout(LayoutKind.Sequential)]
    public struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam; public IntPtr lParam; public uint time; public POINT pt; }

    [StructLayout(LayoutKind.Sequential)]
    public struct MSLLHOOKSTRUCT { public POINT pt; public uint mouseData; public uint flags; public uint time; public IntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    public struct KBDLLHOOKSTRUCT { public uint vkCode; public uint scanCode; public uint flags; public uint time; public IntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    public struct GUITHREADINFO
    {
        public uint cbSize;
        public uint flags;
        public IntPtr hwndActive;
        public IntPtr hwndFocus;
        public IntPtr hwndCapture;
        public IntPtr hwndMenuOwner;
        public IntPtr hwndMoveSize;
        public IntPtr hwndCaret;
        public RECT rcCaret;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    public struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    public struct HARDWAREINPUT { public uint uMsg; public ushort wParamL; public ushort wParamH; }

    [StructLayout(LayoutKind.Explicit)]
    public struct INPUTUNION
    {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
        [FieldOffset(0)] public HARDWAREINPUT hi;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct INPUT { public uint type; public INPUTUNION u; }

    public delegate IntPtr LowLevelProc(int nCode, IntPtr wParam, IntPtr lParam);
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr SetWindowsHookEx(int idHook, LowLevelProc lpfn, IntPtr hMod, uint dwThreadId);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool UnhookWindowsHookEx(IntPtr hhk);
    [DllImport("user32.dll")]
    public static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetModuleHandle(string lpModuleName);
    [DllImport("kernel32.dll")]
    public static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")]
    public static extern int GetMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax);
    [DllImport("user32.dll")]
    public static extern bool TranslateMessage(ref MSG lpMsg);
    [DllImport("user32.dll")]
    public static extern IntPtr DispatchMessage(ref MSG lpMsg);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool PostThreadMessage(uint idThread, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")]
    public static extern int GetWindowTextLengthW(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowTextW(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetClassNameW(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out int lpdwProcessId);
    [DllImport("user32.dll")]
    public static extern IntPtr GetWindow(IntPtr hWnd, uint uCmd);
    [DllImport("user32.dll")]
    public static extern IntPtr GetAncestor(IntPtr hwnd, uint gaFlags);
    [DllImport("user32.dll")]
    public static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern IntPtr ChildWindowFromPointEx(IntPtr hWnd, POINT pt, uint flags);
    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("dwmapi.dll")]
    public static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out RECT pvAttribute, int cbAttribute);
    [DllImport("user32.dll")]
    public static extern IntPtr WindowFromPoint(POINT point);
    [DllImport("user32.dll")]
    public static extern bool ScreenToClient(IntPtr hWnd, ref POINT lpPoint);
    [DllImport("user32.dll")]
    public static extern bool GetCursorPos(out POINT lpPoint);
    [DllImport("user32.dll")]
    public static extern bool SetCursorPos(int X, int Y);
    [DllImport("user32.dll")]
    public static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
    [DllImport("kernel32.dll")]
    public static extern ulong GetTickCount64();
    [DllImport("user32.dll")]
    public static extern bool GetGUIThreadInfo(uint idThread, ref GUITHREADINFO lpgui);
    [DllImport("user32.dll")]
    public static extern int GetSystemMetrics(int nIndex);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern uint MapVirtualKey(uint uCode, uint uMapType);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern IntPtr SendMessageW(IntPtr hWnd, uint Msg, IntPtr wParam, string lParam);

    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")]
    public static extern bool SetProcessDpiAwarenessContext(IntPtr dpiContext);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("user32.dll")]
    public static extern IntPtr GetWindowLongPtrW(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll")]
    public static extern IntPtr SetWindowLongPtrW(IntPtr hWnd, int nIndex, IntPtr dwNewLong);
    [DllImport("user32.dll")]
    public static extern IntPtr GetParent(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool GetClientRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")]
    public static extern bool ClientToScreen(IntPtr hWnd, ref POINT lpPoint);
    [DllImport("user32.dll")]
    public static extern bool PrintWindow(IntPtr hWnd, IntPtr hdcBlt, uint nFlags);

    static readonly DateTime StartTime = DateTime.UtcNow;
    static long lastUserInputTicks = 0;
    static long lastInjectedTick = 0;

    public static volatile bool Paused = false;
    public static volatile bool PhysicalActive = false;
    public static string PauseReason = "";
    public static int UserActiveMs = 800;
    static bool AllowPhysicalMouse = false;

    static readonly object heldLock = new object();
    static readonly List<ushort> heldKeys = new List<ushort>();
    static bool leftDown = false;
    static bool rightDown = false;

    static POINT savedCursor;
    static bool hasSavedCursor = false;

    static IntPtr mouseHook = IntPtr.Zero;
    static IntPtr keyHook = IntPtr.Zero;
    static Thread hookThread = null;
    static uint hookThreadId = 0;
    static Thread hotkeyThread = null;
    static uint hotkeyThreadId = 0;
    static LowLevelProc mouseProc = MouseHookProc;
    static LowLevelProc keyProc = KeyHookProc;
    public static bool HotkeyRegistered = false;

    static DshInput()
    {
        try { SetProcessDpiAwarenessContext(new IntPtr(-4)); }
        catch { try { SetProcessDPIAware(); } catch { } }
        int size = Marshal.SizeOf(typeof(INPUT));
        if (IntPtr.Size == 8 && size != 40) throw new Exception("INPUT size " + size + " is not 40");
    }

    public static long LastUserInputAgeMs()
    {
        try
        {
            LASTINPUTINFO info = new LASTINPUTINFO();
            info.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
            if (GetLastInputInfo(ref info))
            {
                uint now = (uint)(GetTickCount64() & 0xFFFFFFFF);
                return (long)((now - info.dwTime) & 0xFFFFFFFF);
            }
        }
        catch { }
        long last = Interlocked.Read(ref lastUserInputTicks);
        if (last == 0) return -1;
        return (long)((DateTime.UtcNow.Ticks - last) / TimeSpan.TicksPerMillisecond);
    }

    public static int[] CursorPos()
    {
        POINT p;
        GetCursorPos(out p);
        return new int[] { p.X, p.Y };
    }

    public static void SetUserActiveMs(int ms)
    {
        if (ms < 0) ms = 0;
        UserActiveMs = ms;
    }

    static void TouchUserInput()
    {
        Interlocked.Exchange(ref lastUserInputTicks, DateTime.UtcNow.Ticks);
    }

    public static void SimulateUserInput()
    {
        TouchUserInput();
    }

    static IntPtr MouseHookProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0)
        {
            MSLLHOOKSTRUCT data = (MSLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(MSLLHOOKSTRUCT));
            if ((data.flags & LLMHF_INJECTED) == 0)
            {
                TouchUserInput();
            }
        }
        return CallNextHookEx(mouseHook, nCode, wParam, lParam);
    }

    static IntPtr KeyHookProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0)
        {
            KBDLLHOOKSTRUCT data = (KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(KBDLLHOOKSTRUCT));
            if ((data.flags & LLKHF_INJECTED) == 0)
            {
                TouchUserInput();
            }
        }
        return CallNextHookEx(keyHook, nCode, wParam, lParam);
    }

    public static void StartHotkey()
    {
        if (hotkeyThread != null) return;
        hotkeyThread = new Thread(HotkeyThreadProc);
        hotkeyThread.IsBackground = true;
        hotkeyThread.SetApartmentState(ApartmentState.STA);
        hotkeyThread.Start();
    }

    static void HotkeyThreadProc()
    {
        hotkeyThreadId = GetCurrentThreadId();
        try
        {
            HotkeyRegistered = RegisterHotKey(IntPtr.Zero, HOTKEY_ID, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_Q);
        }
        catch { HotkeyRegistered = false; }
        MSG msg;
        while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0)
        {
            if (msg.message == WM_HOTKEY && msg.wParam.ToInt32() == HOTKEY_ID)
            {
                TogglePause("hotkey");
            }
            TranslateMessage(ref msg);
            DispatchMessage(ref msg);
        }
        UnregisterHotKey(IntPtr.Zero, HOTKEY_ID);
        hotkeyThreadId = 0;
    }

    public static void StopHotkey()
    {
        if (hotkeyThreadId != 0)
        {
            PostThreadMessage(hotkeyThreadId, WM_QUIT, IntPtr.Zero, IntPtr.Zero);
            hotkeyThreadId = 0;
        }
        hotkeyThread = null;
    }

    public static void StartHooks()
    {
        if (hookThread != null) return;
        hookThread = new Thread(HookThreadProc);
        hookThread.IsBackground = true;
        hookThread.SetApartmentState(ApartmentState.STA);
        hookThread.Start();
    }

    static void HookThreadProc()
    {
        hookThreadId = GetCurrentThreadId();
        IntPtr hmod = GetModuleHandle(null);
        mouseHook = SetWindowsHookEx(WH_MOUSE_LL, mouseProc, hmod, 0);
        if (mouseHook == IntPtr.Zero) mouseHook = SetWindowsHookEx(WH_MOUSE_LL, mouseProc, IntPtr.Zero, 0);
        keyHook = SetWindowsHookEx(WH_KEYBOARD_LL, keyProc, hmod, 0);
        if (keyHook == IntPtr.Zero) keyHook = SetWindowsHookEx(WH_KEYBOARD_LL, keyProc, IntPtr.Zero, 0);

        MSG msg;
        while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0)
        {
            TranslateMessage(ref msg);
            DispatchMessage(ref msg);
        }
        if (mouseHook != IntPtr.Zero) { UnhookWindowsHookEx(mouseHook); mouseHook = IntPtr.Zero; }
        if (keyHook != IntPtr.Zero) { UnhookWindowsHookEx(keyHook); keyHook = IntPtr.Zero; }
        hookThreadId = 0;
    }

    public static void StopHooks()
    {
        if (hookThreadId != 0)
        {
            PostThreadMessage(hookThreadId, WM_QUIT, IntPtr.Zero, IntPtr.Zero);
            hookThreadId = 0;
        }
        hookThread = null;
    }

    public static void TogglePause(string reason)
    {
        if (Paused) Resume();
        else Pause(reason);
    }

    public static void Pause(string reason)
    {
        Paused = true;
        PauseReason = reason;
        ReleaseAll();
        DshOverlay.SetPaused(true);
    }

    public static void Resume()
    {
        Paused = false;
        PauseReason = "";
        DshOverlay.SetPaused(false);
    }

    public static void ReleaseAll()
    {
        lock (heldLock)
        {
            for (int i = heldKeys.Count - 1; i >= 0; i--)
            {
                try { SendKeyRaw(heldKeys[i], false, false); } catch { }
            }
            heldKeys.Clear();
            if (leftDown) { try { SendMouseRaw(MOUSEEVENTF_LEFTUP, 0, 0, 0); } catch { } leftDown = false; }
            if (rightDown) { try { SendMouseRaw(MOUSEEVENTF_RIGHTUP, 0, 0, 0); } catch { } rightDown = false; }
        }
        RestoreCursor();
    }

    static void SaveCursor()
    {
        if (!hasSavedCursor)
        {
            POINT p;
            if (GetCursorPos(out p))
            {
                savedCursor = p;
                hasSavedCursor = true;
            }
        }
    }

    static void RestoreCursor()
    {
        if (hasSavedCursor)
        {
            try { SetCursorPos(savedCursor.X, savedCursor.Y); } catch { }
            hasSavedCursor = false;
        }
    }

    static void CheckReadyForPhysical()
    {
        // 主人和 AI 可以同时操作；只认显式暂停（Ctrl+Alt+Q / pause），
        // 不再因为检测到主人在动鼠标键盘就拒绝 physical。
        if (Paused) throw new Exception("paused: " + PauseReason);
    }

    static void MoveRaw(int x, int y)
    {
        int left = GetSystemMetrics(SM_XVIRTUALSCREEN);
        int top = GetSystemMetrics(SM_YVIRTUALSCREEN);
        int width = Math.Max(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
        int height = Math.Max(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));
        int nx = (int)Math.Round((x - left) * 65535.0 / Math.Max(1, width - 1));
        int ny = (int)Math.Round((y - top) * 65535.0 / Math.Max(1, height - 1));
        SendMouseRaw(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK, nx, ny, 0);
        Thread.Sleep(12);
    }

    static void SendMouseRaw(uint flags, int dx, int dy, int data)
    {
        INPUT input = new INPUT();
        input.type = INPUT_MOUSE;
        input.u.mi.dx = dx;
        input.u.mi.dy = dy;
        input.u.mi.mouseData = (uint)data;
        input.u.mi.dwFlags = flags;
        input.u.mi.time = 0;
        input.u.mi.dwExtraInfo = IntPtr.Zero;
        INPUT[] inputs = new INPUT[] { input };
        if (SendInput(1, inputs, Marshal.SizeOf(typeof(INPUT))) != 1)
            throw new Exception("SendInput mouse failed");
        Interlocked.Exchange(ref lastInjectedTick, (long)(GetTickCount64() & 0xFFFFFFFF));
    }

    static void SendKeyRaw(ushort vk, bool down, bool extended)
    {
        INPUT input = new INPUT();
        input.type = INPUT_KEYBOARD;
        input.u.ki.wVk = vk;
        input.u.ki.wScan = 0;
        input.u.ki.dwFlags = (down ? 0u : KEYEVENTF_KEYUP) | (extended ? KEYEVENTF_EXTENDEDKEY : 0u);
        input.u.ki.time = 0;
        input.u.ki.dwExtraInfo = IntPtr.Zero;
        INPUT[] inputs = new INPUT[] { input };
        if (SendInput(1, inputs, Marshal.SizeOf(typeof(INPUT))) != 1)
            throw new Exception("SendInput keyboard failed");
        Interlocked.Exchange(ref lastInjectedTick, (long)(GetTickCount64() & 0xFFFFFFFF));
    }

    static void SendUnicodeChar(char ch)
    {
        INPUT down = new INPUT();
        down.type = INPUT_KEYBOARD;
        down.u.ki.wVk = 0;
        down.u.ki.wScan = (ushort)ch;
        down.u.ki.dwFlags = KEYEVENTF_UNICODE;
        INPUT up = down;
        up.u.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
        INPUT[] inputs = new INPUT[] { down, up };
        if (SendInput(2, inputs, Marshal.SizeOf(typeof(INPUT))) != 2)
            throw new Exception("SendInput unicode failed");
        Interlocked.Exchange(ref lastInjectedTick, (long)(GetTickCount64() & 0xFFFFFFFF));
    }

    public static void PhysicalClick(int x, int y, bool right, int count)
    {
        if (!AllowPhysicalMouse) throw new Exception("physical-mouse-forbidden");
        if (count < 1) count = 1;
        CheckReadyForPhysical();
        StartHooks();
        SaveCursor();
        PhysicalActive = true;
        try
        {
            MoveRaw(x, y);
            for (int i = 0; i < count; i++)
            {
                if (Paused) throw new Exception("paused: " + PauseReason);
                if (right)
                {
                    SendMouseRaw(MOUSEEVENTF_RIGHTDOWN, 0, 0, 0);
                    rightDown = true;
                    Thread.Sleep(30);
                    SendMouseRaw(MOUSEEVENTF_RIGHTUP, 0, 0, 0);
                    rightDown = false;
                }
                else
                {
                    SendMouseRaw(MOUSEEVENTF_LEFTDOWN, 0, 0, 0);
                    leftDown = true;
                    Thread.Sleep(30);
                    SendMouseRaw(MOUSEEVENTF_LEFTUP, 0, 0, 0);
                    leftDown = false;
                }
                Thread.Sleep(80);
            }
        }
        finally
        {
            PhysicalActive = false;
            ReleaseAll();
            RestoreCursor();
            StopHooks();
        }
    }

    public static void PhysicalText(string text)
    {
        CheckReadyForPhysical();
        StartHooks();
        PhysicalActive = true;
        try
        {
            int i = 0;
            foreach (char ch in text)
            {
                if (Paused) throw new Exception("paused: " + PauseReason);
                SendUnicodeChar(ch);
                i++;
                if ((i % 24) == 0) Thread.Sleep(4);
            }
        }
        finally
        {
            PhysicalActive = false;
            StopHooks();
        }
    }

    public static void PhysicalKeySequence(ushort[] keys)
    {
        if (keys == null || keys.Length == 0) throw new Exception("keys required");
        CheckReadyForPhysical();
        StartHooks();
        PhysicalActive = true;
        try
        {
            lock (heldLock)
            {
                for (int i = 0; i < keys.Length; i++)
                {
                    if (Paused) throw new Exception("paused: " + PauseReason);
                    SendKeyRaw(keys[i], true, false);
                    heldKeys.Add(keys[i]);
                    Thread.Sleep(15);
                }
            }
            Thread.Sleep(35);
        }
        finally
        {
            PhysicalActive = false;
            ReleaseAll();
            StopHooks();
        }
    }

    public static void PhysicalScroll(int x, int y, int delta)
    {
        if (!AllowPhysicalMouse) throw new Exception("physical-mouse-forbidden");
        CheckReadyForPhysical();
        StartHooks();
        SaveCursor();
        PhysicalActive = true;
        try
        {
            MoveRaw(x, y);
            SendMouseRaw(MOUSEEVENTF_WHEEL, 0, 0, delta);
            Thread.Sleep(90);
        }
        finally
        {
            PhysicalActive = false;
            RestoreCursor();
            StopHooks();
        }
    }

    public static void PhysicalDrag(int x1, int y1, int x2, int y2, int durationMs)
    {
        if (!AllowPhysicalMouse) throw new Exception("physical-mouse-forbidden");
        CheckReadyForPhysical();
        StartHooks();
        SaveCursor();
        PhysicalActive = true;
        try
        {
            MoveRaw(x1, y1);
            SendMouseRaw(MOUSEEVENTF_LEFTDOWN, 0, 0, 0);
            leftDown = true;
            int steps = Math.Max(8, Math.Min(80, durationMs / 16));
            for (int i = 1; i <= steps; i++)
            {
                if (Paused) throw new Exception("paused: " + PauseReason);
                int x = x1 + (x2 - x1) * i / steps;
                int y = y1 + (y2 - y1) * i / steps;
                MoveRaw(x, y);
                Thread.Sleep(16);
            }
            SendMouseRaw(MOUSEEVENTF_LEFTUP, 0, 0, 0);
            leftDown = false;
            Thread.Sleep(60);
        }
        finally
        {
            PhysicalActive = false;
            ReleaseAll();
            RestoreCursor();
            StopHooks();
        }
    }

    public static void SetAllowPhysical(bool allow) { AllowPhysicalMouse = allow; }

    static void SendChord(ushort modifier, ushort key)
    {
        SendKeyRaw(modifier, true, false);
        Thread.Sleep(15);
        SendKeyRaw(key, true, false);
        Thread.Sleep(20);
        SendKeyRaw(key, false, false);
        SendKeyRaw(modifier, false, false);
        Thread.Sleep(30);
    }

    /** 给剪贴板粘贴用：只发 Ctrl+V（replace 时先 Ctrl+A），不移动鼠标。 */
    public static void PhysicalPaste(bool replace)
    {
        CheckReadyForPhysical();
        StartHooks();
        PhysicalActive = true;
        try
        {
            if (replace) SendChord(0x11, 0x41); // Ctrl+A
            SendChord(0x11, 0x56);              // Ctrl+V
        }
        finally
        {
            PhysicalActive = false;
            ReleaseAll();
            StopHooks();
        }
    }

    public static IntPtr FocusWindow(IntPtr hwnd)
    {
        IntPtr prev = GetForegroundWindow();
        if (hwnd == IntPtr.Zero) return prev;
        if (IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);
        SendKeyRaw(VK_MENU, true, false);
        try { SetForegroundWindow(hwnd); }
        finally { SendKeyRaw(VK_MENU, false, false); }
        Thread.Sleep(70);
        return prev;
    }

    public static IntPtr GetFocusWindow()
    {
        GUITHREADINFO gti = new GUITHREADINFO();
        gti.cbSize = (uint)Marshal.SizeOf(typeof(GUITHREADINFO));
        if (GetGUIThreadInfo(0, ref gti))
        {
            if (gti.hwndFocus != IntPtr.Zero) return gti.hwndFocus;
            if (gti.hwndActive != IntPtr.Zero) return gti.hwndActive;
        }
        return GetForegroundWindow();
    }

    /// <summary>目标窗口所属 UI 线程的焦点控件；没有时返回 0。用于后台打字，不碰主人的前台焦点。</summary>
    public static IntPtr FocusOfWindow(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return IntPtr.Zero;
        try
        {
            int pid;
            uint tid = GetWindowThreadProcessId(hwnd, out pid);
            if (tid == 0) return IntPtr.Zero;
            GUITHREADINFO gti = new GUITHREADINFO();
            gti.cbSize = (uint)Marshal.SizeOf(typeof(GUITHREADINFO));
            if (GetGUIThreadInfo(tid, ref gti))
            {
                if (gti.hwndFocus != IntPtr.Zero) return gti.hwndFocus;
                if (gti.hwndActive != IntPtr.Zero) return gti.hwndActive;
            }
        }
        catch { }
        return IntPtr.Zero;
    }

    public static IntPtr WindowAt(int x, int y)
    {
        POINT p;
        p.X = x;
        p.Y = y;
        return WindowFromPoint(p);
    }

    public static IntPtr RootOf(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return IntPtr.Zero;
        IntPtr root = GetAncestor(hwnd, (uint)GA_ROOT);
        return root == IntPtr.Zero ? hwnd : root;
    }

    public static IntPtr ChildAt(IntPtr hwnd, int screenX, int screenY)
    {
        if (hwnd == IntPtr.Zero) return IntPtr.Zero;
        POINT p;
        p.X = screenX;
        p.Y = screenY;
        if (!ScreenToClient(hwnd, ref p)) return hwnd;
        IntPtr child = ChildWindowFromPointEx(hwnd, p, 0x0001 | 0x0002);
        return child == IntPtr.Zero ? hwnd : child;
    }

    public static string WindowTitle(IntPtr hwnd)
    {
        int length = GetWindowTextLengthW(hwnd);
        if (length <= 0) return "";
        StringBuilder sb = new StringBuilder(length + 2);
        GetWindowTextW(hwnd, sb, sb.Capacity);
        return sb.ToString();
    }

    public static string WindowClass(IntPtr hwnd)
    {
        StringBuilder sb = new StringBuilder(512);
        GetClassNameW(hwnd, sb, sb.Capacity);
        return sb.ToString();
    }

    public static int WindowPid(IntPtr hwnd)
    {
        int pid;
        GetWindowThreadProcessId(hwnd, out pid);
        return pid;
    }

    public static int[] WindowRect(IntPtr hwnd)
    {
        RECT r;
        if (DwmGetWindowAttribute(hwnd, 9, out r, Marshal.SizeOf(typeof(RECT))) != 0)
        {
            if (!GetWindowRect(hwnd, out r)) return new int[] { 0, 0, 0, 0 };
        }
        return new int[] { r.Left, r.Top, r.Right - r.Left, r.Bottom - r.Top };
    }

    public static long WindowExStyle(IntPtr hwnd)
    {
        return (long)GetWindowLongPtrW(hwnd, -20);
    }

    public static IntPtr[] EnumTopWindows()
    {
        List<IntPtr> list = new List<IntPtr>();
        EnumWindows(delegate(IntPtr h, IntPtr l) { list.Add(h); return true; }, IntPtr.Zero);
        return list.ToArray();
    }

    public static void PostMouseClick(IntPtr hwnd, int x, int y, bool right, int count)
    {
        if (count < 1) count = 1;
        POINT p;
        p.X = x;
        p.Y = y;
        if (!ScreenToClient(hwnd, ref p)) throw new Exception("ScreenToClient failed");
        int lp = (p.Y << 16) | (p.X & 0xFFFF);
        uint down = right ? (uint)WM_RBUTTONDOWN : (uint)WM_LBUTTONDOWN;
        uint up = right ? (uint)WM_RBUTTONUP : (uint)WM_LBUTTONUP;
        uint dbl = right ? (uint)WM_RBUTTONDBLCLK : (uint)WM_LBUTTONDBLCLK;
        int mk = right ? MK_RBUTTON : MK_LBUTTON;
        PostMessage(hwnd, WM_MOUSEMOVE, IntPtr.Zero, new IntPtr(lp));
        Thread.Sleep(8);
        for (int i = 0; i < count; i++)
        {
            uint msg = (i == 1) ? dbl : down;
            if (!PostMessage(hwnd, msg, new IntPtr(mk), new IntPtr(lp))) throw new Exception("PostMessage down failed");
            Thread.Sleep(28);
            if (!PostMessage(hwnd, up, IntPtr.Zero, new IntPtr(lp))) throw new Exception("PostMessage up failed");
            Thread.Sleep(55);
        }
    }

    public static void PostMouseScroll(IntPtr hwnd, int x, int y, int delta)
    {
        int lp = (y << 16) | (x & 0xFFFF);
        int wp = (delta << 16);
        if (!PostMessage(hwnd, WM_MOUSEWHEEL, new IntPtr(wp), new IntPtr(lp))) throw new Exception("PostMessage wheel failed");
    }

    public static void PostMouseDrag(IntPtr hwnd, int x1, int y1, int x2, int y2, int steps)
    {
        if (steps < 2) steps = 2;
        POINT a;
        a.X = x1;
        a.Y = y1;
        if (!ScreenToClient(hwnd, ref a)) throw new Exception("ScreenToClient failed");
        int lp1 = (a.Y << 16) | (a.X & 0xFFFF);
        PostMessage(hwnd, WM_MOUSEMOVE, IntPtr.Zero, new IntPtr(lp1));
        PostMessage(hwnd, WM_LBUTTONDOWN, new IntPtr(MK_LBUTTON), new IntPtr(lp1));
        for (int i = 1; i <= steps; i++)
        {
            int sx = x1 + (x2 - x1) * i / steps;
            int sy = y1 + (y2 - y1) * i / steps;
            POINT p;
            p.X = sx;
            p.Y = sy;
            if (!ScreenToClient(hwnd, ref p)) continue;
            int lp = (p.Y << 16) | (p.X & 0xFFFF);
            PostMessage(hwnd, WM_MOUSEMOVE, new IntPtr(MK_LBUTTON), new IntPtr(lp));
            Thread.Sleep(16);
        }
        POINT b;
        b.X = x2;
        b.Y = y2;
        if (ScreenToClient(hwnd, ref b))
        {
            int lp2 = (b.Y << 16) | (b.X & 0xFFFF);
            PostMessage(hwnd, WM_LBUTTONUP, IntPtr.Zero, new IntPtr(lp2));
        }
    }

    public static void PostKey(IntPtr hwnd, int vk, bool down, bool extended, bool sys)
    {
        int scan = (int)MapVirtualKey((uint)vk, 0);
        int lParam = 1 | (scan << 16);
        if (extended) lParam |= (1 << 24);
        if (!down) lParam |= (1 << 30);
        if (!down) lParam |= unchecked((int)(1u << 31));
        uint msg = down ? (sys ? (uint)WM_SYSKEYDOWN : (uint)WM_KEYDOWN) : (sys ? (uint)WM_SYSKEYUP : (uint)WM_KEYUP);
        if (!PostMessage(hwnd, msg, new IntPtr(vk), new IntPtr(lParam))) throw new Exception("PostMessage key failed");
    }

    public static void PostText(IntPtr hwnd, string text)
    {
        foreach (char ch in text)
        {
            if (!PostMessage(hwnd, WM_CHAR, new IntPtr((int)ch), new IntPtr(1))) throw new Exception("PostMessage char failed");
            Thread.Sleep(2);
        }
    }

    public static string GetWindowText(IntPtr hwnd)
    {
        return WindowTitle(hwnd);
    }

    public static bool SetTextMessage(IntPtr hwnd, string text)
    {
        SendMessageW(hwnd, WM_SETTEXT, IntPtr.Zero, text);
        return true;
    }

    public static int[] ClientToScreenPoint(IntPtr hwnd, int x, int y)
    {
        POINT p;
        p.X = x;
        p.Y = y;
        if (!ClientToScreen(hwnd, ref p)) throw new Exception("ClientToScreen failed");
        return new int[] { p.X, p.Y };
    }

    /// <summary>
    /// 目标窗口截图：includeFrame=true 含标题栏/边框，false 只客户区（默认）。
    /// PrintWindow 优先（能拍到被挡住的窗口），失败退回屏幕拷贝。
    /// 返回 {图宽,图高,客户区宽,客户区高,客户区在图中的偏移X,偏移Y,是否整窗}。
    /// </summary>
    public static int[] CaptureWindowPng(string path, IntPtr hwnd, int maxW, int maxH, bool includeFrame)
    {
        RECT wr;
        if (!GetWindowRect(hwnd, out wr)) throw new Exception("GetWindowRect failed");
        RECT cr;
        if (!GetClientRect(hwnd, out cr)) throw new Exception("GetClientRect failed");
        int ww = wr.Right - wr.Left;
        int wh = wr.Bottom - wr.Top;
        int cw = cr.Right - cr.Left;
        int ch = cr.Bottom - cr.Top;
        if (ww <= 0 || wh <= 0 || cw <= 0 || ch <= 0) throw new Exception("window has no area");
        POINT origin;
        origin.X = 0;
        origin.Y = 0;
        if (!ClientToScreen(hwnd, ref origin)) throw new Exception("ClientToScreen failed");
        int offX = origin.X - wr.Left;
        int offY = origin.Y - wr.Top;
        int srcX = includeFrame ? 0 : offX;
        int srcY = includeFrame ? 0 : offY;
        int srcW = includeFrame ? ww : cw;
        int srcH = includeFrame ? wh : ch;
        using (Bitmap src = new Bitmap(srcW, srcH, PixelFormat.Format32bppArgb))
        {
            bool ok = false;
            using (Bitmap whole = new Bitmap(ww, wh, PixelFormat.Format32bppArgb))
            {
                using (Graphics g = Graphics.FromImage(whole))
                {
                    IntPtr hdc = g.GetHdc();
                    try { ok = PrintWindow(hwnd, hdc, 2); }
                    finally { g.ReleaseHdc(hdc); }
                }
                if (ok)
                {
                    using (Graphics g = Graphics.FromImage(src))
                    {
                        g.DrawImage(whole, new Rectangle(0, 0, srcW, srcH), new Rectangle(srcX, srcY, srcW, srcH), GraphicsUnit.Pixel);
                    }
                }
            }
            if (!ok)
            {
                using (Graphics g = Graphics.FromImage(src))
                {
                    g.CopyFromScreen(wr.Left + srcX, wr.Top + srcY, 0, 0, new Size(srcW, srcH), CopyPixelOperation.SourceCopy);
                }
            }
            double scale = Math.Min(1.0, Math.Min((double)maxW / srcW, (double)maxH / srcH));
            int iw = Math.Max(1, (int)Math.Round(srcW * scale));
            int ih = Math.Max(1, (int)Math.Round(srcH * scale));
            if (iw == srcW && ih == srcH)
            {
                src.Save(path, ImageFormat.Png);
            }
            else
            {
                using (Bitmap small = new Bitmap(iw, ih, PixelFormat.Format32bppArgb))
                {
                    using (Graphics g = Graphics.FromImage(small))
                    {
                        g.InterpolationMode = InterpolationMode.HighQualityBilinear;
                        g.DrawImage(src, new Rectangle(0, 0, iw, ih));
                    }
                    small.Save(path, ImageFormat.Png);
                }
            }
            return new int[] { iw, ih, cw, ch, includeFrame ? offX : 0, includeFrame ? offY : 0, includeFrame ? 1 : 0, srcW, srcH };
        }
    }

    public static string CapturePng(string path, int x, int y, int w, int h)
    {
        if (w <= 0 || h <= 0)
        {
            x = GetSystemMetrics(SM_XVIRTUALSCREEN);
            y = GetSystemMetrics(SM_YVIRTUALSCREEN);
            w = GetSystemMetrics(SM_CXVIRTUALSCREEN);
            h = GetSystemMetrics(SM_CYVIRTUALSCREEN);
        }
        using (Bitmap bmp = new Bitmap(w, h, PixelFormat.Format32bppArgb))
        {
            using (Graphics g = Graphics.FromImage(bmp))
            {
                g.CopyFromScreen(x, y, 0, 0, new Size(w, h), CopyPixelOperation.SourceCopy);
            }
            bmp.Save(path, ImageFormat.Png);
        }
        return path;
    }
}

public static class DshOverlay
{
    static Thread thread = null;
    static OverlayForm form = null;
    static ManualResetEvent ready = new ManualResetEvent(false);
    static bool pausedState = false;
    static readonly Dictionary<string, Image> styleImages = new Dictionary<string, Image>(StringComparer.OrdinalIgnoreCase);
    public static bool LastSetWindowPosOk = false;
    public static int LastSetWindowPosError = 0;
    public static int LastX = 0;
    public static int LastY = 0;
    public static bool HasLast = false;
    static string cursorStyle = "pointer";
    static string cursorMode = "companion";
    static int cursorHoldMs = 2600;
    static int cursorSize = 64;

    static readonly string[] StyleNames = {
        "pointer", "work", "unavailiable", "link", "text",
        "cross", "busy", "move", "vert", "horz",
        "help", "handwriting", "dgn1", "dgn2", "alternate"
    };

    public static void ConfigureStyles(string assetDir)
    {
        styleImages.Clear();
        for (int i = 0; i < StyleNames.Length; i++)
        {
            string name = StyleNames[i];
            string path = System.IO.Path.Combine(assetDir, name + ".png");
            if (!System.IO.File.Exists(path)) continue;
            try { styleImages[name] = Image.FromFile(path); } catch { }
        }
    }

    static int animMs = 200;

    /** 光标滑动时长（毫秒）；0 = 瞬移。 */
    public static void SetAnimation(int ms)
    {
        animMs = Math.Max(0, Math.Min(1000, ms));
        if (form != null) Run(delegate() { form.animMs = animMs; }, 400);
    }

    public static readonly List<string> CustomStyleNames = new List<string>();

    /** 扫自定义素材目录，把合格的 png 加进样式表（文件名即样式名）；同名覆盖内置图，不释放旧图以免正在绘制。 */
    public static void LoadCustomStyles(string dir)
    {
        CustomStyleNames.Clear();
        if (string.IsNullOrEmpty(dir)) return;
        try { if (!System.IO.Directory.Exists(dir)) return; } catch { return; }
        string[] files;
        try { files = System.IO.Directory.GetFiles(dir, "*.png"); } catch { return; }
        Array.Sort(files, StringComparer.OrdinalIgnoreCase);
        for (int i = 0; i < files.Length; i++)
        {
            string name = System.IO.Path.GetFileNameWithoutExtension(files[i]);
            if (string.IsNullOrEmpty(name)) continue;
            name = name.ToLowerInvariant();
            if (name == "preview") continue;
            try
            {
                Image img = Image.FromFile(files[i]);
                if (img.Width != 512 || img.Height < 64 || (img.Height % 64) != 0)
                {
                    try { img.Dispose(); } catch { }
                    continue;
                }
                styleImages[name] = img;
                CustomStyleNames.Add(name);
            }
            catch { }
        }
    }

    public static void Start()
    {
        if (thread != null) return;
        thread = new Thread(ThreadProc);
        thread.IsBackground = true;
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        ready.WaitOne(5000);
    }

    static void ThreadProc()
    {
        try
        {
            Application.EnableVisualStyles();
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
            Application.ThreadException += delegate(object sender, ThreadExceptionEventArgs e)
            {
                try { Console.Error.WriteLine("overlay: " + e.Exception); } catch { }
            };
            AppDomain.CurrentDomain.UnhandledException += delegate(object sender, UnhandledExceptionEventArgs e)
            {
                try { Console.Error.WriteLine("overlay fatal: " + e.ExceptionObject); } catch { }
            };
            form = new OverlayForm();
            form.animMs = animMs;
            form.LoadSprites(styleImages);
            form.ApplyStyle(cursorStyle);
            form.Paused = pausedState;
            form.ApplyMode(cursorMode, cursorHoldMs);
            form.ApplySize(cursorSize);
            form.Location = new Point(-10000, -10000);
            form.Show();
            form.Hide();
            ready.Set();
            try { Application.Run(); }
            catch (Exception ex) { try { Console.Error.WriteLine("overlay run: " + ex); } catch { } }
        }
        catch { ready.Set(); }
    }

    static bool Run(Action action, int timeoutMs)
    {
        if (form == null) return false;
        try
        {
            using (ManualResetEvent done = new ManualResetEvent(false))
            {
                form.BeginInvoke(new Action(delegate() { try { action(); } finally { done.Set(); } }));
                return done.WaitOne(timeoutMs);
            }
        }
        catch { return false; }
    }

    public static void ShowAt(int x, int y)
    {
        LastX = x;
        LastY = y;
        HasLast = true;
        Start();
        Run(delegate() { form.DisplayAt(x, y); }, 1200 + animMs);
    }

    public static void SetMode(string mode, int holdMs)
    {
        cursorMode = (mode == "clean" || mode == "hidden") ? mode : "companion";
        cursorHoldMs = holdMs > 0 ? holdMs : 2600;
        if (form == null) return;
        Run(delegate() { form.ApplyMode(cursorMode, cursorHoldMs); }, 400);
        if (cursorMode == "hidden") Hide();
    }

    public static void SetSize(int size)
    {
        cursorSize = Math.Max(24, Math.Min(192, size));
        if (form == null) return;
        Run(delegate() { form.ApplySize(cursorSize); }, 900);
    }

    public static void SetStyle(string style)
    {
        string key = string.IsNullOrEmpty(style) ? "pointer" : style.ToLowerInvariant();
        bool known = styleImages.ContainsKey(key);
        if (!known) { for (int i = 0; i < StyleNames.Length; i++) { if (StyleNames[i] == key) { known = true; break; } } }
        cursorStyle = known ? key : "pointer";
        if (form == null) return;
        Run(delegate() { form.ApplyStyle(cursorStyle); }, 500);
    }

    public static void SetPaused(bool paused)
    {
        pausedState = paused;
        if (form == null) return;
        Run(delegate() { form.Paused = paused; }, 400);
    }

    public static void Hide()
    {
        if (form == null) return;
        Run(delegate() { form.HideNow(); }, 500);
    }

    public static bool VisibleNow()
    {
        if (form == null) return false;
        try { return form.Visible; } catch { return false; }
    }

    public static int[] Bounds()
    {
        if (form == null) return new int[] { 0, 0, 0, 0 };
        try { return new int[] { form.Left, form.Top, form.Width, form.Height }; } catch { return new int[] { 0, 0, 0, 0 }; }
    }

    public static long HandleId()
    {
        if (form == null) return 0;
        try { return (long)form.Handle; } catch { return 0; }
    }

    public static void Stop()
    {
        if (form == null) return;
        Run(delegate() { form.HideNow(); Application.ExitThread(); }, 800);
    }

    sealed class OverlayForm : Form
    {
        const int Cell = 64;
        const int Cols = 8;
        readonly System.Windows.Forms.Timer animTimer;
        readonly System.Windows.Forms.Timer hideTimer;
        string mode = "companion";
        int holdMs = 2600;
        Image sprite;
        Dictionary<string, Image> sprites;
        string baseStyle = "pointer";
        int displaySize = 64;
        int lastX = 0;
        int lastY = 0;
        int frame = 0;
        int frameCount = 1;
        bool paused = false;
        public int animMs = 200;
        bool hasPosition = false;

        public OverlayForm()
        {
            FormBorderStyle = FormBorderStyle.None;
            ShowInTaskbar = false;
            TopMost = true;
            StartPosition = FormStartPosition.Manual;
            Size = new Size(displaySize, displaySize);
            BackColor = Color.Fuchsia;
            TransparencyKey = Color.Fuchsia;
            Visible = false;
            SetStyle(ControlStyles.SupportsTransparentBackColor | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer, true);
            animTimer = new System.Windows.Forms.Timer();
            animTimer.Interval = 60;
            animTimer.Tick += delegate { if (frameCount > 1) { frame = (frame + 1) % frameCount; ApplyFrameRegion(); Invalidate(); } };
            hideTimer = new System.Windows.Forms.Timer();
            hideTimer.Tick += delegate { hideTimer.Stop(); HideNow(); };
        }

        public void ApplyMode(string m, int h)
        {
            mode = (m == "clean") ? "clean" : "companion";
            holdMs = h > 0 ? h : 2600;
            if (mode == "clean" && Visible)
            {
                hideTimer.Stop();
                hideTimer.Interval = holdMs;
                hideTimer.Start();
            }
            else
            {
                hideTimer.Stop();
            }
        }

        public void LoadSprites(Dictionary<string, Image> images)
        {
            sprites = images != null ? images : new Dictionary<string, Image>();
            if (!sprites.ContainsKey(baseStyle))
            {
                string first = null;
                foreach (string key in sprites.Keys) { first = key; break; }
                baseStyle = first != null ? first : "pointer";
            }
            if (sprites.ContainsKey(baseStyle)) ApplySprite(sprites[baseStyle]);
        }

        public void ApplyStyle(string style)
        {
            if (sprites == null || sprites.Count == 0) return;
            string key = string.IsNullOrEmpty(style) ? "pointer" : style.ToLowerInvariant();
            if (!sprites.ContainsKey(key)) key = sprites.ContainsKey("pointer") ? "pointer" : baseStyle;
            baseStyle = key;
            if (!paused && sprites.ContainsKey(key)) ApplySprite(sprites[key]);
        }

        void ApplySprite(Image img)
        {
            if (img == null) return;
            sprite = img;
            frame = 0;
            frameCount = Math.Max(1, (img.Width / Cell) * (img.Height / Cell));
            Invalidate();
        }

        public void ApplySize(int size)
        {
            size = Math.Max(24, Math.Min(192, size));
            if (size == displaySize && Width == size && Height == size) return;
            displaySize = size;
            Size = new Size(size, size);
            ApplySprite(sprite);
            if (Visible)
            {
                Location = new Point(lastX, lastY);
                DshInput.SetWindowPos(Handle, DshInput.HWND_TOPMOST, lastX, lastY, size, size,
                    (uint)(DshInput.SWP_NOACTIVATE | DshInput.SWP_SHOWWINDOW));
            }
        }

        void ApplyFrameRegion()
        {
            // color-key 透明方案不需要 Region；保留空方法避免大改调用点。
        }

        public bool Paused
        {
            get { return paused; }
            set
            {
                paused = value;
                if (sprites == null) return;
                if (paused && sprites.ContainsKey("unavailiable")) ApplySprite(sprites["unavailiable"]);
                else if (sprites.ContainsKey(baseStyle)) ApplySprite(sprites[baseStyle]);
            }
        }

        protected override bool ShowWithoutActivation { get { return true; } }

        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams cp = base.CreateParams;
                cp.ExStyle |= 0x00000020; // WS_EX_TRANSPARENT
                cp.ExStyle |= 0x08000000; // WS_EX_NOACTIVATE
                cp.ExStyle |= 0x00000080; // WS_EX_TOOLWINDOW
                return cp;
            }
        }

        public void DisplayAt(int x, int y)
        {
            // 素材热点是 (0,0)：箭头尖就是点击点，所以光标窗口左上角对准 (x,y)
            if (hasPosition && animMs >= 30 && (Math.Abs(x - lastX) > 2 || Math.Abs(y - lastY) > 2))
            {
                AnimateTo(x, y);
            }
            hasPosition = true;
            lastX = x;
            lastY = y;
            Location = new Point(x, y);
            if (!Visible) Show();
            TopMost = false;
            TopMost = true;
            BringToFront();
            bool ok = DshInput.SetWindowPos(Handle, DshInput.HWND_TOPMOST, x, y, displaySize, displaySize,
                (uint)(DshInput.SWP_NOACTIVATE | DshInput.SWP_SHOWWINDOW));
            DshOverlay.LastSetWindowPosOk = ok;
            DshOverlay.LastSetWindowPosError = Marshal.GetLastWin32Error();
            frame = 0;
            ApplyFrameRegion();
            animTimer.Start();
            hideTimer.Stop();
            if (mode == "clean")
            {
                hideTimer.Interval = holdMs;
                hideTimer.Start();
            }
            Invalidate();
            Update();
        }

        /** 从当前位置滑到目标点（ease-out），每步 SetWindowPos；约 15ms 一步。 */
        void AnimateTo(int tx, int ty)
        {
            int fromX = lastX;
            int fromY = lastY;
            int steps = Math.Max(1, Math.Min(40, animMs / 15));
            int stepMs = Math.Max(1, animMs / steps);
            if (!Visible) { Show(); TopMost = true; }
            for (int i = 1; i <= steps; i++)
            {
                double t = (double)i / steps;
                double e = 1.0 - Math.Pow(1.0 - t, 3.0);
                int nx = fromX + (int)Math.Round((tx - fromX) * e);
                int ny = fromY + (int)Math.Round((ty - fromY) * e);
                Location = new Point(nx, ny);
                DshInput.SetWindowPos(Handle, DshInput.HWND_TOPMOST, nx, ny, displaySize, displaySize,
                    (uint)(DshInput.SWP_NOACTIVATE | DshInput.SWP_SHOWWINDOW));
                Update();
                System.Threading.Thread.Sleep(stepMs);
            }
        }

        public void HideNow()
        {
            hideTimer.Stop();
            animTimer.Stop();
            Hide();
        }

        protected override void OnPaintBackground(PaintEventArgs e)
        {
            e.Graphics.Clear(BackColor);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            if (sprite != null)
            {
                int col = frame % Cols;
                int row = frame / Cols;
                if (row * Cell + Cell <= sprite.Height)
                {
                    e.Graphics.InterpolationMode = InterpolationMode.NearestNeighbor;
                    e.Graphics.PixelOffsetMode = PixelOffsetMode.Half;
                    e.Graphics.DrawImage(sprite, new Rectangle(0, 0, displaySize, displaySize),
                        new Rectangle(col * Cell, row * Cell, Cell, Cell), GraphicsUnit.Pixel);
                    return;
                }
            }
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            Color ring = Paused ? Color.Orange : Color.DeepSkyBlue;
            using (Pen pen = new Pen(ring, 3))
            {
                e.Graphics.DrawEllipse(pen, 8, 8, Width - 17, Height - 17);
            }
            using (SolidBrush dot = new SolidBrush(Color.White))
            {
                e.Graphics.FillEllipse(dot, Width / 2 - 3, Height / 2 - 3, 6, 6);
            }
        }
    }
}

'@

Add-Type -TypeDefinition $cs -ReferencedAssemblies $refs

# ---------------------------------------------------------------- UIA helpers

function Get-UiaElementAt([int]$x, [int]$y) {
  if (-not $script:uia) { return $null }
  try {
    $pt = [System.Windows.Point]::new([double]$x, [double]$y)
    return [System.Windows.Automation.AutomationElement]::FromPoint($pt)
  } catch { return $null }
}

function Get-UiaName($el) {
  try { return [string]$el.Current.Name } catch { return '' }
}

function Get-UiaType($el) {
  try { return [string]$el.Current.ControlType.ProgrammaticName } catch { return '' }
}

function Invoke-UiaClick([int]$x, [int]$y) {
  $el = Get-UiaElementAt $x $y
  if ($null -eq $el) { return @{ ok = $false; reason = 'uia-no-element' } }
  $name = Get-UiaName $el
  $type = Get-UiaType $el
  $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
  $cur = $el
  for ($i = 0; $i -lt 6 -and $null -ne $cur; $i++) {
    $n = Get-UiaName $cur
    $t = Get-UiaType $cur
    try {
      $p = $cur.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
      $p.Invoke()
      return @{ ok = $true; via = 'uia'; pattern = 'Invoke'; name = $n; type = $t }
    } catch { }
    try {
      $p = $cur.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
      $p.Toggle()
      return @{ ok = $true; via = 'uia'; pattern = 'Toggle'; name = $n; type = $t }
    } catch { }
    try {
      $p = $cur.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
      $p.Select()
      return @{ ok = $true; via = 'uia'; pattern = 'Select'; name = $n; type = $t }
    } catch { }
    try { $cur = $walker.GetParent($cur) } catch { $cur = $null }
  }
  return @{ ok = $false; reason = 'uia-no-pattern'; name = $name; type = $type }
}

function Invoke-UiaClickInWindow([IntPtr]$hwnd, [int]$x, [int]$y) {
  if (-not $script:uia -or $hwnd -eq [IntPtr]::Zero) { return @{ ok = $false; reason = 'uia-no-window' } }
  try {
    $root = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd)
    if ($null -eq $root) { return @{ ok = $false; reason = 'uia-no-window' } }
    $all = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
    $limit = [Math]::Min($all.Count, 4000)
    for ($i = 0; $i -lt $limit; $i++) {
      $cur = $all.Item($i)
      try {
        $r = $cur.Current.BoundingRectangle
        if ($r.IsEmpty) { continue }
        if ($x -lt $r.Left -or $x -gt $r.Right -or $y -lt $r.Top -or $y -gt $r.Bottom) { continue }
      } catch { continue }
      $n = Get-UiaName $cur
      $t = Get-UiaType $cur
      try {
        $p = $cur.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $p.Invoke()
        return @{ ok = $true; via = 'uia-hwnd'; pattern = 'Invoke'; name = $n; type = $t }
      } catch { }
      try {
        $p = $cur.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
        $p.Toggle()
        return @{ ok = $true; via = 'uia-hwnd'; pattern = 'Toggle'; name = $n; type = $t }
      } catch { }
      try {
        $p = $cur.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
        $p.Select()
        return @{ ok = $true; via = 'uia-hwnd'; pattern = 'Select'; name = $n; type = $t }
      } catch { }
    }
  } catch { }
  return @{ ok = $false; reason = 'uia-no-element' }
}

function Set-UiaTextInWindow([IntPtr]$hwnd, [string]$text, [bool]$replace) {
  if (-not $script:uia -or $hwnd -eq [IntPtr]::Zero) { return @{ ok = $false; reason = 'uia-no-window' } }
  try {
    $el = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd)
    if ($null -eq $el) { return @{ ok = $false; reason = 'uia-no-element' } }
    $vp = $el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    if ($replace) { $vp.SetValue($text) }
    else { $vp.SetValue([string]$vp.Current.Value + $text) }
    return @{ ok = $true; via = 'uia-hwnd'; pattern = 'Value'; name = (Get-UiaName $el); type = (Get-UiaType $el) }
  } catch {
    return @{ ok = $false; reason = 'uia-no-value' }
  }
}

function Set-UiaText([int]$x, [int]$y, [string]$text, [bool]$replace) {
  $el = Get-UiaElementAt $x $y
  if ($null -eq $el) { return @{ ok = $false; reason = 'uia-no-element' } }
  $name = Get-UiaName $el
  $type = Get-UiaType $el
  try {
    $vp = $el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    if ($replace) { $vp.SetValue($text) }
    else { $vp.SetValue([string]$vp.Current.Value + $text) }
    return @{ ok = $true; via = 'uia'; pattern = 'Value'; name = $name; type = $type }
  } catch { }
  try {
    $legacy = $el.GetCurrentPattern([System.Windows.Automation.LegacyIAccessiblePattern]::Pattern)
    $legacy.SetValue($text)
    return @{ ok = $true; via = 'uia'; pattern = 'LegacyValue'; name = $name; type = $type }
  } catch { }
  return @{ ok = $false; reason = 'uia-no-value'; name = $name; type = $type }
}

function Set-UiaFocus([int]$x, [int]$y) {
  $el = Get-UiaElementAt $x $y
  if ($null -eq $el) { return @{ ok = $false; reason = 'uia-no-element' } }
  $name = Get-UiaName $el
  $type = Get-UiaType $el
  try {
    $el.SetFocus()
    return @{ ok = $true; via = 'uia'; pattern = 'Focus'; name = $name; type = $type }
  } catch {
    return @{ ok = $false; reason = 'uia-no-focus'; name = $name; type = $type }
  }
}

function Invoke-UiaScroll([int]$x, [int]$y, [int]$delta) {
  $el = Get-UiaElementAt $x $y
  if ($null -eq $el) { return @{ ok = $false; reason = 'uia-no-element' } }
  $name = Get-UiaName $el
  $type = Get-UiaType $el
  $amount = if ($delta -gt 0) { [System.Windows.Automation.ScrollAmount]::SmallIncrement } else { [System.Windows.Automation.ScrollAmount]::SmallDecrement }
  try {
    $sp = $el.GetCurrentPattern([System.Windows.Automation.ScrollPattern]::Pattern)
    $sp.Scroll([System.Windows.Automation.ScrollAmount]::NoAmount, $amount)
    return @{ ok = $true; via = 'uia'; pattern = 'Scroll'; name = $name; type = $type }
  } catch { }
  try {
    $si = $el.GetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern)
    $si.ScrollIntoView()
    return @{ ok = $true; via = 'uia'; pattern = 'ScrollItem'; name = $name; type = $type }
  } catch { }
  return @{ ok = $false; reason = 'uia-no-scroll'; name = $name; type = $type }
}

# ---------------------------------------------------------------- window list

function Get-WindowsList {
  $result = @()
  $foreground = [long][DshInput]::GetForegroundWindow()
  foreach ($h in [DshInput]::EnumTopWindows()) {
    try {
      if (-not [DshInput]::IsWindowVisible($h)) { continue }
      $title = [DshInput]::WindowTitle($h)
      if ([string]::IsNullOrWhiteSpace($title)) { continue }
      $pid2 = [DshInput]::WindowPid($h)
      $procName = ''
      try { $procName = (Get-Process -Id $pid2 -ErrorAction Stop).ProcessName } catch { }
      $rect = [DshInput]::WindowRect($h)
      $result += @{
        hwnd = [long]$h
        title = $title
        className = [DshInput]::WindowClass($h)
        process = $procName
        pid = $pid2
        rect = @{ x = $rect[0]; y = $rect[1]; w = $rect[2]; h = $rect[3] }
        foreground = ([long]$h -eq $foreground)
        iconic = [DshInput]::IsIconic($h)
      }
    } catch { }
  }
  return ,$result
}

# ---------------------------------------------------------------- keyboard map

function Get-Vk([string]$name) {
  $n = $name.Trim().ToLower()
  switch ($n) {
    'ctrl' { return 0x11 }
    'control' { return 0x11 }
    'shift' { return 0x10 }
    'alt' { return 0x12 }
    'menu' { return 0x12 }
    'win' { return 0x5B }
    'lwin' { return 0x5B }
    'rwin' { return 0x5C }
    'enter' { return 0x0D }
    'return' { return 0x0D }
    'esc' { return 0x1B }
    'escape' { return 0x1B }
    'tab' { return 0x09 }
    'space' { return 0x20 }
    'backspace' { return 0x08 }
    'delete' { return 0x2E }
    'del' { return 0x2E }
    'insert' { return 0x2D }
    'ins' { return 0x2D }
    'home' { return 0x24 }
    'end' { return 0x23 }
    'pageup' { return 0x21 }
    'pagedown' { return 0x22 }
    'up' { return 0x26 }
    'down' { return 0x28 }
    'left' { return 0x25 }
    'right' { return 0x27 }
    'capslock' { return 0x14 }
    'numlock' { return 0x90 }
    'printscreen' { return 0x2C }
    'scrolllock' { return 0x91 }
    'pause' { return 0x13 }
    'apps' { return 0x5D }
    default {
      if ($n.Length -eq 1) { return [int][char]$n.ToUpper() }
      if ($n -match '^f([1-9]|1[0-2])$') { return 0x6F + [int]$Matches[1] }
      throw "unknown key: $name"
    }
  }
}

# ---------------------------------------------------------------- status

function Get-StatusResult {
  $cursor = [DshInput]::CursorPos()
  $fg = [DshInput]::GetForegroundWindow()
  $fgTitle = ''
  try { $fgTitle = [DshInput]::WindowTitle($fg) } catch { }
  return @{
    paused = [DshInput]::Paused
    pauseReason = [DshInput]::PauseReason
    lastUserInputAgeMs = [DshInput]::LastUserInputAgeMs()
    cursor = @{ x = $cursor[0]; y = $cursor[1] }
    foreground = @{
      hwnd = [long]$fg
      title = $fgTitle
      className = [DshInput]::WindowClass($fg)
      pid = [DshInput]::WindowPid($fg)
    }
    overlay = [DshOverlay]::VisibleNow()
    overlayRect = [DshOverlay]::Bounds()
    overlayHwnd = [DshOverlay]::HandleId()
    hotkey = 'Ctrl+Alt+Q'
    hotkeyRegistered = [DshInput]::HotkeyRegistered
    uia = $script:uia
    cursorMode = $script:cursorMode
    cursorHoldMs = $script:cursorHoldMs
    cursorSize = $script:cursorSize
    cursorStyle = $script:cursorStyle
    cursorState = if ([DshInput]::Paused) { 'unavailiable' } else { $script:cursorStyle }
    styles = $script:styleNames
    allowCursor = $script:allowCursor
    operate = if ($script:useReal) { 'real' } else { 'ai' }
    userActiveMs = [DshInput]::UserActiveMs
  }
}

function Get-PausedResult {
  if (-not [DshInput]::Paused) { return $null }
  return @{
    ok = $false
    paused = $true
    reason = 'paused'
    note = '主人已经暂停/接管输入。不要继续操作；等主人说继续，再调用 action:"resume"。'
  }
}

function Show-StateAt([string]$state, [int]$x, [int]$y, [switch]$Force) {
  if ($script:explicitHidden) { return }
  if ($script:useReal) { [DshOverlay]::Hide(); return }
  if (-not $script:allowCursor) { [DshOverlay]::Hide(); return }
  if ($script:cursorMode -eq 'hidden' -and -not $Force) { [DshOverlay]::Hide(); return }
  if ($script:styleNames -contains $state) { $script:cursorStyle = $state }
  [DshOverlay]::SetStyle($script:cursorStyle)
  [DshOverlay]::ShowAt($x, $y)
}

# 剪贴板经常被别的程序短暂占用，SetText/SetDataObject 会抛 "operation did not succeed"，重试几次。
function Set-ClipboardTextSafe([string]$value) {
  for ($i = 0; $i -lt 5; $i++) {
    try { [System.Windows.Forms.Clipboard]::SetText($value); return $true } catch { Start-Sleep -Milliseconds 80 }
  }
  return $false
}

function Restore-ClipboardSafe($savedText, $savedObj) {
  try {
    if ($null -ne $savedText) { [void](Set-ClipboardTextSafe $savedText) }
    elseif ($null -ne $savedObj) {
      for ($i = 0; $i -lt 5; $i++) {
        try { [System.Windows.Forms.Clipboard]::SetDataObject($savedObj, $true); break } catch { Start-Sleep -Milliseconds 80 }
      }
    }
    else { [System.Windows.Forms.Clipboard]::Clear() }
  } catch { }
}

# 陪伴模式保活：任何内部动作结束后，只要用户没显式收起、权限还在，就把光标放回最后位置。
function Keep-CompanionVisible {
  if ($script:cursorMode -ne 'companion') { return }
  if (-not $script:allowCursor) { return }
  if ($script:useReal) { return }
  if ($script:explicitHidden) { return }
  if ([DshOverlay]::VisibleNow()) { return }
  if ([DshOverlay]::HasLast) { [DshOverlay]::ShowAt([DshOverlay]::LastX, [DshOverlay]::LastY) }
}

# ---------------------------------------------------------------- requests

function Invoke-Request($req) {
  $cmd = [string]$req.cmd

  switch ($cmd) {
    'ping' { return @{ pong = $true } }
    'status' { try { Keep-CompanionVisible } catch { }; return Get-StatusResult }
    'setCursorMode' {
      $m = ([string]$req.mode).ToLower()
      if ($m -eq 'clean' -or $m -eq 'companion' -or $m -eq 'hidden') { $script:cursorMode = $m }
      if ($null -ne $req.holdMs) { $script:cursorHoldMs = [int]$req.holdMs }
      [DshOverlay]::SetMode($script:cursorMode, $script:cursorHoldMs)
      return @{ ok = $true; cursorMode = $script:cursorMode; cursorHoldMs = $script:cursorHoldMs }
    }
    'setCursorSize' {
      $s = [int]$req.size
      if ($s -ge 24 -and $s -le 192) { $script:cursorSize = $s }
      [DshOverlay]::SetSize($script:cursorSize)
      return @{ ok = $true; cursorSize = $script:cursorSize }
    }
    'setCursorStyle' {
      $s = ([string]$req.style).ToLower()
      if ($script:styleNames -contains $s) { $script:cursorStyle = $s }
      [DshOverlay]::SetStyle($script:cursorStyle)
      return @{ ok = $true; cursorStyle = $script:cursorStyle; styles = $script:styleNames }
    }
    'simulateUserInput' {
      [DshInput]::SimulateUserInput()
      return Get-StatusResult
    }
    'debug' {
      $h = [DshOverlay]::HandleId()
      $hr = @(0, 0, 0, 0)
      $vis = $false
      $ex = 0
      if ($h -ne 0) {
        $hr = [DshInput]::WindowRect([IntPtr]$h)
        $vis = [DshInput]::IsWindowVisible([IntPtr]$h)
        $ex = [DshInput]::WindowExStyle([IntPtr]$h)
      }
      return @{
        hwnd = $h
        visible = $vis
        rect = $hr
        bounds = [DshOverlay]::Bounds()
        exStyle = ('0x{0:X}' -f $ex)
        style = if ($h -ne 0) { '0x{0:X}' -f ([long][DshInput]::GetWindowLongPtrW([IntPtr]$h, -16)) } else { '0x0' }
        parent = if ($h -ne 0) { [long][DshInput]::GetParent([IntPtr]$h) } else { 0 }
        root = if ($h -ne 0) { [long][DshInput]::RootOf([IntPtr]$h) } else { 0 }
        topmost = (($ex -band 0x8) -ne 0)
        transparent = (($ex -band 0x20) -ne 0)
        noactivate = (($ex -band 0x08000000) -ne 0)
        toolwindow = (($ex -band 0x80) -ne 0)
        setWindowPosOk = [DshOverlay]::LastSetWindowPosOk
        setWindowPosError = [DshOverlay]::LastSetWindowPosError
      }
    }
    'windows' { return @{ windows = (Get-WindowsList) } }
    'windowAt' {
      $h = [DshInput]::WindowAt([int]$req.x, [int]$req.y)
      return @{
        hwnd = [long]$h
        title = [DshInput]::WindowTitle($h)
        className = [DshInput]::WindowClass($h)
        root = [long][DshInput]::RootOf($h)
      }
    }
    'uiaInfo' {
      $el = Get-UiaElementAt ([int]$req.x) ([int]$req.y)
      if ($null -eq $el) { return @{ ok = $false; reason = 'null' } }
      $r = $el.Current.BoundingRectangle
      return @{
        ok = $true
        name = (Get-UiaName $el)
        type = (Get-UiaType $el)
        className = [string]$el.Current.ClassName
        rect = @{ x = [int]$r.X; y = [int]$r.Y; w = [int]$r.Width; h = [int]$r.Height }
      }
    }
    'winInfo' {
      $h = [IntPtr][long]$req.hwnd
      $r = [DshInput]::WindowRect($h)
      return @{
        hwnd = [long]$h
        title = [DshInput]::WindowTitle($h)
        className = [DshInput]::WindowClass($h)
        visible = [DshInput]::IsWindowVisible($h)
        iconic = [DshInput]::IsIconic($h)
        rect = @{ x = $r[0]; y = $r[1]; w = $r[2]; h = $r[3] }
        foreground = ([long][DshInput]::GetForegroundWindow() -eq [long]$h)
      }
    }
    'setUserActiveMs' {
      [DshInput]::SetUserActiveMs([int]$req.ms)
      return Get-StatusResult
    }
    'move' {
      if ($script:useReal) { return @{ ok = $false; reason = 'real-cursor-mode'; note = '当前是「真光标」模式，没有 AI 光标可移动' } }
      if (-not $script:allowCursor) { return @{ ok = $false; reason = 'cursor-disabled'; note = '主人关了「允许助手修改用户光标」；不能移动 AI 光标' } }
      $script:explicitHidden = $false
      $x = [int]$req.x
      $y = [int]$req.y
      Show-StateAt $script:cursorStyle $x $y -Force
      return @{ ok = $true; via = 'overlay'; x = $x; y = $y; note = '只移动 AI 光标，没有移动主人的真实光标' }
    }
    'moveClient' {
      if ($script:useReal) { return @{ ok = $false; reason = 'real-cursor-mode'; note = '当前是「真光标」模式，没有 AI 光标可移动' } }
      if (-not $script:allowCursor) { return @{ ok = $false; reason = 'cursor-disabled'; note = '主人关了「允许助手修改用户光标」；不能移动 AI 光标' } }
      $script:explicitHidden = $false
      # Coopanion 的坐标都是「最近一次 capture 的窗口客户区像素」，这里先换回屏幕坐标再放光标。
      $targetHwnd = [long]$req.hwnd
      if ($targetHwnd -eq 0) { return @{ ok = $false; reason = 'need-target-hwnd' } }
      $target = [IntPtr]$targetHwnd
      if (-not [DshInput]::IsWindow($target)) { return @{ ok = $false; reason = 'target-hwnd-invalid'; hwnd = $targetHwnd } }
      $root = [DshInput]::RootOf($target)
      $sp = [DshInput]::ClientToScreenPoint($root, [int]$req.x, [int]$req.y)
      Show-StateAt $script:cursorStyle $sp[0] $sp[1] -Force
      return @{
        ok = $true; via = 'overlay'; x = $sp[0]; y = $sp[1]
        clientX = [int]$req.x; clientY = [int]$req.y; hwnd = [long]$root
        note = '只移动 AI 光标，没有移动主人的真实光标'
      }
    }
    'overlay' {
      if ($req.show -eq $false) { $script:explicitHidden = $true; [DshOverlay]::Hide(); return @{ ok = $true; visible = $false; cursorMode = $script:cursorMode; cursorState = $script:cursorStyle } }
      if (-not $script:allowCursor) { return @{ ok = $false; reason = 'cursor-disabled'; visible = $false; note = '主人关了「允许助手修改用户光标」；AI 光标不会显示' } }
      if ($script:useReal) { return @{ ok = $false; reason = 'real-cursor-mode'; visible = $false; note = '当前是「真光标」模式，AI 光标不显示；要显示请到设置里切回 AI 光标' } }
      $x = if ($null -ne $req.x) { [int]$req.x } elseif ([DshOverlay]::HasLast) { [DshOverlay]::LastX } else { [DshInput]::CursorPos()[0] }
      $y = if ($null -ne $req.y) { [int]$req.y } elseif ([DshOverlay]::HasLast) { [DshOverlay]::LastY } else { [DshInput]::CursorPos()[1] }
      $st = $script:cursorStyle
      if ($req.style) { $st = ([string]$req.style).ToLower() }
      if ($script:styleNames -notcontains $st) { $st = 'pointer' }
      $script:explicitHidden = $false
      Show-StateAt $st $x $y -Force
      return @{ ok = $true; visible = $true; x = $x; y = $y; cursorMode = $script:cursorMode; cursorSize = $script:cursorSize; cursorState = $script:cursorStyle }
    }
    'pause' {
      [DshInput]::Pause('api')
      if ($script:allowCursor -and -not $script:explicitHidden -and -not $script:useReal -and $script:cursorMode -ne 'hidden' -and [DshOverlay]::HasLast) { [DshOverlay]::ShowAt([DshOverlay]::LastX, [DshOverlay]::LastY) }
      return Get-StatusResult
    }
    'resume' {
      [DshInput]::Resume()
      $script:cursorStyle = 'pointer'
      [DshOverlay]::SetStyle('pointer')
      if ($script:allowCursor -and -not $script:explicitHidden -and -not $script:useReal -and $script:cursorMode -ne 'hidden' -and [DshOverlay]::HasLast) { [DshOverlay]::ShowAt([DshOverlay]::LastX, [DshOverlay]::LastY) }
      return Get-StatusResult
    }
    'click' {
      $x = [int]$req.x
      $y = [int]$req.y
      $button = if ($req.button) { [string]$req.button } else { 'left' }
      $count = if ($req.count) { [int]$req.count } else { 1 }
      $mode = if ($req.mode) { [string]$req.mode } else { 'auto' }
      $paused = Get-PausedResult
      if ($null -ne $paused) { return $paused }
      if ($script:cursorMode -ne 'companion') { [DshOverlay]::Hide() }

      if ($mode -eq 'physical' -and -not $script:useReal) {
        return @{
          ok = $false; reason = 'physical-mouse-forbidden'; strictNoRealMouse = $true
          note = '严格禁止动用真实鼠标；请改用 mode:"auto"（UIA / 窗口消息），不会移动主人的鼠标'
        }
      }

      $targetHwnd = [long]$req.hwnd
      if ($targetHwnd -eq 0) {
        return @{
          ok = $false; reason = 'need-target-hwnd'; strictNoRealMouse = $true
          note = '必须提供目标窗口 hwnd（先用 windows 拿 hwnd）；只按坐标点会点到主人正在用的窗口'
        }
      }
      $target = [IntPtr]$targetHwnd
      if (-not [DshInput]::IsWindow($target)) {
        return @{ ok = $false; reason = 'target-hwnd-invalid'; hwnd = $targetHwnd }
      }
      $root = [DshInput]::RootOf($target)
      if ([bool]$req.client) {
        $sp = [DshInput]::ClientToScreenPoint($root, [int]$req.x, [int]$req.y)
        $x = $sp[0]
        $y = $sp[1]
      }
      if ($script:useReal) {
        try {
          [DshInput]::PhysicalClick($x, $y, ($button -eq 'right'), $count)
          return @{
            ok = $true; via = 'physical'; hwnd = [long]$root; x = $x; y = $y
            button = $button; count = $count; verified = $false
            note = '真光标模式：移动真实鼠标并点击，结束后指针回原位'
          }
        } catch {
          return @{ ok = $false; reason = 'physical-failed'; error = $_.Exception.Message }
        }
      }
      $h = [DshInput]::ChildAt($root, $x, $y)
      if ($h -eq [IntPtr]::Zero) { $h = $root }
      $cls0 = [DshInput]::WindowClass($h)
      if ($button -eq 'left' -and $count -eq 1 -and $cls0 -match 'BUTTON|Button') {
        # BM_CLICK 直接让按钮发命令，不经过鼠标消息，也不抢焦点。
        [DshInput]::PostMessage($h, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
        Show-StateAt 'link' $x $y
        return @{ ok = $true; via = 'bm_click'; hwnd = [long]$h; target = [long]$root; verified = $false; note = '按钮 BM_CLICK；不移动鼠标、不抢焦点' }
      }
      $r = Invoke-UiaClickInWindow $root $x $y
      if ($r.ok) {
        $state = if ($r.pattern -and ([string]$r.type -match 'Edit|Document|Text')) { 'text' } elseif ($r.pattern) { 'link' } else { 'pointer' }
        Show-StateAt $state $x $y
        $r['x'] = $x
        $r['y'] = $y
        $r['hwnd'] = [long]$root
        $r['button'] = $button
        $r['count'] = $count
        return $r
      }
      $h = [DshInput]::ChildAt($root, $x, $y)
      if ($h -eq [IntPtr]::Zero) { $h = $root }
      [DshInput]::PostMouseClick($h, $x, $y, ($button -eq 'right'), $count)
      $cls = [DshInput]::WindowClass($h)
      $state2 = 'pointer'
      if ($cls -match 'BUTTON|Button|SysLink|Toolbar|Menu') { $state2 = 'link' }
      elseif ($cls -match 'EDIT|Edit|TextBox') { $state2 = 'text' }
      Show-StateAt $state2 $x $y
      return @{
        ok = $true; via = 'message-hwnd'; hwnd = [long]$h; target = [long]$root
        className = $cls; verified = $false
        note = '已投递给指定窗口；不移动真实鼠标，也不经过别的窗口'
      }

      $fallbackState = 'pointer'
      $r = $null
      if ($mode -eq 'uia' -or $mode -eq 'auto') {
        $r = Invoke-UiaClick $x $y
        if ($r.ok) {
          $state = if ($r.pattern -and ([string]$r.type -match 'Edit|Document|Text')) { 'text' } elseif ($r.pattern) { 'link' } else { 'pointer' }
          Show-StateAt $state $x $y
          $r['x'] = $x
          $r['y'] = $y
          $r['button'] = $button
          $r['count'] = $count
          return $r
        }
        # UIA 没点成，但已经读到控件类型：消息点击也按控件类型给状态。
        if ($r.type) {
          $t = [string]$r.type
          if ($t -match 'Edit|Document|Text') { $fallbackState = 'text' }
          elseif ($t -match 'Button|Link|MenuItem|ListItem|TabItem|CheckBox|RadioButton|TreeItem') { $fallbackState = 'link' }
        }
        # uia 模式也允许落到窗口消息：老控件没有 InvokePattern，但消息点击有效。
      }

      if ($mode -eq 'message' -or $mode -eq 'auto' -or $mode -eq 'uia') {
        $h = [DshInput]::WindowAt($x, $y)
        if ($h -ne [IntPtr]::Zero) {
          [DshInput]::PostMouseClick($h, $x, $y, ($button -eq 'right'), $count)
          $cls = [DshInput]::WindowClass($h)
          if ($fallbackState -eq 'pointer') {
            if ($cls -match 'BUTTON|Button|SysLink|Toolbar|Menu') { $fallbackState = 'link' }
            elseif ($cls -match 'EDIT|Edit|TextBox') { $fallbackState = 'text' }
          }
          Show-StateAt $fallbackState $x $y
          return @{
            ok = $true; via = 'message'; hwnd = [long]$h
            title = [DshInput]::WindowTitle($h)
            className = $cls
            verified = $false
            note = '窗口消息已投递，目标不一定处理；请截图确认'
          }
        }
        if ($mode -eq 'message') { return @{ ok = $false; reason = 'no-window' } }
      }

      if ($mode -eq 'physical' -and -not $script:useReal) {
        return @{
          ok = $false; reason = 'physical-mouse-forbidden'; strictNoRealMouse = $true
          note = '严格禁止动用真实鼠标；请改用 mode:"auto"（UIA / 窗口消息），不会移动主人的鼠标'
        }
      }

      Show-StateAt 'help' $x $y
      return @{
        ok = $false; reason = 'no-route'; needsPhysical = $false; strictNoRealMouse = $true
        note = 'UIA 与窗口消息都没成功；严格禁止用真实鼠标，改用其他不碰鼠标的方式或问主人'
      }
    }
    'type' {
      $text = [string]$req.text
      $mode = if ($req.mode) { [string]$req.mode } else { 'auto' }
      $replace = $false
      if ($null -ne $req.replace) { $replace = [bool]$req.replace }
      $hasPoint = ($null -ne $req.x -and $null -ne $req.y)
      $paused = Get-PausedResult
      if ($null -ne $paused) { return $paused }
      if ($script:cursorMode -ne 'companion') { [DshOverlay]::Hide() }

      if ($mode -eq 'physical' -and -not $script:useReal -and -not $script:allowFallback) {
        return @{
          ok = $false; reason = 'physical-keyboard-forbidden'; strictNoFocusSteal = $true
          note = '严格禁止抢输入焦点；physical 键盘会切前台，已禁用。到 设置 → 独立输入 → 回退 打开「后台无效时回退前台键盘」，或改用 type 的 auto（UIA Value / 窗口消息）'
        }
      }
      $targetHwnd = [long]$req.hwnd
      if ($targetHwnd -eq 0) {
        return @{
          ok = $false; reason = 'need-target-hwnd'; strictNoFocusSteal = $true
          note = '必须提供目标窗口 hwnd；不会把文字打进主人当前聚焦的输入框'
        }
      }
      $target = [IntPtr]$targetHwnd
      if (-not [DshInput]::IsWindow($target)) { return @{ ok = $false; reason = 'target-hwnd-invalid'; hwnd = $targetHwnd } }
      $root = [DshInput]::RootOf($target)
      if ([bool]$req.client -and $hasPoint) {
        $sp = [DshInput]::ClientToScreenPoint($root, [int]$req.x, [int]$req.y)
        $req.x = $sp[0]
        $req.y = $sp[1]
      }
      # 含非 ASCII（中文等）不能走 WM_CHAR / WM_SETTEXT：Chromium/Edge 会绕过 IME 出乱码。
      # 改成「写剪贴板 + Ctrl+V」，粘贴完把原剪贴板放回去；纯 ASCII 仍走下面的键入路径。
      if (-not $script:useReal -and ($text -match '[^\x00-\x7F]')) {
        $savedText = $null
        $savedObj = $null
        try {
          if ([System.Windows.Forms.Clipboard]::ContainsText()) { $savedText = [System.Windows.Forms.Clipboard]::GetText() }
          else { $savedObj = [System.Windows.Forms.Clipboard]::GetDataObject() }
        } catch { }
        try {
          if ($hasPoint) { Set-UiaFocus ([int]$req.x) ([int]$req.y) | Out-Null }
          elseif ([long][DshInput]::GetForegroundWindow() -ne [long]$root) { [DshInput]::FocusWindow($root) | Out-Null }
          # 粘贴会把文字送进当前焦点窗口，抢不到前台就宁可失败，也不要粘到别的程序里。
          if ([long][DshInput]::GetForegroundWindow() -ne [long]$root) {
            return @{ ok = $false; reason = 'focus-not-target'; note = '目标窗口没切到前台（可能被别的程序占着），没发 Ctrl+V，避免粘贴到别的窗口；请先切到目标再试，或改用真光标模式' }
          }
          if (-not (Set-ClipboardTextSafe $text)) {
            return @{ ok = $false; reason = 'clipboard-busy'; note = '剪贴板被别的程序占用，没能写入；稍后重试，或改用「真光标」模式输入' }
          }
          [DshInput]::PhysicalPaste($replace)
          Start-Sleep -Milliseconds 350
          # 粘贴会把目标窗口切到前台，这里把光标放回动作点（陪伴模式下不许因此消失）。
          if ($hasPoint) { Show-StateAt 'text' ([int]$req.x) ([int]$req.y) }
          elseif ([DshOverlay]::HasLast) { Show-StateAt 'text' ([DshOverlay]::LastX) ([DshOverlay]::LastY) }
          return @{
            ok = $true; via = 'clipboard-paste'; hwnd = [long]$root; target = [long]$root; verified = $false
            note = '含非 ASCII：已写剪贴板并发送 Ctrl+V（会切到目标窗口）；原剪贴板内容已恢复'
          }
        } catch {
          return @{ ok = $false; reason = 'clipboard-paste-failed'; error = $_.Exception.Message }
        } finally {
          Restore-ClipboardSafe $savedText $savedObj
        }
      }
      # 终端类窗口（conhost / Windows Terminal 等）自己读控制台输入，不处理投递过来的 WM_CHAR，
      # 所以 auto 模式先认出它们：开了前台回退就自动改走 physical，没开就明确失败并指出开关在哪。
      $rootClass = [DshInput]::WindowClass($root)
      if ($mode -eq 'auto' -and $rootClass -match 'ConsoleWindowClass|CASCADIA_HOSTING|PseudoConsoleWindow|mintty') {
        if ($script:allowFallback) { $mode = 'physical' }
        else {
          return @{
            ok = $false; reason = 'terminal-ignores-background-input'; terminal = $rootClass; verified = $false
            note = '这个窗口是终端，不接收后台投递的文字（投了也打不进去）。到 设置 → 独立输入 → 回退 打开「后台无效时回退前台键盘」，或者让助手用 mode=physical。'
          }
        }
      }
      if ($script:useReal -or $mode -eq 'physical') {
        try {
          $prev = [DshInput]::FocusWindow($root)
          [DshInput]::PhysicalText($text)
          if ($prev -ne [IntPtr]::Zero) { [DshInput]::FocusWindow($prev) | Out-Null }
          $viaNote = if ($script:useReal) { '真光标模式：真实键盘输入（会抢焦点，结束后切回原窗口）' } else { '前台回退：这个窗口不认后台投递，已切到前台用真实键盘打（会抢焦点，结束后切回原窗口）' }
          return @{ ok = $true; via = 'physical'; hwnd = [long]$root; verified = $false; note = $viaNote }
        } catch {
          return @{ ok = $false; reason = 'physical-failed'; error = $_.Exception.Message }
        }
      }
      $h = $root
      if ($hasPoint) {
        $child = [DshInput]::ChildAt($root, [int]$req.x, [int]$req.y)
        if ($child -ne [IntPtr]::Zero) { $h = $child }
      } else {
        # 没给坐标：投给目标窗口线程自己的焦点控件，而不是主人正在用的前台焦点。
        $focus = [DshInput]::FocusOfWindow($root)
        if ($focus -ne [IntPtr]::Zero -and [DshInput]::RootOf($focus) -eq $root) { $h = $focus }
      }

      $cls = [DshInput]::WindowClass($h)
      if ($cls -match 'EDIT|Edit|TextBox') {
        $cur = [DshInput]::GetWindowText($h)
        $want = if ($replace) { $text } else { $cur + $text }
        [DshInput]::SetTextMessage($h, $want) | Out-Null
        Start-Sleep -Milliseconds 60
        $now = [DshInput]::GetWindowText($h)
        if ($now -eq $want) {
          if ($hasPoint) { Show-StateAt 'text' ([int]$req.x) ([int]$req.y) }
          return @{ ok = $true; via = 'wm_settext'; hwnd = [long]$h; target = [long]$root; verified = $true; note = '直接写入目标 Edit 控件，未抢焦点、未移动鼠标' }
        }
      }

      $r = Set-UiaTextInWindow $h $text $replace
      if ($r.ok) {
        if ($hasPoint) { Show-StateAt 'text' ([int]$req.x) ([int]$req.y) }
        $r['hwnd'] = [long]$h
        $r['target'] = [long]$root
        return $r
      }

      [DshInput]::PostText($h, $text)
      if ($hasPoint) { Show-StateAt 'text' ([int]$req.x) ([int]$req.y) }
      return @{ ok = $true; via = 'message-hwnd'; hwnd = [long]$h; target = [long]$root; verified = $false; note = '已向目标窗口投递文字；不抢焦点' }
    }
    'key' {
      $mode = if ($req.mode) { [string]$req.mode } else { 'auto' }
      $paused = Get-PausedResult
      if ($null -ne $paused) { return $paused }
      $raw = [string]$req.keys
      # chords：[{vk, extended}, …] 的组合键数组，由 Coopanion 的 parseKeys 解析好传来；
      # 没有 chords 时才退回按名字解析（兼容 DSH 的调用方式）。
      $chords = @()
      if ($null -ne $req.chords) {
        foreach ($chord in $req.chords) {
          $list = @()
          foreach ($k in $chord) { $list += @{ vk = [int]$k.vk; ext = [bool]$k.extended } }
          if ($list.Count -gt 0) { $chords += ,$list }
        }
      } else {
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{ ok = $false; reason = 'keys required' } }
        $names = $raw -split '\+'
        $list = @()
        foreach ($n in $names) { $list += @{ vk = (Get-Vk $n); ext = $false } }
        if ($list.Count -gt 0) { $chords += ,$list }
      }
      if ($chords.Count -eq 0) { return @{ ok = $false; reason = 'keys required' } }

      if ($mode -eq 'physical' -and -not $script:useReal -and -not $script:allowFallback) {
        return @{
          ok = $false; reason = 'physical-keyboard-forbidden'; strictNoFocusSteal = $true
          note = '严格禁止抢输入焦点；physical 键盘会切前台，已禁用。到 设置 → 独立输入 → 回退 打开「后台无效时回退前台键盘」，或改用 key 的 auto（窗口消息）'
        }
      }
      $targetHwnd = [long]$req.hwnd
      if ($targetHwnd -eq 0) {
        return @{
          ok = $false; reason = 'need-target-hwnd'; strictNoFocusSteal = $true
          note = '必须提供目标窗口 hwnd；不会把按键打到主人当前聚焦的窗口'
        }
      }
      $target = [IntPtr]$targetHwnd
      if (-not [DshInput]::IsWindow($target)) { return @{ ok = $false; reason = 'target-hwnd-invalid'; hwnd = $targetHwnd } }
      $root = [DshInput]::RootOf($target)
      # 终端类窗口不处理投递的 WM_KEYDOWN，auto 模式先认出它们（同 type）。
      $rootClass = [DshInput]::WindowClass($root)
      if ($mode -eq 'auto' -and $rootClass -match 'ConsoleWindowClass|CASCADIA_HOSTING|PseudoConsoleWindow|mintty') {
        if ($script:allowFallback) { $mode = 'physical' }
        else {
          return @{
            ok = $false; reason = 'terminal-ignores-background-input'; terminal = $rootClass; verified = $false
            note = '这个窗口是终端，不接收后台投递的按键（投了也没反应）。到 设置 → 独立输入 → 回退 打开「后台无效时回退前台键盘」，或者让助手用 mode=physical。'
          }
        }
      }
      if ($script:useReal -or $mode -eq 'physical') {
        try {
          $vkList = New-Object 'System.Collections.Generic.List[UInt16]'
          foreach ($chord in $chords) { foreach ($k in $chord) { $vkList.Add([UInt16][int]$k.vk) } }
          $prev = [DshInput]::FocusWindow($root)
          [DshInput]::PhysicalKeySequence($vkList.ToArray())
          if ($prev -ne [IntPtr]::Zero) { [DshInput]::FocusWindow($prev) | Out-Null }
          $viaNote = if ($script:useReal) { '真光标模式：真实按键（会抢焦点，结束后切回原窗口）' } else { '前台回退：这个窗口不认后台投递，已切到前台用真实按键（会抢焦点，结束后切回原窗口）' }
          return @{ ok = $true; via = 'physical'; hwnd = [long]$root; keys = $raw; verified = $false; note = $viaNote }
        } catch {
          return @{ ok = $false; reason = 'physical-failed'; error = $_.Exception.Message }
        }
      }
      $h = $root
      $hasPoint = ($null -ne $req.x -and $null -ne $req.y)
      if ([bool]$req.client -and $hasPoint) {
        $sp = [DshInput]::ClientToScreenPoint($root, [int]$req.x, [int]$req.y)
        $req.x = $sp[0]
        $req.y = $sp[1]
      }
      if ($hasPoint) {
        $child = [DshInput]::ChildAt($root, [int]$req.x, [int]$req.y)
        if ($child -ne [IntPtr]::Zero) { $h = $child }
      } else {
        $focus = [DshInput]::FocusOfWindow($root)
        if ($focus -ne [IntPtr]::Zero -and [DshInput]::RootOf($focus) -eq $root) { $h = $focus }
      }
      foreach ($chord in $chords) {
        foreach ($k in $chord) { [DshInput]::PostKey($h, [int]$k.vk, $true, [bool]$k.ext, $false) }
        [Array]::Reverse($chord)
        foreach ($k in $chord) { [DshInput]::PostKey($h, [int]$k.vk, $false, [bool]$k.ext, $false) }
        Start-Sleep -Milliseconds 30
      }
      $script:cursorStyle = 'text'
      [DshOverlay]::SetStyle('text')
      return @{ ok = $true; via = 'message-hwnd'; hwnd = [long]$h; target = [long]$root; keys = $raw; verified = $false; note = '已向指定窗口投递按键；不抢焦点' }
    }
    'scroll' {
      $x = [int]$req.x
      $y = [int]$req.y
      $delta = if ($req.delta) { [int]$req.delta } else { -120 }
      $mode = if ($req.mode) { [string]$req.mode } else { 'auto' }
      $paused = Get-PausedResult
      if ($null -ne $paused) { return $paused }
      if ($script:cursorMode -ne 'companion') { [DshOverlay]::Hide() }

      if ($mode -eq 'physical' -and -not $script:useReal) {
        return @{
          ok = $false; reason = 'physical-mouse-forbidden'; strictNoRealMouse = $true
          note = '严格禁止动用真实鼠标；滚轮请用 mode:"auto"（窗口消息）'
        }
      }
      $targetHwnd = [long]$req.hwnd
      if ($targetHwnd -eq 0) {
        return @{
          ok = $false; reason = 'need-target-hwnd'; strictNoRealMouse = $true
          note = '必须提供目标窗口 hwnd；只按坐标滚动会滚到主人正在用的窗口'
        }
      }
      $target = [IntPtr]$targetHwnd
      if (-not [DshInput]::IsWindow($target)) { return @{ ok = $false; reason = 'target-hwnd-invalid'; hwnd = $targetHwnd } }
      $root = [DshInput]::RootOf($target)
      $h = [DshInput]::ChildAt($root, $x, $y)
      if ($h -eq [IntPtr]::Zero) { $h = $root }
      [DshInput]::PostMouseScroll($h, $x, $y, $delta)
      Show-StateAt 'vert' $x $y
      return @{ ok = $true; via = 'message-hwnd'; hwnd = [long]$h; target = [long]$root; delta = $delta; verified = $false; note = '已投递给指定窗口；不移动真实鼠标' }
    }
    'drag' {
      $x1 = [int]$req.x
      $y1 = [int]$req.y
      $x2 = [int]$req.toX
      $y2 = [int]$req.toY
      $mode = if ($req.mode) { [string]$req.mode } else { 'auto' }
      $duration = if ($req.durationMs) { [int]$req.durationMs } else { 400 }
      $dx = $x2 - $x1
      $dy = $y2 - $y1
      $dragState = if ([Math]::Abs($dx) -gt [Math]::Abs($dy) * 1.6) { 'horz' }
                   elseif ([Math]::Abs($dy) -gt [Math]::Abs($dx) * 1.6) { 'vert' }
                   elseif ($dx * $dy -gt 0) { 'dgn1' }
                   elseif ($dx * $dy -lt 0) { 'dgn2' }
                   else { 'move' }
      $paused = Get-PausedResult
      if ($null -ne $paused) { return $paused }
      if ($script:cursorMode -ne 'companion') { [DshOverlay]::Hide() }

      if ($mode -eq 'physical' -and -not $script:useReal) {
        return @{
          ok = $false; reason = 'physical-mouse-forbidden'; strictNoRealMouse = $true
          note = '严格禁止动用真实鼠标；拖拽请用 mode:"auto"（窗口消息）'
        }
      }
      $targetHwnd = [long]$req.hwnd
      if ($targetHwnd -eq 0) {
        return @{
          ok = $false; reason = 'need-target-hwnd'; strictNoRealMouse = $true
          note = '必须提供目标窗口 hwnd；只按坐标拖拽会拖到主人正在用的窗口'
        }
      }
      $target = [IntPtr]$targetHwnd
      if (-not [DshInput]::IsWindow($target)) { return @{ ok = $false; reason = 'target-hwnd-invalid'; hwnd = $targetHwnd } }
      $root = [DshInput]::RootOf($target)
      $h = [DshInput]::ChildAt($root, $x1, $y1)
      if ($h -eq [IntPtr]::Zero) { $h = $root }
      [DshInput]::PostMouseDrag($h, $x1, $y1, $x2, $y2, [Math]::Max(8, [int]($duration / 20)))
      Show-StateAt $dragState $x2 $y2
      return @{ ok = $true; via = 'message-hwnd'; hwnd = [long]$h; target = [long]$root; verified = $false; note = '已投递给指定窗口；不移动真实鼠标' }
    }
    'capture' {
      $path = [string]$req.path
      if ([string]::IsNullOrWhiteSpace($path)) { throw 'path required' }
      $wasVisible = [DshOverlay]::VisibleNow()
      if ($wasVisible) { [DshOverlay]::Hide() }
      try {
        $dir = [System.IO.Path]::GetDirectoryName($path)
        if (-not [string]::IsNullOrWhiteSpace($dir)) { [System.IO.Directory]::CreateDirectory($dir) | Out-Null }
        if ($req.rect) {
          $parts = ([string]$req.rect) -split ','
          $x = [int]$parts[0]; $y = [int]$parts[1]; $w = [int]$parts[2]; $h = [int]$parts[3]
          [DshInput]::CapturePng($path, $x, $y, $w, $h) | Out-Null
        } else {
          [DshInput]::CapturePng($path, 0, 0, 0, 0) | Out-Null
        }
      } finally {
        if ($wasVisible -and [DshOverlay]::HasLast) {
          [DshOverlay]::ShowAt([DshOverlay]::LastX, [DshOverlay]::LastY)
        }
      }
      return @{ ok = $true; path = $path }
    }
    'captureWindow' {
      $path = [string]$req.path
      if ([string]::IsNullOrWhiteSpace($path)) { throw 'path required' }
      $h = [IntPtr][long]$req.hwnd
      if ($h -eq [IntPtr]::Zero -or -not [DshInput]::IsWindow($h)) { return @{ ok = $false; reason = 'target-hwnd-invalid' } }
      $dir = [System.IO.Path]::GetDirectoryName($path)
      if (-not [string]::IsNullOrWhiteSpace($dir)) { [System.IO.Directory]::CreateDirectory($dir) | Out-Null }
      $maxW = if ($req.maxWidth) { [int]$req.maxWidth } else { 1280 }
      $maxH = if ($req.maxHeight) { [int]$req.maxHeight } else { 800 }
      $d = [DshInput]::CaptureWindowPng($path, $h, $maxW, $maxH, [bool]$req.includeFrame)
      $scale = if ($d[0] -gt 0) { [Math]::Round([double]$d[7] / [double]$d[0], 6) } else { 1.0 }
      return @{
        ok = $true; path = $path; hwnd = [long]$h
        width = $d[0]; height = $d[1]
        clientWidth = $d[2]; clientHeight = $d[3]
        clientOffsetX = $d[4]; clientOffsetY = $d[5]
        includeFrame = ([int]$d[6] -ne 0)
        scale = $scale
        title = [DshInput]::WindowTitle($h)
      }
    }
    'overlayShot' {
      $path = [string]$req.path
      if ([string]::IsNullOrWhiteSpace($path)) { throw 'path required' }
      $dir = [System.IO.Path]::GetDirectoryName($path)
      if (-not [string]::IsNullOrWhiteSpace($dir)) { [System.IO.Directory]::CreateDirectory($dir) | Out-Null }
      $s = 0
      if ($null -ne $req.size) { $s = [int]$req.size }
      if ($s -le 0) { $s = $script:cursorSize }
      [DshInput]::CapturePng($path, [DshOverlay]::LastX, [DshOverlay]::LastY, $s, $s) | Out-Null
      return @{ ok = $true; path = $path; x = [DshOverlay]::LastX; y = [DshOverlay]::LastY; size = $s }
    }
    'shutdown' {
      [DshOverlay]::Stop()
      [DshInput]::StopHooks()
      [DshInput]::StopHotkey()
      return @{ ok = $true }
    }
    default { throw "unknown command: $cmd" }
  }
}

# ---------------------------------------------------------------- main

$assetDir = Join-Path $PSScriptRoot 'assets\cursors'
try {
  [DshOverlay]::ConfigureStyles($assetDir)
  # 自定义素材目录：扫到的样式名并列进 styleNames（同名覆盖内置图，不重复列）。
  try { [DshOverlay]::LoadCustomStyles($script:cursorAssetDir) } catch { }
  foreach ($custom in [DshOverlay]::CustomStyleNames) {
    if ($script:styleNames -notcontains $custom) { $script:styleNames += $custom }
  }
  # 环境变量里的默认样式要在自定义名字补齐之后再校验（否则 sparkle 这种会被当成未知）。
  if ($script:envStyle -and ($script:styleNames -contains $script:envStyle)) { $script:cursorStyle = $script:envStyle }
  [DshOverlay]::SetStyle($script:cursorStyle)
  [DshOverlay]::SetMode($script:cursorMode, $script:cursorHoldMs)
  [DshOverlay]::SetSize($script:cursorSize)
  [DshOverlay]::SetAnimation($script:cursorAnimMs)
  # 只有「真光标」模式并且权限打开时才允许 physical，否则一律拒绝。
  [DshInput]::SetAllowPhysical((($script:useReal -and $script:allowCursor) -or $script:allowFallback))
} catch { }

# 陪伴模式：sidecar 一起来就把 AI 光标亮出来（放在主屏工作区中心），
# 不等第一次 move/click。召唤 / 隐藏 模式维持原行为；权限关掉或真光标模式也不显示。
if ($script:cursorMode -eq 'companion' -and $script:allowCursor -and -not $script:useReal) {
  try {
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $cx = [int]($wa.Left + [Math]::Floor($wa.Width / 2))
    $cy = [int]($wa.Top + [Math]::Floor($wa.Height / 2))
    [DshOverlay]::ShowAt($cx, $cy)
  } catch { }
}

[DshInput]::StartHotkey()
$ready = @{
  event = 'ready'
  pid = $PID
  uia = $script:uia
  hotkey = 'Ctrl+Alt+Q'
  version = '0.2.0'
}
[Console]::Out.WriteLine((ConvertTo-Json $ready -Compress))
[Console]::Out.Flush()

while ($true) {
  $line = [Console]::In.ReadLine()
  if ($null -eq $line) { break }
  if ([string]::IsNullOrWhiteSpace($line)) { continue }
  $id = $null
  try {
    $req = $line | ConvertFrom-Json
    $id = $req.id
    $result = Invoke-Request $req
    if ([string]$req.cmd -ne 'shutdown') {
      try { Keep-CompanionVisible } catch { }
    }
    if ($result -is [hashtable]) {
      $result['cursorState'] = if ([DshInput]::Paused) { 'unavailiable' } else { $script:cursorStyle }
    }
    $resp = @{ id = $id; ok = $true; result = $result }
  } catch {
    $resp = @{ id = $id; ok = $false; error = $_.Exception.Message }
  }
  [Console]::Out.WriteLine((ConvertTo-Json $resp -Compress -Depth 16))
  [Console]::Out.Flush()
  if ($req.cmd -eq 'shutdown') { break }
}


