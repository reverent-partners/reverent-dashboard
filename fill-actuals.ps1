# =============================================================
#  Fill export WEIGHT / UNIT PRICE of provisional months with the
#  confirmed (final) Customs figures.
#
#  Why: the 1st-of-month provisional release carries the export AMOUNT
#  only, so provisional rows in trade.json have weight/unitPrice = null.
#  The item-level Customs OpenAPI (data.go.kr #15101609, same confirmed
#  data TRASS publishes) gets month M on the 15th of M+1. So on the 1st
#  of each month the month-before-last (M-2) is available as final.
#
#  What it does (default target = current month minus 2):
#    - for every series (ssd/nand/dram/mcp), every row with prov=true,
#      month <= target, and weight or unitPrice missing:
#        weight    <- final export weight (kg)
#        unitPrice <- final unit price (final USD / final kg)
#        wuFinal   <- true
#    - the AMOUNT (value / expDlrRaw) and prov flag are NOT touched
#      (standing rule: provisional amounts are kept as the board basis).
#    - prints provisional-vs-final amount divergence for reference.
#
#  ASCII-only on purpose (PS 5.1 reads BOM-less .ps1 as ANSI).
#
#  Usage:
#    .\fill-actuals.ps1                    # target = month-2, fill blanks
#    .\fill-actuals.ps1 -Month 2026-10     # explicit target month
#    .\fill-actuals.ps1 -DryRun            # preview only
#    .\fill-actuals.ps1 -Month 2026-10 -Overwrite   # also replace existing
#                                          # weight/unitPrice of that month
# =============================================================
param(
    [ValidatePattern('^(\d{4}-\d{2})?$')]
    [string]$Month = '',
    [switch]$DryRun,
    [switch]$Overwrite
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
Set-Location $root
$utf8 = New-Object System.Text.UTF8Encoding($false)

if (-not $Month) { $Month = (Get-Date).AddMonths(-2).ToString('yyyy-MM') }

$cfg = [IO.File]::ReadAllText((Join-Path $root 'config.json')) | ConvertFrom-Json
$apiKey = $cfg.DATA_GO_KR_API_KEY
if (-not $apiKey -or $apiKey -like '*PASTE*') { Write-Host 'ERROR: DATA_GO_KR_API_KEY not set in config.json' -ForegroundColor Red; exit 1 }

$HS = [ordered]@{ ssd = '8523511000'; nand = '8542321030'; dram = '8542321010'; mcp = '8542323000' }
$baseUrl = 'https://apis.data.go.kr/1220000/Itemtrade/getItemtradeList'

$outPath = Join-Path $root 'trade.json'
$j = [IO.File]::ReadAllText($outPath, $utf8) | ConvertFrom-Json

function Get-FinalRows {
    param([string]$Hs, [string]$From, [string]$To)   # yyyy-MM, same calendar year
    $url = "${baseUrl}?serviceKey=${apiKey}&strtYymm=$($From.Replace('-',''))&endYymm=$($To.Replace('-',''))&hsSgn=${Hs}&numOfRows=100"
    $map = @{}
    $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 40
    [xml]$xml = $resp.Content
    if ($xml.response.header.resultCode -ne '00') { throw ("API " + $xml.response.header.resultMsg) }
    foreach ($it in $xml.response.body.items.item) {
        if ($it.year -match '^(\d{4})\.(\d{2})$') {
            $d = [double]$it.expDlr; $w = [double]$it.expWgt
            if ($d -gt 0 -and $w -gt 0) {
                $map[($matches[1] + '-' + $matches[2])] = [PSCustomObject]@{ dlr = $d; wgt = $w; unit = [Math]::Round($d / $w, 2) }
            }
        }
    }
    return $map
}

Write-Host ''
Write-Host '========================================================' -ForegroundColor Cyan
Write-Host (' Fill final weight/unit price  (target <= ' + $Month + ')' + $(if ($DryRun) { '   [DRY RUN]' } else { '' })) -ForegroundColor Cyan
Write-Host '========================================================' -ForegroundColor Cyan

$filled = 0; $missing = @(); $failed = 0
foreach ($key in $HS.Keys) {
    if ($j.PSObject.Properties.Name -notcontains $key) { continue }
    $rows = @($j.$key)
    $todo = @($rows | Where-Object {
        $_.prov -eq $true -and $_.month -le $Month -and (
            $null -eq $_.weight -or $null -eq $_.unitPrice -or ($Overwrite -and $_.month -eq $Month)
        )
    })
    if ($todo.Count -eq 0) { Write-Host ('  [--]   ' + $key.ToUpper().PadRight(5) + ' nothing to fill') -ForegroundColor DarkGray; continue }

    # one API call per calendar year touched
    $final = @{}
    foreach ($yr in @($todo | ForEach-Object { $_.month.Substring(0, 4) } | Sort-Object -Unique)) {
        try {
            $m = Get-FinalRows -Hs $HS[$key] -From ($yr + '-01') -To ($yr + '-12')
            foreach ($k in $m.Keys) { $final[$k] = $m[$k] }
        } catch {
            Write-Host ('  [ERR]  ' + $key.ToUpper() + ' ' + $yr + ' : ' + $_.Exception.Message) -ForegroundColor Red
            $failed++
        }
        Start-Sleep -Milliseconds 150
    }

    foreach ($r in $todo) {
        if (-not $final.ContainsKey($r.month)) { $missing += ($key.ToUpper() + ' ' + $r.month); continue }
        $f = $final[$r.month]
        $diff = if ($r.expDlrRaw) { (($f.dlr - [double]$r.expDlrRaw) / [double]$r.expDlrRaw) * 100 } else { $null }
        $dTxt = if ($null -eq $diff) { '-' } else { '{0:N2}%' -f $diff }
        Write-Host ('  [OK]   {0,-5} {1}  weight {2,10:N0} kg   unit {3,10:N0} $/kg   (amount prov {4:N0} vs final {5:N0} $mn, gap {6})' -f `
            $key.ToUpper(), $r.month, $f.wgt, $f.unit, $r.value, ($f.dlr / 1e6), $dTxt) -ForegroundColor Green
        $r.weight = $f.wgt
        $r.unitPrice = $f.unit
        $r | Add-Member -NotePropertyName wuFinal -NotePropertyValue $true -Force
        $filled++
    }
}

Write-Host ''
if ($missing.Count -gt 0) { Write-Host (' Not yet in API (left blank): ' + ($missing -join ', ')) -ForegroundColor Yellow }
if ($filled -eq 0) {
    Write-Host ' Nothing filled. trade.json untouched.' -ForegroundColor Yellow
    Write-Host '========================================================' -ForegroundColor Cyan
    if ($failed -gt 0) { exit 1 } else { exit 0 }
}
if ($DryRun) {
    Write-Host (' DRY RUN - not saved (' + $filled + ' rows would be filled)') -ForegroundColor Yellow
    Write-Host '========================================================' -ForegroundColor Cyan
    exit 0
}

$j.updated   = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$j.updatedKr = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
[IO.File]::WriteAllText($outPath, ($j | ConvertTo-Json -Depth 6), $utf8)
Write-Host (' Saved -> trade.json  (' + $filled + ' rows filled; amounts and prov flags unchanged)') -ForegroundColor Green
Write-Host '========================================================' -ForegroundColor Cyan
if ($failed -gt 0) { exit 1 }
