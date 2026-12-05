# Test whether the DeepSeek API key in config.json is accepted.
# Prints ONLY the HTTP status and a short redacted message - never the key.
$ErrorActionPreference = 'Stop'
$scriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($scriptDir)) { $scriptDir = (Get-Location).Path }
$configPath = Join-Path $scriptDir 'config.json'

$cfg = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
$key = $cfg.apiKey

if ([string]::IsNullOrWhiteSpace($key)) {
    Write-Host "No apiKey in config.json." -ForegroundColor Red
    exit 1
}

# redact: show only first 6 and last 4 chars
$masked = if ($key.Length -gt 12) { $key.Substring(0,6) + "..." + $key.Substring($key.Length-4) } else { "***" }
Write-Host "Key in config: $masked  (length $($key.Length))" -ForegroundColor Cyan

if ($key -match '\s') {
    Write-Host "PROBLEM: the key contains whitespace. Trim it." -ForegroundColor Red
}
if ($key -match '^"|"$') {
    Write-Host "PROBLEM: the key has surrounding quotes inside the JSON value." -ForegroundColor Red
}

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$body = @{
    model    = 'deepseek-chat'
    messages = @(@{ role = 'user'; content = 'reply with OK' })
    max_tokens = 5
    stream   = $false
} | ConvertTo-Json -Depth 5

$headers = @{
    'Authorization' = 'Bearer ' + $key
    'Content-Type'  = 'application/json; charset=utf-8'
}

try {
    $resp = Invoke-WebRequest -Uri 'https://api.deepseek.com/v1/chat/completions' `
        -Method Post -Headers $headers -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
        -UseBasicParsing -TimeoutSec 60

    Write-Host ""
    Write-Host "RESULT: HTTP $($resp.StatusCode) - key is VALID" -ForegroundColor Green
    $json = [System.Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray()) | ConvertFrom-Json
    Write-Host ("Model replied: " + $json.choices[0].message.content) -ForegroundColor Gray
    exit 0
}
catch {
    $status = 0
    try { $status = [int]$_.Exception.Response.StatusCode } catch { }

    Write-Host ""
    switch ($status) {
        401 { Write-Host "RESULT: 401 Unauthorized - key is WRONG, REVOKED, or for a different service." -ForegroundColor Red }
        402 { Write-Host "RESULT: 402 Payment Required - account has no balance." -ForegroundColor Red }
        429 { Write-Host "RESULT: 429 Too Many Requests - rate limited, try again later." -ForegroundColor Yellow }
        0   { Write-Host ("RESULT: network error - cannot reach the API. " + $_.Exception.Message) -ForegroundColor Red }
        default { Write-Host ("RESULT: HTTP $status - " + $_.Exception.Message) -ForegroundColor Red }
    }
    exit 1
}
