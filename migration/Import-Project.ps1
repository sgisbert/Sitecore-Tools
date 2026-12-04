#Requires -Version 5.1
<#
.SYNOPSIS
    Imports a project bundle (made by Export-Project.ps1) onto this (new) server.

.DESCRIPTION
    Runs in this order: certificates, SQL (contained auth, restores, logins), folders, Solr
    (instance once, then this project's cores), IIS app pools and sites, http.sys SSL bindings,
    folder and private key permissions, Windows services, hosts file, then starts everything.

    Safe to re-run: anything that already exists is left as it is unless -Force is given
    (which overwrites databases, re-copies folders and Solr cores).

    Run Install-Prerequisites.ps1 first.

.EXAMPLE
    .\Import-Project.ps1 -Project Contoso
    .\Import-Project.ps1 -Project Contoso -BundleRoot \\oldvm\Migration\bundle
#>
param(
    [Parameter(Mandatory)][string]$Project,
    [string]$BundleRoot,
    [string]$SqlInstance = '.',
    [switch]$SkipDatabases,
    [switch]$SkipFiles,
    [switch]$SkipSolr,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'common\SitecoreMigration.psm1') -Force -DisableNameChecking
Assert-SmAdmin

$bundle = Get-SmBundlePath -BundleRoot $BundleRoot -Project $Project -ScriptsRoot $PSScriptRoot
$manifestPath = Join-Path $bundle 'manifest.json'
if (-not (Test-Path -LiteralPath $manifestPath)) { throw "No manifest at $manifestPath. Run Export-Project.ps1 on the old server first." }
$m = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json

$stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
Start-SmLog -Path (Join-Path $bundle "logs\import-$env:COMPUTERNAME-$stamp.log")
$roboLog = Join-Path $bundle "logs\robocopy-import-$env:COMPUTERNAME-$stamp.log"
Write-SmLog "Importing $Project (exported from $($m.SourceMachine) on $($m.ExportedAt)) onto $env:COMPUTERNAME" 'STEP'

# --- Preflight --------------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath (Join-Path $env:windir 'System32\inetsrv\appcmd.exe'))) { throw 'IIS is not installed. Run Install-Prerequisites.ps1 first.' }
# Every ASP.NET Core Module a site's web.config names (Identity Server, .NET Core APIs) must be registered in IIS.
foreach ($f in $m.Folders) {
    $wc = Join-Path (Join-Path $bundle $f.BundleDir) 'web.config'
    if (-not (Test-Path -LiteralPath $wc)) { continue }
    foreach ($mod in (Select-String -LiteralPath $wc -Pattern 'modules="(AspNetCoreModule(V2)?)"' -AllMatches | ForEach-Object { $_.Matches } | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)) {
        if (-not (Test-SmAspNetCoreModule -Name $mod)) { throw "$($f.Source)\web.config needs $mod, which isn't registered in IIS. Install the matching ASP.NET Core Hosting Bundle (see common\Prerequisites.psd1) after IIS." }
    }
}
$sqlInfo = Get-SmSqlServerInfo -Instance $SqlInstance
if ([version]$sqlInfo.Version -lt [version]$m.Sql.SourceVersion) {
    throw "SQL Server here is $($sqlInfo.Version), older than the source ($($m.Sql.SourceVersion)). Backups can't be restored onto an older version."
}

# Stop anything of ours that already runs, so files aren't locked on a re-run.
foreach ($s in $m.Sites) { if (Test-SmIisObject -Type site -Name $s.Name) { Stop-SmIisSite -Name $s.Name -AppPool $s.AppPool } }
foreach ($svc in $m.Services) { if (Get-Service -Name $svc.Name -ErrorAction SilentlyContinue) { Stop-Service -Name $svc.Name -Force -ErrorAction SilentlyContinue } }

# --- 1. Certificates --------------------------------------------------------------------------
Write-SmLog 'Certificates' 'STEP'
$pfxPassword = $null
if (@($m.Certificates | Where-Object { $_.File -like '*.pfx' }).Count -gt 0) { $pfxPassword = Read-SmPassword -Prompt 'Password of the exported PFX files' }
# Roots and intermediates first, so the leaf certificates chain properly.
foreach ($c in ($m.Certificates | Sort-Object { if ($_.Store -eq 'My') { 1 } else { 0 } })) {
    Import-SmCertificateFile -Path (Join-Path $bundle $c.File) -Store $c.Store -Thumbprint $c.Thumbprint -Password $pfxPassword
}

# --- 2. SQL -----------------------------------------------------------------------------------
if ($SkipDatabases) { Write-SmLog 'Skipping databases (-SkipDatabases).' 'WARN' }
else {
    Write-SmLog "SQL Server $($sqlInfo.Version) $($sqlInfo.Edition)" 'STEP'
    if ($m.Sql.ContainedAuth -and -not $sqlInfo.ContainedAuth) { Enable-SmSqlContainedAuth -Instance $SqlInstance; Write-SmLog 'Enabled contained database authentication' 'OK' }
    if ($sqlInfo.WindowsAuthOnly) { Write-SmLog 'SQL Server is in Windows-only authentication mode; Sitecore uses SQL logins. Run Install-Prerequisites.ps1 -EnableSqlMixedMode.' 'WARN' }
    Restore-SmSqlDatabases -Instance $SqlInstance -SourceDir (Join-Path $bundle $m.Sql.BackupDir) -Databases @($m.Sql.Databases) -Force:$Force
    $loginsFile = Join-Path $bundle $m.Sql.LoginsFile
    if (Test-Path -LiteralPath $loginsFile) { Import-SmSqlLogins -Instance $SqlInstance -Path $loginsFile }
    $orphans = @(Get-SmSqlOrphanUsers -Instance $SqlInstance -Databases @($m.Sql.Databases))
    foreach ($o in $orphans) { Write-SmLog "Orphaned user $($o.User) in [$($o.Database)]: its server login is missing." 'WARN' }
    if ($orphans.Count -eq 0) { Write-SmLog 'Databases restored; no orphaned users' 'OK' }
}

# --- 3. Folders -------------------------------------------------------------------------------
if ($SkipFiles) { Write-SmLog 'Skipping folders (-SkipFiles).' 'WARN' }
else {
    Write-SmLog 'Copying folders' 'STEP'
    foreach ($f in $m.Folders) {
        if ((Test-Path -LiteralPath $f.Source) -and -not $Force -and (Get-ChildItem -LiteralPath $f.Source -Force | Select-Object -First 1)) {
            Write-SmLog "$($f.Source) already has content; skipped (use -Force to overwrite it)." 'WARN'
            continue
        }
        Write-SmLog "Copying to $($f.Source)"
        Copy-SmFolder -Source (Join-Path $bundle $f.BundleDir) -Destination $f.Source -LogPath $roboLog
        # A bundle that came through a zip or untrusted share carries Mark of the Web; .NET then refuses to load the DLLs.
        Get-ChildItem -LiteralPath $f.Source -Recurse -File | Unblock-File
    }
}

# --- 4. Solr ----------------------------------------------------------------------------------
if ($m.Solr -and -not $SkipSolr) {
    $root = $m.Solr.Root
    Write-SmLog "Solr $($m.Solr.ServiceName) at $root" 'STEP'
    if (-not (Test-Path -LiteralPath (Join-Path $root 'bin\solr.cmd'))) {
        Write-SmLog 'Solr instance not on this server yet; copying it.'
        Copy-SmFolder -Source (Join-Path $bundle $m.Solr.InstanceDir) -Destination $root -LogPath $roboLog
        Get-ChildItem -LiteralPath $root -Recurse -File | Unblock-File
    }
    else { Write-SmLog 'Solr instance already on this server (shared); adding cores only.' }
    if ($m.Solr.Service) { Register-SmService -Definition $m.Solr.Service }

    $svc = Get-Service -Name $m.Solr.ServiceName -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -eq 'Running') { Stop-Service -Name $m.Solr.ServiceName -Force }
    foreach ($core in $m.Solr.Cores) {
        $target = Join-Path $root "server\solr\$core"
        if ((Test-Path -LiteralPath $target) -and -not $Force) { Write-SmLog "Core $core already exists; skipped." 'WARN'; continue }
        Copy-SmFolder -Source (Join-Path $bundle "$($m.Solr.CoresDir)\$core") -Destination $target -Mirror -LogPath $roboLog
    }
    Write-SmLog "Copied $(@($m.Solr.Cores).Count) cores" 'OK'
}

# --- 5. IIS -----------------------------------------------------------------------------------
Write-SmLog 'IIS' 'STEP'
foreach ($s in $m.Sites) { Import-SmIisAppPool -XmlPath (Join-Path $bundle $s.AppPoolFile) }
foreach ($s in $m.Sites) { Import-SmIisSite -XmlPath (Join-Path $bundle $s.SiteFile) }

Write-SmLog 'HTTPS certificate bindings' 'STEP'
$xconnectEndpoints = @($m.Sites | Where-Object { $_.Role -eq 'XConnect' } | ForEach-Object { $_.HttpsHostnames } | ForEach-Object { "$($_):443" })
foreach ($b in $m.SslBindings) {
    Set-SmSslBinding -Kind $b.Kind -Endpoint $b.Endpoint -Thumbprint $b.Thumbprint -Store $b.Store -NegotiateClientCert:($xconnectEndpoints -contains $b.Endpoint)
    Write-SmLog "Bound $($b.Thumbprint) to $($b.Endpoint)" 'OK'
}

# --- 6. Permissions ---------------------------------------------------------------------------
Write-SmLog 'Folder and private key permissions' 'STEP'
foreach ($s in $m.Sites) {
    $ids = @($s.AppPoolIdentity)
    foreach ($svc in $m.Services) {
        if (([string]$svc.PathName).TrimStart('"').StartsWith($s.Path.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { $ids += ConvertTo-SmAclIdentity $svc.StartName }
    }
    Grant-SmFolderModify -Path $s.Path -Identities ($ids | Where-Object { $_ } | Sort-Object -Unique)
}
foreach ($c in ($m.Certificates | Where-Object { $_.Store -eq 'My' -and @($_.GrantTo).Count -gt 0 })) {
    Grant-SmPrivateKeyRead -Thumbprint $c.Thumbprint -Identities @($c.GrantTo)
}

# --- 7. Services ------------------------------------------------------------------------------
Write-SmLog 'Windows services' 'STEP'
foreach ($svc in $m.Services) { Register-SmService -Definition $svc }

# --- 8. Hosts file ----------------------------------------------------------------------------
Write-SmLog 'Hosts file' 'STEP'
Add-SmHostsEntries -Hostnames @($m.Hostnames)

# --- 9. Start ---------------------------------------------------------------------------------
Write-SmLog 'Starting' 'STEP'
if ($m.Solr) {
    try { Start-Service -Name $m.Solr.ServiceName; Write-SmLog "Started $($m.Solr.ServiceName)" 'OK' }
    catch {
        Write-SmLog "Couldn't start $($m.Solr.ServiceName). The reason is in $env:windir\System32\LogFiles\Apache\commons-daemon.<date>.log, or run '$($m.Solr.Root)\bin\solr.cmd start -f -p $($m.Solr.Port)' to see Solr's own error." 'WARN'
    }
}
foreach ($role in 'XConnect', 'IdentityServer', 'CM', 'Other') {
    foreach ($s in ($m.Sites | Where-Object { $_.Role -eq $role })) { Start-SmIisSite -Name $s.Name -AppPool $s.AppPool; Write-SmLog "Started $($s.Name)" 'OK' }
}
foreach ($svc in ($m.Services | Where-Object { $_.StartMode -eq 'Auto' })) {
    try { Start-Service -Name $svc.Name; Write-SmLog "Started $($svc.Name)" 'OK' }
    catch { Write-SmLog "Couldn't start $($svc.Name): $($_.Exception.Message)" 'WARN' }
}

Write-SmLog "Import finished. Next: .\Test-Project.ps1 -Project $Project" 'OK'
