# verify-deploy.ps1
# Safety net for GitHub Pages deploys (workflow: .github/workflows/pages.yml).
# Waits for the Pages run of origin/main HEAD, re-runs it if it failed, and
# confirms the live site serves the expected news date.
#
# Why: the deploy step intermittently fails right after a successful upload
# with "No artifacts named github-pages were found" (2026-12-13, 2026-12-17).
# A failed run leaves the site on the previous commit with no visible sign.
#
# Usage:  powershell -ExecutionPolicy Bypass -File .\ops\verify-deploy.ps1
# Exit:   0 = deployed and live, 1 = still not deployed (message says why)

param(
    [int]$TimeoutSec = 300,
    [int]$MaxReruns = 2
)

$ErrorActionPreference = 'Continue'
$repo = 'reverent-partners/reverent-dashboard'
$site = 'https://reverent-partners.github.io/reverent-dashboard'
$repoDir = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Definition)
Set-Location $repoDir

if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    Write-Host '[verify-deploy] gh CLI not found - cannot verify'
    exit 1
}

git fetch -q origin 2>$null
$head = (git rev-parse origin/main).Trim()
$deadline = (Get-Date).AddSeconds($TimeoutSec)
$reruns = 0
$ok = $false

while ((Get-Date) -lt $deadline) {
    $json = gh run list -R $repo -w pages.yml -b main -L 1 --json databaseId,headSha,status,conclusion 2>$null
    $run = $null
    if ($json) { $run = ($json | ConvertFrom-Json) | Select-Object -First 1 }

    if (-not $run -or $run.headSha -ne $head) {
        # A newer push may have landed meanwhile; follow it.
        git fetch -q origin 2>$null
        $head = (git rev-parse origin/main).Trim()
        Start-Sleep -Seconds 8
        continue
    }
    if ($run.status -ne 'completed') { Start-Sleep -Seconds 8; continue }
    if ($run.conclusion -eq 'success') { $ok = $true; break }

    if ($reruns -ge $MaxReruns) {
        Write-Host "[verify-deploy] run $($run.databaseId) ended '$($run.conclusion)' after $reruns re-run(s)"
        break
    }
    $reruns++
    Write-Host "[verify-deploy] run $($run.databaseId) ended '$($run.conclusion)' - re-running ($reruns/$MaxReruns)"
    gh run rerun $run.databaseId -R $repo 2>$null | Out-Null
    Start-Sleep -Seconds 15
}

if (-not $ok) {
    Write-Host "[verify-deploy] FAILED - Pages deploy for $($head.Substring(0,8)) not confirmed. Check: gh run list -R $repo"
    exit 1
}

# Live check: the newest date in the repo's news index must be served.
$expected = $null
try {
    $local = [IO.File]::ReadAllText((Join-Path $repoDir 'news\index.json')) | ConvertFrom-Json
    $expected = $local.dates | Select-Object -First 1
} catch {}

if ($expected) {
    $live = $null
    for ($i = 0; $i -lt 6; $i++) {
        try {
            $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 20 -Uri "$site/news/index.json?t=$(Get-Random)"
            $live = ($r.Content | ConvertFrom-Json).dates | Select-Object -First 1
        } catch {}
        if ($live -eq $expected) { break }
        Start-Sleep -Seconds 10
    }
    if ($live -ne $expected) {
        Write-Host "[verify-deploy] FAILED - run succeeded but live news index shows '$live', expected '$expected'"
        exit 1
    }
}

Write-Host "[verify-deploy] OK - $($head.Substring(0,8)) live (re-runs: $reruns, news: $expected)"
exit 0
