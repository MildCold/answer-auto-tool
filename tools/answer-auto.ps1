<#

.SYNOPSIS
    Auto-answer helper: hotkey -> screenshot -> OCR -> DeepSeek API -> inject answer.

.DESCRIPTION
    Runs locally at the same integrity level as your PowerShell, so synthetic
    input and global hotkeys behave normally (no sandbox restrictions).

    One cycle (default hotkey Ctrl+Alt+V):
      1. Grab the target window (by -WindowTitle pattern, else foreground).
      2. OCR it with the Windows built-in Chinese OCR engine.
      3. Ask the configured OpenAI-compatible API (DeepSeek by default).
      4. Put the model's answer into the focused input box with SendInput.

    The API key lives in config.json next to this script. Nothing is sent
    anywhere except the configured API endpoint.

.PARAMETER Config
    Path to config.json. Defaults to config.json next to this script.

.PARAMETER Once
    Run exactly one cycle now, then exit. Useful for testing without hotkeys.

.PARAMETER Countdown
    Seconds to wait in -Once mode before capturing. Default 3.

.PARAMETER CaptureOnly
    Capture + OCR + print, but do not call the API and do not inject.
    Use this first to check OCR quality.

.PARAMETER NoInject
    Call the API and copy the answer to the clipboard, but do not type it.

.NOTES
    Pure ASCII source. Chinese only appears in config.json, which is UTF-8.
    Requires PowerShell 5.1+ and Windows 10/11 with the Chinese OCR
    language pack (zh-Hans-CN).
#>
[CmdletBinding()]
param(
    [string]$Config = '',
    [switch]$Once,
    [int]$Countdown = 3,
    [switch]$CaptureOnly,
    [switch]$NoInject,
    [switch]$AnswerOnly,
    [switch]$NoPick,
    [string]$WindowTitle = ''
)

$ErrorActionPreference = 'Stop'

# Windows PowerShell normally starts in STA, but a host that starts us in
# MTA (some IDEs, or -MTA) breaks WinForms, the clipboard and hotkeys. The
# .cmd launcher passes -STA explicitly; this check catches the other cases.
$apartment = [System.Threading.Thread]::CurrentThread.GetApartmentState().ToString()
if ($apartment -ne 'STA') {
    Write-Host ("This tool needs STA, but PowerShell is running in " + $apartment + " mode.") -ForegroundColor Red
    Write-Host "Start it like this instead:" -ForegroundColor Yellow
    Write-Host "  powershell -STA -ExecutionPolicy Bypass -File answer-auto.ps1" -ForegroundColor Gray
    exit 1
}


# Resolve the script folder unconditionally: it is needed later for ocr-prep.cs
# and config.json even when -Config was passed on the command line.
$scriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($scriptDir)) {
    try { $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path } catch { }
}
if ([string]::IsNullOrWhiteSpace($scriptDir)) {
    $scriptDir = (Get-Location).Path
}

if ([string]::IsNullOrWhiteSpace($Config)) {
    $Config = Join-Path $scriptDir 'config.json'
}

# PowerShell 5.1 defaults to legacy TLS; the API needs 1.2+.
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

# ---------------- assemblies / WinRT ----------------
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Runtime.WindowsRuntime

$null = [Windows.Globalization.Language, Windows.Foundation, ContentType = WindowsRuntime]
$null = [Windows.Graphics.Imaging.BitmapTransform, Windows.Foundation, ContentType = WindowsRuntime]
$null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]
$null = [Windows.Graphics.Imaging.SoftwareBitmap, Windows.Foundation, ContentType = WindowsRuntime]
$null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Foundation, ContentType = WindowsRuntime]
$null = [Windows.Graphics.Imaging.BitmapTransform, Windows.Foundation, ContentType = WindowsRuntime]
$null = [Windows.Storage.Streams.InMemoryRandomAccessStream, Windows.Foundation, ContentType = WindowsRuntime]
$null = [Windows.Storage.Streams.DataWriter, Windows.Foundation, ContentType = WindowsRuntime]

if (-not ('DshAutoNative' -as [type])) {
Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition @'
using System;
using System.Text;
using System.Windows.Forms;
using System.Runtime.InteropServices;

public static class DshAutoNative
{
    public const int HotkeyRun = 11;
    public const int HotkeyQuit = 12;
    public const int HotkeyRegion = 13;

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    // Screen coordinates, window rects and captured pixels only agree with each
    // other when the process is DPI aware; otherwise a 125%/150% display scale
    // silently offsets everything.
    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();

    [DllImport("kernel32.dll")]
    public static extern IntPtr GetConsoleWindow();

    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);

    // A console in QuickEdit mode stops answering writes the moment the user
    // clicks inside it, which looks exactly like the program freezing. This
    // tool only prints, so the mode buys nothing and costs a stuck window.
    // CONIN$ is opened directly because a redirected stdin leaves
    // GetStdHandle(STD_INPUT_HANDLE) invalid even though a console exists.
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFileW(string name, uint access, uint share,
                                             IntPtr sec, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int which);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetConsoleMode(IntPtr h, out uint mode);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetConsoleMode(IntPtr h, uint mode);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr h);

    public static string DisableQuickEdit()
    {
        IntPtr h = CreateFileW("CONIN$", 0xC0000000u, 0x00000003u, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h == IntPtr.Zero || h == new IntPtr(-1))
        {
            IntPtr stdin = GetStdHandle(-10);
            h = stdin;
        }
        if (h == IntPtr.Zero || h == new IntPtr(-1)) return "no console";

        uint mode;
        if (!GetConsoleMode(h, out mode)) { CloseHandle(h); return "no console mode"; }
        uint before = mode;
        mode |= 0x0080u;      // ENABLE_EXTENDED_FLAGS
        mode &= ~0x0040u;     // clear ENABLE_QUICK_EDIT_MODE
        bool ok = SetConsoleMode(h, mode);
        CloseHandle(h);
        return ok ? ("quickedit off (was 0x" + before.ToString("x") + ")") : "quickedit not changed";
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint nInputs, IntPtr pInputs, int cbSize);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowTextW(IntPtr hWnd, StringBuilder text, int maxCount);

    public static string ForegroundTitle()
    {
        StringBuilder sb = new StringBuilder(512);
        GetWindowTextW(GetForegroundWindow(), sb, 512);
        return sb.ToString();
    }

    // Let the CLR measure the real ABI layout instead of hardcoding byte
    // offsets. Hardcoded values broke on x64: mouse dwFlags lives at 20 there,
    // not 16, so every synthetic click silently did nothing. The keyboard
    // fields were also mixed up (wScan@6/dwFlags@8 is the x86 layout only).
    [StructLayout(LayoutKind.Sequential)]
    private struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct INPUT_LAYOUT
    {
        public uint type;
        public MOUSEINPUT mi;
    }

    private static int Stride()
    {
        return Marshal.SizeOf(typeof(INPUT_LAYOUT));
    }

    private static int UnionOffset()
    {
        return (int)Marshal.OffsetOf(typeof(INPUT_LAYOUT), "mi");
    }

    private static int MouseFlagOffset()
    {
        return UnionOffset() + (int)Marshal.OffsetOf(typeof(MOUSEINPUT), "dwFlags");
    }

    // KEYBDINPUT: wVk(2) wScan(2) dwFlags(4) time(4) ...
    private static int KeyVkOffset()   { return UnionOffset(); }
    private static int KeyScanOffset() { return UnionOffset() + 2; }
    private static int KeyFlagOffset() { return UnionOffset() + 4; }

    public static string LayoutInfo()
    {
        return "sizeof(INPUT)=" + Stride() +
               " union@" + UnionOffset() +
               " mouseFlags@" + MouseFlagOffset() +
               " keyScan@" + KeyScanOffset() +
               " keyFlags@" + KeyFlagOffset();
    }

    public static void SendVirtualKey(ushort vk)
    {
        int stride = Stride();
        IntPtr mem = Marshal.AllocHGlobal(stride * 2);
        try
        {
            for (int i = 0; i < stride * 2; i++) Marshal.WriteByte(mem, i, 0);
            Marshal.WriteInt32(mem, 0, 1);
            Marshal.WriteInt16(mem, KeyVkOffset(), (short)vk);
            int off = stride;
            Marshal.WriteInt32(mem, off, 1);
            Marshal.WriteInt16(mem, off + 4, (short)vk);
            Marshal.WriteInt32(mem, off + KeyFlagOffset(), 0x0002);
            SendInput(2, mem, stride);
        }
        finally { Marshal.FreeHGlobal(mem); }
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool GetWindowRect(IntPtr hWnd, ref RECT rect);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

    [DllImport("kernel32.dll")]
    public static extern uint GetCurrentThreadId();

    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    // Bring a window to the foreground. Windows eats the first click on an
    // inactive window as an activation click, so a synthetic click on a
    // background radio button would select nothing.
    public static bool ActivateWindow(IntPtr hWnd)
    {
        if (hWnd == IntPtr.Zero) return false;
        ShowWindow(hWnd, 9);
        IntPtr fg = GetForegroundWindow();
        if (fg == hWnd) return true;

        uint fgPid;
        uint fgThread = GetWindowThreadProcessId(fg, out fgPid);
        uint myThread = GetCurrentThreadId();
        bool attached = false;
        if (fgThread != 0 && fgThread != myThread)
        {
            attached = AttachThreadInput(myThread, fgThread, true);
        }
        bool ok = SetForegroundWindow(hWnd);
        if (attached) AttachThreadInput(myThread, fgThread, false);
        return ok;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT
    {
        public int X;
        public int Y;
    }

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetCursorPos(int x, int y);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool GetCursorPos(out POINT point);

    [DllImport("user32.dll")]
    private static extern IntPtr WindowFromPoint(POINT point);
    [DllImport("user32.dll")]
    private static extern IntPtr GetAncestor(IntPtr hWnd, uint flags);

    // Top-level window under a screen point. Region mode has no window handle
    // to activate before clicking, so it asks the screen instead - otherwise the
    // first click on an inactive window is eaten as an activation click.
    public static IntPtr TopWindowAt(int x, int y)
    {
        POINT p = new POINT();
        p.X = x;
        p.Y = y;
        IntPtr h = WindowFromPoint(p);
        if (h == IntPtr.Zero) return h;
        return GetAncestor(h, 2);   // GA_ROOT
    }

    // Click at absolute screen coordinates.
    //
    // dwFlags position comes from MouseFlagOffset(), measured by the CLR above.
    // A button-up is sent before and after the click, so an interrupted click
    // can never leave the left button stuck down.
    private static void SendMouseFlag(uint flag)
    {
        int stride = Stride();
        IntPtr mem = Marshal.AllocHGlobal(stride);
        try
        {
            for (int i = 0; i < stride; i++) Marshal.WriteByte(mem, i, 0);
            Marshal.WriteInt32(mem, 0, 0);                 // INPUT_MOUSE
            Marshal.WriteInt32(mem, MouseFlagOffset(), (int)flag);
            SendInput(1, mem, stride);
        }
        finally { Marshal.FreeHGlobal(mem); }
    }

    // Press and release in ONE SendInput call. Two separate calls left a
    // window where killing the process (or a crash) kept the button down,
    // which turns every later touchpad tap into a drag.
    private static void SendLeftClickAtomic()
    {
        int stride = Stride();
        int off = MouseFlagOffset();
        IntPtr mem = Marshal.AllocHGlobal(stride * 2);
        try
        {
            for (int i = 0; i < stride * 2; i++) Marshal.WriteByte(mem, i, 0);

            Marshal.WriteInt32(mem, 0, 0);              // INPUT_MOUSE
            Marshal.WriteInt32(mem, off, 0x0002);       // LEFTDOWN

            Marshal.WriteInt32(mem, stride, 0);
            Marshal.WriteInt32(mem, stride + off, 0x0004); // LEFTUP

            SendInput(2, mem, stride);
        }
        finally { Marshal.FreeHGlobal(mem); }
    }

    // Returns true only when the click was actually delivered at (x,y).
    //
    // SetCursorPos can fail (access denied, lock screen, an elevated target),
    // and clicking anyway would press the button wherever the cursor happens
    // to be. So the move is verified first and the click is refused when the
    // cursor did not arrive. The caller's cursor is restored afterwards.
    public static bool ClickAt(int x, int y, bool restoreCursor)
    {
        POINT before;
        bool haveBefore = GetCursorPos(out before);

        // Clear any button state left behind by an earlier run.
        SendMouseFlag(0x0004);                              // LEFTUP
        System.Threading.Thread.Sleep(20);

        SetCursorPos(x, y);
        System.Threading.Thread.Sleep(70);

        POINT now;
        GetCursorPos(out now);
        bool onTarget = (Math.Abs(now.X - x) <= 2 && Math.Abs(now.Y - y) <= 2);

        if (!onTarget)
        {
            // Clicking here would hit the wrong place: refuse and bail out.
            if (restoreCursor && haveBefore) SetCursorPos(before.X, before.Y);
            LastClickNote = "cursor move blocked: wanted (" + x + "," + y +
                            ") but cursor is (" + now.X + "," + now.Y + ")";
            return false;
        }

        SendLeftClickAtomic();   // press + release together

        if (restoreCursor && haveBefore)
        {
            System.Threading.Thread.Sleep(60);
            SetCursorPos(before.X, before.Y);
        }

        LastClickNote = "clicked at (" + x + "," + y + ")";
        return true;
    }

    public static string LastClickNote = "";
    public static int SendUnicode(string text, int delayMs)
    {
        int stride = Stride();
        int delivered = 0;

        foreach (char ch in text)
        {
            if (ch == '\n' || ch == '\r')
            {
                SendVirtualKey(0x0D);
                delivered++;
            }
            else
            {
                IntPtr mem = Marshal.AllocHGlobal(stride * 2);
                try
                {
                    for (int i = 0; i < stride * 2; i++) Marshal.WriteByte(mem, i, 0);
                    Marshal.WriteInt32(mem, 0, 1);
                    Marshal.WriteInt16(mem, KeyScanOffset(), (short)ch);
                    Marshal.WriteInt32(mem, KeyFlagOffset(), 0x0004);
                    int off = stride;
                    Marshal.WriteInt32(mem, off, 1);
                    Marshal.WriteInt16(mem, off + KeyScanOffset(), (short)ch);
                    Marshal.WriteInt32(mem, off + KeyFlagOffset(), 0x0006);
                    if (SendInput(2, mem, stride) == 2) delivered++;
                }
                finally { Marshal.FreeHGlobal(mem); }
            }
            if (delayMs > 0) System.Threading.Thread.Sleep(delayMs);
        }

        return delivered;
    }
}

public sealed class DshAutoListener : NativeWindow, IDisposable
{
    public event Action<int> Hotkey;

    public void Create()
    {
        CreateParams cp = new CreateParams();
        cp.Caption = "DshAutoListenerWindow";
        cp.Parent = new IntPtr(-3);
        CreateHandle(cp);
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == 0x0312)
        {
            Action<int> h = Hotkey;
            if (h != null) h(m.WParam.ToInt32());
        }
        base.WndProc(ref m);
    }

    public void Dispose()
    {
        if (Handle != IntPtr.Zero) DestroyHandle();
    }
}

// A plain Form flickers badly here: every mouse move invalidates it, Windows
// erases the client area with BackColor (a full screen of black) before the
// paint runs, so dragging shows black flashes instead of the screen. Opaque +
// AllPaintingInWmPaint removes that erase, and OptimizedDoubleBuffer draws into
// an offscreen buffer that is blitted in one go.
public sealed class DshPickOverlay : Form
{
    public DshPickOverlay()
    {
        SetStyle(ControlStyles.Opaque
               | ControlStyles.AllPaintingInWmPaint
               | ControlStyles.UserPaint
               | ControlStyles.OptimizedDoubleBuffer, true);
        UpdateStyles();
    }

    protected override void OnPaintBackground(PaintEventArgs e)
    {
        // intentionally empty: the overlay paints every pixel itself
    }
}
'@
}

# ---------------- logging ----------------
# Must happen before any capture or window is created, so screen pixels,
# cursor positions and window rects all use the same physical pixel grid.
try { $null = [DshAutoNative]::SetProcessDPIAware() } catch { }

$logPath = Join-Path $scriptDir 'answer-auto.log'

# Keep the log from growing without bound: past 2 MB it is moved to .1 and a
# fresh file starts. Checked every 200 writes, not once per line.
$script:logWrites = 0
function Write-Log([string]$msg) {
    try {
        $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $msg
        Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
        $script:logWrites++
        if (($script:logWrites % 200) -eq 0) {
            $fi = Get-Item -LiteralPath $logPath -ErrorAction SilentlyContinue
            if ($fi -and $fi.Length -gt 2MB) {
                Move-Item -LiteralPath $logPath -Destination ($logPath + ".1") -Force -ErrorAction SilentlyContinue
                Add-Content -LiteralPath $logPath -Value ((Get-Date -Format "yyyy-MM-dd HH:mm:ss") + "  log rotated, previous " + $fi.Length + " bytes") -Encoding UTF8
            }
        }
    }
    catch { }
}

# Clicking inside a console window switches it to text selection, and from that
# moment every write to it blocks - the program looks dead until the user
# presses Esc. Answer printing is all this tool does, so selection is not worth
# that failure mode.
try { Write-Log ("console: " + [DshAutoNative]::DisableQuickEdit()) } catch { }

# The answer line. Nothing else: no label, no frame. showText only decides
# whether the surrounding noise (capture info, OCR dump, model chatter) is
# echoed as well - the answer itself is always printed.
function Show-Answer([string]$answer) {
    if ($cfg.showText) {
        Write-Host $answer -ForegroundColor Yellow
    }
    else {
        Write-Host $answer
    }
}

# Progress chatter. Silent unless showText is on, so the window only carries the
# answer. Errors and warnings never go through here - they must stay visible.
function Write-Info([string]$msg, [string]$color = 'Gray') {
    if ($cfg.showText) {
        Write-Host $msg -ForegroundColor $color
    }
}

# Record the ABI layout once, so the log proves which offsets are really used.
try { Write-Log ("input layout: " + [DshAutoNative]::LayoutInfo()) } catch { }

# ---------------- config ----------------
if (-not (Test-Path -LiteralPath $Config)) {
    Write-Host "Config not found: $Config" -ForegroundColor Red
    Write-Host "Copy config.example.json to config.json and fill in your API key." -ForegroundColor Yellow
    exit 1
}

$cfg = Get-Content -LiteralPath $Config -Raw -Encoding UTF8 | ConvertFrom-Json

if ([string]::IsNullOrWhiteSpace($cfg.apiKey)) {
    Write-Host "config.json has no apiKey. Fill it in first." -ForegroundColor Red
    Write-Host "Get one at https://platform.deepseek.com/ -> API Keys" -ForegroundColor Yellow
    exit 1
}

if ($cfg.apiKey -match 'REPLACE|YOUR_KEY|YOUR_DEEPSEEK|sk-xxx|sk-\.\.\.') {
    Write-Host "config.json still contains the placeholder API key." -ForegroundColor Red
    Write-Host 'Replace  "apiKey": "sk-REPLACE_WITH_YOUR_DEEPSEEK_KEY"  with your real key.' -ForegroundColor Yellow
    Write-Host "Get one at https://platform.deepseek.com/ -> API Keys" -ForegroundColor Yellow
    exit 1
}

# Only the official endpoint needs a real sk- key. A LAN gateway or a local
# model server takes any placeholder, so do not nag in that case.
if (([string]$cfg.apiUrl -match 'api\.deepseek\.com') -and ($cfg.apiKey -notmatch '^sk-')) {
    Write-Host "Warning: apiKey does not start with 'sk-'. DeepSeek keys look like sk-xxxxxxxx." -ForegroundColor Yellow
}

# normalize defaults
$cfg | Add-Member -NotePropertyName apiUrl -NotePropertyValue $(if ($cfg.apiUrl) { $cfg.apiUrl } else { 'https://api.deepseek.com/v1/chat/completions' }) -Force
$cfg | Add-Member -NotePropertyName model -NotePropertyValue $(if ($cfg.model) { $cfg.model } else { 'deepseek-chat' }) -Force
$cfg | Add-Member -NotePropertyName windowTitle -NotePropertyValue $(if ($null -ne $cfg.windowTitle) { $cfg.windowTitle } else { '' }) -Force
$cfg | Add-Member -NotePropertyName ocrLanguage -NotePropertyValue $(if ($cfg.ocrLanguage) { $cfg.ocrLanguage } else { 'zh-Hans-CN' }) -Force
$cfg | Add-Member -NotePropertyName delayMs -NotePropertyValue $(if ($null -ne $cfg.delayMs) { $cfg.delayMs } else { 8 }) -Force
$cfg | Add-Member -NotePropertyName maxChars -NotePropertyValue $(if ($cfg.maxChars) { $cfg.maxChars } else { 6000 }) -Force
$cfg | Add-Member -NotePropertyName inject -NotePropertyValue $(if ($null -ne $cfg.inject) { $cfg.inject } else { $true }) -Force
$cfg | Add-Member -NotePropertyName enterAfter -NotePropertyValue $(if ($null -ne $cfg.enterAfter) { $cfg.enterAfter } else { $false }) -Force
if ($null -eq $cfg.clickChoices) { $cfg | Add-Member -NotePropertyName clickChoices -NotePropertyValue $true -Force }
if ($null -eq $cfg.ocrContrast) { $cfg | Add-Member -NotePropertyName ocrContrast -NotePropertyValue 1.0 -Force }
if ($null -eq $cfg.answerOnly) { $cfg | Add-Member -NotePropertyName answerOnly -NotePropertyValue $true -Force }
# Off by default: the window shows the answer and nothing else.
if ($null -eq $cfg.showText) { $cfg | Add-Member -NotePropertyName showText -NotePropertyValue $false -Force }
if ($null -eq $cfg.voteCount) { $cfg | Add-Member -NotePropertyName voteCount -NotePropertyValue 1 -Force }
if ($null -eq $cfg.mouseAnchor) { $cfg | Add-Member -NotePropertyName mouseAnchor -NotePropertyValue $true -Force }
if ($null -eq $cfg.restoreCursor) { $cfg | Add-Member -NotePropertyName restoreCursor -NotePropertyValue $true -Force }
if ($null -eq $cfg.ocrEnhance) { $cfg | Add-Member -NotePropertyName ocrEnhance -NotePropertyValue $true -Force }
if ($null -eq $cfg.ocrBackend) { $cfg | Add-Member -NotePropertyName ocrBackend -NotePropertyValue 'rapidocr' -Force }
if ($null -eq $cfg.pythonPath) { $cfg | Add-Member -NotePropertyName pythonPath -NotePropertyValue '' -Force }
if ($null -eq $cfg.rapidUpscale) { $cfg | Add-Member -NotePropertyName rapidUpscale -NotePropertyValue 2.0 -Force }
if ($null -eq $cfg.rapidMaxSide) { $cfg | Add-Member -NotePropertyName rapidMaxSide -NotePropertyValue 2200 -Force }
if ($null -eq $cfg.ocrTimeoutMs) { $cfg | Add-Member -NotePropertyName ocrTimeoutMs -NotePropertyValue 60000 -Force }
if ($null -eq $cfg.ocrUpscale) { $cfg | Add-Member -NotePropertyName ocrUpscale -NotePropertyValue 2.0 -Force }
if ($null -eq $cfg.captureMode) {
    $cfg | Add-Member -NotePropertyName captureMode -NotePropertyValue $(if ($cfg.useRegion) { 'region' } else { 'foreground' }) -Force
}
if ($null -eq $cfg.useRegion) { $cfg | Add-Member -NotePropertyName useRegion -NotePropertyValue $false -Force }
if ($null -eq $cfg.regionLeft) { $cfg | Add-Member -NotePropertyName regionLeft -NotePropertyValue 0 -Force }
if ($null -eq $cfg.regionTop) { $cfg | Add-Member -NotePropertyName regionTop -NotePropertyValue 0 -Force }
if ($null -eq $cfg.regionWidth) { $cfg | Add-Member -NotePropertyName regionWidth -NotePropertyValue 0 -Force }
if ($null -eq $cfg.regionHeight) { $cfg | Add-Member -NotePropertyName regionHeight -NotePropertyValue 0 -Force }
if ($null -eq $cfg.choicePreviewSec) { $cfg | Add-Member -NotePropertyName choicePreviewSec -NotePropertyValue 2 -Force }
$script:regionHotkeyName = 'Ctrl+Alt+R'
$cfg | Add-Member -NotePropertyName cropTop -NotePropertyValue $(if ($null -ne $cfg.cropTop) { $cfg.cropTop } else { 0 }) -Force
$cfg | Add-Member -NotePropertyName systemPrompt -NotePropertyValue $(if ($cfg.systemPrompt) { $cfg.systemPrompt } else { '' }) -Force

if (-not $cfg.systemPrompt) {
    # Default prompt lives in config.json (UTF-8). This fallback is ASCII on purpose
    # so the script itself never depends on source-file encoding.
        $cfg.systemPrompt = 'Answer ONE question from OCR text. Output STRICT JSON only.' +
        ' Choice: {"type":"choice","answer":"B"}  (multi: "ABD")' +
        ' True/false: {"type":"choice","answer":"T"} or "F"' +
        ' Fill-in: {"type":"fill","text":"..."}' +
        ' No explanation, no markdown, no code fence.'
}

if ($WindowTitle) {
    $cfg.windowTitle = $WindowTitle
    $cfg.captureMode = 'title'
}

# ---------------- OCR preprocessing ----------------
# Small dark-theme text is the main cause of OCR errors. Upscaling 2x plus
# inversion plus a contrast stretch fixes it; 3x makes it worse.
$ocrPrepSource = Join-Path $scriptDir 'ocr-prep.cs'
if ((Test-Path -LiteralPath $ocrPrepSource) -and -not ('OcrPrep' -as [type])) {
    Add-Type -Path $ocrPrepSource -ReferencedAssemblies System.Drawing
}

# Returns @{ Bitmap = <enhanced>; Scale = <factor applied> } or the input
# bitmap unchanged when enhancement is off/unavailable.
function Optimize-ForOcr([System.Drawing.Bitmap]$bmp) {
    $factor = 1.0

    if (-not $cfg.ocrEnhance) {
        return [pscustomobject]@{ Bitmap = $bmp; Scale = $factor }
    }

    $target = [double]$cfg.ocrUpscale
    if ($target -lt 1.0) { $target = 1.0 }

    # Keep the result inside the OCR engine's practical size limit.
    $maxSide = 3000
    if (($bmp.Width * $target) -gt $maxSide) { $target = $maxSide / $bmp.Width }
    if (($bmp.Height * $target) -gt $maxSide) {
        $byHeight = $maxSide / $bmp.Height
        if ($byHeight -lt $target) { $target = $byHeight }
    }
    if ($target -lt 1.0) { $target = 1.0 }

    try {
        $better = [OcrPrep]::Improve($bmp, $target, [double]$cfg.ocrContrast)
        return [pscustomobject]@{ Bitmap = $better; Scale = $target }
    }
    catch {
        Write-Log ("ocr enhance failed: " + $_.Exception.Message)
        return [pscustomobject]@{ Bitmap = $bmp; Scale = 1.0 }
    }
}

# Answer-only mode: print the answer in this console and touch nothing else.
$script:answerOnlyMode = [bool]($AnswerOnly -or $cfg.answerOnly)

# ---------------- WinRT async helper ----------------
function Await-WinRT($Operation, [Type]$ResultType) {
    $methods = [System.WindowsRuntimeSystemExtensions].GetMethods()
    $method = $null
    foreach ($m in $methods) {
        if ($m.Name -ne 'AsTask') { continue }
        if (-not $m.IsGenericMethod) { continue }
        $ps = $m.GetParameters()
        if ($ps.Count -ne 1) { continue }
        if ($ps[0].ParameterType.Name -ne ('IAsyncOperation' + [string][char]0x60 + '1')) { continue }
        $method = $m
        break
    }
    if ($null -eq $method) { throw "AsTask not found on WindowsRuntimeSystemExtensions." }

    $generic = $method.MakeGenericMethod($ResultType)
    $task = $generic.Invoke($null, @($Operation))
    $task.Wait()
    return $task.Result
}

function Get-OcrEngine {
    $lang = New-Object Windows.Globalization.Language($cfg.ocrLanguage)
    $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage($lang)
    if ($null -eq $engine) {
        $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
    }
    if ($null -eq $engine) { throw "No usable OCR engine. Install the Chinese OCR language pack (zh-Hans-CN)." }
    return $engine
}

function Ocr-Bitmap([System.Drawing.Bitmap]$bmp) {
    $engine = Get-OcrEngine

    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $bytes = $ms.ToArray()
    $ms.Dispose()

    $ras = New-Object Windows.Storage.Streams.InMemoryRandomAccessStream
    $writer = New-Object Windows.Storage.Streams.DataWriter($ras)
    $writer.WriteBytes($bytes)
    $null = Await-WinRT ($writer.StoreAsync()) ([uint32])
    $null = Await-WinRT ($writer.FlushAsync()) ([bool])
    $writer.DetachStream()
    $ras.Seek(0)

    $decoder = Await-WinRT ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($ras)) ([Windows.Graphics.Imaging.BitmapDecoder])
    $bitmap = Await-WinRT ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
    $result = Await-WinRT ($engine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])

    $sb = New-Object System.Text.StringBuilder
    $words = New-Object System.Collections.ArrayList
    foreach ($line in $result.Lines) {
        [void]$sb.AppendLine($line.Text)
        foreach ($w in $line.Words) {
            $r = $w.BoundingRect
            [void]$words.Add([pscustomobject]@{
                Text = $w.Text
                X    = [double]$r.X
                Y    = [double]$r.Y
                W    = [double]$r.Width
                H    = [double]$r.Height
            })
        }
    }

    return [pscustomobject]@{
        Text  = $sb.ToString().Trim()
        Words = $words
    }
}

# ---------------- RapidOCR backend ----------------
# Windows OCR caps out on small Chinese text (measured 53-86% character error
# on 10pt UI text, versus 0% for RapidOCR on the same image). RapidOCR loads
# its models in ~1.3s, so it runs as a persistent worker and each question
# then costs about 1s.

function Get-PythonExe {
    if ($cfg.pythonPath -and (Test-Path -LiteralPath $cfg.pythonPath)) { return $cfg.pythonPath }

    $candidates = @()

    # DeepSeek Harness ?????????????????DSH ????????????????????
    # ????????????????????????????????????????? clone ??????????
    if ($env:USERPROFILE) {
        $runtimes = Join-Path $env:USERPROFILE '.dsh\dsh-runtimes'
        if (Test-Path -LiteralPath $runtimes) {
            foreach ($d in @(Get-ChildItem -LiteralPath $runtimes -Directory -ErrorAction SilentlyContinue)) {
                $candidates += (Join-Path $d.FullName 'dependencies\python\python.exe')
            }
        }
    }

    $candidates += @(
        'C:\Program Files\Python313\python.exe',
        'C:\Program Files\Python312\python.exe',
        'C:\Program Files\Python311\python.exe',
        'C:\Python313\python.exe',
        'C:\Python312\python.exe',
        'C:\Python311\python.exe'
    )
    # python.org's installer puts a per-user install here by default, which is
    # not on PATH unless the user ticked the box.
    if ($env:LOCALAPPDATA) {
        foreach ($v in '313', '312', '311', '310', '39') {
            $candidates += (Join-Path $env:LOCALAPPDATA ('Programs\Python\Python' + $v + '\python.exe'))
        }
    }
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { return $c }
    }

    $cmd = Get-Command python -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    # Last resort: the py launcher, which knows where python lives even when it
    # is not on PATH.
    $pyLauncher = Get-Command py -ErrorAction SilentlyContinue
    if ($pyLauncher) {
        try {
            $exe = (& $pyLauncher.Source -3 -c "import sys; print(sys.executable)" 2>$null | Select-Object -First 1)
            if ($exe -and (Test-Path -LiteralPath $exe.Trim())) { return $exe.Trim() }
        }
        catch { }
    }
    return $null
}

function Start-OcrDaemon {
    if ($null -ne $script:ocrProc -and -not $script:ocrProc.HasExited) { return $script:ocrProc }

    $py = Get-PythonExe
    if (-not $py) {
        throw "Python not found. Install it from python.org (tick 'Add python.exe to PATH'), then run:  pip install rapidocr-onnxruntime  - or set pythonPath in config.json, or set ocrBackend to 'windows'."
    }
    Write-Log ("python: " + $py)

    $daemon = Join-Path $scriptDir 'ocr_daemon.py'
    if (-not (Test-Path -LiteralPath $daemon)) {
        throw "ocr_daemon.py not found next to answer-auto.ps1"
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $py
    $psi.Arguments = '"' + $daemon + '"'
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    # .NET writes a 3-byte UTF-8 BOM into this pipe once, when the console input
    # encoding is UTF-8 (which `chcp 65001` in run-answer-auto.cmd makes it).
    # ProcessStartInfo has no StandardInputEncoding on .NET Framework 4.x, so it
    # cannot be pinned here; ocr_daemon.py strips the BOM instead.
    # Python defaults to the system ANSI code page on pipes (GBK here), which
    # turns the returned JSON into mojibake. Force UTF-8 on both directions.
    $psi.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'
    $psi.EnvironmentVariables['PYTHONUTF8'] = '1'

    $proc = [System.Diagnostics.Process]::Start($psi)

    # stderr is redirected but deliberately never read here. Draining it with a
    # PowerShell event handler does not work reliably: the handler needs the
    # runspace, and the runspace is blocked waiting for OCR, so the pipe fills
    # and the worker deadlocks mid-frame. The worker sends its own diagnostics
    # to ocr_daemon.log instead, which leaves this pipe empty.
    $readyTask = $proc.StandardOutput.ReadLineAsync()
    # Loading the ONNX models can take far longer on a loaded machine than the
    # 1.3 s measured on an idle one, so startup gets a more generous budget than
    # a single frame does.
    $readyTimeout = [Math]::Max([int]$cfg.ocrTimeoutMs, 120000)
    if (-not $readyTask.Wait($readyTimeout)) {
        try { $proc.Kill() } catch { }
        throw ("RapidOCR worker did not become ready within " + $readyTimeout + " ms. Close other copies of this tool and try again.")
    }
    $ready = $readyTask.Result
    if ($ready -ne 'READY 3') {
        try { $proc.Kill() } catch { }
        throw ("RapidOCR worker protocol mismatch (got '" + $ready + "'). " +
               "ocr_daemon.py and answer-auto.ps1 must come from the same version, " +
               "and no old instance may still be running. Restart the tool.")
    }

    $script:ocrProc = $proc
    Write-Log "rapidocr worker started"
    return $proc
}

# The worker's stdin is written as raw bytes on purpose. The text StreamWriter
# behind StandardInput buffers and can prepend a byte order mark, which is fatal
# in the middle of a length prefixed image payload.
function Stop-OcrDaemon {
    if ($null -eq $script:ocrProc) { return }
    $p = $script:ocrProc
    $script:ocrProc = $null

    # The quit is best effort and bounded: this runs precisely when the worker
    # may already be stuck, and a blocking write there would hang the tool in
    # its own cleanup path.
    if (-not $p.HasExited) {
        try {
            $bytes = [System.Text.Encoding]::ASCII.GetBytes("QUIT`n")
            $task = $p.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length)
            $null = $task.Wait(1500)
        }
        catch { }
    }
    try { if (-not $p.WaitForExit(1500)) { $p.Kill() } } catch { }
}

function Invoke-RapidOcr([System.Drawing.Bitmap]$bmp) {
    # Upscale before OCR. Measured on a code snippet rendered at 11pt:
    #   x1 -> "e*=q*}..."  (operators and braces lost)
    #   x2 -> "void f(STU *a, STU *b) { *b = *a; }"  (correct)
    #   x3 -> garbled again
    # Plain Chinese is fine at x1, but code needs x2, so x2 is the default.
    $scale = 1.0
    if ($null -ne $cfg.rapidUpscale) { $scale = [double]$cfg.rapidUpscale }
    if ($scale -lt 1.0) { $scale = 1.0 }

    # Cap the pixel count after upscaling. A large region at x2 becomes a huge
    # image (1600x1200 -> 3200x2400) and OCR then burns 20-30 s of CPU on it,
    # which in turn makes a freshly spawned worker look "dead" because loading
    # the models competes with it. 2200 keeps x2 for ordinary quiz regions.
    $maxSide = 2200
    if ($null -ne $cfg.rapidMaxSide) { $maxSide = [int]$cfg.rapidMaxSide }
    $longSide = [Math]::Max($bmp.Width, $bmp.Height)
    if ($longSide -gt 0 -and ($longSide * $scale) -gt $maxSide) {
        $scale = [Math]::Max(1.0, [double]$maxSide / [double]$longSide)
    }

    $work = $bmp
    if ($scale -gt 1.01) {
        $w = [Math]::Max(1, [int]($bmp.Width * $scale))
        $h = [Math]::Max(1, [int]($bmp.Height * $scale))
        $scaled = New-Object System.Drawing.Bitmap($w, $h)
        $g = [System.Drawing.Graphics]::FromImage($scaled)
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $g.DrawImage($bmp, 0, 0, $w, $h)
        $g.Dispose()
        $work = $scaled
    }

    try {
        $ms = New-Object System.IO.MemoryStream
        try {
            $work.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
            $png = $ms.ToArray()
        }
        finally { $ms.Dispose() }
    }
    finally {
        if ($work -ne $bmp) { $work.Dispose() }
    }

    $attempt = 0
    $resp = $null
    while ($true) {
        $attempt++
        $proc = Start-OcrDaemon

        # Every step is bounded. A blocked write or a worker that never answers
        # used to freeze the whole tool with the last printed line still on
        # screen, which gives the user nothing to act on.
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $timeout = [int]$cfg.ocrTimeoutMs
            $hdr = [System.Text.Encoding]::ASCII.GetBytes('OCR ' + $png.Length + "`n")
            Write-Log ("ocr send: [" + [System.Text.Encoding]::ASCII.GetString($hdr).TrimEnd() + "] bytes=" + $png.Length + " attempt=" + $attempt)
            $stream = $proc.StandardInput.BaseStream
            $stream.Write($hdr, 0, $hdr.Length)
            $stream.Flush()

            $wt = $stream.WriteAsync($png, 0, $png.Length)
            if (-not $wt.Wait($timeout)) { throw ("image transfer timed out after " + $timeout + " ms") }
            $wroteAt = $sw.ElapsedMilliseconds

            $rt = $proc.StandardOutput.ReadLineAsync()
            if (-not $rt.Wait($timeout)) { throw ("no answer from the OCR worker within " + $timeout + " ms") }
            $resp = $rt.Result
            Write-Log ("ocr " + $png.Length + "B sent in " + $wroteAt + "ms, answered in " + $sw.ElapsedMilliseconds + "ms")
        }
        catch {
            $inner = $_.Exception
            while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
            Write-Log ("rapidocr attempt " + $attempt + " failed after " + $sw.ElapsedMilliseconds + "ms: " + $inner.Message + " | worker exited=" + $proc.HasExited + " code=" + $(try { [string]$proc.ExitCode } catch { '?' }))
            $resp = $null
        }

        if ($null -eq $resp) {
            Write-Log "rapidocr worker died or stalled; restarting (attempt $attempt)"
            Stop-OcrDaemon
            if ($attempt -ge 2) {
                throw "RapidOCR worker did not answer twice in a row. Restart the tool; if it happens again, set ocrBackend to 'windows' in config.json."
            }
            continue
        }
        break
    }

    if (-not $resp.StartsWith('OK ')) {
        throw ("RapidOCR failed: " + $resp)
    }

    $data = $resp.Substring(3) | ConvertFrom-Json

    $words = New-Object System.Collections.ArrayList
    foreach ($l in @($data.lines)) {
        [void]$words.Add([pscustomobject]@{
            Text = [string]$l.t
            X    = [double]$l.x
            Y    = [double]$l.y
            W    = [double]$l.w
            H    = [double]$l.h
        })
    }

    return [pscustomobject]@{
        Text  = [string]$data.text
        Words = $words
        Scale = $scale
    }
}

# ---------------- window capture ----------------
function Capture-Window([IntPtr]$hwnd) {
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Runtime.InteropServices;

public static class DshCapture
{
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }

    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);

    [DllImport("user32.dll")]
    public static extern bool PrintWindow(IntPtr hWnd, IntPtr hdc, uint flags);

    public static Bitmap Grab(IntPtr hWnd)
    {
        RECT r;
        if (!GetWindowRect(hWnd, out r)) return null;
        int w = r.Right - r.Left;
        int h = r.Bottom - r.Top;
        if (w <= 0 || h <= 0) return null;

        Bitmap bmp = new Bitmap(w, h, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(bmp))
        {
            IntPtr hdc = g.GetHdc();
            bool ok = PrintWindow(hWnd, hdc, 2); // PW_RENDERFULLCONTENT
            g.ReleaseHdc(hdc);
            if (!ok) return null;
        }
        return bmp;
    }
}
'@

    return [DshCapture]::Grab($hwnd)
}

function Capture-FromScreen([IntPtr]$hwnd) {
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Runtime.InteropServices;

public static class DshScreenGrab
{
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }

    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);

    public static Bitmap Grab(IntPtr hWnd)
    {
        RECT r;
        if (!GetWindowRect(hWnd, out r)) return null;
        int w = r.Right - r.Left;
        int h = r.Bottom - r.Top;
        if (w <= 0 || h <= 0) return null;

        Bitmap bmp = new Bitmap(w, h, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(bmp))
        {
            g.CopyFromScreen(r.Left, r.Top, 0, 0, new Size(w, h));
        }
        return bmp;
    }
}
'@
    return [DshScreenGrab]::Grab($hwnd)
}

function Find-TargetWindow {
Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition @'
using System;
using System.Text;
using System.Windows.Forms;
using System.Runtime.InteropServices;

public static class DshFindWindow
{
    public delegate bool EnumProc(IntPtr h, IntPtr l);

    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumProc cb, IntPtr l);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);

    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr h);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    private static bool IsNoiseTitle(string title)
    {
        if (title.IndexOf("DeepSeek Harness", StringComparison.OrdinalIgnoreCase) >= 0) return true;
        if (title.IndexOf("powershell", StringComparison.OrdinalIgnoreCase) >= 0) return true;
        if (title.IndexOf("cmd.exe", StringComparison.OrdinalIgnoreCase) >= 0) return true;
        if (title.IndexOf("DshAuto", StringComparison.OrdinalIgnoreCase) >= 0) return true;
        if (title.IndexOf("cmd.exe", StringComparison.OrdinalIgnoreCase) >= 0 && title.IndexOf(":", StringComparison.OrdinalIgnoreCase) >= 0) return true;
        if (title.IndexOf("Visual Studio Code", StringComparison.OrdinalIgnoreCase) >= 0) return true;
        return false;
    }

    private static bool IsBrowserTitle(string title)
    {
        string low = title.ToLowerInvariant();
        return low.Contains("edge") || low.Contains("chrome") ||
               low.Contains("firefox") || low.Contains("msedge") ||
               low.Contains("brave") || low.Contains("opera");
    }

    // Strict priority so the tool never captures its own console or chat UI:
    //   1. the explicit pattern, if given
    //   2. the foreground window when it is a browser
    //   3. any browser window
    //   4. the foreground window
    public static IntPtr Find(string pattern)
    {
        IntPtr patternHit = IntPtr.Zero;
        IntPtr browserHit = IntPtr.Zero;
        IntPtr fg = GetForegroundWindow();
        bool fgIsBrowser = false;
        string fgTitle = "";

        EnumWindows(delegate(IntPtr h, IntPtr l)
        {
            if (!IsWindowVisible(h)) return true;
            StringBuilder sb = new StringBuilder(512);
            GetWindowTextW(h, sb, 512);
            string title = sb.ToString();
            if (title.Length == 0) return true;
            if (IsNoiseTitle(title)) return true;

            if (h == fg) { fgTitle = title; }

            if (patternHit == IntPtr.Zero && WildcardMatch(title, pattern))
            {
                patternHit = h;
            }

            if (browserHit == IntPtr.Zero && IsBrowserTitle(title))
            {
                browserHit = h;
                if (h == fg) { fgIsBrowser = true; }
            }
            return true;
        }, IntPtr.Zero);

        // Priority: explicit pattern > browser (foreground, then any) > foreground > pattern hit.
        if (pattern != "*" && patternHit != IntPtr.Zero) return patternHit;
        if (fgIsBrowser) return fg;
        if (browserHit != IntPtr.Zero) return browserHit;
        if (fg != IntPtr.Zero && fgTitle.Length > 0) return fg;
        if (patternHit != IntPtr.Zero) return patternHit;
        return IntPtr.Zero;
    }

    public static IntPtr Foreground() { return GetForegroundWindow(); }

    private static bool WildcardMatch(string text, string pattern)
    {
        string p = "^" + System.Text.RegularExpressions.Regex.Escape(pattern)
            .Replace("\\*", ".*").Replace("\\?", ".") + "$";
        return System.Text.RegularExpressions.Regex.IsMatch(text, p,
            System.Text.RegularExpressions.RegexOptions.IgnoreCase);
    }
}
'@
}

# ---------------- API call ----------------
function Ask-Model([string]$questionText) {
    # deepseek-reasoner thinks before answering: it rejects temperature and
    # needs a much longer timeout. Its answer still arrives in message.content
    # (the chain of thought is in reasoning_content), so parsing is unchanged.
    $isReasoner = ([string]$cfg.model -like "*reasoner*")

    $body = @{
        model   = $cfg.model
        messages = @(
            @{ role = 'system'; content = $cfg.systemPrompt },
            @{ role = 'user'; content = $questionText }
        )
        # The reasoner spends its max_tokens on the chain of thought too, so a
        # small budget leaves content empty and the answer silently lost.
        max_tokens  = $(if ($isReasoner) { 8192 } else { 512 })
        stream      = $false
    }
    if (-not $isReasoner) {
        # Sampling only matters when several answers are compared, so a single
        # call stays at temperature 0 and voting raises it to get variety.
        $temp = 0
        if ([int]$cfg.voteCount -gt 1) { $temp = 0.7 }
        $body["temperature"] = $temp
    }
    $body = $body | ConvertTo-Json -Depth 6

    $timeoutSec = 90
    if ($isReasoner) { $timeoutSec = 240 }

    $headers = @{
        'Authorization' = 'Bearer ' + $cfg.apiKey
        'Content-Type'  = 'application/json; charset=utf-8'
    }

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)

    # Network hiccups happen (the log has seen "connection was expected to be
    # kept alive but was closed"). Retry a transport failure twice before
    # giving up; HTTP status errors are not retried.
    $resp = $null
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            $resp = Invoke-WebRequest -Uri $cfg.apiUrl -Method Post -Headers $headers -Body $bytes -UseBasicParsing -TimeoutSec $timeoutSec
            break
        }
        catch {
            $status = 0
            try { $status = [int]$_.Exception.Response.StatusCode } catch { }

            if ($status -eq 401) {
                throw "API key rejected (401 Unauthorized). config.json still has the placeholder, or the key is wrong/expired. Get one at https://platform.deepseek.com/ and put it in apiKey."
            }
            if ($status -eq 402) {
                throw "API account has no balance (402 Payment Required). Top up the DeepSeek account."
            }
            if ($status -eq 429) {
                throw "Rate limited (429). Wait a few seconds and retry."
            }
            if ($status -gt 0) {
                throw ("API error HTTP " + $status + ": " + $_.Exception.Message)
            }

            # transport failure
            if ($attempt -ge 3) {
                throw ("Network error reaching " + $cfg.apiUrl + " after " + $attempt + " attempts: " + $_.Exception.Message + " (check connectivity / proxy / VPN)")
            }
            Write-Log ("model request attempt " + $attempt + " failed, retrying: " + $_.Exception.Message)
            Start-Sleep -Seconds 2
        }
    }

    $json = [System.Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray()) | ConvertFrom-Json
    $choice = $json.choices[0]
    $content = [string]$choice.message.content
    if ([string]::IsNullOrWhiteSpace($content)) {
        Write-Log ("empty content: finish_reason=" + $choice.finish_reason + " usage=" + ($json.usage | ConvertTo-Json -Compress))
        throw ("Model returned empty content (finish_reason=" + $choice.finish_reason + "). deepseek-reasoner spends max_tokens on its chain of thought; raise max_tokens.")
    }
    return $content
}

function Clean-Answer([string]$raw) {
    if ($null -eq $raw) { return '' }
    $a = $raw.Trim()
    # strip wrapping quotes and CJK brackets
    $a = $a.Trim([char]0x22, [char]0x27, [char]0x201C, [char]0x201D, [char]0x300C, [char]0x300D, [char]0x300E, [char]0x300F)
    $a = $a.Trim()
    # strip answer prefixes
    $cjkPrefix = [string][char]0x7B54 + [string][char]0x6848 + "|" + [string][char]0x7B54
    $colon = [string][char]0x3A + [string][char]0xFF1A
    $a = $a -replace ("^(" + $cjkPrefix + ")\s*[" + $colon + "]\s*"), ''
    return $a.Trim()
}

# An answer must carry information: a letter, a digit or a CJK ideograph.
# A lone punctuation mark means the model had nothing to work with (typically
# because the capture held no question at all), and printing "?" as the answer
# is worse than printing nothing.
function Test-AnswerUsable([string]$a) {
    if ([string]::IsNullOrWhiteSpace($a)) { return $false }
    if ($a -match '[\w\u4e00-\u9fff]') { return $true }
    return $false
}

function Normalize-OcrText([string]$text) {
    if ([string]::IsNullOrEmpty($text)) { return '' }
    # CJK ideographs and CJK punctuation, expressed as ranges via code points
    # so this source file can stay pure ASCII.
    $cjk = '[\u4e00-\u9fff\u3400-\u4dbf]'
    $punct = '[\u3000-\u303f\uff00-\uffef]'
    # CJK followed by punctuation
    $reA = New-Object System.Text.RegularExpressions.Regex("($cjk) ($punct)")
    # punctuation followed by CJK
    $reB = New-Object System.Text.RegularExpressions.Regex("($punct) ($cjk)")
    # CJK followed by CJK
    $reC = New-Object System.Text.RegularExpressions.Regex("($cjk) ($cjk)")
    for ($i = 0; $i -lt 4; $i++) {
        $text = $reA.Replace($text, '$1$2')
        $text = $reB.Replace($text, '$1$2')
        $text = $reC.Replace($text, '$1$2')
    }
    $text = $text -replace "(`r?`n\s*){3,}", "`r`n`r`n"
    return $text.Trim()
}

# ---------------- one cycle ----------------
$script:cycleLock = New-Object object

function Initialize-CaptureTypes {
    if (-not ('DshFindWindow' -as [type])) { Find-TargetWindow | Out-Null }
    if (-not ('DshCapture' -as [type])) { Capture-Window ([IntPtr]::Zero) | Out-Null }
    if (-not ('DshScreenGrab' -as [type])) { Capture-FromScreen ([IntPtr]::Zero) | Out-Null }
}

# Parse the model reply. Expected: {"type":"choice","answer":"B"} or
# {"type":"fill","text":"..."}. Falls back to treating plain text as the answer.
function ConvertFrom-ModelAnswer([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    $s = $raw.Trim()

    # strip a markdown code fence if the model added one
    $s = $s -replace '^```(json)?\s*', '' -replace '\s*```$', ''

    # try JSON first
    try {
        $obj = $s | ConvertFrom-Json -ErrorAction Stop
        if ($null -ne $obj) {
            $type = 'fill'
            if ($obj.PSObject.Properties['type']) { $type = [string]$obj.type }

            if ($type -eq 'choice' -and $obj.PSObject.Properties['answer']) {
                $a = ([string]$obj.answer).Trim().ToUpper()

                # ????? the default prompt tells the model to answer T or F.
                # Filtering to [A-F] silently dropped T (empty -> "no usable
                # answer") and turned F into option F. Keep both as-is; the
                # caller decides later whether a lone F is an option letter by
                # looking at the option letters actually present on screen.
                if ($a -eq 'T' -or $a -eq 'F') {
                    return [pscustomobject]@{
                        Type = 'choice'; Answer = $a; ChoiceOnly = $true
                    }
                }

                # Multiple choice: keep only A-F characters
                $a = ($a.ToCharArray() | Where-Object { $_ -match '[A-F]' }) -join ''
                if ($a.Length -gt 0) {
                    return [pscustomobject]@{
                        Type = 'choice'; Answer = $a; ChoiceOnly = $true
                    }
                }
            }
            if ($obj.PSObject.Properties['text']) {
                $a = Clean-Answer ([string]$obj.text)
                if (-not (Test-AnswerUsable $a)) { return $null }
                return [pscustomobject]@{ Type = 'fill'; Answer = $a; ChoiceOnly = $false }
            }
        }

        # Valid JSON but nothing usable inside it (e.g. {"type":"choice",
        # "answer":"?"}). Returning $null makes the caller skip typing
        # instead of dumping the raw JSON into the answer box.
        return $null
    }
    catch { }

    # plain-text fallback -- only reached when the reply was not JSON at all
    $a = Clean-Answer $s

    # Never type a JSON blob or a lone punctuation mark (ASCII or full-width)
    # into the page.
    if ($a.StartsWith('{')) { return $null }
    if (-not (Test-AnswerUsable $a)) { return $null }

    $isLetterOnly = ($a -match '^[A-Fa-f]{1,6}$')
    return [pscustomobject]@{
        Type       = $(if ($isLetterOnly) { 'choice' } else { 'fill' })
        Answer     = $(if ($isLetterOnly) { $a.ToUpper() } else { $a })
        ChoiceOnly = $isLetterOnly
    }
}

# ---- choice-question helpers -------------------------------------------------

# Group OCR word boxes into visual rows and return them top-to-bottom.
# Each row carries its left edge and vertical centre, which is all the click
# path needs: options stack vertically, so A/B/C/D are rows 1..4 from the top
# and no letter glyph has to be recognised reliably.
function Get-OcrRows($words) {
    if ($null -eq $words -or $words.Count -eq 0) { return @() }

    $sorted = @($words | Sort-Object { $_.Y + $_.H / 2 })
    $groups = New-Object System.Collections.ArrayList
    $cur = $null

    foreach ($w in $sorted) {
        $cy = [double]$w.Y + [double]$w.H / 2
        $h = [Math]::Max(6.0, [double]$w.H)

        if ($null -eq $cur) {
            $cur = [pscustomobject]@{ Cys = @($cy); Words = @($w); H = $h }
            continue
        }

        $avg = ($cur.Cys | Measure-Object -Average).Average
        if ([Math]::Abs($cy - $avg) -le [Math]::Max(4.0, $cur.H * 0.6)) {
            $cur.Cys += $cy
            $cur.Words += $w
            $cur.H = [Math]::Max($cur.H, $h)
        }
        else {
            [void]$groups.Add($cur)
            $cur = [pscustomobject]@{ Cys = @($cy); Words = @($w); H = $h }
        }
    }
    if ($null -ne $cur) { [void]$groups.Add($cur) }

    $rows = New-Object System.Collections.ArrayList
    foreach ($g in $groups) {
        $ws = @($g.Words | Sort-Object { $_.X })
        $text = (($ws | ForEach-Object { ([string]$_.Text).Trim() }) -join ' ')
        $left = ($ws | Measure-Object -Property X -Minimum).Minimum
        $y = ($g.Cys | Measure-Object -Average).Average
        [void]$rows.Add([pscustomobject]@{
            Text    = $text
            LeftX   = [double]$left
            CenterY = [double]$y
            Height  = [double]$g.H
        })
    }

    return @($rows | Sort-Object { $_.CenterY })
}

# Does this row start with an option marker such as "A)", "0 B." or "C:"?
# Returns the letter, or $null.
function Get-RowOptionLetter([string]$rowText) {
    if ([string]::IsNullOrWhiteSpace($rowText)) { return $null }
    $re = [regex]'(?:^|[\s0Oo\u25CB\u25CF\u2022\u00B7\(\[\|\uFF08])([A-Fa-f])\s*[\.\u3001\uFF09\uFF1A\)\uFF0E:]'
    $m = $re.Match($rowText)
    if ($m.Success) { return $m.Groups[1].Value.ToUpper() }
    return $null
}

# Options on a real quiz page usually carry NO letter glyph at all: the page
# renders "<radio> text" and OCR yields "O printf", "O main", ...
#
# Left-edge clustering looked tempting but is unreliable: when OCR swallows the
# radio circle the option's left edge jumps (observed 140 -> 267 on the same
# question), which split one option out and shifted every later letter.
#
# What IS stable is the vertical rhythm: options are laid out on an even grid,
# while the gap between the question, the hint line and the first option is not
# equal to it. So pick the contiguous run of 2..6 rows whose gaps are most
# uniform, preferring 4-row runs and runs further down the page.
function Get-OptionRowGroup($rows) {
    if ($null -eq $rows -or $rows.Count -lt 2) { return @() }

    $n = $rows.Count
    $maxSize = [Math]::Min(6, $n)
    $best = @()
    $bestScore = [double]::MaxValue

    for ($size = 2; $size -le $maxSize; $size++) {
        for ($start = 0; $start + $size -le $n; $start++) {
            $window = @($rows[$start..($start + $size - 1)])

            $gaps = @()
            $ordered = $true
            for ($k = 1; $k -lt $size; $k++) {
                $g = [double]$window[$k].CenterY - [double]$window[$k - 1].CenterY
                if ($g -le 1.0) { $ordered = $false; break }
                $gaps += $g
            }
            if (-not $ordered) { continue }

            $mean = ($gaps | Measure-Object -Average).Average
            if ($mean -le 1.0) { continue }

            $dev = 0.0
            foreach ($g in $gaps) { $dev += [Math]::Abs($g - $mean) / $mean }
            $dev = $dev / $gaps.Count

            # lower deviation is better; 4 rows is the common case; later is better
            $score = $dev + (0.08 * [Math]::Abs($size - 4)) - (0.0005 * $start)

            if ($score -lt $bestScore) {
                $bestScore = $score
                $best = $window
            }
        }
    }

    return @($best | Sort-Object { $_.CenterY })
}

# Use the mouse position as a geometric anchor.
#
# The row under the cursor is identified by its INDEX inside the option block,
# which gives its letter (A=0, B=1, ...). From that corroborated anchor the
# other rows are reached by extrapolating the block's mean spacing, so a row
# that OCR failed to segment can still be hit. The cursor's X is also the best
# available guess for where the option is actually clickable.
function Get-HoverAnchor($rows, $group, [double]$cursorY) {
    if ($null -eq $rows -or $rows.Count -eq 0) { return $null }

    $pool = if ($null -ne $group -and $group.Count -ge 2) { @($group) } else { @($rows) }
    if ($pool.Count -eq 0) { return $null }

    $bestIdx = -1
    $bestDist = [double]::MaxValue
    for ($i = 0; $i -lt $pool.Count; $i++) {
        $d = [Math]::Abs([double]$pool[$i].CenterY - $cursorY)
        if ($d -lt $bestDist) { $bestDist = $d; $bestIdx = $i }
    }
    if ($bestIdx -lt 0) { return $null }

    $row = $pool[$bestIdx]
    # Only anchor when the cursor really sits on that row. A generous tolerance
    # would snap a cursor resting on the question line onto option A.
    $tol = [Math]::Max(18.0, [double]$row.Height * 1.0)
    if ($bestDist -gt $tol) { return $null }   # cursor is not on an option

    $gap = 0.0
    if ($pool.Count -ge 2) {
        $sum = 0.0
        for ($i = 1; $i -lt $pool.Count; $i++) {
            $sum += [double]$pool[$i].CenterY - [double]$pool[$i - 1].CenterY
        }
        $gap = $sum / ($pool.Count - 1)
    }

    return [pscustomobject]@{
        Index = $bestIdx
        Row   = $row
        Gap   = $gap
        Count = $pool.Count
    }
}

# Pick the row to click for an answer letter.
#
# Works on the option block only, so a leading question row or a hint line can
# no longer shift the mapping.
#   1. a row whose own marker matches the letter exactly
#   2. offset inferred from the markers that were read (survives "B" -> "8")
#   3. plain vertical ordinal inside the block
function Find-OptionRow($rows, [string]$letter) {
    if ($null -eq $rows -or $rows.Count -eq 0) { return $null }
    if ([string]::IsNullOrWhiteSpace($letter)) { return $null }

    $target = $letter.ToUpper()
    $idx = [int][char]$target - [int][char]'A'
    if ($idx -lt 0 -or $idx -gt 5) { return $null }

    $group = @(Get-OptionRowGroup $rows)
    $pool = if ($group.Count -ge 2) { $group } else { @($rows) }

    # Collect the markers that were actually read.
    $markers = @()
    for ($i = 0; $i -lt $pool.Count; $i++) {
        $l = Get-RowOptionLetter $pool[$i].Text
        if ($null -ne $l) {
            $markers += [pscustomobject]@{ Index = $i; Letter = $l }
        }
    }

    # Two or more markers can be cross-checked; one marker is noise. OCR reads
    # "printf" as "C)" often enough that a lone marker must be ignored, and the
    # plain row order is used instead.
    if ($markers.Count -ge 2) {
        $votes = @{}
        foreach ($m in $markers) {
            $li = [int][char]$m.Letter - [int][char]'A'
            $off = $m.Index - $li
            if ($votes.ContainsKey($off)) { $votes[$off]++ } else { $votes[$off] = 1 }
        }

        $bestOff = $null
        $bestCount = 0
        foreach ($k in $votes.Keys) {
            if ($votes[$k] -gt $bestCount) { $bestCount = $votes[$k]; $bestOff = $k }
        }

        if ($null -ne $bestOff -and $bestCount -ge 2) {
            $pos = $idx + $bestOff
            if ($pos -ge 0 -and $pos -lt $pool.Count) { return $pool[$pos] }
        }

        # corroborated exact match
        foreach ($m in $markers) {
            if ($m.Letter -eq $target) { return $pool[$m.Index] }
        }
    }

    # Plain vertical ordinal inside the option block.
    if ($idx -lt $pool.Count) { return $pool[$idx] }

    return $null
}

# Scan OCR text for option markers and return the letters that look like real
# options (at least two distinct ones).
#
# OCR commonly reads the radio button circle as "0", "O", "o", a bullet, "(" or
# "|" and puts it right before the letter, e.g. "0 A) answer one". A pattern that
# demands the letter at line start therefore misses every option, so the marker
# is matched anywhere in the line as long as a delimiter follows the letter.
function Get-OptionLetters([string]$text) {
    $found = New-Object System.Collections.Generic.HashSet[string]
    $re = [regex]'(?:^|[\s0Oo\u25CB\u25CF\u2022\u00B7\(\[\|\uFF08\uFF08])([A-Fa-f])\s*[\.\u3001\uFF09\uFF1A\)\uFF0E:]'
    foreach ($line in ($text -split "`r?`n")) {
        foreach ($m in $re.Matches($line)) {
            if ($m.Success) { [void]$found.Add($m.Groups[1].Value.ToUpper()) }
        }
    }
    return @($found | Sort-Object)
}

# Find the centre of a given option letter from OCR word boxes.
# Returns $null when the letter cannot be located.
function Find-OptionAnchor($words, [string]$letter) {
    if ($null -eq $words) { return $null }

    $target = $letter.ToUpper()
    $best = $null

    foreach ($w in $words) {
        $wt = ([string]$w.Text).Trim()
        if ($wt.Length -eq 0) { continue }

        # Strip leading OCR noise such as a radio circle read as "0", "O", "o",
        # "(", "|" so "0A)" and "A)" both resolve to the letter A.
        $clean = $wt -replace '^[^A-Za-z]+', ''
        if ($clean.Length -eq 0) { continue }

        $first = $clean.Substring(0, 1).ToUpper()
        if ($first -ne $target) { continue }

        # Prefer tokens that are only the letter plus a delimiter, e.g. "A)".
        $isBare = ($clean.Length -eq 1 -or $clean -match ('^' + [regex]::Escape($target) + '\s*[\.\u3001\uFF09\uFF1A\)\uFF0E:]'))
        if ($isBare) { $best = $w; break }
        if ($null -eq $best) { $best = $w }
    }

    if ($null -eq $best) { return $null }

    # When OCR glued the marker to the option text, the centre of that box
    # sits in the middle of the sentence. Click near the left edge instead,
    # where the radio button and the letter actually are.
    if ($best.W -gt 80) {
        return [pscustomobject]@{
            Letter  = $target
            CenterX = [int]($best.X + 10)
            CenterY = [int]($best.Y + $best.H / 2)
        }
    }

    return [pscustomobject]@{
        Letter  = $target
        CenterX = [int]($best.X + $best.W / 2)
        CenterY = [int]($best.Y + $best.H / 2)
    }
}

function Invoke-OptionClick {
    param(
        [string]$Answer,
        $Rows,
        $Group,
        [double]$OcrFactor,
        [scriptblock]$GetOrigin,
        [IntPtr]$WindowHandle,
        [string]$Scope
    )

    $idx = [int][char]$Answer.ToUpper() - [int][char]'A'
    $row = Find-OptionRow $Rows $Answer
    $origin = & $GetOrigin
    $ox = [double]$origin.X
    $oy = [double]$origin.Y

    # Mouse anchor: the option the cursor rests on pins the block, and the
    # remaining rows follow the measured spacing.
    $hover = $null
    $cursorRelX = 0.0
    if ($cfg.mouseAnchor -and $idx -ge 0) {
        $pt = New-Object DshAutoNative+POINT
        if ([DshAutoNative]::GetCursorPos([ref]$pt)) {
            $cursorRelY = ([double]$pt.Y - $oy) * $OcrFactor
            $cursorRelX = ([double]$pt.X - $ox) * $OcrFactor
            $hover = Get-HoverAnchor $Rows $Group $cursorRelY
            if ($null -ne $hover) {
                Write-Log ($Scope + " hover anchor: cursorY=" + [int]$cursorRelY + " blockRow=" + $hover.Index + "/" + $hover.Count + " gap=" + [int]$hover.Gap)
            }
        }
    }

    if ($null -eq $row -and ($null -eq $hover -or $hover.Gap -le 5)) {
        Write-Host ("Could not find a row for '" + $Answer + "'; typing instead.") -ForegroundColor Yellow
        Write-Log ($Scope + " row for " + $Answer + " not found; rows=" + $Rows.Count)
        return $false
    }

    if ($null -ne $hover -and $hover.Gap -gt 5) {
        $delta = $idx - $hover.Index
        $targetY = [double]$hover.Row.CenterY + ($delta * $hover.Gap)
        $targetX = $cursorRelX
        $how = "hover(row " + $hover.Index + ", gap " + [int]$hover.Gap + ", delta " + $delta + ")"
    }
    else {
        $targetY = [double]$row.CenterY
        $targetX = [double]$row.LeftX + 14
        $how = "ocr row"
    }

    $screenX = [int]$ox + [int]($targetX / $OcrFactor)
    $screenY = [int]$oy + [int]($targetY / $OcrFactor)

    Write-Info ("Will click option {0} at screen ({1},{2})  via {3}" -f $Answer, $screenX, $screenY, $how) 'Cyan'
    if ($cfg.choicePreviewSec -gt 0) {
        Write-Host ("Preview: clicking in {0}s." -f $cfg.choicePreviewSec) -ForegroundColor Yellow
        Start-Sleep -Seconds $cfg.choicePreviewSec
    }

    # An inactive window eats the first click as an activation click. Region
    # mode has no handle of its own, so it asks the screen what is under the
    # point that is about to be clicked.
    $target = $WindowHandle
    if ($target -eq [IntPtr]::Zero) { $target = [DshAutoNative]::TopWindowAt($screenX, $screenY) }
    if ($target -ne [IntPtr]::Zero) {
        try { [void][DshAutoNative]::ActivateWindow($target); Start-Sleep -Milliseconds 120 } catch { }
    }

    $clicked = [DshAutoNative]::ClickAt($screenX, $screenY, [bool]$cfg.restoreCursor)
    Write-Log ($Scope + " click " + $Answer + " -> " + $clicked + " | " + [DshAutoNative]::LastClickNote + " via " + $how + " targetY=" + [int]$targetY)
    if ($clicked) { Write-Host ("Clicked option {0}." -f $Answer) -ForegroundColor Green }
    else { Write-Host "Click refused (the cursor could not be moved); typing instead." -ForegroundColor Yellow }
    return $clicked
}

# Everything that happens after the screen has been turned into text: ask the
# model, parse, answer-only / no-inject shortcuts, click a choice, or type.
# Both capture paths share this, so a fix here cannot be applied to only one of
# them - the reason the true/false bug survived was exactly that duplication.
# Ask the model and, when voteCount > 1, ask it more than once and take the
# majority. A single call is the old behaviour. Disagreement is reported rather
# than hidden: an answer printed as "B/D" tells the user to check it, which is
# better than a confident wrong letter.
function Get-ModelAnswer([string]$Text, [string]$Scope) {
    $votes = [int]$cfg.voteCount
    if ($votes -lt 1) { $votes = 1 }

    $results = New-Object System.Collections.ArrayList
    # One extra call is allowed when the first batch ties, so voteCount=2
    # usually costs 2 calls but can break a 1-1 tie with a third.
    $maxCalls = $(if ($votes -gt 1) { $votes + 1 } else { 1 })
    for ($i = 1; $i -le $maxCalls; $i++) {
        $raw = Ask-Model $Text
        $parsed = ConvertFrom-ModelAnswer $raw
        $ans = $null
        if ($null -ne $parsed -and -not [string]::IsNullOrWhiteSpace($parsed.Answer)) { $ans = $parsed.Answer }

        [void]$results.Add([pscustomobject]@{ Answer = $ans; Parsed = $parsed; Raw = $raw })
        Write-Log ($Scope + " vote " + $i + "/" + $maxCalls + ": " + $(if ($null -eq $ans) { '(none)' } else { $ans }) + "  raw=" + $raw)

        if ($votes -gt 1) {
            $nonNull = @($results | Where-Object { $null -ne $_.Answer })
            if ($nonNull.Count -gt 0) {
                $top = $nonNull | Group-Object Answer | Sort-Object Count -Descending | Select-Object -First 1
                if ($top.Count -gt ($votes / 2)) { break }   # majority is already certain
            }
        }
    }

    $good = @($results | Where-Object { $null -ne $_.Answer })
    if ($good.Count -eq 0) {
        return [pscustomobject]@{ Answer = $null; Parsed = $null; Certain = $false; Votes = $results; Raw = $results[0].Raw }
    }

    $ranked = $good | Group-Object Answer | Sort-Object Count -Descending
    $best = $ranked[0]
    $certain = ($best.Count -gt ($good.Count / 2))

    # Pick the parsed object that belongs to the winning answer.
    $winner = $good | Where-Object { $_.Answer -eq $best.Name } | Select-Object -First 1

    return [pscustomobject]@{
        Answer  = $best.Name
        Parsed  = $winner.Parsed
        Certain = $certain
        Votes   = $results
        All     = @($ranked | ForEach-Object { $_.Name })
        Raw     = $winner.Raw
    }
}

function Invoke-AnswerPipeline {
    param(
        [string]$Text,
        $Words,
        [double]$OcrFactor,
        [string]$Scope,
        [scriptblock]$GetOrigin,
        [IntPtr]$WindowHandle
    )

    # Log the exact input every time: without it there is no way to tell an
    # OCR mistake from a model mistake after the fact.
    $flat = ($Text -replace "`r?`n", " / ")
    Write-Log ($Scope + " ocr text: " + $flat)

    Write-Info "Asking model..." 'Cyan'
    $vote = Get-ModelAnswer -Text $Text -Scope $Scope
    $raw = $vote.Raw
    $parsed = $vote.Parsed

    if ($null -eq $parsed -or [string]::IsNullOrWhiteSpace($vote.Answer)) {
        Write-Host "Model gave no usable answer; raw reply copied to clipboard." -ForegroundColor Yellow
        try { Set-Clipboard -Value $raw } catch { }
        Write-Log ("model unusable; raw=" + $raw)
        return
    }

    $answer = $vote.Answer
    if (-not $vote.Certain) {
        $answer = ($vote.All -join "/")
        Write-Host ("Model disagreed with itself: " + $answer + " - check this one.") -ForegroundColor Yellow
    }


    if ($script:answerOnlyMode) {
        Show-Answer $answer
        try { Set-Clipboard -Value $answer } catch { }
        Write-Log ("answer-only: " + $answer)
        return
    }

    if ($NoInject) {
        try { Set-Clipboard -Value $answer } catch { }
        Write-Host "Copied to clipboard (no injection)." -ForegroundColor Yellow
        Write-Log ("no-inject; answer=" + $answer)
        return
    }

    $optionLetters = Get-OptionLetters $Text
    $rows = @(Get-OcrRows $Words)
    $group = @(Get-OptionRowGroup $rows)
    # A single letter answer plus a locatable option marker is enough to click;
    # options on this platform often carry no letter glyph, so an option block
    # of two or more rows also counts, A/B/C/D being that block from the top.
    $isChoice = ($parsed.ChoiceOnly) -and ($answer -match '^[A-Fa-f]$') -and
                (($optionLetters.Count -ge 1) -or ($group.Count -ge 2))

    # Diagnostics: without these the log cannot explain why a choice was typed.
    $flat = ($Text -replace "`r?`n", ' / ')
    Write-Log ($Scope + " diag: letters=[" + ($optionLetters -join ',') + "] type=" + $parsed.Type +
               " choiceOnly=" + $parsed.ChoiceOnly + " answer=" + $answer + " words=" + $Words.Count)
    Write-Log ($Scope + " diag ocr: " + $flat.Substring(0, [Math]::Min(400, $flat.Length)))

    if ($isChoice -and $cfg.clickChoices) {
        Write-Info ("Choice question, options: " + ($optionLetters -join ' ')) 'Cyan'
        $clicked = Invoke-OptionClick -Answer $answer -Rows $rows -Group $group -OcrFactor $OcrFactor `
                                      -GetOrigin $GetOrigin -WindowHandle $WindowHandle -Scope $Scope
        if ($clicked) { return }
        # Invoke-OptionClick already explained why (row not found / click refused)
    }
    elseif ($isChoice) {
        Write-Host "clickChoices is false; typing the letter instead." -ForegroundColor Yellow
    }

    if ($cfg.inject) {
        Start-Sleep -Milliseconds 150
        $n = [DshAutoNative]::SendUnicode($answer, $cfg.delayMs)
        if ($cfg.enterAfter) {
            Start-Sleep -Milliseconds 60
            [DshAutoNative]::SendVirtualKey(0x0D)
        }
        Write-Log ($Scope + " typed " + $n + "/" + $answer.Length + " chars, answer=" + $answer)
    }
    else {
        try { Set-Clipboard -Value $answer } catch { }
        Write-Log ($Scope + " inject disabled; copied answer=" + $answer)
    }
}

function Invoke-RegionCycle {
    Write-Info ("Capturing region: {0}x{1} at ({2},{3})" -f $cfg.regionWidth, $cfg.regionHeight, $cfg.regionLeft, $cfg.regionTop) 'Cyan'

    $bmp = New-Object System.Drawing.Bitmap($cfg.regionWidth, $cfg.regionHeight)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($cfg.regionLeft, $cfg.regionTop, 0, 0, (New-Object System.Drawing.Size($cfg.regionWidth, $cfg.regionHeight)))
    $g.Dispose()

    if ($cfg.ocrBackend -eq 'rapidocr') {
        $ocr = Invoke-RapidOcr $bmp
        $ocrFactor = [double]$ocr.Scale
    }
    else {
        $prep = Optimize-ForOcr $bmp
        $ocr = Ocr-Bitmap $prep.Bitmap
        $ocrFactor = $prep.Scale
        if ($prep.Bitmap -ne $bmp) { $prep.Bitmap.Dispose() }
    }
    $bmp.Dispose()

    $text = Normalize-OcrText $ocr.Text
    $words = $ocr.Words

    if ([string]::IsNullOrWhiteSpace($text)) {
        Write-Log "OCR returned empty (region mode)"
        Write-Host "OCR returned no text." -ForegroundColor Red
        return
    }

    # Almost no text means the capture missed the question (window moved,
    # wrong window in front, stale region). Asking the model would waste a call.
    if ($text.Length -lt 15) {
        Write-Log ("capture too short (" + $text.Length + " chars): " + $text)
        Write-Host ("Captured almost no text (" + $text.Length + " chars): [" + $text + "]") -ForegroundColor Red
        Write-Host ("The region no longer covers the question. Press " + $script:regionHotkeyName + " to pick the area again.") -ForegroundColor Yellow
        return
    }
    if ($text.Length -gt $cfg.maxChars) { $text = $text.Substring(0, $cfg.maxChars) }

    Write-Info "--- OCR ---" 'DarkGray'
    Write-Info $text 'DarkGray'
    Write-Info "-----------" 'DarkGray'

    if ($CaptureOnly) {
        Write-Log ("capture-only region, ocr chars=" + $text.Length)
        Write-Host $text
        return
    }

    Invoke-AnswerPipeline -Text $text -Words $words -OcrFactor $ocrFactor -Scope 'region' `
                          -GetOrigin { @{ X = $cfg.regionLeft; Y = $cfg.regionTop } } `
                          -WindowHandle ([IntPtr]::Zero)
}

function Invoke-Cycle {
    Initialize-CaptureTypes

    # ---- captureMode decides where the picture comes from ----
    #   region     : fixed rectangle from config (most predictable)
    #   foreground : whatever window is in front right now (default, no setup)
    #   title      : the window whose title matches cfg.windowTitle
    $mode = $cfg.captureMode
    if ([string]::IsNullOrWhiteSpace($mode)) {
        if ($cfg.useRegion) { $mode = 'region' } else { $mode = 'foreground' }
    }

    if ($mode -eq 'region' -and $cfg.regionWidth -gt 0 -and $cfg.regionHeight -gt 0) {
        Invoke-RegionCycle
        return
    }

    $targetTitle = ''
    $hwnd = [IntPtr]::Zero

    if ($mode -eq 'title' -and -not [string]::IsNullOrWhiteSpace($cfg.windowTitle) -and $cfg.windowTitle -ne '*') {
        $hwnd = [DshFindWindow]::Find($cfg.windowTitle)
        $targetTitle = "title:" + $cfg.windowTitle
        if ($hwnd -eq [IntPtr]::Zero) {
            Write-Host ("No window matched title '" + $cfg.windowTitle + "'. Falling back to the foreground window.") -ForegroundColor Yellow
        }
    }

    if ($hwnd -eq [IntPtr]::Zero) {
        $hwnd = [DshFindWindow]::Foreground()
        $targetTitle = "foreground:" + [DshAutoNative]::ForegroundTitle()
    }

    if ($hwnd -eq [IntPtr]::Zero) {
        Write-Log "no target window"
        Write-Host "No target window found." -ForegroundColor Red
        return
    }

    Write-Info ("Capturing window: {0}" -f $targetTitle) 'Cyan'

    $bmp = Capture-Window $hwnd
    if ($null -eq $bmp) {
        Write-Host "PrintWindow failed, falling back to screen grab." -ForegroundColor Yellow
        $bmp = Capture-FromScreen $hwnd
    }
    if ($null -eq $bmp) {
        Write-Log "capture failed; hwnd=$hwnd"
        Write-Host "Capture failed." -ForegroundColor Red
        return
    }

    # optional: crop the top
    if ($cfg.cropTop -gt 0 -and $bmp.Height -gt $cfg.cropTop) {
        $rect = New-Object System.Drawing.Rectangle(0, $cfg.cropTop, $bmp.Width, $bmp.Height - $cfg.cropTop)
        $cropped = $bmp.Clone($rect, $bmp.PixelFormat)
        $bmp.Dispose()
        $bmp = $cropped
    }

    # RapidOCR wants the original pixels: it scored 0% character error on 10pt
    # text that Windows OCR got 53-86% wrong, and it needs no upscaling.
    if ($cfg.ocrBackend -eq 'rapidocr') {
        try { $ocr = Invoke-RapidOcr $bmp }
        finally { $bmp.Dispose() }
        $ocrFactor = [double]$ocr.Scale
    }
    else {
        # Enhance first (upscale, dark-theme inversion, contrast), then make
        # sure the result still fits the OCR engine's size limit.
        $prep = Optimize-ForOcr $bmp
        $work = $prep.Bitmap
        $ocrFactor = $prep.Scale

        $maxSide = 3200
        if ($work.Width -gt $maxSide -or $work.Height -gt $maxSide) {
            $scale = [Math]::Min($maxSide / $work.Width, $maxSide / $work.Height)
            $nw = [int]($work.Width * $scale)
            $nh = [int]($work.Height * $scale)
            $small = New-Object System.Drawing.Bitmap($nw, $nh)
            $g = [System.Drawing.Graphics]::FromImage($small)
            $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $g.DrawImage($work, 0, 0, $nw, $nh)
            $g.Dispose()
            $ocrFactor = $ocrFactor * $scale
            if ($work -ne $bmp) { $work.Dispose() }
            $work = $small
        }

        try {
            $ocr = Ocr-Bitmap $work
        }
        finally {
            if ($work -ne $bmp) { $work.Dispose() }
            $bmp.Dispose()
        }
    }

    $text = $ocr.Text
    $words = $ocr.Words

    # OCR often inserts spaces between CJK glyphs. Collapse them so the model
    # sees natural Chinese instead of characters separated by spaces.
    $text = Normalize-OcrText $text

    if ([string]::IsNullOrWhiteSpace($text)) {
        Write-Log "OCR returned empty"
        Write-Host "OCR returned no text." -ForegroundColor Red
        return
    }

    # Almost no text means the capture missed the question (window moved,
    # wrong window in front, stale region). Asking the model would waste a call.
    if ($text.Length -lt 15) {
        Write-Log ("capture too short (" + $text.Length + " chars): " + $text)
        Write-Host ("Captured almost no text (" + $text.Length + " chars): [" + $text + "]") -ForegroundColor Red
        Write-Host "The quiz window is probably not the one in front. Click it, then press the hotkey again." -ForegroundColor Yellow
        return
    }

    if ($text.Length -gt $cfg.maxChars) {
        $text = $text.Substring(0, $cfg.maxChars)
    }

    Write-Info "--- OCR ---" 'DarkGray'
    Write-Info $text 'DarkGray'
    Write-Info "-----------" 'DarkGray'

    if ($CaptureOnly) {
        Write-Log ("capture-only, ocr chars=" + $text.Length)
        Write-Host $text
        return
    }

    $winHwnd = $hwnd
    Invoke-AnswerPipeline -Text $text -Words $words -OcrFactor $ocrFactor -Scope 'window' `
                          -GetOrigin {
                              $r = New-Object DshAutoNative+RECT
                              $null = [DshAutoNative]::GetWindowRect($winHwnd, [ref]$r)
                              @{ X = $r.Left; Y = $r.Top }
                          } `
                          -WindowHandle $winHwnd
}

# ---------------- region picker ----------------
# Built in so the flow is: start the tool, drag over the question once, and
# every later capture is that exact rectangle. It used to be a separate script,
# which meant two windows, a preview file and a second confirmation key.
# Text is assembled from code points so this source file stays pure ASCII.
function CN([int[]]$cp) {
    $s = ''
    foreach ($c in $cp) { $s += [char]$c }
    return $s
}

$script:pickResult = $null
$script:picking = $false

function Select-CaptureRegion {
    $screen = [System.Windows.Forms.SystemInformation]::VirtualScreen

    # Freeze the desktop first. The overlay paints this bitmap, so the part you
    # drag over shows real pixels at full brightness while everything else is
    # dimmed - you see exactly what will be captured before you let go.
    $script:pickShot = New-Object System.Drawing.Bitmap($screen.Width, $screen.Height)
    $shotG = [System.Drawing.Graphics]::FromImage($script:pickShot)
    $shotG.CopyFromScreen($screen.X, $screen.Y, 0, 0, (New-Object System.Drawing.Size($screen.Width, $screen.Height)))
    $shotG.Dispose()

    $script:pickScreen = $screen
    $script:pickStart = $null
    $script:pickEnd = $null
    $script:pickDrag = $false
    $script:pickResult = $null

    $script:pickDim = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(150, 0, 0, 0))
    $script:pickPen = New-Object System.Drawing.Pen([System.Drawing.Color]::Lime, 3)
    $script:pickFont = New-Object System.Drawing.Font('Consolas', 15, [System.Drawing.FontStyle]::Bold)
    $script:pickHintFont = New-Object System.Drawing.Font('Microsoft YaHei', 18, [System.Drawing.FontStyle]::Bold)
    $script:pickBrush = [System.Drawing.Brushes]::White
    $script:pickShadow = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(170, 0, 0, 0))

    # Pre-bake the dimmed screenshot once. Redrawing and dimming a full screen
    # bitmap on every mouse move is what made the overlay stutter; now a paint
    # is two bitmap copies plus the selection rectangle.
    $script:pickBase = New-Object System.Drawing.Bitmap($screen.Width, $screen.Height)
    $baseG = [System.Drawing.Graphics]::FromImage($script:pickBase)
    $baseG.DrawImageUnscaled($script:pickShot, 0, 0)
    $baseG.FillRectangle($script:pickDim, 0, 0, $screen.Width, $screen.Height)
    $baseG.Dispose()

    $form = New-Object DshPickOverlay
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $form.Bounds = New-Object System.Drawing.Rectangle($screen.X, $screen.Y, $screen.Width, $screen.Height)
    $form.TopMost = $true
    $form.ShowInTaskbar = $false
    $form.Cursor = [System.Windows.Forms.Cursors]::Cross
    $form.BackColor = [System.Drawing.Color]::Black
    $form.KeyPreview = $true

    $form.Add_MouseDown({
        param($s, $e)
        if ([DateTime]::Now -lt $script:pickIgnoreUntil) { return }
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Right) {
            # Cancelling must not depend on keyboard focus, which a borderless
            # topmost window does not always get.
            $script:pickResult = $null
            $s.Close()
            return
        }
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
            $script:pickStart = $e.Location
            $script:pickEnd = $e.Location
            $script:pickDrag = $true
            Write-Log ("pick down " + $e.X + "," + $e.Y)
            $s.Invalidate()
        }
    })

    $form.Add_MouseMove({
        param($s, $e)
        if ($script:pickDrag) {
            $script:pickEnd = $e.Location
            $s.Invalidate()
        }
    })

    $form.Add_MouseUp({
        param($s, $e)
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        if (-not $script:pickDrag) { return }
        $script:pickDrag = $false
        $script:pickEnd = $e.Location

        $w = [Math]::Abs($script:pickEnd.X - $script:pickStart.X)
        $h = [Math]::Abs($script:pickEnd.Y - $script:pickStart.Y)
        if ($w -lt 60 -or $h -lt 40) { $s.Invalidate(); return }

        $x1 = [Math]::Min($script:pickStart.X, $script:pickEnd.X)
        $y1 = [Math]::Min($script:pickStart.Y, $script:pickEnd.Y)
        Write-Log ("pick up " + $script:pickEnd.X + "," + $script:pickEnd.Y + " size " + $w + "x" + $h)
        $script:pickResult = [pscustomobject]@{
            Left   = [int]($script:pickScreen.X + $x1)
            Top    = [int]($script:pickScreen.Y + $y1)
            Width  = [int]$w
            Height = [int]$h
        }
        $s.Close()
    })

    $form.Add_Paint({
        param($s, $e)
        $gs = $e.Graphics
        $gs.DrawImageUnscaled($script:pickBase, 0, 0)

        if ($null -ne $script:pickStart -and $null -ne $script:pickEnd) {
            $x1 = [Math]::Min($script:pickStart.X, $script:pickEnd.X)
            $y1 = [Math]::Min($script:pickStart.Y, $script:pickEnd.Y)
            $w = [Math]::Abs($script:pickEnd.X - $script:pickStart.X)
            $h = [Math]::Abs($script:pickEnd.Y - $script:pickStart.Y)
            if ($w -ge 2 -and $h -ge 2) {
                $dst = New-Object System.Drawing.Rectangle($x1, $y1, $w, $h)
                $src = New-Object System.Drawing.Rectangle($x1, $y1, $w, $h)
                $gs.DrawImage($script:pickShot, $dst, $src, [System.Drawing.GraphicsUnit]::Pixel)
                $gs.DrawRectangle($script:pickPen, $x1, $y1, $w, $h)
                $label = ('' + $w + ' x ' + $h)
                $ly = $y1 - 30
                if ($ly -lt 4) { $ly = $y1 + 6 }
                $gs.FillRectangle($script:pickShadow, $x1 + 4, $ly, ($label.Length * 10 + 12), 26)
                $gs.DrawString($label, $script:pickFont, $script:pickBrush, [float]($x1 + 8), [float]$ly)
            }
        }

        $hint = CN @(0x62D6, 0x62FD, 0x6846, 0x9009, 0x9898, 0x76EE, 0x533A, 0x57DF,
                     0x0020, 0x0020, 0x0045, 0x0073, 0x0063, 0x0020,
                     0x53D6, 0x6D88)
        $hint2 = CN @(0x5148, 0x5207, 0x5230, 0x7B54, 0x9898, 0x7A97, 0x53E3,
                      0xFF0C, 0x518D, 0x62D6, 0x62FD, 0x6846, 0x9009)
        $gs.FillRectangle($script:pickShadow, 0, 0, 560, 106)
        $gs.DrawString($hint, $script:pickHintFont, $script:pickBrush, [float]14, [float]6)
        $gs.DrawString($hint2, $script:pickHintFont, $script:pickBrush, [float]14, [float]56)
    })

    $form.Add_KeyDown({
        param($s, $e)
        if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
            $script:pickResult = $null
            $s.Close()
        }
    })

    $form.Add_Shown({
        param($s, $e)
        Write-Log "picker shown"
        # Input that the system queued before the overlay existed (a click that
        # was aimed at the window underneath) must not become a selection.
        $script:pickIgnoreUntil = [DateTime]::Now.AddMilliseconds(400)
        try { $s.Activate() } catch { }
    })

    # Fallback deadline: if Shown never fires, picking still becomes possible
    # after two seconds instead of never.
    $script:pickIgnoreUntil = [DateTime]::Now.AddSeconds(2)
    $form.ShowDialog() | Out-Null
    $form.Dispose()

    try { $script:pickShot.Dispose() } catch { }
    try { $script:pickBase.Dispose() } catch { }
    foreach ($r in @($script:pickDim, $script:pickPen, $script:pickFont, $script:pickHintFont, $script:pickShadow)) {
        try { $r.Dispose() } catch { }
    }

    return $script:pickResult
}

function Save-CaptureRegion($r) {
    $cfg | Add-Member -NotePropertyName captureMode -NotePropertyValue 'region' -Force
    $cfg | Add-Member -NotePropertyName useRegion -NotePropertyValue $true -Force
    $cfg | Add-Member -NotePropertyName regionLeft -NotePropertyValue ([int]$r.Left) -Force
    $cfg | Add-Member -NotePropertyName regionTop -NotePropertyValue ([int]$r.Top) -Force
    $cfg | Add-Member -NotePropertyName regionWidth -NotePropertyValue ([int]$r.Width) -Force
    $cfg | Add-Member -NotePropertyName regionHeight -NotePropertyValue ([int]$r.Height) -Force

    try {
        Copy-Item -LiteralPath $Config -Destination ($Config + '.bak') -Force -ErrorAction SilentlyContinue
        ($cfg | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $Config -Encoding UTF8
        Write-Log ("region saved: " + $r.Width + "x" + $r.Height + " at " + $r.Left + "," + $r.Top)
    }
    catch {
        Write-Log ("region save failed: " + $_.Exception.Message)
        Write-Host ("Could not write config.json: " + $_.Exception.Message) -ForegroundColor Yellow
        Write-Host "The region still works for this run." -ForegroundColor Yellow
    }
}

function Invoke-RegionPicker([int]$countdown = 0) {
    if ($countdown -gt 0) {
        for ($i = $countdown; $i -ge 1; $i--) {
            Write-Host ("  Region pick starts in " + $i + "s - click the quiz window now") -ForegroundColor Yellow
            Start-Sleep -Seconds 1
        }

        # The console this tool runs in is usually what just took the focus, and
        # whatever is in front is what gets frozen into the picker. Waiting for
        # the focus to move to the quiz window removes the need to guess how
        # long the user takes to click it.
        $con = [DshAutoNative]::GetConsoleWindow()
        $deadline = (Get-Date).AddSeconds(8)
        $moved = $false
        $next = Get-Date
        while ((Get-Date) -lt $deadline) {
            $fg = [DshAutoNative]::GetForegroundWindow()
            if ($con -eq [IntPtr]::Zero -or $fg -ne $con) { $moved = $true; break }
            # Say something every couple of seconds: a silent gap looks frozen.
            if ((Get-Date) -ge $next) {
                $left = [int][Math]::Ceiling(($deadline - (Get-Date)).TotalSeconds)
                Write-Host ("  Waiting for you to click the quiz window... " + $left + "s (picks this window if you do not)") -ForegroundColor DarkYellow
                $next = (Get-Date).AddSeconds(2)
            }
            Start-Sleep -Milliseconds 250
        }
        if ($moved) {
            Start-Sleep -Milliseconds 450   # let the activated window repaint
        }
        else {
            Write-Host "Nothing else came to the front; picking this window instead." -ForegroundColor Yellow
            Write-Host "If the picture is wrong: Esc, then press Ctrl+Alt+R later." -ForegroundColor Yellow
        }
    }

    $script:picking = $true
    try { $r = Select-CaptureRegion }
    finally { $script:picking = $false }

    if ($null -eq $r) {
        Write-Log "region pick cancelled"
        Write-Host "Region pick cancelled." -ForegroundColor Yellow
        if ($cfg.regionWidth -gt 0 -and $cfg.captureMode -eq 'region') {
            Write-Host ("Keeping " + $cfg.regionWidth + "x" + $cfg.regionHeight + " at (" + $cfg.regionLeft + "," + $cfg.regionTop + ")") -ForegroundColor Gray
        }
        else {
            Write-Host "No region set, so captures use the window that is in front." -ForegroundColor Gray
        }
        return
    }

    Save-CaptureRegion $r
    Write-Info ("Region set: " + $r.Width + "x" + $r.Height + " at (" + $r.Left + "," + $r.Top + ")") 'Green'

    # This window is drawn on top of everything, so if it overlaps the region
    # every later capture would photograph the console instead of the question.
    $covered = $false
    try {
        $con = [DshAutoNative]::GetConsoleWindow()
        if ($con -ne [IntPtr]::Zero -and [DshAutoNative]::IsWindowVisible($con)) {
            $cr = New-Object DshAutoNative+RECT
            $null = [DshAutoNative]::GetWindowRect($con, [ref]$cr)
            $ix = [Math]::Max(0, [Math]::Min($cr.Right, $r.Left + $r.Width) - [Math]::Max($cr.Left, $r.Left))
            $iy = [Math]::Max(0, [Math]::Min($cr.Bottom, $r.Top + $r.Height) - [Math]::Max($cr.Top, $r.Top))
            if (($ix * $iy) -gt ($r.Width * $r.Height * 0.2)) { $covered = $true }
        }
    }
    catch { }

    if ($covered) {
        Write-Host "This window covers the region you picked." -ForegroundColor Yellow
        Write-Host "Move it to the side, otherwise the capture photographs this text." -ForegroundColor Yellow
        return
    }

    # Prove the rectangle right now instead of on the first hotkey press: one
    # OCR of the chosen area, printed as text. Wrong region becomes obvious
    # immediately, and the OCR worker is warm for the first real question.
    Write-Info "Checking the region..." 'DarkGray'
    try {
        $bmp = New-Object System.Drawing.Bitmap([int]$r.Width, [int]$r.Height)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen([int]$r.Left, [int]$r.Top, 0, 0, (New-Object System.Drawing.Size([int]$r.Width, [int]$r.Height)))
        $g.Dispose()
        try {
            if ($cfg.ocrBackend -eq 'rapidocr') { $ocr = Invoke-RapidOcr $bmp }
            else {
                $prep = Optimize-ForOcr $bmp
                $ocr = Ocr-Bitmap $prep.Bitmap
                if ($prep.Bitmap -ne $bmp) { $prep.Bitmap.Dispose() }
            }
        }
        finally { $bmp.Dispose() }

        $probe = Normalize-OcrText $ocr.Text
        $firstLine = (($probe -split "`r?`n") | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 1)
        if ($probe.Length -lt 15) {
            Write-Host ("Region check: only " + $probe.Length + " characters found.") -ForegroundColor Red
            Write-Host "That area has almost no text - press Ctrl+Alt+R and frame it again." -ForegroundColor Yellow
        }
        else {
            Write-Info ("Region check: " + $probe.Length + " characters, first line:") 'Green'
            Write-Info ("  " + $firstLine) 'Gray'
        }
        Write-Log ("region check: " + $probe.Length + " chars")
    }
    catch {
        Write-Log ("region check failed: " + $_.Exception.Message)
        Write-Host ("Region check could not run: " + $_.Exception.Message) -ForegroundColor Yellow
    }
}

# ---------------- entry points ----------------
# Region first, before any hotkey or capture: everything downstream assumes the
# picture is of the question area, so getting it wrong here wastes every later
# step. Esc keeps whatever was configured before.
if (-not $NoPick) {
    Invoke-RegionPicker 3
}

if ($Once) {
    Write-Host "One-shot cycle starting in $Countdown s. Focus the answer window." -ForegroundColor Yellow
    Start-Sleep -Seconds $Countdown
    Invoke-Cycle
    exit 0
}

# hotkey mode
$listener = New-Object DshAutoListener
$listener.Create()

$mods = [uint32](0x0002 -bor 0x0001 -bor 0x4000)   # Ctrl + Alt + NoRepeat

# Another copy of this tool (or another app) may already own the primary
# hotkey. Rather than refusing to start, walk a short fallback list and report
# whichever combination was actually taken.
$runCandidates = @(
    @{ vk = 0x56; name = 'Ctrl+Alt+V' },
    @{ vk = 0x42; name = 'Ctrl+Alt+B' },
    @{ vk = 0x4E; name = 'Ctrl+Alt+N' },
    @{ vk = 0x78; name = 'Ctrl+Alt+F9' },
    @{ vk = 0x79; name = 'Ctrl+Alt+F10' }
)

$okRun = $false
$runName = ''
foreach ($c in $runCandidates) {
    if ([DshAutoNative]::RegisterHotKey($listener.Handle, [DshAutoNative]::HotkeyRun, $mods, [uint32]$c.vk)) {
        $okRun = $true
        $runName = $c.name
        break
    }
}

$okQuit = [DshAutoNative]::RegisterHotKey($listener.Handle, [DshAutoNative]::HotkeyQuit, $mods, 0x51)
$quitName = 'Ctrl+Alt+Q'
if (-not $okQuit) {
    # Q is optional; closing the window also stops the tool.
    Write-Log "quit hotkey unavailable"
}

# Re-pick the question area without restarting: the one thing that goes wrong
# in practice is the quiz window moving or resizing.
$regionCandidates = @(
    @{ vk = 0x52; name = 'Ctrl+Alt+R' },
    @{ vk = 0x47; name = 'Ctrl+Alt+G' },
    @{ vk = 0x77; name = 'Ctrl+Alt+F8' }
)
$okRegion = $false
$regionName = ''
foreach ($c in $regionCandidates) {
    if ([DshAutoNative]::RegisterHotKey($listener.Handle, [DshAutoNative]::HotkeyRegion, $mods, [uint32]$c.vk)) {
        $okRegion = $true
        $regionName = $c.name
        $script:regionHotkeyName = $c.name
        break
    }
}

Write-Log ("listener=" + $listener.Handle + " run=" + $okRun + " name=" + $runName + " quit=" + $okQuit + " region=" + $okRegion + " name=" + $regionName)

if (-not $okRun) {
    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
    Write-Host ("No hotkey available (Win32 " + $err + "). Another program owns them all.") -ForegroundColor Red
    Write-Host "Use one-shot mode instead:" -ForegroundColor Yellow
    Write-Host "  powershell -ExecutionPolicy Bypass -File answer-auto.ps1 -Once -Countdown 5" -ForegroundColor Gray
    Write-Log "all hotkeys failed err=$err"
    exit 1
}

if ($runName -ne 'Ctrl+Alt+V') {
    Write-Host ("Note: Ctrl+Alt+V was taken, using " + $runName + " instead.") -ForegroundColor Yellow
}
$script:busy = $false

$listener.add_Hotkey([Action[int]]{
    param($id)

    if ($id -eq [DshAutoNative]::HotkeyQuit) {
        Write-Log "quit"
        Stop-OcrDaemon
        [DshAutoNative]::UnregisterHotKey($listener.Handle, [DshAutoNative]::HotkeyRun)
        [DshAutoNative]::UnregisterHotKey($listener.Handle, [DshAutoNative]::HotkeyQuit)
        [DshAutoNative]::UnregisterHotKey($listener.Handle, [DshAutoNative]::HotkeyRegion)
        $listener.Dispose()
        [System.Windows.Forms.Application]::Exit()
        return
    }

    if ($id -eq [DshAutoNative]::HotkeyRegion) {
        if ($script:busy -or $script:picking) { Write-Log "region pick ignored (busy)"; return }
        try { Invoke-RegionPicker 0 }
        catch { Write-Log ("region pick error: " + $_.Exception.Message); Write-Host $_.Exception.Message -ForegroundColor Red }
        return
    }

    if ($id -ne [DshAutoNative]::HotkeyRun) { return }
    if ($script:busy -or $script:picking) { Write-Log "busy, ignored"; return }

    $script:busy = $true
    try { Invoke-Cycle }
    catch { Write-Log ("cycle error: " + $_.Exception.Message); Write-Host $_.Exception.Message -ForegroundColor Red }
    finally { $script:busy = $false }
})

Write-Host "Auto-answer tool is running." -ForegroundColor Green
Write-Host ("  {0,-12}: capture -> OCR -> answer" -f $runName) -ForegroundColor Gray
if ($okRegion) {
    Write-Host ("  {0,-12}: pick the question area again" -f $regionName) -ForegroundColor Gray
}
Write-Host ("  {0,-12}: quit" -f $quitName) -ForegroundColor Gray
Write-Host ("  region     : {0}x{1} at ({2},{3})  mode={4}" -f $cfg.regionWidth, $cfg.regionHeight, $cfg.regionLeft, $cfg.regionTop, $cfg.captureMode) -ForegroundColor DarkGray
Write-Host ("  config     : {0}" -f $Config) -ForegroundColor DarkGray
Write-Host ("  log        : {0}" -f $logPath) -ForegroundColor DarkGray
Write-Log "started"

[System.Windows.Forms.Application]::Run()

# Reached when the message loop ends (quit hotkey or window close).
Stop-OcrDaemon


