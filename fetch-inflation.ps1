# =============================================================
#  US inflation fetcher (CPI + PCE, monthly)
#
#  Sources (no API key needed):
#    CPI  -> BLS Public API v1  (api.bls.gov)
#            YoY from NSA index (CUUR0000SA0 / CUUR0000SA0L1E) = BLS headline basis
#            MoM from SA index  (CUSR0000SA0 / CUSR0000SA0L1E)
#    PCE  -> BEA NIPA monthly flat file (apps.bea.gov/national/Release/TXT/NipaDataM.txt)
#            YoY from price index level (DPCERG / DPCCRG)
#            MoM as published by BEA     (DPCERGM / DPCCRGM)
#  FRED (fred.stlouisfed.org) times out from this PC, so we go to the
#  primary publishers instead.
#
#  Output: inflation.json (rewritten only when the data actually changes)
#
#  Release-aware polling: data for month M is due in month M+1. If the
#  file already holds last month for a source, that source is skipped
#  entirely. Otherwise it is checked every 25 min in the 21:00-01:59 KST
#  release window and every 2 h elsewhere (BLS v1 allows 25 queries/day per
#  IP without a key). BEA's 37 MB file is downloaded only when its
#  Last-Modified header changed.
#  Called every 5 min by sync-repo.ps1 (primary host) and by deploy-snapshot.ps1.
#
#  Usage: powershell -ExecutionPolicy Bypass -File .\fetch-inflation.ps1 [-Force] [-Quiet]
#  ASCII-only source (PS 5.1 reads .ps1 as cp949). Korean labels live in app.js.
# =============================================================
param([switch]$Force, [switch]$Quiet)
$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
Set-Location $root
function Say { param([string]$m, [string]$c = 'Gray') if (-not $Quiet) { Write-Host $m -ForegroundColor $c } }

$outPath   = Join-Path $root 'inflation.json'
$statePath = Join-Path $env:TEMP 'reverent-inflation-check.json'
$UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/120.0.0.0 Safari/537.36'
$startYear = (Get-Date).Year - 7          # 5Y chart + 12m for YoY + slack
$minMonth  = '{0}-01' -f $startYear
$enc = New-Object System.Text.UTF8Encoding($false)

# ---------- existing file + local poll state ----------
$existing = $null
if (Test-Path -LiteralPath $outPath) {
    try { $existing = [System.IO.File]::ReadAllText($outPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $existing = $null }
}
$state = [PSCustomObject]@{ cpiCheck = ''; pceCheck = ''; beaLastModified = '' }
if (Test-Path -LiteralPath $statePath) {
    try { $state = [System.IO.File]::ReadAllText($statePath) | ConvertFrom-Json } catch {}
}
foreach ($p in 'cpiCheck','pceCheck','beaLastModified') {
    if (-not ($state.PSObject.Properties.Name -contains $p)) { $state | Add-Member -NotePropertyName $p -NotePropertyValue '' }
}

$expected = (Get-Date).AddMonths(-1).ToString('yyyy-MM')   # newest month that can be out
function Get-Latest($key) {
    if (-not $existing) { return '' }
    $s = @($existing.series | Where-Object { $_.key -eq $key })
    if ($s.Count -eq 0 -or -not $s[0].latest) { return '' }
    return [string]$s[0].latest.month
}
function Is-Due($key, $lastCheck) {
    if ($Force) { return $true }
    if ((Get-Latest $key) -ge $expected) { return $false }
    if (-not $lastCheck) { return $true }
    # US releases are 08:30 ET = 21:30/22:30 KST -> poll every 25 min from 21:00 to 01:59 KST,
    # every 2 h otherwise (~18 BLS calls/day max, under the keyless 25/day cap).
    $kstHour = (Get-Date).ToUniversalTime().AddHours(9).Hour
    $gap = $(if ($kstHour -ge 21 -or $kstHour -le 1) { 25 } else { 120 })
    try { return (((Get-Date).ToUniversalTime() - [DateTime]::Parse($lastCheck).ToUniversalTime()).TotalMinutes -ge $gap) } catch { return $true }
}

$cpiDue = Is-Due 'cpi' $state.cpiCheck
$pceDue = Is-Due 'pce' $state.pceCheck
if (-not $cpiDue -and -not $pceDue) { Say "inflation: up to date (latest expected $expected) -- skip" DarkGray; exit 0 }

# ---------- helpers ----------
function Build-Rows($levels, $momGiven, $yoyLevels) {
    # $levels / $yoyLevels : hashtable month->double ; $momGiven : hashtable month->double or $null
    $months = @($levels.Keys) | Sort-Object
    $rows = @()
    foreach ($m in $months) {
        if ($m -lt $minMonth) { continue }
        $d = [datetime]::ParseExact($m + '-01', 'yyyy-MM-dd', $null)
        $pm = $d.AddMonths(-1).ToString('yyyy-MM')
        $py = $d.AddMonths(-12).ToString('yyyy-MM')
        $mom = $null; $yoy = $null
        if ($momGiven -and $momGiven.ContainsKey($m)) { $mom = $momGiven[$m] }
        elseif ($levels.ContainsKey($pm)) { $mom = [Math]::Round(($levels[$m] / $levels[$pm] - 1) * 100, 1) }
        if ($yoyLevels.ContainsKey($m) -and $yoyLevels.ContainsKey($py)) { $yoy = [Math]::Round(($yoyLevels[$m] / $yoyLevels[$py] - 1) * 100, 1) }
        $rows += [PSCustomObject]@{ m = $m; yoy = $yoy; mom = $mom }
    }
    return ,$rows
}
function Make-Series($key, $rows, $source) {
    $valid = @($rows | Where-Object { $_.yoy -ne $null -or $_.mom -ne $null })
    $latest = $null
    if ($valid.Count -gt 0) {
        $l = $valid[-1]; $p = $null
        if ($valid.Count -gt 1) { $p = $valid[-2] }
        $latest = [ordered]@{ month = $l.m; yoy = $l.yoy; mom = $l.mom
                              prevYoy = $(if ($p) { $p.yoy } else { $null }); prevMom = $(if ($p) { $p.mom } else { $null }) }
    }
    return [ordered]@{ key = $key; source = $source; latest = $latest; monthly = $rows }
}
function Keep-Old($key) {
    if (-not $existing) { return $null }
    $s = @($existing.series | Where-Object { $_.key -eq $key })
    if ($s.Count -eq 0) { return $null }
    return $s[0]
}

$series = @{}
$nowIso = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

# ---------- CPI (BLS) ----------
if ($cpiDue) {
    Say "inflation: fetching CPI from BLS..." Yellow
    $body = @{ seriesid = @('CUUR0000SA0','CUUR0000SA0L1E','CUSR0000SA0','CUSR0000SA0L1E'); startyear = "$startYear"; endyear = "$((Get-Date).Year)" } | ConvertTo-Json
    try {
        $r = Invoke-RestMethod -Uri 'https://api.bls.gov/publicAPI/v1/timeseries/data/' -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 40
        if ($r.status -ne 'REQUEST_SUCCEEDED') { throw ("BLS status " + $r.status + " " + ($r.message -join ' ')) }
        $lv = @{}
        foreach ($s in $r.Results.series) {
            $h = @{}
            foreach ($d in $s.data) {
                if ($d.period -notmatch '^M(0[1-9]|1[0-2])$') { continue }
                $v = 0.0
                if (-not [double]::TryParse([string]$d.value, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { continue }
                $h[('{0}-{1}' -f $d.year, $d.period.Substring(1))] = $v
            }
            $lv[$s.seriesID] = $h
        }
        $series['cpi']      = Make-Series 'cpi'      (Build-Rows $lv['CUSR0000SA0']    $null $lv['CUUR0000SA0'])    'BLS'
        $series['core_cpi'] = Make-Series 'core_cpi' (Build-Rows $lv['CUSR0000SA0L1E'] $null $lv['CUUR0000SA0L1E']) 'BLS'
        Say ("  CPI latest " + $series['cpi'].latest.month + " yoy " + $series['cpi'].latest.yoy + " / core " + $series['core_cpi'].latest.yoy) Green
    } catch { Say ("  CPI fetch failed: " + $_.Exception.Message) Red }
    $state.cpiCheck = $nowIso
}

# ---------- PCE (BEA) ----------
if ($pceDue) {
    Say "inflation: checking BEA NIPA monthly file..." Yellow
    $beaUrl = 'https://apps.bea.gov/national/Release/TXT/NipaDataM.txt'
    $lm = ''
    try {
        $head = Invoke-WebRequest -Uri $beaUrl -Method Head -UseBasicParsing -UserAgent $UA -TimeoutSec 30
        $lm = [string]$head.Headers['Last-Modified']
    } catch { Say ("  BEA HEAD failed: " + $_.Exception.Message) DarkYellow }
    $haveOld = [bool](Keep-Old 'pce')
    if (-not $Force -and $lm -and $lm -eq $state.beaLastModified -and $haveOld) {
        Say "  BEA file unchanged ($lm) -- skip download" DarkGray
    } else {
        $tmp = Join-Path $env:TEMP 'reverent-NipaDataM.txt'
        try {
            Invoke-WebRequest -Uri $beaUrl -OutFile $tmp -UseBasicParsing -UserAgent $UA -TimeoutSec 180
            $want = @{ 'DPCERG' = @{}; 'DPCCRG' = @{}; 'DPCERGM' = @{}; 'DPCCRGM' = @{} }
            $reader = New-Object System.IO.StreamReader($tmp)
            while ($null -ne ($line = $reader.ReadLine())) {
                $c = $line.IndexOf(',')
                if ($c -lt 5 -or $c -gt 8) { continue }
                $code = $line.Substring(0, $c)
                if (-not $want.ContainsKey($code)) { continue }
                $parts = $line.Split(',', 3)
                if ($parts[1] -notmatch '^(\d{4})M(\d{2})$') { continue }
                $mon = $Matches[1] + '-' + $Matches[2]
                $raw = $parts[2].Trim('"').Replace(',', '')
                $v = 0.0
                if ([double]::TryParse($raw, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { $want[$code][$mon] = $v }
            }
            $reader.Close()
            Remove-Item $tmp -ErrorAction SilentlyContinue
            if ($want['DPCERG'].Count -lt 24) { throw "PCE series not found in BEA file" }
            $series['pce']      = Make-Series 'pce'      (Build-Rows $want['DPCERG'] $want['DPCERGM'] $want['DPCERG']) 'BEA'
            $series['core_pce'] = Make-Series 'core_pce' (Build-Rows $want['DPCCRG'] $want['DPCCRGM'] $want['DPCCRG']) 'BEA'
            $state.beaLastModified = $lm
            Say ("  PCE latest " + $series['pce'].latest.month + " yoy " + $series['pce'].latest.yoy + " / core " + $series['core_pce'].latest.yoy) Green
        } catch { Say ("  PCE fetch failed: " + $_.Exception.Message) Red }
    }
    $state.pceCheck = $nowIso
}

[System.IO.File]::WriteAllText($statePath, ($state | ConvertTo-Json), $enc)

# ---------- merge with existing + write only on change ----------
$order = @('cpi','core_cpi','pce','core_pce')
$out = @()
foreach ($k in $order) {
    if ($series.ContainsKey($k)) { $out += $series[$k] }
    else { $old = Keep-Old $k; if ($old) { $out += $old } }
}
if ($out.Count -eq 0) { Say "inflation: nothing fetched, inflation.json untouched" Red; exit 1 }

$newSeriesJson = ($out | ConvertTo-Json -Depth 6 -Compress)
$oldSeriesJson = $(if ($existing) { ($existing.series | ConvertTo-Json -Depth 6 -Compress) } else { '' })
if ($newSeriesJson -eq $oldSeriesJson) { Say "inflation: no new data" DarkGray; exit 0 }

$result = [ordered]@{
    updated   = $nowIso
    updatedKr = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    sources   = [ordered]@{ cpi = 'BLS (CPI-U, YoY NSA / MoM SA)'; pce = 'BEA NIPA Table 2.8.7 / 2.8.4' }
    series    = $out
}
[System.IO.File]::WriteAllText($outPath, ($result | ConvertTo-Json -Depth 6), $enc)
Say "inflation: wrote inflation.json" Green
