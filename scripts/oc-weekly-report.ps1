[CmdletBinding()]
param(
    [int]$Days = 7,
    [switch]$NoSynthesis
)

$ErrorActionPreference = 'Stop'

$auditDir = if ($env:OC_AUDIT_DIR) { $env:OC_AUDIT_DIR } else { Join-Path $env:USERPROFILE '.config\opencode\audit' }
if (-not (Test-Path $auditDir)) {
    New-Item -ItemType Directory -Path $auditDir -Force | Out-Null
}
$telemetryPath = Join-Path $auditDir 'telemetry.jsonl'
$verdictsPath = Join-Path $auditDir 'verdicts.jsonl'
$runsPath = Join-Path $auditDir 'runs.jsonl'
$cutoff = (Get-Date).AddDays(-$Days)

$telItems = @()
if (Test-Path $telemetryPath) {
    foreach ($line in (Get-Content -Path $telemetryPath -Encoding UTF8 | Where-Object { $_.Trim() -ne '' })) {
        try {
            $obj = $line | ConvertFrom-Json
            if ([datetimeoffset]$obj.ts -ge $cutoff) { $telItems += $obj }
        } catch {}
    }
}

$runItems = @()
if (Test-Path $runsPath) {
    foreach ($line in (Get-Content -Path $runsPath -Encoding UTF8 | Where-Object { $_.Trim() -ne '' })) {
        try {
            $obj = $line | ConvertFrom-Json
            if ([datetimeoffset]$obj.ts -ge $cutoff) { $runItems += $obj }
        } catch {}
    }
}

# Latest verdict per (session, telemetry row) wins when reporting; verdicts.jsonl stays append-only.
$verdictMap = @{}
if (Test-Path $verdictsPath) {
    foreach ($line in (Get-Content -Path $verdictsPath -Encoding UTF8 | Where-Object { $_.Trim() -ne '' })) {
        try {
            $obj = $line | ConvertFrom-Json
            $lineTsMatch = [regex]::Match($line, '"ts"\s*:\s*"((?:[^"\\]|\\.)*)"')
            $lineTs = if ($lineTsMatch.Success) { $lineTsMatch.Groups[1].Value } else { '' }
            $parsedLineTs = [datetimeoffset]::MinValue
            $okLineTs = $lineTs -and [datetimeoffset]::TryParse($lineTs, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsedLineTs)
            if ($okLineTs) {
                if ($parsedLineTs -lt $cutoff) { continue }
            } elseif ([datetimeoffset]$obj.ts -lt $cutoff) { continue }
            $rawRowTsMatch = [regex]::Match($line, '"rowTs"\s*:\s*"((?:[^"\\]|\\.)*)"')
            $rowKey = if ($rawRowTsMatch.Success -and $rawRowTsMatch.Groups[1].Value) { $rawRowTsMatch.Groups[1].Value } elseif ($lineTs) { $lineTs } else { [string]$obj.ts }
            $parsedRowTs = [datetimeoffset]::MinValue
            if ([datetimeoffset]::TryParse($rowKey, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsedRowTs)) {
                $rowKey = $parsedRowTs.UtcTicks.ToString([System.Globalization.CultureInfo]::InvariantCulture)
            }
            $key = ([string]$obj.session) + '|' + $rowKey
            $verdictMap[$key] = $obj
        } catch {}
    }
}
$verdictList = @($verdictMap.Values)

$runCounts = @{}
foreach ($t in $telItems) {
    $tTier = if ($t.PSObject.Properties.Name -contains 'tier' -and $t.tier) { [string]$t.tier } else { [string]$t.agent }
    $k = ([string]$t.model) + '|' + $tTier
    if (-not $runCounts.ContainsKey($k)) { $runCounts[$k] = 0 }
    $runCounts[$k]++
}
$verdictGroups = @{}
foreach ($v in $verdictList) {
    $k = ([string]$v.model) + '|' + ([string]$v.tier)
    if (-not $verdictGroups.ContainsKey($k)) {
        $verdictGroups[$k] = @{ Pass = 0; Fixed = 0; Redo = 0; Total = 0 }
    }
    $grp = $verdictGroups[$k]
    $grp.Total = [int]$grp.Total + 1
    switch ([string]$v.verdict) {
        'pass' { $grp.Pass = [int]$grp.Pass + 1 }
        'fixed' { $grp.Fixed = [int]$grp.Fixed + 1 }
        'redo' { $grp.Redo = [int]$grp.Redo + 1 }
    }
}
$allKeys = @($runCounts.Keys) + @($verdictGroups.Keys) | Sort-Object -Unique

$verdictRowsMd = @('| Modelo | Tier | Runs | Vereditos | Taxa de Acerto | Fixed | Redo | Sem Veredito |', '| :--- | :--- | ---: | ---: | :--- | ---: | ---: | ---: |')
foreach ($k in $allKeys) {
    $parts = $k -split '\|', 2
    $model = $parts[0]
    $tier = $parts[1]
    $runs = if ($runCounts.ContainsKey($k)) { [int]$runCounts[$k] } else { 0 }
    $g = if ($verdictGroups.ContainsKey($k)) { $verdictGroups[$k] } else { @{ Pass = 0; Fixed = 0; Redo = 0; Total = 0 } }
    $vd = [int]$g.Total
    $without = $runs - $vd
    if ($without -lt 0) { $without = 0 }
    if ($vd -ge 10) {
        $pct = [math]::Round((100.0 * $g.Pass / $vd), 0)
        $rate = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0}% ({1}/{2})', $pct, $g.Pass, $vd)
    } else {
        $rate = 'sample too small'
    }
    $verdictRowsMd += "| ``$model`` | $tier | $runs | $vd | $rate | $($g.Fixed) | $($g.Redo) | $without |"
}
$verdictMetricsMd = $verdictRowsMd -join "`n"

$byAgent = $telItems | Group-Object -Property agent | ForEach-Object {
    $g = $_.Group
    $calls = $g.Count
    $fails = ($g | Where-Object { $_.exitCode -ne 0 }).Count
    $fallbacks = ($g | Where-Object { $_.fallbackUsed -eq $true }).Count
    $avgSec = [math]::Round((($g | Measure-Object -Property elapsedSec -Average).Average), 2)
    $sumTok = [int](($g | Measure-Object -Property estTokens -Sum).Sum)
    $models = (($g | Select-Object -ExpandProperty model -Unique) -join ', ')
    [PSCustomObject]@{
        Agent     = $_.Name
        Models    = $models
        Calls     = $calls
        Errors    = $fails
        Fallbacks = $fallbacks
        AvgSec    = $avgSec
        EstTokens = $sumTok
    }
}

$metricsMd = if ($byAgent) {
    $rows = @('| Agente | Modelo(s) | Chamadas | Erros | Fallbacks | Tempo Médio | Tokens Est. |', '| :--- | :--- | ---: | ---: | ---: | ---: | ---: |')
    foreach ($r in $byAgent) {
        $rows += "| $($r.Agent) | ``$($r.Models)`` | $($r.Calls) | $($r.Errors) | $($r.Fallbacks) | $($r.AvgSec)s | $($r.EstTokens) |"
    }
    $rows -join "`n"
} else {
    "_Sem dados de telemetria nos últimos $Days dias._"
}

$auditsSnippet = if ($runItems.Count -gt 0) {
    ($runItems | Select-Object -Last 15 | ForEach-Object {
        "- [$($_.ts)] Task: $($_.task) (estTokens=$($_.estTokens))`n  $($_.diagnosis -replace '\r?\n', ' ')"
    }) -join "`n"
} else {
    "Nenhuma auditoria pós-tarefa registrada nos últimos $Days dias."
}

$weeklyPrompt = @"
Gere uma sintese semanal objetiva dos subagentes (ultimos $Days dias) com base nestas metricas medidas e auditorias:

METRICAS POR AGENTE:
$metricsMd

VEREDITOS POR MODELO E TIER:
$verdictMetricsMd

AUDITORIAS POS-TAREFA:
$auditsSnippet

Responda em portugues curto (max 15 linhas) apontando:
1) Qual modelo/agente esta sendo mais eficiente e qual esta 'fezes' (lento/caro/errando/acionando fallback);
2) Onde estamos gastando tokens a toa e o que resumir;
3) Ajustes concretos de prompt, modelo ou memoria para a proxima semana.
"@

if ($NoSynthesis) {
    $synthExit = 0
    $synthesis = '_Síntese IA desativada (-NoSynthesis)._'
} else {
    $subagentScript = Join-Path $PSScriptRoot 'oc-subagent.ps1'
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $rawSynthesis = & $subagentScript -Agent auditor -Dir $auditDir -Prompt $weeklyPrompt -Quiet 2>&1
    $synthExit = $LASTEXITCODE
    $ErrorActionPreference = $prevEap

    $synthesis = (($rawSynthesis | ForEach-Object { "$_" } | Where-Object { $_ -notmatch '^\s*>\s*auditor\s' }) -join "`n").Trim()
    if ($synthExit -ne 0 -or -not $synthesis) {
        $synthesis = "_Síntese IA indisponível (exit=$synthExit): $synthesis_"
    }
}

$today = (Get-Date).ToString('yyyy-MM-dd')
$reportPath = Join-Path $auditDir "weekly-$today.md"
$reportContent = @"
# Relatório Semanal de Subagentes OpenCode ($today)

- **Janela:** últimos $Days dias
- **Chamadas registradas:** $($telItems.Count)
- **Auditorias pós-tarefa:** $($runItems.Count)

## Métricas Medidas por Agente

$metricsMd

## Vereditos por Modelo e Tier

$verdictMetricsMd

## Síntese e Melhorias Sugeridas (auditor)

$synthesis

## Auditorias Incluídas

$auditsSnippet
"@

[System.IO.File]::WriteAllText($reportPath, $reportContent, [System.Text.UTF8Encoding]::new($false))
Write-Output "Relatorio semanal gerado em: $reportPath"
Write-Output ""
Write-Output $synthesis
