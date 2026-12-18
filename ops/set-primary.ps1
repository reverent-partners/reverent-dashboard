# =============================================================
#  Multi-day handover of the "primary" role (ops/hosts.json roles.primary)
#
#  take-today.ps1 covers a single day. For a longer stand-in period, change
#  the default owner instead and change it back afterwards. Both steps can be
#  run by hand or registered as one-time Windows tasks on a PC that stays on.
#
#    powershell -NoProfile -ExecutionPolicy Bypass -File ops\set-primary.ps1 -Owner DESKTOP-ABC123 -Note "stand-in 12/19-01/04"
#    ... -Owner self       the PC running this script (its COMPUTERNAME or REVERENT_HOST_ID)
#    ... -NoCommit         write hosts.json locally only (testing)
#
#  Any one-day "today" entry is cleared too, so the new owner takes over at once.
#  Prints one JSON line; exit 0 = done, 1 = could not push (nothing changed remotely).
# =============================================================
param([Parameter(Mandatory)][string]$Owner, [string]$Note = '', [switch]$NoCommit)
$ErrorActionPreference = 'Continue'
$repo = Split-Path $PSScriptRoot -Parent
Set-Location $repo
$env:GIT_TERMINAL_PROMPT = '0'
$env:GCM_INTERACTIVE = 'Never'
$hostsPath = Join-Path $PSScriptRoot 'hosts.json'
$utf8 = New-Object System.Text.UTF8Encoding($false)

. (Join-Path $PSScriptRoot 'role.ps1')
if ($Owner -ieq 'self') { $Owner = Get-ReverentHostId }

function Show([string]$note) {
    $j = [System.IO.File]::ReadAllText($hostsPath, $utf8) | ConvertFrom-Json
    [ordered]@{
        date         = (Get-ReverentToday)
        defaultOwner = "$($j.roles.primary)"
        thisPc       = (Get-ReverentHostId)
        thisPcOnDuty = (Test-ReverentRole 'primary')
        note         = $note
    } | ConvertTo-Json -Compress
}

if (-not $NoCommit) { & git pull -q --rebase --autostash origin main 2>&1 | Out-Null }

$j = [System.IO.File]::ReadAllText($hostsPath, $utf8) | ConvertFrom-Json
$hasToday = ($j.PSObject.Properties['today'] -ne $null)
if ("$($j.roles.primary)" -ieq $Owner -and -not $hasToday) { Show 'already the owner'; exit 0 }

# Same hand-formatted layout as take-today.ps1, minus the today block.
$j.roles.primary = $Owner
$q = { param($s) ConvertTo-Json ([string]$s) }
$out = @('{', ('  "_comment": {0},' -f (& $q $j._comment)), '  "roles": {')
$r = @($j.roles.PSObject.Properties)
for ($i = 0; $i -lt $r.Count; $i++) {
    $out += ('    "{0}": {1}{2}' -f $r[$i].Name, (& $q $r[$i].Value), $(if ($i -lt $r.Count - 1) { ',' } else { '' }))
}
$out += '  }'
$out += '}'
[System.IO.File]::WriteAllText($hostsPath, (($out -join "`r`n") + "`r`n"), $utf8)
if ($NoCommit) { Show 'written locally (not committed)'; exit 0 }

$msg = "ops: primary -> $Owner" + $(if ($Note) { " ($Note)" } else { '' })
& git add ops/hosts.json 2>&1 | Out-Null
& git commit -q -m $msg -- ops/hosts.json 2>&1 | Out-Null
for ($try = 1; $try -le 3; $try++) {
    & git push -q origin HEAD:main 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) { Show 'pushed'; exit 0 }
    Start-Sleep -Seconds 5
    & git pull -q --rebase --autostash origin main 2>&1 | Out-Null
}
Show 'PUSH FAILED - check GitHub access (git push) and retry'
exit 1
