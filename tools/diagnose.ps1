<#
.SYNOPSIS
    Diagnose the answer-auto pipeline: list windows, capture, OCR, show what
    the model would receive. No API call, no clicking.

.EXAMPLE
    .\diagnose.ps1
    .\diagnose.ps1 -WindowTitle "*Edge*"
#>
param(
    [string]$WindowTitle = ''
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$script = Join-Path $root 'answer-auto.ps1'

Write-Host "=== 1. Windows that can be captured ===" -ForegroundColor Cyan
Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition @'
using System;
using System.Text;
using System.Windows.Forms;
using System.Runtime.InteropServices;
using System.Collections.Generic;

public static class DiagWin
{
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);

    public static List<string> List()
    {
        List<string> result = new List<string>();
        IntPtr fg = GetForegroundWindow();
        EnumWindows(delegate(IntPtr h, IntPtr l)
        {
            if (!IsWindowVisible(h)) return true;
            StringBuilder sb = new StringBuilder(512);
            GetWindowTextW(h, sb, 512);
            string title = sb.ToString();
            if (title.Length == 0) return true;
            uint pid; GetWindowThreadProcessId(h, out pid);
            string mark = (h == fg) ? "  <== FOREGROUND" : "";
            result.Add("0x" + h.ToInt64().ToString("X") + "  pid=" + pid + "  [" + title + "]" + mark);
            return true;
        }, IntPtr.Zero);
        return result;
    }
}
'@
$all = [DiagWin]::List()
foreach ($w in $all) { Write-Host "  $w" }

Write-Host ""
Write-Host "=== 2. Run capture + OCR ===" -ForegroundColor Cyan
if ($WindowTitle) {
    Write-Host "Window title filter: $WindowTitle" -ForegroundColor Yellow
    & powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File $script -Once -Countdown 2 -CaptureOnly -WindowTitle $WindowTitle
}
else {
    Write-Host "No filter -> the tool picks a browser window automatically." -ForegroundColor Yellow
    Write-Host "If the OCR below is not your question, re-run with -WindowTitle '*你的浏览器标题片段*'" -ForegroundColor Yellow
    & powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File $script -Once -Countdown 2 -CaptureOnly
}

Write-Host ""
Write-Host "=== Done ===" -ForegroundColor Green
Write-Host "If the OCR text above is NOT your question:" -ForegroundColor Yellow
Write-Host "  1. copy a distinctive part of your browser tab title" -ForegroundColor Gray
Write-Host "  2. run:  .\diagnose.ps1 -WindowTitle '*那段标题*'" -ForegroundColor Gray
Write-Host "  3. then put that same value into config.json -> windowTitle" -ForegroundColor Gray
