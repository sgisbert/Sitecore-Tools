#Requires -Version 5.1
<#
.SYNOPSIS
    Smoke-tests a project on this server: services, Solr cores, databases, and HTTPS endpoints.

.DESCRIPTION
    Works on either server. Run it on the old server first for a baseline, then on the new one.
    Uses the project config and live discovery; if a bundle manifest is found, it also checks
    that every exported database and Solr core is present.

    Exit code 0 when everything passes, 1 otherwise.

.EXAMPLE
    .\Test-Project.ps1 -Project Contoso
#>
param(
    [Parameter(Mandatory)][string]$Project,
    [string]$BundleRoot,
    [int]$TimeoutSec = 300
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'common\SitecoreMigration.psm1') -Force -DisableNameChecking
Assert-SmAdmin

$config = Get-SmProjectConfig -Project $Project -ScriptsRoot $PSScriptRoot
$manifest = $null
$manifestPath = Join-Path (Get-SmBundlePath -BundleRoot $BundleRoot -Project $Project -ScriptsRoot $PSScriptRoot) 'manifest.json'
if (Test-Path -LiteralPath $manifestPath) { $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json }

$results = New-Object Collections.Generic.List[object]
function Add-Result([string]$Area, [string]$Check, [bool]$Pass, [string]$Detail) {
    $results.Add([pscustomobject]@{ Result = $(if ($Pass) { 'PASS' } else { 'FAIL' }); Area = $Area; Check = $Check; Detail = $Detail })
}

function Invoke-SmHttpCheck([string]$Url) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    # HttpWebRequest, not Invoke-WebRequest: in PowerShell 5.1 -MaximumRedirection 0 throws
    # "Operation is not valid due to the current state of the object" on an HTTPS redirect.
    $resp = $null
    try {
        $req = [Net.HttpWebRequest]::Create($Url)
        $req.AllowAutoRedirect = $false
        $req.Timeout = $TimeoutSec * 1000
        $req.ReadWriteTimeout = $TimeoutSec * 1000
        $resp = $req.GetResponse()
        return [pscustomobject]@{ Code = [int]$resp.StatusCode; Error = $null }
    }
    catch [Net.WebException] {
        $resp = $_.Exception.InnerException.Response
        if (-not $resp) { $resp = $_.Exception.Response }
        if ($resp) { return [pscustomobject]@{ Code = [int]$resp.StatusCode; Error = $null } }
        return [pscustomobject]@{ Code = 0; Error = $_.Exception.Message }
    }
    catch { return [pscustomobject]@{ Code = 0; Error = $_.Exception.Message } }
    finally { if ($resp) { $resp.Close() } }
}

Write-SmLog "Testing $Project on $env:COMPUTERNAME" 'STEP'

# IIS sites, services
$sites = @()
foreach ($s in $config.Sites) {
    try {
        $site = Get-SmIisSite -Name $s.Name
        $sites += [pscustomobject]@{ Name = $s.Name; Role = $s.Role; Site = $site }
        Add-Result 'IIS' $s.Name $true $site.Path
        $poolState = Get-SmIisAppPoolState -Name $site.AppPool
        Add-Result 'IIS' "App pool $($site.AppPool)" ($poolState -eq 'Started') $poolState
    }
    catch { Add-Result 'IIS' $s.Name $false $_.Exception.Message }
}
foreach ($svc in @(Get-SmServicesUnder -Roots @($sites | ForEach-Object { $_.Site.Path }))) {
    $state = (Get-Service -Name $svc.Name).Status
    Add-Result 'Service' $svc.Name ($state -eq 'Running') ([string]$state)
}
if ($manifest) {
    foreach ($svc in $manifest.Services) {
        if (-not (Get-Service -Name $svc.Name -ErrorAction SilentlyContinue)) { Add-Result 'Service' $svc.Name $false 'Missing' }
    }
}

# Solr
if ($config.Solr) {
    $state = (Get-Service -Name $config.Solr.ServiceName -ErrorAction SilentlyContinue).Status
    Add-Result 'Solr' "Service $($config.Solr.ServiceName)" ($state -eq 'Running') ([string]$state)
    $expected = @(Get-SmSolrCores -Root $config.Solr.Root -Patterns $config.Solr.CorePatterns | ForEach-Object { $_.Name })
    if ($manifest -and $manifest.Solr) { $expected = @($manifest.Solr.Cores) }
    try {
        $live = Get-SmSolrLiveCores -Port $config.Solr.Port
        $missing = @($expected | Where-Object { $live -notcontains $_ })
        Add-Result 'Solr' "Cores loaded ($($expected.Count) expected)" ($missing.Count -eq 0) $(if ($missing.Count) { 'Missing: ' + ($missing -join ', ') } else { 'All loaded' })
    }
    catch { Add-Result 'Solr' 'Admin API' $false $_.Exception.Message }
}

# SQL
try {
    $dbs = @(Get-SmSqlDatabases -Instance $config.Sql.Instance -Patterns $config.Sql.DatabasePatterns)
    $expectedDbs = @($dbs | ForEach-Object { $_.Name })
    if ($manifest) { $expectedDbs = @($manifest.Sql.Databases) }
    foreach ($name in $expectedDbs) {
        $db = $dbs | Where-Object { $_.Name -eq $name }
        Add-Result 'SQL' $name ([bool]$db -and $db.State -eq 'ONLINE') $(if ($db) { $db.State } else { 'Missing' })
    }
    $orphans = @(Get-SmSqlOrphanUsers -Instance $config.Sql.Instance -Databases $expectedDbs)
    Add-Result 'SQL' 'Orphaned users' ($orphans.Count -eq 0) $(if ($orphans.Count) { ($orphans | ForEach-Object { "$($_.Database)\$($_.User)" }) -join ', ' } else { 'None' })
}
catch { Add-Result 'SQL' 'Connection' $false $_.Exception.Message }

# HTTP endpoints (xConnect and Identity Server first, CM last because its first request warms up)
$order = @{ XConnect = 0; IdentityServer = 1; CM = 2; Other = 3 }
foreach ($s in ($sites | Sort-Object { $order[$_.Role] })) {
    $hosts = @($s.Site.Bindings | Where-Object { $_.Protocol -eq 'https' -and $_.Host } | ForEach-Object { $_.Host.ToLower() } | Sort-Object -Unique)
    $urls = @()
    switch ($s.Role) {
        'XConnect' { $urls = @($hosts | ForEach-Object { "https://$_/healthz/live" }) }
        'IdentityServer' { $urls = @($hosts | ForEach-Object { "https://$_/.well-known/openid-configuration" }) }
        'CM' { $urls = @("https://$($s.Name)/sitecore/login") + @($hosts | ForEach-Object { "https://$_/" }) }
        default { $urls = @($hosts | ForEach-Object { "https://$_/" }) }
    }
    foreach ($u in $urls) {
        Write-SmLog "GET $u"
        $r = Invoke-SmHttpCheck $u
        $ok = $r.Code -ge 200 -and $r.Code -lt 400
        Add-Result 'HTTP' $u $ok $(if ($r.Error) { $r.Error } else { [string]$r.Code })
    }
}

Write-Host ''
Write-Host ($results | Format-Table -AutoSize -Wrap | Out-String -Width 220)
$failed = @($results | Where-Object { $_.Result -eq 'FAIL' }).Count
if ($failed -gt 0) {
    Write-SmLog "$failed check(s) failed." 'ERROR'
    Write-SmLog 'If CM shows "Could not create controller", delete MVC-ControllerTypeCache.xml under Temporary ASP.NET Files and recycle the app pool.' 'INFO'
    exit 1
}
Write-SmLog 'All checks passed.' 'OK'
exit 0
