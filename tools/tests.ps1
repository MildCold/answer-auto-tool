# Unit tests for the pure helpers in answer-auto.ps1.
#
# The tool itself is a hotkey loop, but the parts that decide things (parsing the
# model reply, normalising OCR text, finding which row is option B) are plain
# functions. This file loads just the function definitions - it parses the
# script and evaluates the function blocks, so the main flow never runs - and
# checks them.
#
#   powershell -ExecutionPolicy Bypass -File tools\tests.ps1
#
# Exit code 0 = all passed, 1 = something failed.

$ErrorActionPreference = 'Stop'

$here = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($here)) { $here = (Get-Location).Path }
$tool = Join-Path $here 'answer-auto.ps1'
if (-not (Test-Path -LiteralPath $tool)) { Write-Host 'answer-auto.ps1 not found next to tests.ps1' -ForegroundColor Red; exit 1 }

# ---- load only the function definitions -------------------------------------
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($tool, [ref]$tokens, [ref]$errors)
if ($errors -and $errors.Count) {
    Write-Host 'answer-auto.ps1 has parse errors:' -ForegroundColor Red
    $errors | ForEach-Object { Write-Host ('  line ' + $_.Extent.StartLineNumber + ': ' + $_.Message) }
    exit 1
}
$defs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
foreach ($d in $defs) { Invoke-Expression $d.Extent.Text }

# ---- tiny assert helpers ----------------------------------------------------
$script:pass = 0
$script:fail = 0

function Check([string]$name, $expected, $actual) {
    $e = if ($null -eq $expected) { '<null>' } else { [string]$expected }
    $a = if ($null -eq $actual) { '<null>' } else { [string]$actual }
    if ($e -eq $a) {
        $script:pass++
    }
    else {
        $script:fail++
        Write-Host ('FAIL  ' + $name) -ForegroundColor Red
        Write-Host ('      expected: ' + $e) -ForegroundColor DarkGray
        Write-Host ('      actual  : ' + $a) -ForegroundColor DarkGray
    }
}

function Section([string]$name) { Write-Host ('-- ' + $name) -ForegroundColor Cyan }

# ---- ConvertFrom-ModelAnswer ------------------------------------------------
Section 'ConvertFrom-ModelAnswer'

Check 'choice B'          'B'   (ConvertFrom-ModelAnswer '{"type":"choice","answer":"B"}').Answer
Check 'choice ABD'        'ABD' (ConvertFrom-ModelAnswer '{"type":"choice","answer":"ABD"}').Answer
Check 'true/false T'      'T'   (ConvertFrom-ModelAnswer '{"type":"choice","answer":"T"}').Answer
Check 'true/false F'      'F'   (ConvertFrom-ModelAnswer '{"type":"choice","answer":"F"}').Answer
Check 'lowercase b'       'B'   (ConvertFrom-ModelAnswer '{"type":"choice","answer":"b"}').Answer
Check 'question mark'     $null (ConvertFrom-ModelAnswer '{"type":"choice","answer":"?"}')
Check 'empty answer'      $null (ConvertFrom-ModelAnswer '{"type":"choice","answer":""}')
Check 'fill with spaces'  'int x = 5' (ConvertFrom-ModelAnswer '{"type":"fill","text":"int x = 5"}').Answer
Check 'fill punctuation'  $null (ConvertFrom-ModelAnswer '{"type":"fill","text":"..."}')
Check 'plain letter'      'B'   (ConvertFrom-ModelAnswer 'B').Answer
Check 'empty reply'       $null (ConvertFrom-ModelAnswer '')

# markdown fence, built without backtick escapes getting in the way
$fence = '`' + '`' + '`'
$fenced = $fence + 'json' + [char]10 + '{"type":"choice","answer":"B"}' + [char]10 + $fence
Check 'code fence'        'B'   (ConvertFrom-ModelAnswer $fenced).Answer

# ---- Normalize-OcrText ------------------------------------------------------
Section 'Normalize-OcrText'

$cjk = ''
foreach ($code in @(0x7B54, 0x9898, 0x5E73, 0x53F0)) { $cjk += [char]$code }
$spaced = ''
foreach ($code in @(0x7B54, 0x0020, 0x9898, 0x0020, 0x5E73, 0x0020, 0x53F0)) { $spaced += [char]$code }
Check 'CJK gaps removed'  $cjk (Normalize-OcrText $spaced)
Check 'code untouched'    'if (a > b) return a;' (Normalize-OcrText 'if (a > b) return a;')
Check 'empty stays empty' '' (Normalize-OcrText '')

# ---- Clean-Answer / Test-AnswerUsable ---------------------------------------
Section 'Clean-Answer / Test-AnswerUsable'

$colon = [string][char]0xFF1A
$answerWord = [string][char]0x7B54 + [string][char]0x6848
Check 'strips CJK prefix' 'B' (Clean-Answer ($answerWord + $colon + ' B'))
Check 'quotes stripped'   'B' (Clean-Answer '"B"')
Check 'usable letter'     $true  (Test-AnswerUsable 'B')
Check 'usable CJK'        $true  (Test-AnswerUsable $cjk)
Check 'not usable ?'      $false (Test-AnswerUsable '?')
Check 'not usable ...'    $false (Test-AnswerUsable '...')
Check 'not usable blank'  $false (Test-AnswerUsable '   ')

# ---- Get-OptionLetters ------------------------------------------------------
Section 'Get-OptionLetters'

$optText = "A. foo`r`nB. bar`r`nC. baz`r`nD. qux"
Check 'A B C D' 'A,B,C,D' ((Get-OptionLetters $optText) -join ',')

# ---- rows / option group / row lookup --------------------------------------
Section 'Rows and option lookup'

$words = @(
    [pscustomobject]@{ Text = 'A. foo'; X = 100; Y = 200; W = 80; H = 20 },
    [pscustomobject]@{ Text = 'B. bar'; X = 100; Y = 260; W = 80; H = 20 },
    [pscustomobject]@{ Text = 'C. baz'; X = 100; Y = 320; W = 80; H = 20 },
    [pscustomobject]@{ Text = 'D. qux'; X = 100; Y = 380; W = 80; H = 20 }
)
$rows = @(Get-OcrRows $words)
Check 'four rows' 4 $rows.Count
Check 'row order' 'A. foo' $rows[0].Text
Check 'row centre' 210 ([int]$rows[0].CenterY)

$group = @(Get-OptionRowGroup $rows)
Check 'group size' 4 $group.Count

Check 'find B row' 'B. bar' (Find-OptionRow $rows 'B').Text
Check 'find D row' 'D. qux' (Find-OptionRow $rows 'D').Text
Check 'find Z missing' $null (Find-OptionRow $rows 'Z')

Check 'row letter from A.' 'A' (Get-RowOptionLetter 'A. foo')
Check 'row letter from O'  $null (Get-RowOptionLetter 'O bar')

# ---- summary ----------------------------------------------------------------
Write-Host ''
if ($script:fail -eq 0) {
    Write-Host ('PASS  ' + $script:pass + ' checks') -ForegroundColor Green
    exit 0
}
Write-Host ('FAILED  ' + $script:fail + ' of ' + ($script:pass + $script:fail) + ' checks') -ForegroundColor Red
exit 1
