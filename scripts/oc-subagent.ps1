[CmdletBinding()]
param(
    [ValidateSet('scout', 'worker', 'specialist', 'reviewer', 'auditor', 'art', 'd1', 'd2', 'd3', 'd3x')]
    [string]$Agent = '',

    [string]$Prompt = '',

    [ValidateSet('d1', 'd2', 'd3')]
    [string]$Tier = '',

    [string]$Dir = (Get-Location).Path,
    [string]$Session = '',
    [string]$Model = '',
    [string]$Verdict = '',
    [string]$Note = '',
    [switch]$ShowSession,
    [switch]$Quiet,
    [switch]$NoFallback
)

$ErrorActionPreference = 'Stop'

function Get-AuditDir {
    if ($env:OC_AUDIT_DIR) { return $env:OC_AUDIT_DIR }
    return (Join-Path $env:USERPROFILE '.config\opencode\audit')
}

# Verdict mode: record the outcome of delegated work. No model call.
if ($Verdict) {
    if (@('pass', 'fixed', 'redo') -notcontains $Verdict) {
        [Console]::Error.WriteLine("[oc-subagent] error: invalid -Verdict '$Verdict'. Use pass, fixed or redo.")
        exit 1
    }
    if (-not $Session) {
        [Console]::Error.WriteLine('[oc-subagent] error: -Session is required with -Verdict.')
        exit 1
    }
    if ($Note.Length -gt 200) {
        [Console]::Error.WriteLine('[oc-subagent] error: -Note must be at most 200 characters.')
        exit 1
    }
    $auditDir = Get-AuditDir
    if (-not (Test-Path $auditDir)) { New-Item -ItemType Directory -Path $auditDir -Force | Out-Null }
    $telemetryPath = Join-Path $auditDir 'telemetry.jsonl'
    $latest = $null
    $latestRowTs = $null
    $latestTs = $null
    if (Test-Path $telemetryPath) {
        foreach ($line in (Get-Content -Path $telemetryPath -Encoding UTF8)) {
            if (-not $line.Trim()) { continue }
            try { $row = $line | ConvertFrom-Json } catch { continue }
            $rowSession = if ($row.PSObject.Properties.Name -contains 'callerSession' -and $row.callerSession) { [string]$row.callerSession } else { [string]$row.session }
            $rowCliSession = if ($row.PSObject.Properties.Name -contains 'session') { [string]$row.session } else { '' }
            if ($rowSession -ne $Session -and $rowCliSession -ne $Session) { continue }
            $rawTsMatch = [regex]::Match($line, '"ts"\s*:\s*"((?:[^"\\]|\\.)*)"')
            $rawRowTs = if ($rawTsMatch.Success) { $rawTsMatch.Groups[1].Value } else { [string]$row.ts }
            $parsedTs = [datetimeoffset]::MinValue
            $okTs = [datetimeoffset]::TryParse($rawRowTs, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsedTs)
            if (-not $latest -or ($okTs -and (-not $latestTs -or $parsedTs -ge $latestTs))) {
                $latest = $row
                $latestRowTs = $rawRowTs
                if ($okTs) { $latestTs = $parsedTs }
                else { $latestTs = $null }
            }
        }
    }
    if (-not $latest) {
        [Console]::Error.WriteLine("[oc-subagent] error: Unknown session '$Session' (no telemetry rows found). Nothing written.")
        exit 1
    }
    $rowTier = if ($latest.PSObject.Properties.Name -contains 'tier' -and $latest.tier) { [string]$latest.tier } else { [string]$latest.agent }
    $entry = [ordered]@{
        ts      = (Get-Date).ToString('o')
        session = $Session
        tier    = $rowTier
        agent   = [string]$latest.agent
        model   = [string]$latest.model
        verdict = $Verdict
        note    = $Note
        rowTs   = $latestRowTs
    } | ConvertTo-Json -Compress
    [System.IO.File]::AppendAllText((Join-Path $auditDir 'verdicts.jsonl'), $entry + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    Write-Output ("verdict recorded: session={0} verdict={1}" -f $Session, $Verdict)
    exit 0
}

if (-not $Prompt) {
    [Console]::Error.WriteLine('[oc-subagent] error: -Prompt is required.')
    exit 1
}
if (-not $Tier -and -not $Agent) {
    [Console]::Error.WriteLine('[oc-subagent] error: Specify -Agent or -Tier.')
    exit 1
}
if ($Tier) { $Agent = $Tier }
$callerSession = [string]$env:OPENCODE_SESSION_ID

function Resolve-OpenCodeCli {
    $desktopCliRoot = Join-Path $env:APPDATA 'ai.opencode.desktop\cli'
    if (Test-Path $desktopCliRoot) {
        $latest = Get-ChildItem -Path $desktopCliRoot -Directory | Sort-Object {
            $v = $null
            if ([version]::TryParse(($_.Name -replace '-.*$', ''), [ref]$v)) { $v } else { [version]'0.0' }
        } -Descending | Select-Object -First 1
        if ($latest) {
            $candidate = Join-Path $latest.FullName 'opencode-cli.exe'
            if (Test-Path $candidate) { return $candidate }
        }
    }
    $npmCmd = Join-Path $env:APPDATA 'npm\opencode.cmd'
    if (Test-Path $npmCmd) { return $npmCmd }
    $cmd = Get-Command opencode -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw 'OpenCode CLI not found. Install OpenCode Desktop or OpenCode CLI.'
}

function Get-DefaultFallbackChains {
    return @{
        scout      = @('opencode-go/subq-savant-1.4-free', 'opencode-go/muse-ember-1.1-free', 'opencode-go/iceman-contributor-free', 'opencode-go/hy4-flash')
        worker     = @('opencode-go/hy4-flash', 'opencode-go/deepseek-v4.1-flash', 'opencode-go/glm-5.3-flash')
        specialist = @('opencode-go/deepseek-v4.1-flash', 'opencode-go/glm-5.3', 'opencode-go/hy4-flash')
        reviewer   = @('opencode-go/deepseek-v4.1-flash', 'opencode-go/hy4-flash', 'opencode-go/subq-savant-1.4-free')
        auditor    = @('opencode-go/subq-savant-1.4-free', 'opencode-go/muse-ember-1.1-free', 'opencode-go/hy4-flash')
    }
}

function Get-CandidateModels {
    param([string]$TargetAgent, [string]$OverrideModel, [switch]$DisableFallback)

    $configDir = Join-Path $env:USERPROFILE '.config\opencode'
    $cfgPath = Join-Path $configDir 'opencode.json'
    $chainsPath = Join-Path $configDir 'fallback-chains.json'

    $configuredModel = ''
    if (Test-Path $cfgPath) {
        try {
            $cfg = Get-Content -Path $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $configuredModel = [string]$cfg.agent.$TargetAgent.model
        } catch {}
    }

    $chains = Get-DefaultFallbackChains
    if (Test-Path $chainsPath) {
        try {
            $custom = Get-Content -Path $chainsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($custom.$TargetAgent) {
                $chains[$TargetAgent] = @($custom.$TargetAgent)
            }
        } catch {}
    }

    $list = [System.Collections.Generic.List[string]]::new()
    # -NoFallback with an explicit -Model: try only that model (no configured default, no chain).
    $seed = if ($DisableFallback -and $OverrideModel) { @($OverrideModel) } else { @($OverrideModel, $configuredModel) }
    foreach ($m in $seed) {
        if ($m -and -not $list.Contains($m)) { $list.Add($m) }
    }
    if (-not $DisableFallback -and $chains.ContainsKey($TargetAgent)) {
        foreach ($m in $chains[$TargetAgent]) {
            if ($m -and -not $list.Contains($m)) { $list.Add([string]$m) }
        }
    }
    if ($list.Count -eq 0) { $list.Add('') }
    return ,$list.ToArray()
}

$cliExe = Resolve-OpenCodeCli
$ansiPattern = "$([char]27)\[[0-9;]*[A-Za-z]"
$failPattern = 'Free usage limit reached|ProviderModelNotFoundError|ModelNotFoundError|Model not found|Provider not found|rate limit|too many requests|\b429\b|\b503\b|service unavailable|not authorized|unauthorized|AI_APICallError|quota exceeded'

function Test-AgentFailure {
    param([int]$Code, [string]$Joined)
    # Pattern match only on error-shaped output (CLI prints "Error: ..." and exits 1 on real failures): a
    # successful answer that merely mentions "rate limit"/"429" must not trigger a re-run (double side effects).
    return ($Code -ne 0) -or ($Joined -eq '') -or (($Joined.Length -lt 600) -and ($Joined -match '^\s*Error') -and ($Joined -match $failPattern))
}

# Tier mode: escalation ladder (max 3 attempts).
# attempt 1: tier agent; attempt 2: same agent + error appended; attempt 3: next tier up; else ESCALATE.
if ($Tier) {
    $ladders = @{
        d1 = @('d1', 'd1', 'd2')
        d2 = @('d2', 'd2', 'd3')
        d3 = @('d3', 'd3', 'd3x')
    }
    $ladder = $ladders[$Tier]
    $auditDir = Get-AuditDir
    if (-not (Test-Path $auditDir)) { New-Item -ItemType Directory -Path $auditDir -Force | Out-Null }
    $telemetryPath = Join-Path $auditDir 'telemetry.jsonl'

    $tierSw = [System.Diagnostics.Stopwatch]::StartNew()
    $lastError = ''
    $finalLines = @()
    $finalModel = ''
    $finalAgent = ''
    $usedAttempt = 0
    $exitCode = 1
    $done = $false

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    Push-Location $Dir
    try {
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            $attAgent = $ladder[$attempt - 1]
            $attCandidates = Get-CandidateModels -TargetAgent $attAgent -OverrideModel $Model -DisableFallback
            $attModel = $attCandidates[0]
            $attPrompt = $Prompt
            if ($attempt -gt 1 -and $lastError) {
                $safeError = (($lastError -replace '"', "'") -replace '\r?\n', ' ')
                if ($safeError.Length -gt 1200) { $safeError = $safeError.Substring(0, 1200) }
                $attPrompt = $Prompt + "`n`nPrevious attempt failed with:`n" + $safeError
            }

            $argsList = @('run', '--agent', $attAgent, '--auto')
            if (-not $ShowSession -and -not $Session) { $argsList += '--archived' }
            if ($Session) { $argsList += @('--session', $Session) }
            if ($attModel) { $argsList += @('--model', $attModel) }
            $argsList += $attPrompt

            $attSw = [System.Diagnostics.Stopwatch]::StartNew()
            $buf = [System.Collections.Generic.List[string]]::new()
            $null | & $cliExe @argsList 2>&1 | ForEach-Object {
                $rawLine = if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" }
                $buf.Add(($rawLine -replace $ansiPattern, ''))
            }
            $attSw.Stop()
            $code = if ($null -eq $LASTEXITCODE) { 1 } else { [int]$LASTEXITCODE }
            $joined = ($buf -join "`n").Trim()
            $isError = Test-AgentFailure -Code $code -Joined $joined

            $finalLines = $buf.ToArray()
            $finalModel = $attModel
            $finalAgent = $attAgent
            $usedAttempt = $attempt
            $exitCode = if ($isError) { if ($code -ne 0) { $code } else { 1 } } else { 0 }

            $entry = [ordered]@{
                ts              = (Get-Date).ToString('o')
                agent           = $attAgent
                tier            = $Tier
                attempt         = $attempt
                model           = $attModel
                fallbackUsed    = $false
                attemptedModels = [string[]]@($attModel)
                dir             = $Dir
                session         = $Session
                callerSession   = $callerSession
                elapsedSec      = [math]::Round($attSw.Elapsed.TotalSeconds, 2)
                exitCode        = $code
                promptChars     = $attPrompt.Length
                outputChars     = $joined.Length
                estTokens       = [math]::Ceiling(($attPrompt.Length + $joined.Length) / 4.0)
            } | ConvertTo-Json -Compress
            [System.IO.File]::AppendAllText($telemetryPath, $entry + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))

            if (-not $isError) { $done = $true; break }

            $lastError = if ($joined) { $joined.Substring(0, [Math]::Min(1200, $joined.Length)) } else { "exit code $code" }
            if ($attempt -lt 3) {
                $nextAgent = $ladder[$attempt]
                $nextModel = (Get-CandidateModels -TargetAgent $nextAgent -OverrideModel $Model -DisableFallback)[0]
                Write-Warning "[oc-subagent] tier=$Tier attempt $attempt ($attAgent/$attModel) failed -> attempt $($attempt + 1) ($nextAgent/$nextModel)"
            }
        }
    } finally {
        Pop-Location
        $ErrorActionPreference = $prevEap
        $tierSw.Stop()
    }

    $shown = (($finalLines | Where-Object { $_ -notmatch '^>\s+\w+\s+[^\w\s]\s+\S+\s*$' }) -join "`n").Trim()
    $maxChars = 8000
    if ($shown.Length -gt $maxChars) {
        $shown = $shown.Substring(0, $maxChars) + "`n[oc-subagent] output truncated: $($shown.Length) chars total, showing first $maxChars. Ask the subagent for a shorter answer or a file path."
    }
    Write-Output $shown
    if (-not $done) {
        Write-Output ("ESCALATE tier={0} attempts=3 lastError={1}" -f $Tier, ($lastError -replace "\s+", ' '))
    }
    if (-not $Quiet) {
        Write-Output ""
        Write-Output ("[oc-subagent] tier={0} attempt={1} agent={2} model={3} exit={4} elapsed={5:N2}s" -f $Tier, $usedAttempt, $finalAgent, $finalModel, $exitCode, $tierSw.Elapsed.TotalSeconds)
    }
    if ($Session) { Write-Output ("verdict pending for session {0}" -f $Session) }
    exit $exitCode
}

$candidates = Get-CandidateModels -TargetAgent $Agent -OverrideModel $Model -DisableFallback:$NoFallback

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$attempted = [System.Collections.Generic.List[string]]::new()
$finalLines = @()
$finalModel = $candidates[0]
$exitCode = 1

$prevEap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
Push-Location $Dir
try {
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $candidateModel = $candidates[$i]
        $attempted.Add($candidateModel)

        $argsList = @('run', '--agent', $Agent, '--auto')
        if (-not $ShowSession -and -not $Session) { $argsList += '--archived' }
        if ($Session) { $argsList += @('--session', $Session) }
        if ($candidateModel) { $argsList += @('--model', $candidateModel) }
        $argsList += $Prompt

        $buf = [System.Collections.Generic.List[string]]::new()
        # Stdin is closed (empty input) so the CLI can never block waiting for it.
        $null | & $cliExe @argsList 2>&1 | ForEach-Object {
            $rawLine = if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" }
            $buf.Add(($rawLine -replace $ansiPattern, ''))
        }
        $exitCode = $LASTEXITCODE
        $joined = ($buf -join "`n").Trim()

        $modelError = Test-AgentFailure -Code $exitCode -Joined $joined
        if (-not $modelError) {
            $finalLines = $buf.ToArray()
            $finalModel = $candidateModel
            $exitCode = 0
            break
        }

        $finalLines = $buf.ToArray()
        $finalModel = $candidateModel
        if ($exitCode -eq 0) { $exitCode = 1 }

        if ($i -lt ($candidates.Count - 1)) {
            $nextModel = $candidates[$i + 1]
            Write-Warning "[oc-subagent] fallback: '$candidateModel' failed -> trying '$nextModel'"
        }
    }
} finally {
    Pop-Location
    $ErrorActionPreference = $prevEap
    $sw.Stop()
}

$outputText = ($finalLines -join "`n")

# Token hygiene for the caller: drop the "> agent · model" banner lines and leading blanks,
# and cap what is printed (telemetry still records the full size).
$shown = ($finalLines | Where-Object { $_ -notmatch '^>\s+\w+\s+[^\w\s]\s+\S+\s*$' }) -join "`n"
$shown = $shown.Trim()
$maxChars = 8000
if ($shown.Length -gt $maxChars) {
    $shown = $shown.Substring(0, $maxChars) + "`n[oc-subagent] output truncated: $($shown.Length) chars total, showing first $maxChars. Ask the subagent for a shorter answer or a file path."
}
Write-Output $shown
$promptChars = $Prompt.Length
$outputChars = $outputText.Length
$estTokens = [math]::Ceiling(($promptChars + $outputChars) / 4.0)
$fallbackUsed = ($attempted.Count -gt 1)

if ($Agent -ne 'auditor') {
    $auditDir = Get-AuditDir
    if (-not (Test-Path $auditDir)) {
        New-Item -ItemType Directory -Path $auditDir -Force | Out-Null
    }
    $telemetryPath = Join-Path $auditDir 'telemetry.jsonl'
    $entry = [ordered]@{
        ts              = (Get-Date).ToString('o')
        agent           = $Agent
        model           = $finalModel
        fallbackUsed    = $fallbackUsed
        attemptedModels = $attempted.ToArray()
        dir             = $Dir
        session         = $Session
        callerSession   = $callerSession
        elapsedSec      = [math]::Round($sw.Elapsed.TotalSeconds, 2)
        exitCode        = $exitCode
        promptChars     = $promptChars
        outputChars     = $outputChars
        estTokens       = $estTokens
    } | ConvertTo-Json -Compress
    [System.IO.File]::AppendAllText($telemetryPath, $entry + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}

if (-not $Quiet) {
    Write-Output ""
    Write-Output ("[oc-subagent] agent={0} model={1} fallback={2} exit={3} elapsed={4:N2}s estTokens={5}" -f $Agent, $finalModel, $fallbackUsed, $exitCode, $sw.Elapsed.TotalSeconds, $estTokens)
}
if ($Session -and $Agent -ne 'auditor') { Write-Output ("verdict pending for session {0}" -f $Session) }
exit $exitCode
