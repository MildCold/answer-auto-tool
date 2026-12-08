<#
.SYNOPSIS
    自动找 Python、检查 OCR 依赖，并把结果写进 config.json。

.DESCRIPTION
    换电脑、重装 Python、或者"工具说找不到 Python"的时候跑一次：

      1. 从 py 启动器、注册表、常见安装目录、PATH 里收集所有 Python
      2. 逐个检查里面有没有装 rapidocr_onnxruntime
      3. 挑一个（优先：你自己装的、且已装依赖的）
      4. 把路径写进 config.json 的 pythonPath

.PARAMETER Install
    全自动模式：
      - 一个 Python 都没有  -> 先用 winget 装 Python 3.12，再继续
      - 选中的没装 OCR 依赖 -> 直接 pip install rapidocr-onnxruntime
    不加这个参数时只扫描和写配置，缺什么只提示、不动手。

.PARAMETER DryRun
    只显示扫描结果，不写 config.json。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File setup-python.ps1
    powershell -ExecutionPolicy Bypass -File setup-python.ps1 -Install
    powershell -ExecutionPolicy Bypass -File setup-python.ps1 -DryRun
#>
param(
    [switch]$Install,
    [switch]$DryRun,
    [switch]$SimulateNoPython
)

$ErrorActionPreference = 'Stop'

$scriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($scriptDir)) { $scriptDir = (Get-Location).Path }
$configPath = Join-Path $scriptDir 'config.json'
$examplePath = Join-Path $scriptDir 'config.example.json'

# ---------------------------------------------------------------- 收集候选
function Find-PythonCandidates {
    $list = New-Object System.Collections.Generic.List[string]

    # 1) py 启动器：它自己维护一份清单，最准
    $py = Get-Command py -ErrorAction SilentlyContinue
    if ($py) {
        try {
            foreach ($line in @(& $py.Source -0p 2>$null)) {
                $m = [regex]::Match([string]$line, '([A-Za-z]:\\[^\r\n]*?python\.exe)')
                if ($m.Success) { $list.Add($m.Groups[1].Value) }
            }
        }
        catch { }
    }

    # 2) 注册表：标准安装器都会写
    foreach ($root in 'HKCU:\Software\Python\PythonCore', 'HKLM:\SOFTWARE\Python\PythonCore') {
        if (-not (Test-Path $root)) { continue }
        foreach ($k in @(Get-ChildItem $root -ErrorAction SilentlyContinue)) {
            $ip = Join-Path $k.PSPath 'InstallPath'
            if (-not (Test-Path $ip)) { continue }
            $v = (Get-ItemProperty $ip -ErrorAction SilentlyContinue).'(default)'
            if ($v) { $list.Add((Join-Path $v 'python.exe')) }
        }
    }

    # 3) 常见安装目录
    $dirs = @()
    foreach ($v in '314', '313', '312', '311', '310', '39') {
        $dirs += ('C:\Program Files\Python' + $v)
        $dirs += ('C:\Python' + $v)
        if ($env:LOCALAPPDATA) { $dirs += (Join-Path $env:LOCALAPPDATA ('Programs\Python\Python' + $v)) }
    }
    foreach ($d in $dirs) { $list.Add((Join-Path $d 'python.exe')) }

    # 4) DeepSeek Harness 自带的运行时（装了 DSH 才有），按当前用户展开
    if ($env:USERPROFILE) {
        $runtimes = Join-Path $env:USERPROFILE '.dsh\dsh-runtimes'
        if (Test-Path -LiteralPath $runtimes) {
            foreach ($d in @(Get-ChildItem -LiteralPath $runtimes -Directory -ErrorAction SilentlyContinue)) {
                $list.Add((Join-Path $d.FullName 'dependencies\python\python.exe'))
            }
        }
    }

    # 5) PATH
    try {
        foreach ($l in @(& where.exe python 2>$null)) {
            if (-not [string]::IsNullOrWhiteSpace($l)) { $list.Add($l.Trim()) }
        }
    }
    catch { }

    # 去重、过滤微软商店的占位程序
    $seen = @{}
    foreach ($p in $list) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        if ($p -match 'WindowsApps') { continue }
        $full = $null
        try { $full = (Resolve-Path -LiteralPath $p -ErrorAction Stop).Path } catch { continue }
        $key = $full.ToLower()
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $true
            $full
        }
    }
}

# ---------------------------------------------------------------- 逐个探测
function Get-PythonInfo([string]$exe) {
    $version = ''
    try { $version = (@(& $exe -c "import sys; print('.'.join(map(str, sys.version_info[:3])))" 2>$null) | Select-Object -First 1) }
    catch { }
    if ([string]::IsNullOrWhiteSpace($version)) { return $null }   # 占位/坏文件

    $hasRapid = $false
    try {
        $null = & $exe -c "import rapidocr_onnxruntime" 2>$null
        $hasRapid = ($LASTEXITCODE -eq 0)
    }
    catch { }

    [pscustomobject]@{
        Path        = $exe
        Version     = $version.Trim()
        HasRapidOcr = $hasRapid
        IsDsh       = ($exe -match '\\\.dsh\\')
    }
}

# ---------------------------------------------------------------- 主流程
Write-Host ''
Write-Host '扫描本机的 Python ...' -ForegroundColor Cyan

$infos = @()
foreach ($c in @(Find-PythonCandidates)) {
    Write-Host ('  检查 ' + $c) -ForegroundColor DarkGray
    $i = Get-PythonInfo $c
    if ($null -ne $i) { $infos += $i }
}
if ($SimulateNoPython) { $infos = @() }   # 仅供测试"一台全新电脑"的分支

if ($infos.Count -eq 0) {
    Write-Host ''
    Write-Host '本机没有找到任何可用的 Python。' -ForegroundColor Red
    if (-not $Install) {
        Write-Host '加上 -Install 就会自动装（需要联网）：' -ForegroundColor Yellow
        Write-Host '  powershell -ExecutionPolicy Bypass -File setup-python.ps1 -Install' -ForegroundColor Gray
        Write-Host '或者手动装：https://www.python.org/downloads/  安装时勾 Add python.exe to PATH' -ForegroundColor Gray
        exit 1
    }

    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if (-not $winget) {
        Write-Host '这台机器没有 winget，没法自动装。手动装：https://www.python.org/downloads/' -ForegroundColor Red
        Write-Host '装的时候勾上 Add python.exe to PATH，装完重跑本脚本。' -ForegroundColor Yellow
        exit 1
    }

    Write-Host '用 winget 安装 Python 3.12（约 25 MB，可能要几分钟）...' -ForegroundColor Yellow
    & winget install --id Python.Python.3.12 -e --silent --accept-package-agreements --accept-source-agreements
    $wingetExit = $LASTEXITCODE
    if ($wingetExit -ne 0) {
        Write-Host ''
        Write-Host ('winget 返回 ' + $wingetExit + '，没装成功。') -ForegroundColor Red
        Write-Host '常见原因：网络/代理不通、需要管理员权限、或系统太旧没有 App Installer。' -ForegroundColor Yellow
        Write-Host '手动装最快：https://www.python.org/downloads/（勾 Add python.exe to PATH）' -ForegroundColor Yellow
        exit 1
    }

    Write-Host '装完了，重新扫描 ...' -ForegroundColor Cyan
    $infos = @()
    foreach ($c in @(Find-PythonCandidates)) {
        $i = Get-PythonInfo $c
        if ($null -ne $i) { $infos += $i }
    }
    if ($infos.Count -eq 0) {
        Write-Host '安装完成但当前会话还看不到它。重开一个命令行窗口，再跑一次本脚本即可。' -ForegroundColor Yellow
        exit 1
    }
}

Write-Host ''
Write-Host ('' + $infos.Count + ' 个可用：') -ForegroundColor Cyan
$infos |
    Sort-Object { try { [version]$_.Version } catch { [version]'0.0.0' } } -Descending |
    Format-Table @{ n = '版本'; e = { $_.Version } },
                 @{ n = 'OCR依赖'; e = { if ($_.HasRapidOcr) { '已装' } else { '没装' } } },
                 @{ n = 'DSH自带'; e = { if ($_.IsDsh) { '是' } else { '' } } },
                 @{ n = '路径'; e = { $_.Path } } -AutoSize |
    Out-String -Width 200 |
    Write-Host

# ---- 挑选 ----
$chosen = $infos | Where-Object { $_.HasRapidOcr -and -not $_.IsDsh } | Sort-Object { try { [version]$_.Version } catch { [version]'0.0.0' } } -Descending | Select-Object -First 1
$reason = '你自己装的，依赖齐全'
if (-not $chosen) {
    $chosen = $infos | Where-Object { $_.HasRapidOcr } | Sort-Object { try { [version]$_.Version } catch { [version]'0.0.0' } } -Descending | Select-Object -First 1
    $reason = '目前只有 DSH 自带的这份能跑（换机器就没了）'
}
if (-not $chosen) {
    $chosen = $infos | Where-Object { -not $_.IsDsh } | Sort-Object { try { [version]$_.Version } catch { [version]'0.0.0' } } -Descending | Select-Object -First 1
    if (-not $chosen) { $chosen = $infos | Sort-Object { try { [version]$_.Version } catch { [version]'0.0.0' } } -Descending | Select-Object -First 1 }
    $reason = '版本最新，但还没装 OCR 依赖'
}

Write-Host ('选中 ' + $chosen.Path) -ForegroundColor Green
Write-Host ('    版本 ' + $chosen.Version + ' | ' + $reason) -ForegroundColor Gray
Write-Host ''

# ---- 依赖缺失 ----
if (-not $chosen.HasRapidOcr) {
    if ($Install) {
        Write-Host '安装 rapidocr-onnxruntime（约 100-200 MB，取决于网络）...' -ForegroundColor Yellow
        & $chosen.Path -m pip install rapidocr-onnxruntime
        if ($LASTEXITCODE -ne 0) {
            Write-Host ''
            Write-Host '安装失败。检查网络/代理后重试，或者换一个 Python：' -ForegroundColor Red
            Write-Host '  - pythonPath 手动写在 config.json 里' -ForegroundColor Gray
            exit 1
        }
        $chosen = Get-PythonInfo $chosen.Path
        if ($null -eq $chosen -or -not $chosen.HasRapidOcr) {
            Write-Host '装完了但仍导入失败，可能装到了别的解释器。' -ForegroundColor Red
            exit 1
        }
        Write-Host '依赖装好了。' -ForegroundColor Green
    }
    else {
        Write-Host '这个 Python 还没装 OCR 依赖，加 -Install 重跑就会自动装：' -ForegroundColor Yellow
        Write-Host ('  powershell -ExecutionPolicy Bypass -File setup-python.ps1 -Install') -ForegroundColor Gray
        Write-Host '或者手动：' -ForegroundColor Yellow
        Write-Host ('  & "' + $chosen.Path + '" -m pip install rapidocr-onnxruntime') -ForegroundColor Gray
        Write-Host ''
    }
}

# ---- 写入配置 ----
if ($DryRun) {
    Write-Host '（-DryRun：没有修改 config.json）' -ForegroundColor DarkYellow
}
else {
    if (-not (Test-Path -LiteralPath $configPath)) {
        if (Test-Path -LiteralPath $examplePath) {
            Copy-Item -LiteralPath $examplePath -Destination $configPath -Force
            Write-Host 'config.json 不存在，已从 config.example.json 复制。' -ForegroundColor Yellow
            Write-Host '记得填 apiKey，否则只能用系统 OCR。' -ForegroundColor Yellow
        }
        else {
            Write-Host 'config.json 和 config.example.json 都没有，跳过写入。' -ForegroundColor Red
            exit 1
        }
    }

    try {
        $cfg = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName pythonPath -NotePropertyValue $chosen.Path -Force
        ($cfg | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $configPath -Encoding UTF8
        Write-Host ('已写入 config.json  ->  pythonPath = ' + $chosen.Path) -ForegroundColor Green

        if ([string]::IsNullOrWhiteSpace($cfg.apiKey) -or $cfg.apiKey -match 'REPLACE|YOUR_KEY|sk-xxx') {
            Write-Host '提醒：apiKey 还是空的/占位符，答题功能需要真实 Key。' -ForegroundColor Yellow
        }
    }
    catch {
        Write-Host ('写 config.json 失败：' + $_.Exception.Message) -ForegroundColor Red
        exit 1
    }
}

Write-Host ''
Write-Host '下一步：重开 run-answer-auto.cmd（旧窗口不会读到新配置）。' -ForegroundColor Cyan
Write-Host ''
