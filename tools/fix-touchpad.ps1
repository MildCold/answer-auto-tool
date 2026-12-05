<#
.SYNOPSIS
    Touchpad / mouse recovery. Safe to run; it only re-enables things.

.DESCRIPTION
    1. Sends button-up for left / right / middle (clears a stuck drag state).
    2. Re-enables the Windows precision-touchpad switches (master switch, taps).
    3. If running as administrator, restarts the touchpad HID device
       (disable -> wait -> enable). Without admin that step is skipped.

    How to run it with the keyboard only:
        Win  ->  type "powershell"  ->  Ctrl+Shift+Enter   (runs as admin)
        then paste/type:
        powershell -ExecutionPolicy Bypass -File "C:\Users\Administrator\Documents\deepseek-harness\default-workspace\tools\fix-touchpad.ps1"
#>
$ErrorActionPreference = 'Continue'

function Say([string]$m, [string]$c = 'Gray') { Write-Host $m -ForegroundColor $c }

Say "=== 1. 清除鼠标按键卡住状态 ===" 'Cyan'
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class TpFix
{
    [StructLayout(LayoutKind.Sequential)]
    public struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Sequential)]
    public struct INPUT_MOUSE { public uint type; public MOUSEINPUT mi; }

    [DllImport("user32.dll", SetLastError = true)] public static extern uint SendInput(uint n, IntPtr p, int cb);
    [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vk);

    private static int Stride() { return Marshal.SizeOf(typeof(INPUT_MOUSE)); }
    private static int FlagOff()
    {
        return (int)Marshal.OffsetOf(typeof(INPUT_MOUSE), "mi") +
               (int)Marshal.OffsetOf(typeof(MOUSEINPUT), "dwFlags");
    }

    public static void Up(uint flag)
    {
        int stride = Stride();
        IntPtr mem = Marshal.AllocHGlobal(stride);
        try
        {
            for (int i = 0; i < stride; i++) Marshal.WriteByte(mem, i, 0);
            Marshal.WriteInt32(mem, 0, 0);
            Marshal.WriteInt32(mem, FlagOff(), (int)flag);
            SendInput(1, mem, stride);
        }
        finally { Marshal.FreeHGlobal(mem); }
    }

    public static string State(int vk)
    {
        return ((GetAsyncKeyState(vk) & 0x8000) != 0) ? "DOWN" : "up";
    }
}
'@

Say ("  左键=" + [TpFix]::State(0x01) + " 右键=" + [TpFix]::State(0x02) + " 中键=" + [TpFix]::State(0x04))
[TpFix]::Up(0x0004)
Start-Sleep -Milliseconds 60
[TpFix]::Up(0x0010)
Start-Sleep -Milliseconds 60
[TpFix]::Up(0x0040)
Start-Sleep -Milliseconds 150
Say ("  复位后 左键=" + [TpFix]::State(0x01) + " 右键=" + [TpFix]::State(0x02) + " 中键=" + [TpFix]::State(0x04)) 'Green'

Say ""
Say "=== 2. 重新打开精确式触摸板开关 ===" 'Cyan'
$base = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\PrecisionTouchPad'
try {
    New-Item -Path "$base\Status" -Force | Out-Null
    Set-ItemProperty -Path "$base\Status" -Name 'Enabled' -Value 1 -Type DWord -Force
    New-Item -Path $base -Force | Out-Null
    foreach ($pair in @(
        @{ n = 'TapsEnabled'; v = 1 },
        @{ n = 'TapAndDrag'; v = 1 },
        @{ n = 'TwoFingerTapEnabled'; v = 1 },
        @{ n = 'RightClickZoneEnabled'; v = 1 },
        @{ n = 'LeaveOnWithMouse'; v = 1 },
        @{ n = 'PanEnabled'; v = 1 },
        @{ n = 'ZoomEnabled'; v = 1 }
    )) {
        Set-ItemProperty -Path $base -Name $pair.n -Value $pair.v -Type DWord -Force
    }
    Say "  已设置 Enabled=1、TapsEnabled=1 等" 'Green'
}
catch { Say ("  设置失败: " + $_.Exception.Message) 'Yellow' }

Say ""
Say "=== 3. 重启触摸板设备（需要管理员）===" 'Cyan'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Say ("  当前是否管理员: " + $isAdmin)

$targets = @()
try {
    $targets = @(Get-PnpDevice -Class HIDClass -ErrorAction Stop |
        Where-Object { $_.FriendlyName -match 'touch pad|触摸板|Trackpad' -and $_.Status -eq 'OK' })
} catch { }

if ($targets.Count -eq 0) {
    Say "  没找到触摸板 HID 设备" 'Yellow'
}
else {
    foreach ($d in $targets) {
        Say ("  设备: " + $d.FriendlyName + "  " + $d.InstanceId)
        if (-not $isAdmin) {
            Say "    跳过（需要管理员权限）" 'Yellow'
            continue
        }
        try {
            Disable-PnpDevice -InstanceId $d.InstanceId -Confirm:$false -ErrorAction Stop
            Start-Sleep -Seconds 2
            Enable-PnpDevice -InstanceId $d.InstanceId -Confirm:$false -ErrorAction Stop
            Start-Sleep -Seconds 1
            Say "    已重启" 'Green'
        }
        catch {
            Say ("    重启失败: " + $_.Exception.Message) 'Yellow'
        }
    }
}

Say ""
Say "=== 4. 结果 ===" 'Cyan'
try {
    Get-PnpDevice -Class HIDClass -ErrorAction Stop |
        Where-Object { $_.FriendlyName -match 'touch pad|触摸板|Trackpad' } |
        Select-Object Status, FriendlyName | Format-Table -AutoSize
} catch { }

Say ""
Say "如果还是点不了，按顺序试：" 'Yellow'
Say "  1) Fn + 触摸板图标键（F6/F7/F9 之一），这是笔记本的硬件开关"
Say "  2) Win + L 锁屏，再解锁（重置输入栈）"
Say "  3) 插一个 USB 鼠标兜底"
Say "  4) 重启电脑"
