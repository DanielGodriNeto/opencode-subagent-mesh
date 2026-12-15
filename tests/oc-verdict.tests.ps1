$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$subagent = Join-Path $repo 'scripts\oc-subagent.ps1'
$weekly = Join-Path $repo 'scripts\oc-weekly-report.ps1'
$shell = (Get-Process -Id $PID).Path

$audit = Join-Path ([System.IO.Path]::GetTempPath()) ('oc-verdict-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $audit -Force | Out-Null
$prevAudit = $env:OC_AUDIT_DIR
$env:OC_AUDIT_DIR = $audit
$failures = [System.Collections.Generic.List[string]]::new()
$passed = 0
$telemetry = Join-Path $audit 'telemetry.jsonl'
$verdicts = Join-Path $audit 'verdicts.jsonl'

function Check {
    param([string]$Name, [bool]$Condition)
    if ($Condition) { $script:passed++ } else { $script:failures.Add($Name) }
}

function Invoke-Script {
    param([string]$Path, [string[]]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $Path @Arguments 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return @{ Code = $code; Output = ($out -join "`n") }
}

function Add-JsonLine {
    param([string]$Path, [object]$Object)
    [System.IO.File]::AppendAllText($Path, ($Object | ConvertTo-Json -Compress) + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}

function Read-JsonLines {
    param([string]$Path)
    $list = @()
    if (Test-Path $Path) {
        foreach ($line in (Get-Content -Path $Path -Encoding UTF8)) {
            if ($line.Trim()) { $list += ($line | ConvertFrom-Json) }
        }
    }
    return $list
}

try {
    # pass
    $tsA = (Get-Date).AddMinutes(-5).ToString('o')
    Add-JsonLine $telemetry ([ordered]@{ ts = $tsA; agent = 'd1'; tier = 'd1'; model = 'mx'; session = 'ses_a'; callerSession = 'ses_a'; exitCode = 0; elapsedSec = 1; estTokens = 10 })
    $r = Invoke-Script $subagent @('-Verdict', 'pass', '-Session', 'ses_a', '-Note', 'accepted ok')
    Check 'pass exit 0' ($r.Code -eq 0)
    $v = @(Read-JsonLines $verdicts)
    Check 'pass wrote one line' ($v.Count -eq 1)
    if ($v.Count -ge 1) {
        Check 'pass verdict value' ($v[0].verdict -eq 'pass')
        Check 'pass session value' ($v[0].session -eq 'ses_a')
        Check 'pass tier value' ($v[0].tier -eq 'd1')
        Check 'pass agent value' ($v[0].agent -eq 'd1')
        Check 'pass model value' ($v[0].model -eq 'mx')
        Check 'pass note value' ($v[0].note -eq 'accepted ok')
        Check 'pass has timestamp' ([bool]$v[0].ts)
    }

    # invalid verdict
    $before = @(Read-JsonLines $verdicts).Count
    $r = Invoke-Script $subagent @('-Verdict', 'maybe', '-Session', 'ses_a')
    Check 'invalid verdict exit 1' ($r.Code -eq 1)
    Check 'invalid verdict writes nothing' (@(Read-JsonLines $verdicts).Count -eq $before)
    Check 'invalid verdict error clear' ($r.Output -match 'Verdict')

    # unknown session
    $r = Invoke-Script $subagent @('-Verdict', 'pass', '-Session', 'ses_missing')
    Check 'unknown session exit 1' ($r.Code -eq 1)
    Check 'unknown session writes nothing' (@(Read-JsonLines $verdicts).Count -eq $before)
    Check 'unknown session error clear' ($r.Output -match 'Unknown session')

    # session required
    $r = Invoke-Script $subagent @('-Verdict', 'pass')
    Check 'missing session exit 1' ($r.Code -eq 1)
    Check 'missing session writes nothing' (@(Read-JsonLines $verdicts).Count -eq $before)

    # last wins: second verdict for same session/row replaces first, file append-only
    Add-JsonLine $telemetry ([ordered]@{ ts = (Get-Date).AddMinutes(-4).ToString('o'); agent = 'd1'; tier = 'd1'; model = 'mx'; session = 'ses_dup'; exitCode = 0; elapsedSec = 1; estTokens = 10 })
    $r = Invoke-Script $subagent @('-Verdict', 'pass', '-Session', 'ses_dup')
    Check 'dup first exit 0' ($r.Code -eq 0)
    $r = Invoke-Script $subagent @('-Verdict', 'redo', '-Session', 'ses_dup')
    Check 'dup second exit 0' ($r.Code -eq 0)
    $dupLines = @(Read-JsonLines $verdicts | Where-Object { $_.session -eq 'ses_dup' })
    Check 'dup append-only two lines' ($dupLines.Count -eq 2)

    # report math
    $base = (Get-Date).AddMinutes(-3)
    function Add-MathRun {
        param([string]$Session, [string]$Model, [string]$Tier, [int]$Offset)
        Add-JsonLine $telemetry ([ordered]@{
            ts = $base.AddSeconds($Offset).ToString('o'); agent = $Tier; tier = $Tier; model = $Model
            session = $Session; callerSession = $Session; exitCode = 0; elapsedSec = 1; estTokens = 10
        })
    }
    for ($i = 1; $i -le 12; $i++) { Add-MathRun -Session "math$i" -Model 'm1' -Tier 'd2' -Offset $i }
    for ($i = 1; $i -le 3; $i++) { Add-MathRun -Session "small$i" -Model 'm2' -Tier 'd3' -Offset (20 + $i) }

    # math1: earlier redo replaced by pass (last wins); math11/math12 left without verdict
    $r = Invoke-Script $subagent @('-Verdict', 'redo', '-Session', 'math1')
    Check 'math1 redo exit 0' ($r.Code -eq 0)
    foreach ($s in @('math1', 'math2', 'math3', 'math4', 'math5', 'math6')) {
        $r = Invoke-Script $subagent @('-Verdict', 'pass', '-Session', $s)
        if ($r.Code -ne 0) { Check "verdict pass $s" $false }
    }
    foreach ($s in @('math7', 'math8')) {
        $r = Invoke-Script $subagent @('-Verdict', 'fixed', '-Session', $s)
        if ($r.Code -ne 0) { Check "verdict fixed $s" $false }
    }
    foreach ($s in @('math9', 'math10')) {
        $r = Invoke-Script $subagent @('-Verdict', 'redo', '-Session', $s)
        if ($r.Code -ne 0) { Check "verdict redo $s" $false }
    }
    $r = Invoke-Script $subagent @('-Verdict', 'pass', '-Session', 'small1')
    Check 'small1 pass exit 0' ($r.Code -eq 0)

    # existing ses_a and ses_dup verdicts are from earlier timestamps; still in window
    $r = Invoke-Script $weekly @('-Days', '7', '-NoSynthesis')
    Check 'weekly exit 0' ($r.Code -eq 0)
    $reportPath = Join-Path $audit ("weekly-" + (Get-Date).ToString('yyyy-MM-dd') + ".md")
    Check 'weekly report written' (Test-Path $reportPath)
    $md = if (Test-Path $reportPath) { Get-Content -Path $reportPath -Raw -Encoding UTF8 } else { '' }
    $m1Row = ($md -split "`r?`n" | Where-Object { $_ -match '\| `m1` \| d2 \|' } | Select-Object -First 1)
    $m2Row = ($md -split "`r?`n" | Where-Object { $_ -match '\| `m2` \| d3 \|' } | Select-Object -First 1)
    Check 'm1 row exists' ([bool]$m1Row)
    if ($m1Row) {
        Check 'm1 runs 12' ($m1Row -match '\| 12 \|')
        Check 'm1 verdicts 10 (last wins)' ($m1Row -match '\| 10 \|')
        Check 'm1 pass rate 60%' ($m1Row -match '60%')
        Check 'm1 fixed 2' ($m1Row -match '\| 2 \| 2 \| 2 \|$')
    }
    Check 'm2 row exists' ([bool]$m2Row)
    if ($m2Row) {
        Check 'm2 small sample' ($m2Row -match 'sample too small')
        Check 'm2 runs 3' ($m2Row -match '\| 3 \|')
    }

    # normal mode without prompt fails fast, never interacts
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-Script $subagent @('-Agent', 'worker')
    $sw.Stop()
    Check 'no prompt exit 1' ($r.Code -eq 1)
    Check 'no prompt error clear' ($r.Output -match 'Prompt')
    Check 'no prompt fails fast' ($sw.Elapsed.TotalSeconds -lt 10)
} finally {
    $env:OC_AUDIT_DIR = $prevAudit
    if (Test-Path $audit) { Remove-Item -Path $audit -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Output ("PASSED={0} FAILED={1}" -f $passed, $failures.Count)
foreach ($f in $failures) { Write-Output ("FAIL: " + $f) }
if ($failures.Count -gt 0) { exit 1 }
exit 0
