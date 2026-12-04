#Requires -Version 5.1
<#
.SYNOPSIS
    Exports a project from this (old) server into a migration bundle.

.DESCRIPTION
    Writes to <BundleRoot>\<Project>:
      sql\        copy-only backups of the project databases, logins.json (SIDs and password hashes: a secret)
      certs\      PFX files (password-protected) for certificates with private keys, CER files for trusted roots
      iis\        app pool and site definitions (appcmd XML, app pool passwords stripped)
      files\      the web roots and any ExtraFolders
      solr\       the Solr instance without cores (once), plus only this project's cores
      manifest.json, logs\

    Only touches the source to read, except: SQL writes the backups to its default backup folder
    first, and Solr is stopped briefly while its cores are copied (use -SolrLiveCopy to avoid that).

.EXAMPLE
    .\Export-Project.ps1 -Project Contoso
    .\Export-Project.ps1 -Project Contoso -BundleRoot \\newvm\Migration\bundle
#>
param(
    [Parameter(Mandatory)][string]$Project,
    [string]$BundleRoot,
    [switch]$SkipDatabases,
    [switch]$SkipFiles,
    [switch]$SkipSolr,
    [switch]$SolrLiveCopy,
    [switch]$NoCompression,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'common\SitecoreMigration.psm1') -Force -DisableNameChecking
Assert-SmAdmin

$config = Get-SmProjectConfig -Project $Project -ScriptsRoot $PSScriptRoot
$bundle = Get-SmBundlePath -BundleRoot $BundleRoot -Project $Project -ScriptsRoot $PSScriptRoot
$manifestPath = Join-Path $bundle 'manifest.json'
if ((Test-Path -LiteralPath $manifestPath) -and -not $Force) { throw "A bundle already exists at $bundle. Use -Force to overwrite it." }
foreach ($d in 'sql', 'certs', 'iis', 'files', 'solr', 'logs') { New-Item -ItemType Directory -Path (Join-Path $bundle $d) -Force | Out-Null }
$stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
Start-SmLog -Path (Join-Path $bundle "logs\export-$stamp.log")
$roboLog = Join-Path $bundle "logs\robocopy-export-$stamp.log"

Write-SmLog "Exporting $Project from $env:COMPUTERNAME to $bundle" 'STEP'
$plan = Get-SmProjectPlan -Config $config
foreach ($w in $plan.Warnings) { Write-SmLog $w 'WARN' }

$manifest = [ordered]@{
    Project       = $Project
    SourceMachine = $env:COMPUTERNAME
    ExportedAt    = (Get-Date).ToString('s')
    Sites         = @()
    Hostnames     = $plan.Hostnames
    SslBindings   = $plan.SslBindings
    Certificates  = @()
    Services      = @()
    Folders       = @()
    Sql           = $null
    Solr          = $null
}

# --- Certificates -----------------------------------------------------------------------------
Write-SmLog 'Certificates' 'STEP'
$needsPfx = @($plan.Certificates | Where-Object { $_.WithPrivateKey }).Count -gt 0
$pfxPassword = $null
if ($needsPfx) { $pfxPassword = Read-SmPassword -Prompt 'Choose a password for the exported PFX files (you will need it on the new server)' -Verify }
foreach ($c in $plan.Certificates) {
    $cert = Get-SmCertificate -Thumbprint $c.Thumbprint -Store $c.Store
    if ($c.WithPrivateKey) {
        if ($c.Exportable -eq $false) { Write-SmLog "Skipped $($c.Subject): private key not exportable." 'WARN'; continue }
        $rel = "certs\$($c.Store)-$($c.Thumbprint).pfx"
        Export-SmCertificateFile -Certificate $cert -Path (Join-Path $bundle $rel) -WithPrivateKey -Password $pfxPassword
    }
    else {
        $rel = "certs\$($c.Store)-$($c.Thumbprint).cer"
        Export-SmCertificateFile -Certificate $cert -Path (Join-Path $bundle $rel)
    }
    $manifest.Certificates += [pscustomobject]@{ Thumbprint = $c.Thumbprint; Store = $c.Store; Subject = $c.Subject; File = $rel; GrantTo = $c.GrantTo }
    Write-SmLog "Exported $($c.Store)\$($c.Thumbprint) $($c.Subject)" 'OK'
}

# --- IIS --------------------------------------------------------------------------------------
Write-SmLog 'IIS app pools and sites' 'STEP'
foreach ($s in $plan.Sites) {
    $poolRel = "iis\apppool-$(ConvertTo-SmFileName $s.AppPool.Name).xml"
    $siteRel = "iis\site-$(ConvertTo-SmFileName $s.Name).xml"
    $s.AppPool.Xml.Save((Join-Path $bundle $poolRel))
    $s.Xml.Save((Join-Path $bundle $siteRel))
    $manifest.Sites += [pscustomobject]@{
        Name = $s.Name; Role = $s.Role; Path = $s.Path; AppPool = $s.AppPool.Name
        AppPoolIdentity = (Get-SmAppPoolAclIdentity -AppPool $s.AppPool)
        AppPoolFile = $poolRel; SiteFile = $siteRel
        Hostnames = @($s.Bindings | Where-Object { $_.Host } | ForEach-Object { $_.Host.ToLower() } | Sort-Object -Unique)
        HttpsHostnames = @($s.Bindings | Where-Object { $_.Host -and $_.Protocol -eq 'https' } | ForEach-Object { $_.Host.ToLower() } | Sort-Object -Unique)
    }
    Write-SmLog "Exported $($s.Name) and app pool $($s.AppPool.Name)" 'OK'
}

# --- Services ---------------------------------------------------------------------------------
foreach ($svc in $plan.Services) {
    $manifest.Services += $svc
}

# --- SQL --------------------------------------------------------------------------------------
$dbNames = @($plan.Sql.Databases | ForEach-Object { $_.Name })
$manifest.Sql = [ordered]@{
    SourceVersion = $plan.Sql.Server.Version
    ContainedAuth = $plan.Sql.Server.ContainedAuth
    Databases     = $dbNames
    BackupDir     = 'sql'
    LoginsFile    = 'sql\logins.json'
}
if ($SkipDatabases) { Write-SmLog 'Skipping database backups (-SkipDatabases).' 'WARN' }
else {
    Write-SmLog "SQL: backing up $($dbNames.Count) databases" 'STEP'
    Backup-SmSqlDatabases -Instance $plan.Sql.Instance -Databases $dbNames -Destination (Join-Path $bundle 'sql') -NoCompression:$NoCompression
    Export-SmSqlLogins -Instance $plan.Sql.Instance -Logins $plan.Sql.Logins -Path (Join-Path $bundle 'sql\logins.json')
    Write-SmLog 'SQL backups and logins exported' 'OK'
}

# --- Files ------------------------------------------------------------------------------------
foreach ($f in $plan.Folders) { $manifest.Folders += [pscustomobject]@{ Source = $f.Source; BundleDir = "files\$($f.Name)" } }
if ($SkipFiles) { Write-SmLog 'Skipping web root copy (-SkipFiles).' 'WARN' }
else {
    Write-SmLog 'Copying folders' 'STEP'
    foreach ($f in $manifest.Folders) {
        Write-SmLog "Copying $($f.Source)"
        Copy-SmFolder -Source $f.Source -Destination (Join-Path $bundle $f.BundleDir) -ExcludeDirs $config.FolderExcludeDirs -Mirror -LogPath $roboLog
    }
    Write-SmLog 'Folders copied' 'OK'
}

# --- Solr -------------------------------------------------------------------------------------
if ($plan.Solr) {
    $solrDir = "solr\$(ConvertTo-SmFileName $plan.Solr.ServiceName)"
    $svcDef = $plan.Solr.Service
    $manifest.Solr = [ordered]@{
        ServiceName = $plan.Solr.ServiceName; Root = $plan.Solr.Root; Port = $plan.Solr.Port
        Service = $svcDef; CertificateThumbprint = $plan.Solr.CertificateThumbprint
        InstanceDir = "$solrDir\instance"; CoresDir = "$solrDir\cores"
        Cores = @($plan.Solr.Cores | ForEach-Object { $_.Name })
    }
    if ($SkipSolr) { Write-SmLog 'Skipping Solr copy (-SkipSolr).' 'WARN' }
    else {
        Write-SmLog "Solr: instance files (without cores) from $($plan.Solr.Root)" 'STEP'
        $root = $plan.Solr.Root
        $instance = Join-Path $bundle $manifest.Solr.InstanceDir
        Copy-SmFolder -Source $root -Destination $instance -ExcludeDirs @((Join-Path $root 'server\solr'), (Join-Path $root 'server\logs')) -Mirror -LogPath $roboLog
        Copy-SmFolder -Source (Join-Path $root 'server\solr') -Destination (Join-Path $instance 'server\solr') -TopLevelFilesOnly -LogPath $roboLog
        if (Test-Path -LiteralPath (Join-Path $root 'server\solr\configsets')) {
            Copy-SmFolder -Source (Join-Path $root 'server\solr\configsets') -Destination (Join-Path $instance 'server\solr\configsets') -Mirror -LogPath $roboLog
        }

        $svc = Get-Service -Name $plan.Solr.ServiceName -ErrorAction SilentlyContinue
        $stopped = $false
        try {
            if ($svc -and $svc.Status -eq 'Running' -and -not $SolrLiveCopy) {
                Write-SmLog "Stopping $($plan.Solr.ServiceName) while its cores are copied (every project on this Solr is briefly unavailable)." 'WARN'
                Stop-Service -Name $plan.Solr.ServiceName -Force
                $stopped = $true
            }
            Write-SmLog "Solr: copying $($manifest.Solr.Cores.Count) cores" 'STEP'
            foreach ($core in $manifest.Solr.Cores) {
                Copy-SmFolder -Source (Join-Path $root "server\solr\$core") -Destination (Join-Path $bundle "$($manifest.Solr.CoresDir)\$core") -Mirror -LogPath $roboLog
            }
        }
        finally {
            if ($stopped) { Start-Service -Name $plan.Solr.ServiceName; Write-SmLog "Restarted $($plan.Solr.ServiceName)" 'OK' }
        }
        Write-SmLog 'Solr copied' 'OK'
    }
}

ConvertTo-Json -InputObject $manifest -Depth 8 | Set-Content -LiteralPath $manifestPath -Encoding UTF8
Write-SmLog "Export finished. Manifest: $manifestPath" 'OK'
Write-SmLog 'The bundle holds private keys and SQL password hashes: keep it on a restricted share and delete it once the new server is live.' 'WARN'
