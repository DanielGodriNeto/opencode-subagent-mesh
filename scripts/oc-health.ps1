[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'
$issues = [System.Collections.Generic.List[string]]::new()

Write-Output '=== OpenCode Subagent Mesh Health Check ==='

$desktopCliRoot = Join-Path $env:APPDATA 'ai.opencode.desktop\cli'
$cliExe = $null
if (Test-Path $desktopCliRoot) {
    $latest = Get-ChildItem -Path $desktopCliRoot -Directory | Sort-Object {
        $v = $null
        if ([version]::TryParse(($_.Name -replace '-.*$', ''), [ref]$v)) { $v } else { [version]'0.0' }
    } -Descending | Select-Object -First 1
    if ($latest) {
        $candidate = Join-Path $latest.FullName 'opencode-cli.exe'
        if (Test-Path $candidate) { $cliExe = $candidate }
    }
}
if (-not $cliExe) {
    $cmd = Get-Command opencode -ErrorAction SilentlyContinue
    if ($cmd) { $cliExe = $cmd.Source }
}

if (-not $cliExe) {
    $issues.Add('OpenCode CLI not found.')
    Write-Output '[FAIL] CLI: not found'
    exit 1
}

$ver = (& $cliExe --version 2>&1) -join ' '
Write-Output "[OK] CLI: $cliExe ($ver)"

$authOut = (& $cliExe auth list 2>&1) -join "`n"
if ($authOut -match 'stored|environment') {
    Write-Output '[OK] Auth: credentials present'
} else {
    $issues.Add('No stored OpenCode auth credentials found. Run: opencode auth login')
    Write-Output '[WARN] Auth: no stored credentials found'
}

$availableModels = (& $cliExe models 2>&1) | ForEach-Object { "$_".Trim() } | Where-Object { $_ -ne '' }
$configDir = Join-Path $env:USERPROFILE '.config\opencode'
$cfgPath = Join-Path $configDir 'opencode.json'
$chainsPath = Join-Path $configDir 'fallback-chains.json'

if (Test-Path $cfgPath) {
    $cfg = Get-Content -Path $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $chains = $null
    if (Test-Path $chainsPath) {
        $chains = Get-Content -Path $chainsPath -Raw -Encoding UTF8 | ConvertFrom-Json
    }

    foreach ($agentName in @('scout', 'worker', 'specialist', 'reviewer', 'auditor')) {
        $primary = [string]$cfg.agent.$agentName.model
        $primaryOk = $availableModels -contains $primary
        $fallbacks = if ($chains -and $chains.$agentName) { @($chains.$agentName) } else { @() }
        $workingFallbacks = @($fallbacks | Where-Object { $availableModels -contains $_ })

        if ($primaryOk) {
            Write-Output "[OK] $agentName primary=$primary (fallbacks_available=$($workingFallbacks.Count))"
        } elseif ($workingFallbacks.Count -gt 0) {
            Write-Output "[WARN] $agentName primary=$primary missing from catalog, fallback ready: $($workingFallbacks[0])"
        } else {
            $issues.Add("Agent '$agentName' has neither primary '$primary' nor any available fallback model.")
            Write-Output "[FAIL] $agentName primary=$primary and no available fallback"
        }
    }
} else {
    $issues.Add("Missing config file: $cfgPath")
    Write-Output "[FAIL] Config missing: $cfgPath"
}

$auditDir = Join-Path $configDir 'audit'
$telPath = Join-Path $auditDir 'telemetry.jsonl'
$runsPath = Join-Path $auditDir 'runs.jsonl'
$telCount = if (Test-Path $telPath) { (Get-Content $telPath | Where-Object { $_.Trim() -ne '' }).Count } else { 0 }
$runsCount = if (Test-Path $runsPath) { (Get-Content $runsPath | Where-Object { $_.Trim() -ne '' }).Count } else { 0 }
Write-Output "[INFO] Audit logs: telemetry=$telCount calls, audits=$runsCount runs"

if ($issues.Count -gt 0) {
    Write-Output ''
    Write-Output 'Issues detected:'
    foreach ($i in $issues) { Write-Output "- $i" }
    exit 1
}

Write-Output ''
Write-Output '[OK] Mesh is healthy.'
exit 0
