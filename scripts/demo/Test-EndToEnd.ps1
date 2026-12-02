<#
.SYNOPSIS
  End-to-end checks through the gateway, with three failure scenarios that stop and restart containers.
.DESCRIPTION
  A  report -> gRPC analysis -> incident -> SOAP work order, then a duplicate report
  B  correlation-service down: the report is saved as UNCHECKED, then analysed after the restart
  C  legacy SOAP system down: the work order stays pending, then an operator retry succeeds
  Needs the stack started with docker-compose.debug.yml (case-service on :8083) and $env:JWT_SECRET set.
  -ComposeDir is the folder that holds docker-compose.yml and .env.
.EXAMPLE
  .\scripts\demo\Test-EndToEnd.ps1 -ComposeDir ..\civicshield
#>
param(
    [string]$GatewayUrl = 'http://localhost:8084',
    [string]$CaseDirectUrl = 'http://localhost:8083',
    [string]$ComposeDir = '.',
    [switch]$SkipFailureScenarios
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')

$api = "$GatewayUrl/api/v1"
$operatorToken = New-DemoToken 'demo-operator' 'OPERATOR' 10
$serviceToken = New-DemoToken 'report-service' 'SERVICE' 4

function Get-Json([string]$Url, [string]$Token) {
    $raw = & curl.exe -s --max-time 15 -H 'Accept: application/json' -H "Authorization: Bearer $Token" $Url
    try { ($raw -join "`n") | ConvertFrom-Json } catch { $null }
}

# Sends a request without printing PASS or FAIL. Returns the status code and the parsed body.
function Send-Quiet([string]$Method, [string]$Url, [string]$Token) {
    $out = [IO.Path]::GetTempFileName()
    try {
        $code = [int](& curl.exe -s -o $out -w '%{http_code}' --max-time 15 -X $Method -H 'Accept: application/json' -H "Authorization: Bearer $Token" $Url)
        $raw = [IO.File]::ReadAllText($out)
        $json = $null
        if ($raw) { try { $json = $raw | ConvertFrom-Json } catch { $json = $null } }
        [pscustomobject]@{ Code = $code; Json = $json }
    } finally { Remove-Item $out -ErrorAction SilentlyContinue }
}

function Wait-Until([scriptblock]$Condition, [int]$TimeoutSeconds, [int]$EverySeconds = 5) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $result = & $Condition
        if ($result) { return $result }
        Start-Sleep -Seconds $EverySeconds
    }
    return $null
}

function Find-Incident([string]$ReportId) {
    $list = Get-Json "$api/incidents?size=100" $operatorToken
    if (-not $list) { return $null }
    $list | Where-Object { $_.reportId -eq $ReportId } | Select-Object -First 1
}

function Invoke-Compose([string[]]$ComposeArgs) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & docker compose --project-directory $ComposeDir -f (Join-Path $ComposeDir 'docker-compose.yml') @ComposeArgs 2>&1 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
    } finally { $ErrorActionPreference = $previous }
}

function New-Citizen {
    $email = "e2e-$([Guid]::NewGuid().ToString('N').Substring(0, 8))@example.test"
    $password = [Guid]::NewGuid().ToString('N') + 'aA1!'
    Invoke-Api 'register citizen' 'POST' "$api/auth/register" -Body @{ email = $email; password = $password; firstName = 'E2E'; lastName = 'Citizen' } -Expect 201 | Out-Null
    $login = Invoke-Api 'login citizen' 'POST' "$api/auth/login" -Body @{ email = $email; password = $password } -Expect 200
    if ($login.Json) { $login.Json.accessToken } else { $null }
}

# A random spot for every run, so reports of an earlier run are never near these ones.
$random = New-Object System.Random
function New-Spot {
    [pscustomobject]@{
        Lat = [math]::Round(36.0 + $random.NextDouble() * 1.5, 5)
        Lon = [math]::Round(9.5 + $random.NextDouble() * 1.5, 5)
    }
}
$spotA = New-Spot
$spotB = New-Spot
$spotC = New-Spot

function Test-HasFlag($report, [string]$Flag) { [bool]($report -and $report.flags -and ($report.flags -contains $Flag)) }

$citizen = New-Citizen

Write-Host ''
Write-Host '== A. Happy path: report -> analysis -> incident -> work order (SOAP)'
$body = @{ category = 'POTHOLE'; description = 'Deep pothole near the school entrance, cars swerve to avoid it'; latitude = $spotA.Lat; longitude = $spotA.Lon }
$r1 = Invoke-Api 'submit report' 'POST' "$api/reports" -Token $citizen -Body $body -Expect 201
$reportId = $null
if ($r1.Json) { $reportId = $r1.Json.id }
$incident = Wait-Until { Find-Incident $reportId } 90
Write-Result 'incident created from the report' ([bool]$incident) ''
if ($incident) {
    Write-Host ("    incident {0} status={1} workOrderState={2} workOrderId={3} risk={4}" -f $incident.id, $incident.status, $incident.workOrderState, $incident.workOrderId, $incident.abuseRiskLevel)
    Write-Result 'work order accepted by the legacy system' ($incident.workOrderState -eq 'CREATED') "(state $($incident.workOrderState))"
}
Invoke-Api 'citizen reads own report' 'GET' "$api/reports/$reportId" -Token $citizen -Expect 200 | Out-Null

$body2 = @{ category = 'POTHOLE'; description = 'Deep pothole near the school entrance, cars swerve to avoid it'; latitude = [math]::Round($spotA.Lat + 0.00018, 5); longitude = [math]::Round($spotA.Lon + 0.00013, 5) }
$r2 = Invoke-Api 'submit a near-identical report' 'POST' "$api/reports" -Token $citizen -Body $body2 -Expect 201
$dup = Wait-Until { $g = Get-Json "$api/reports/$($r2.Json.id)" $citizen; if ($g -and (($g.flags -contains 'DUPLICATE') -or $g.duplicateOfReportId)) { $g } } 60
Write-Result 'duplicate detected by correlation-service (gRPC)' ([bool]$dup) ''
if ($dup) { Write-Host ("    flags={0} duplicateOf={1}" -f ($dup.flags -join ','), $dup.duplicateOfReportId) }

if ($SkipFailureScenarios) { Write-Summary; return }

Write-Host ''
Write-Host '== B. correlation-service down: report saved as UNCHECKED, analysed after the restart'
Invoke-Compose @('stop', 'correlation-service')
$body3 = @{ category = 'WATER_LEAK'; description = 'Water leaking from a broken pipe on the pavement'; latitude = $spotB.Lat; longitude = $spotB.Lon }
$r3 = Invoke-Api 'submit report while correlation is down' 'POST' "$api/reports" -Token $citizen -Body $body3 -Expect 201
$saved = if ($r3.Json) { Get-Json "$api/reports/$($r3.Json.id)" $citizen } else { $null }
Write-Result 'report saved and marked UNCHECKED' (Test-HasFlag $saved 'UNCHECKED') ("(flags: $($saved.flags -join ','))")
Invoke-Compose @('start', 'correlation-service')
Write-Host '    waiting for the retry job (runs every 30 s) ...'
$done = Wait-Until { $g = Get-Json "$api/reports/$($r3.Json.id)" $citizen; if ($g -and -not (Test-HasFlag $g 'UNCHECKED')) { $g } } 180 10
Write-Result 'report analysed after correlation came back' ([bool]$done) ''
$late = Wait-Until { Find-Incident $r3.Json.id } 90
Write-Result 'incident created after the retry' ([bool]$late) ''

Write-Host ''
Write-Host '== C. legacy SOAP system down: work order stays pending, operator retry succeeds'
Invoke-Compose @('stop', 'municipal-legacy-sim')
$caseBody = @{ reportId = [Guid]::NewGuid().ToString(); category = 'BROKEN_LIGHT'; description = 'Street light out on the main road'; latitude = $spotC.Lat; longitude = $spotC.Lon; abuseRiskLevel = 'LOW' }
$c1 = Invoke-Api 'create incident while the SOAP system is down' 'POST' "$CaseDirectUrl/api/v1/internal/incidents" -Token $serviceToken -Body $caseBody -Expect 201
if ($c1.Json) {
    Write-Result 'work order left pending, incident kept' ($c1.Json.workOrderState -eq 'PENDING_WORK_ORDER') "(state $($c1.Json.workOrderState))"
    Invoke-Compose @('start', 'municipal-legacy-sim')
    Write-Host '    waiting for the simulator to answer ...'
    $retried = Wait-Until { $x = Send-Quiet 'POST' "$api/incidents/$($c1.Json.id)/work-order" $operatorToken; if ($x.Code -eq 200 -and $x.Json.workOrderState -eq 'CREATED') { $x } } 120 10
    Write-Result 'operator retry creates the work order' ([bool]$retried) ''
}

Write-Summary
