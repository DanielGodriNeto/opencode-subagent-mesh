[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Task,

    [string]$Notes = '',
    [int]$LastN = 5
)

$ErrorActionPreference = 'Stop'

$auditDir = Join-Path $env:USERPROFILE '.config\opencode\audit'
if (-not (Test-Path $auditDir)) {
    New-Item -ItemType Directory -Path $auditDir -Force | Out-Null
}
$telemetryPath = Join-Path $auditDir 'telemetry.jsonl'
$runsPath = Join-Path $auditDir 'runs.jsonl'

$recent = @()
if (Test-Path $telemetryPath) {
    $lines = Get-Content -Path $telemetryPath -Encoding UTF8 | Where-Object { $_.Trim() -ne '' } | Select-Object -Last $LastN
    foreach ($l in $lines) {
        try { $recent += ($l | ConvertFrom-Json) } catch {}
    }
}

$telemetrySummary = if ($recent.Count -eq 0) {
    'Sem chamadas registradas em telemetry.jsonl.'
} else {
    ($recent | ForEach-Object {
        "- agent=$($_.agent) model=$($_.model) fallback=$($_.fallbackUsed) elapsed=$($_.elapsedSec)s exit=$($_.exitCode) promptChars=$($_.promptChars) outChars=$($_.outputChars) estTokens=$($_.estTokens)"
    }) -join "`n"
}

$totalTokens = ($recent | Measure-Object -Property estTokens -Sum).Sum
if (-not $totalTokens) { $totalTokens = 0 }

$auditPrompt = @"
Tarefa executada: $Task
Notas do orquestrador: $(if ($Notes) { $Notes } else { 'nenhuma' })
Chamadas recentes ($($recent.Count), total estTokens=$totalTokens):
$telemetrySummary

Avalie objetivamente nos 4 topicos do seu perfil (ADEQUACAO_MODELO, GASTO_TOKENS, FALHA_INSTRUCAO_OU_MEMORIA, MELHORIA_CONCRETA).
"@

$subagentScript = Join-Path $PSScriptRoot 'oc-subagent.ps1'
$prevEap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$rawOut = & $subagentScript -Agent auditor -Dir $auditDir -Prompt $auditPrompt -Quiet 2>&1
$exitCode = $LASTEXITCODE
$ErrorActionPreference = $prevEap

$diagnosis = (($rawOut | ForEach-Object { "$_" } | Where-Object { $_ -notmatch '^\s*>\s*auditor\s' }) -join "`n").Trim()

if ($exitCode -ne 0) {
    Write-Warning "oc-audit falhou (exit=$exitCode): $diagnosis"
    exit $exitCode
}

$record = [ordered]@{
    ts         = (Get-Date).ToString('o')
    task       = $Task
    notes      = $Notes
    callsCount = $recent.Count
    estTokens  = $totalTokens
    exitCode   = $exitCode
    diagnosis  = $diagnosis
} | ConvertTo-Json -Compress
[System.IO.File]::AppendAllText($runsPath, $record + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))

Write-Output "=== Auditoria Pos-Tarefa (salva em $runsPath) ==="
Write-Output $diagnosis
exit $exitCode
