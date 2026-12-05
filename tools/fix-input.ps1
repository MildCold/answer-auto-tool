<#
.SYNOPSIS
    Emergency input reset: force all mouse buttons up and release stuck
    modifier keys. Safe to run anytime.

.DESCRIPTION
    A synthetic click that never sent its button-up leaves Windows believing
    the left button is held down, so every later click behaves like a drag and
    the UI stops responding to clicks. This sends explicit button-up events
    for left / right / middle and releases Ctrl, Shift, Alt and Win.

    It performs no clicks and moves nothing, so it cannot make things worse.
#>
$ErrorActionPreference = 'Stop'

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class InputFix
{
    [StructLayout(LayoutKind.Sequential)]
    public struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct KEYBDINPUT
    {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint nInputs, IntPtr pInputs, int cbSize);

    private static int Stride() { return IntPtr.Size == 8 ? 40 : 28; }

    // Offset of the union's dwFlags inside INPUT, computed for this process.
    private static int MouseFlagOffset() { return IntPtr.Size == 8 ? 20 : 16; }
    private static int KeyFlagOffset()   { return IntPtr.Size == 8 ? 20 : 16; }

    private static void WriteMouse(uint flag)
    {
        int stride = Stride();
        int flagOff = MouseFlagOffset();
        IntPtr mem = Marshal.AllocHGlobal(stride);
        try
        {
            for (int i = 0; i < stride; i++) Marshal.WriteByte(mem, i, 0);
            Marshal.WriteInt32(mem, 0, 0);            // INPUT_MOUSE
            Marshal.WriteInt32(mem, flagOff, (int)flag);
            SendInput(1, mem, stride);
        }
        finally { Marshal.FreeHGlobal(mem); }
    }

    private static void ReleaseKey(ushort vk)
    {
        int stride = Stride();
        int flagOff = KeyFlagOffset();
        IntPtr mem = Marshal.AllocHGlobal(stride);
        try
        {
            for (int i = 0; i < stride; i++) Marshal.WriteByte(mem, i, 0);
            Marshal.WriteInt32(mem, 0, 1);            // INPUT_KEYBOARD
            Marshal.WriteInt16(mem, 4, (short)vk);    // wVk
            Marshal.WriteInt32(mem, flagOff, 0x0002); // KEYEVENTF_KEYUP
            SendInput(1, mem, stride);
        }
        finally { Marshal.FreeHGlobal(mem); }
    }

    public static void Reset()
    {
        WriteMouse(0x0004); // left up
        System.Threading.Thread.Sleep(30);
        WriteMouse(0x0010); // right up
        System.Threading.Thread.Sleep(30);
        WriteMouse(0x0040); // middle up
        System.Threading.Thread.Sleep(30);

        ReleaseKey(0x11);   // Ctrl
        ReleaseKey(0x10);   // Shift
        ReleaseKey(0x12);   // Alt
        ReleaseKey(0x5B);   // Win
        ReleaseKey(0x5C);   // right Win
    }
}
'@

[InputFix]::Reset()

# Report what the system now thinks
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class KeyStateNow
{
    [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
    public static string Check(int vk)
    {
        short st = GetAsyncKeyState(vk);
        return ((st & 0x8000) != 0) ? "DOWN" : "up";
    }
}
'@

Write-Host "Input reset sent." -ForegroundColor Green
Write-Host ("  left   : " + [KeyStateNow]::Check(0x01))
Write-Host ("  right  : " + [KeyStateNow]::Check(0x02))
Write-Host ("  middle : " + [KeyStateNow]::Check(0x04))
Write-Host ("  Ctrl   : " + [KeyStateNow]::Check(0x11))
Write-Host ("  Shift  : " + [KeyStateNow]::Check(0x10))
Write-Host ("  Alt    : " + [KeyStateNow]::Check(0x12))
Write-Host ""
Write-Host "If clicks still do not work, click once on the desktop, then return to the app." -ForegroundColor Yellow
Write-Host "If the app itself is stuck, close and reopen it (browser: just reload the page)." -ForegroundColor Yellow
