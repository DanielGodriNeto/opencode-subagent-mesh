[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('scout', 'worker', 'specialist', 'reviewer', 'auditor')]
    [string]$Agent,

    [Parameter(Mandatory = $true)]
    [string]$Prompt,

    [string]$Dir = (Get-Location).Path,
    [string]$Session = '',
    [string]$Model = '',
    [switch]$ShowSession,
    [switch]$Quiet,
    [switch]$NoFallback
)

$ErrorActionPreference = 'Stop'

function Resolve-OpenCodeCli {
    $desktopCliRoot = Join-Path $env:APPDATA 'ai.opencode.desktop\cli'
    if (Test-Path $desktopCliRoot) {
        $latest = Get-ChildItem -Path $desktopCliRoot -Directory | Sort-Object Name -Descending | Select-Object -First 1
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
    foreach ($m in @($OverrideModel, $configuredModel)) {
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
$candidates = Get-CandidateModels -TargetAgent $Agent -OverrideModel $Model -DisableFallback:$NoFallback
$failPattern = 'Free usage limit reached|ProviderModelNotFoundError|ModelNotFoundError|Model not found|Provider not found|rate limit|too many requests|\b429\b|\b503\b|service unavailable|not authorized|unauthorized|AI_APICallError|quota exceeded'
$ansiPattern = "$([char]27)\[[0-9;]*[A-Za-z]"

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
        "" | & $cliExe @argsList 2>&1 | ForEach-Object {
            $rawLine = if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" }
            $buf.Add(($rawLine -replace $ansiPattern, ''))
        }
        $exitCode = $LASTEXITCODE
        $joined = ($buf -join "`n").Trim()

        $modelError = ($exitCode -ne 0) -or ($joined -eq '') -or ($joined -match $failPattern)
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

foreach ($l in $finalLines) {
    Write-Output $l
}

$outputText = ($finalLines -join "`n")
$promptChars = $Prompt.Length
$outputChars = $outputText.Length
$estTokens = [math]::Ceiling(($promptChars + $outputChars) / 4.0)
$fallbackUsed = ($attempted.Count -gt 1)

if ($Agent -ne 'auditor') {
    $auditDir = Join-Path $env:USERPROFILE '.config\opencode\audit'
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
exit $exitCode
