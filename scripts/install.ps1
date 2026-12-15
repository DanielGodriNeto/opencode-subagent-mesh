[CmdletBinding()]
param(
    [switch]$UpdateConfig,
    [switch]$ForceConfig
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$binDir = Join-Path $env:USERPROFILE 'bin'
$configDir = Join-Path $env:USERPROFILE '.config\opencode'

if (-not (Test-Path $binDir)) { New-Item -ItemType Directory -Path $binDir -Force | Out-Null }
if (-not (Test-Path $configDir)) { New-Item -ItemType Directory -Path $configDir -Force | Out-Null }

foreach ($scriptName in @('oc-subagent.ps1', 'oc-audit.ps1', 'oc-weekly-report.ps1', 'oc-health.ps1')) {
    Copy-Item (Join-Path $PSScriptRoot $scriptName) (Join-Path $binDir $scriptName) -Force
    Write-Output "Installed: $(Join-Path $binDir $scriptName)"
}

$chainsSrc = Join-Path $repoRoot 'config\fallback-chains.json'
$chainsDst = Join-Path $configDir 'fallback-chains.json'
if (-not (Test-Path $chainsDst) -or $ForceConfig) {
    Copy-Item $chainsSrc $chainsDst -Force
    Write-Output "Installed: $chainsDst"
} else {
    Write-Output "Kept existing: $chainsDst (use -ForceConfig to overwrite)"
}

if ($UpdateConfig -or $ForceConfig) {
    $cfgSrc = Join-Path $repoRoot 'config\opencode.template.json'
    $cfgDst = Join-Path $configDir 'opencode.json'
    if (Test-Path $cfgDst) {
        $bak = "$cfgDst.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Copy-Item $cfgDst $bak -Force
        Write-Output "Backed up existing opencode.json -> $bak"
    }
    if (-not (Test-Path $cfgDst) -or $ForceConfig) {
        Copy-Item $cfgSrc $cfgDst -Force
        Write-Output "Installed: $cfgDst"
    }
}

Write-Output ''
Write-Output 'Done. Next: run oc-health.ps1 to verify CLI, auth, and model fallback readiness.'
