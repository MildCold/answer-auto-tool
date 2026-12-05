@echo off
chcp 65001 >nul
cd /d "%~dp0"

if not exist config.json (
    echo [ERROR] config.json is missing.
    echo Copy config.example.json to config.json and fill in your API key.
    pause
    exit /b 1
)

echo Starting answer-auto tool...
echo.
echo   It asks you to drag a box around the question area first.
echo   Click the quiz window within 3 seconds so it is the one shown.
echo.
echo   Ctrl+Alt+V  = capture - OCR - ask model - show the answer here
echo   Ctrl+Alt+R  = pick the question area again
echo   Ctrl+Alt+Q  = quit
echo.
echo   Mode is controlled by answerOnly in config.json:
echo     true  = print the answer only (no clicking, no typing)
echo     false = auto-click the option / type the answer
echo.

powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0answer-auto.ps1" -Config "%~dp0config.json"

echo.
echo Tool exited.
pause
