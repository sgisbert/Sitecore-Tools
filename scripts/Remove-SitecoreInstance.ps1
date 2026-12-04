<#
.SYNOPSIS
    Removes every artifact belonging to a Sitecore XP0 (SIF / Sitecore Install Assistant)
    installation, identified by its instance prefix.

.DESCRIPTION
    Written for cleaning up after a FAILED or ABANDONED SIF install so the installer can be
    re-run from a clean machine state.

    Removes, in dependency-safe order:
        1. Windows services matching <Prefix>*             (xConnect IndexWorker, Marketing
                                                            Automation, Processing Engine),
                                                            plus any service whose binary lives
                                                            inside a site folder being removed
        2. IIS sites        matching <Prefix>*
        3. IIS app pools    matching <Prefix>*
        4. Site folders     matching <Prefix>* under -SiteRoot
        5. Certificates     matching <Prefix>* in LocalMachine\My and LocalMachine\Root
        6. Hosts entries    containing <Prefix>            (file is backed up first)
        7. Solr cores       matching <Prefix>*             (Solr service is stopped/started)
        8. SQL databases    matching <Prefix>*             (only with -IncludeDatabases / -Full)
        9. SQL logins       matching <Prefix>*             (only with -IncludeDatabases / -Full)

    Everything is matched on the prefix, so other Sitecore instances sharing the same IIS,
    Solr and SQL Server are left untouched. Shared SIF logins that carry no prefix
    (sitecore, collectionuser, reportinguser, ...) are deliberately NOT removed.

    NOTHING IS DELETED until you have seen the plan and confirmed it. Use -WhatIf to see the
    plan and exit, or -Force to skip the prompt (for unattended use).

.PARAMETER Prefix
    The instance prefix, e.g. 'contoso10'. Matching is case-insensitive. Minimum 3 characters,
    to make it hard to accidentally match everything.

.PARAMETER SolrRoot
    The Solr 'solr' home directory that contains one folder per core.

.PARAMETER SolrService
    Windows service name for that Solr instance. Solr locks core directories while running,
    so it is stopped before core removal and restarted afterwards.

.PARAMETER SiteRoot
    One or more parent folders to search for the site directories.

.PARAMETER SqlServer
    SQL Server instance used only when -IncludeDatabases is supplied.

.PARAMETER IncludeDatabases
    Also drop SQL databases and logins whose name starts with the prefix. Off by default
    because dropping a database is not recoverable without a backup.

.PARAMETER Full
    Full uninstall: implies -IncludeDatabases. Nothing belonging to the instance is left behind.

.PARAMETER Force
    Skip the confirmation prompt.

.EXAMPLE
    .\Remove-SitecoreInstance.ps1 -Prefix contoso10 -Full -WhatIf
    Shows exactly what a full uninstall would remove, and changes nothing.

.EXAMPLE
    .\Remove-SitecoreInstance.ps1 -Prefix contoso10
    Shows the plan, asks for confirmation, then removes everything except SQL.

.EXAMPLE
    .\Remove-SitecoreInstance.ps1 -Prefix contoso10 -Full -Force
    Unattended full uninstall, including contoso10* databases and logins.

.NOTES
    Must be run elevated (Administrator).

    Works in both Windows PowerShell 5.1 and PowerShell 7.x. IIS is driven through
    appcmd.exe rather than the WebAdministration module, because under PowerShell 7 that
    module loads in a compatibility session and never creates the IIS: drive.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{2,}$')]
    [string] $Prefix,

    [string]   $SolrRoot    = 'C:\Solr\sc103-solr-8.11.2\server\solr',
    [string]   $SolrService = 'sc103-solr-8.11.2',
    [string[]] $SiteRoot    = @('C:\inetpub\wwwroot'),
    [string]   $SqlServer   = 'localhost',

    [switch] $IncludeDatabases,
    [switch] $Full,
    [switch] $Force
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ($Full) { $IncludeDatabases = $true }

# --------------------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------------------

function Write-Section {
    param([string] $Text)
    Write-Host ''
    Write-Host $Text -ForegroundColor Cyan
    Write-Host ('-' * $Text.Length) -ForegroundColor DarkCyan
}

function Write-Ok   { param([string] $m) Write-Host "  [ok]   $m" -ForegroundColor Green }
function Write-Skip { param([string] $m) Write-Host "  [skip] $m" -ForegroundColor DarkGray }
function Write-Warn { param([string] $m) Write-Host "  [warn] $m" -ForegroundColor Yellow }

function Assert-Elevated {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'This script must be run from an elevated (Administrator) PowerShell session.'
    }
}

# Solr and Sitecore reserve these; never treat them as cores even if the prefix matched.
$script:ReservedSolrDirs = @('configsets', 'filestore', 'userfiles', 'lib')

$script:AppCmd = Join-Path $env:SystemRoot 'System32\inetsrv\appcmd.exe'
$script:HostsFile = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'

function Invoke-AppCmd {
    param([string[]] $Arguments)
    $out = & $script:AppCmd @Arguments 2>&1
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($out -join [Environment]::NewLine) }
}

function Invoke-Sc {
    param([string[]] $Arguments)
    $out = & "$env:SystemRoot\System32\sc.exe" @Arguments 2>&1
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($out -join [Environment]::NewLine) }
}

function Remove-Tree {
    param([string] $Path)
    # Sitecore drops read-only files (licences, packaged items); clear the attribute first,
    # otherwise Remove-Item -Force still fails on directory junction contents.
    Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Attributes -band [IO.FileAttributes]::ReadOnly } |
        ForEach-Object { $_.Attributes = $_.Attributes -bxor [IO.FileAttributes]::ReadOnly }

    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
}

function Invoke-SqlQuery {
    param([string] $Query, [switch] $NoHeaders)

    $sqlcmd = Get-Command sqlcmd.exe -ErrorAction SilentlyContinue
    if (-not $sqlcmd) { return $null }

    $sqlArgs = @('-S', $SqlServer, '-E', '-b')
    if ($NoHeaders) { $sqlArgs += @('-h', '-1', '-W') }
    $sqlArgs += @('-Q', $Query)

    $out = & $sqlcmd.Source @sqlArgs 2>&1
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $out }
}

# --------------------------------------------------------------------------------------
# Discovery - build the plan without changing anything
# --------------------------------------------------------------------------------------

function Get-Plan {
    param([string] $Prefix)

    $plan = [ordered]@{
        Services  = @()
        Sites     = @()
        AppPools  = @()
        Folders   = @()
        Certs     = @()
        HostsLines= @()
        SolrCores = @()
        Databases = @()
        SqlLogins = @()
    }

    # --- IIS sites -----------------------------------------------------------------
    if (Test-Path $script:AppCmd) {
        $raw = (Invoke-AppCmd @('list', 'site')).Output
        foreach ($line in ($raw -split "`r?`n")) {
            if ($line -match '^SITE\s+"([^"]+)"') {
                $name = $Matches[1]
                if ($name -like "$Prefix*") { $plan.Sites += $name }
            }
        }

        # --- IIS app pools ----------------------------------------------------------
        $raw = (Invoke-AppCmd @('list', 'apppool')).Output
        foreach ($line in ($raw -split "`r?`n")) {
            if ($line -match '^APPPOOL\s+"([^"]+)"') {
                $name = $Matches[1]
                if ($name -like "$Prefix*") { $plan.AppPools += $name }
            }
        }
    }
    else {
        Write-Warn "appcmd.exe not found at $script:AppCmd - IIS will be skipped."
    }

    # --- Site folders ------------------------------------------------------------------
    foreach ($root in $SiteRoot) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like "$Prefix*" } |
            ForEach-Object { $plan.Folders += $_.FullName }
    }

    # --- Windows services --------------------------------------------------------------
    # xConnect IndexWorker / Marketing Automation / Processing Engine are named after the
    # xConnect site, so they carry the prefix. The binary-path check is a safety net for
    # services that were renamed but still run out of a folder we are about to delete.
    foreach ($svc in @(Get-CimInstance -ClassName Win32_Service -ErrorAction SilentlyContinue)) {
        $isMatch = ($svc.Name -like "$Prefix*") -or ($svc.DisplayName -like "$Prefix*")

        if (-not $isMatch -and $svc.PathName) {
            foreach ($folder in $plan.Folders) {
                if ($svc.PathName -like "*$folder*") { $isMatch = $true; break }
            }
        }

        if ($isMatch) {
            $plan.Services += [pscustomobject]@{
                Name        = $svc.Name
                DisplayName = $svc.DisplayName
                State       = $svc.State
            }
        }
    }

    # --- Certificates ------------------------------------------------------------------
    foreach ($store in @('Cert:\LocalMachine\My', 'Cert:\LocalMachine\Root')) {
        if (-not (Test-Path $store)) { continue }
        # @() forces full enumeration first; deleting while the pipeline is still
        # enumerating a Cert: drive silently skips items.
        $found = @(Get-ChildItem -Path $store -ErrorAction SilentlyContinue | Where-Object {
            $subject  = $_.Subject
            $friendly = $_.FriendlyName
            ($subject  -and $subject  -match [regex]::Escape($Prefix)) -or
            ($friendly -and $friendly -match [regex]::Escape($Prefix))
        })
        foreach ($c in $found) {
            $plan.Certs += [pscustomobject]@{
                Store      = $store
                Thumbprint = $c.Thumbprint
                Subject    = $c.Subject
                Path       = Join-Path $store $c.Thumbprint
            }
        }
    }

    # --- Hosts entries -----------------------------------------------------------------
    if (Test-Path -LiteralPath $script:HostsFile) {
        $plan.HostsLines = @(
            Get-Content -LiteralPath $script:HostsFile |
                Where-Object { $_ -match [regex]::Escape($Prefix) -and $_.Trim() -notmatch '^#' }
        )
    }

    # --- Solr cores --------------------------------------------------------------------
    if (Test-Path -LiteralPath $SolrRoot) {
        Get-ChildItem -LiteralPath $SolrRoot -Directory -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Name -like "$Prefix*" -and
                $script:ReservedSolrDirs -notcontains $_.Name.ToLowerInvariant()
            } |
            ForEach-Object { $plan.SolrCores += $_.FullName }
    }
    else {
        Write-Warn "Solr root '$SolrRoot' not found - Solr cores will be skipped."
    }

    # --- SQL databases and logins ------------------------------------------------------
    if ($IncludeDatabases) {
        if (Get-Command sqlcmd.exe -ErrorAction SilentlyContinue) {
            $r = Invoke-SqlQuery -NoHeaders -Query "SET NOCOUNT ON; SELECT name FROM sys.databases WHERE name LIKE '$Prefix%';"
            if ($r.ExitCode -eq 0) {
                $plan.Databases = @(
                    $r.Output | ForEach-Object { $_.ToString().Trim() } |
                    Where-Object { $_ -and $_ -notmatch '^\(' -and $_ -like "$Prefix*" }
                )
            }
            else {
                Write-Warn "Could not query databases on '$SqlServer': $($r.Output)"
            }

            # Only prefixed logins. Shared SIF logins (sitecore, collectionuser, ...) have no
            # prefix and may belong to another instance on the same SQL Server.
            $r = Invoke-SqlQuery -NoHeaders -Query "SET NOCOUNT ON; SELECT name FROM sys.server_principals WHERE type IN ('S','U','G') AND name LIKE '$Prefix%';"
            if ($r.ExitCode -eq 0) {
                $plan.SqlLogins = @(
                    $r.Output | ForEach-Object { $_.ToString().Trim() } |
                    Where-Object { $_ -and $_ -notmatch '^\(' -and $_ -like "$Prefix*" }
                )
            }
        }
        else {
            Write-Warn 'sqlcmd.exe not found - databases and logins cannot be enumerated or dropped.'
        }
    }

    return $plan
}

function Show-Plan {
    param($Plan)

    Write-Section "Cleanup plan for prefix '$Prefix'"

    $rows = @(
        @{ Label = 'Services';       Items = @($Plan.Services | ForEach-Object { "$($_.Name)  [$($_.State)]" }) }
        @{ Label = 'IIS sites';      Items = $Plan.Sites }
        @{ Label = 'IIS app pools';  Items = $Plan.AppPools }
        @{ Label = 'Folders';        Items = $Plan.Folders }
        @{ Label = 'Certificates';   Items = @($Plan.Certs | ForEach-Object { "$($_.Thumbprint)  $($_.Subject)  [$($_.Store)]" }) }
        @{ Label = 'Hosts entries';  Items = $Plan.HostsLines }
        @{ Label = 'Solr cores';     Items = $Plan.SolrCores }
        @{ Label = 'SQL databases';  Items = $Plan.Databases }
        @{ Label = 'SQL logins';     Items = $Plan.SqlLogins }
    )

    $total = 0
    foreach ($row in $rows) {
        $items = @($row.Items)
        $total += $items.Count
        Write-Host ("{0,-16} {1}" -f ($row.Label + ':'), $items.Count) -ForegroundColor White
        foreach ($i in $items) { Write-Host "                   $i" -ForegroundColor Gray }
    }

    if (-not $IncludeDatabases) {
        Write-Host ''
        Write-Host '  (SQL not included - pass -Full or -IncludeDatabases to drop databases and logins too)' -ForegroundColor DarkGray
    }

    return $total
}

# --------------------------------------------------------------------------------------
# Removal
# --------------------------------------------------------------------------------------

function Remove-Services {
    param($Plan)

    # Services must go first: the xConnect workers hold handles on their own site folder,
    # and a running service also blocks deletion of the certificate it authenticates with.
    Write-Section 'Windows services'
    if (-not $Plan.Services) { Write-Skip 'nothing to remove'; return }

    foreach ($svc in $Plan.Services) {
        if ($PSCmdlet.ShouldProcess($svc.Name, 'Stop and delete Windows service')) {
            try {
                $live = Get-Service -Name $svc.Name -ErrorAction Stop
                if ($live.Status -ne 'Stopped') {
                    Stop-Service -Name $svc.Name -Force -ErrorAction Stop
                    $live.WaitForStatus('Stopped', '00:01:00')
                }
            }
            catch {
                Write-Warn "$($svc.Name) -> could not stop: $($_.Exception.Message)"
            }

            $r = Invoke-Sc @('delete', $svc.Name)
            if ($r.ExitCode -eq 0) {
                Write-Ok $svc.Name
            }
            else {
                Write-Warn "$($svc.Name) -> $($r.Output)"
                Write-Warn '        (a service marked for deletion disappears once every handle to it is closed)'
            }
        }
    }
}

function Remove-IisArtifacts {
    param($Plan)

    # Sites and app pools must go before the folders, otherwise the worker process keeps
    # a handle on the directory and the delete fails.
    Write-Section 'IIS sites'
    if (-not $Plan.Sites) { Write-Skip 'nothing to remove' }
    foreach ($s in $Plan.Sites) {
        if ($PSCmdlet.ShouldProcess($s, 'Delete IIS site')) {
            Invoke-AppCmd @('stop', 'site', "/site.name:$s") | Out-Null   # may fail if already stopped
            $r = Invoke-AppCmd @('delete', 'site', "/site.name:$s")
            if ($r.ExitCode -eq 0) { Write-Ok $s } else { Write-Warn "$s -> $($r.Output)" }
        }
    }

    Write-Section 'IIS application pools'
    if (-not $Plan.AppPools) { Write-Skip 'nothing to remove' }
    foreach ($p in $Plan.AppPools) {
        if ($PSCmdlet.ShouldProcess($p, 'Delete IIS app pool')) {
            Invoke-AppCmd @('stop', 'apppool', "/apppool.name:$p") | Out-Null
            $r = Invoke-AppCmd @('delete', 'apppool', "/apppool.name:$p")
            if ($r.ExitCode -eq 0) { Write-Ok $p } else { Write-Warn "$p -> $($r.Output)" }
        }
    }
}

function Remove-Folders {
    param($Plan)

    Write-Section 'Site folders'
    if (-not $Plan.Folders) { Write-Skip 'nothing to remove' }
    foreach ($f in $Plan.Folders) {
        if ($PSCmdlet.ShouldProcess($f, 'Delete folder')) {
            try {
                Remove-Tree -Path $f
                Write-Ok $f
            }
            catch {
                Write-Warn "$f -> $($_.Exception.Message)"
                Write-Warn '        (a locked folder usually means a worker process or an open shell is still using it)'
            }
        }
    }
}

function Remove-Certificates {
    param($Plan)

    Write-Section 'Certificates'
    if (-not $Plan.Certs) { Write-Skip 'nothing to remove' }
    foreach ($c in $Plan.Certs) {
        if ($PSCmdlet.ShouldProcess("$($c.Thumbprint) $($c.Subject)", "Delete certificate from $($c.Store)")) {
            try {
                Remove-Item -LiteralPath $c.Path -Force -DeleteKey -ErrorAction Stop
                Write-Ok "$($c.Thumbprint)  $($c.Subject)"
            }
            catch {
                # -DeleteKey is unavailable on some providers/versions; retry without it.
                try {
                    Remove-Item -LiteralPath $c.Path -Force -ErrorAction Stop
                    Write-Ok "$($c.Thumbprint)  $($c.Subject)  (private key may remain)"
                }
                catch {
                    Write-Warn "$($c.Thumbprint) -> $($_.Exception.Message)"
                }
            }
        }
    }
}

function Remove-HostsEntries {
    param($Plan)

    Write-Section 'Hosts file entries'
    if (-not $Plan.HostsLines) { Write-Skip 'nothing to remove'; return }

    if ($PSCmdlet.ShouldProcess($script:HostsFile, "Remove $($Plan.HostsLines.Count) entry/entries")) {
        $backup = "$script:HostsFile.bak-$Prefix-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Copy-Item -LiteralPath $script:HostsFile -Destination $backup -Force
        Write-Ok "backup -> $backup"

        $kept = Get-Content -LiteralPath $script:HostsFile |
                Where-Object { -not ($_ -match [regex]::Escape($Prefix) -and $_.Trim() -notmatch '^#') }

        Set-Content -LiteralPath $script:HostsFile -Value $kept -Encoding ASCII -Force
        foreach ($l in $Plan.HostsLines) { Write-Ok "removed: $($l.Trim())" }
    }
}

function Remove-SolrCores {
    param($Plan)

    Write-Section 'Solr cores'
    if (-not $Plan.SolrCores) { Write-Skip 'nothing to remove'; return }

    $svc = Get-Service -Name $SolrService -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-Warn "Service '$SolrService' not found. Cores will not be removed, because deleting"
        Write-Warn '        them while Solr is running corrupts the instance.'
        return
    }

    $wasRunning = $svc.Status -eq 'Running'

    if ($PSCmdlet.ShouldProcess($SolrService, 'Stop Solr service')) {
        if ($wasRunning) {
            Stop-Service -Name $SolrService -Force
            (Get-Service $SolrService).WaitForStatus('Stopped', '00:01:00')
            Write-Ok "stopped service '$SolrService'"
        }
        else {
            Write-Skip "service '$SolrService' was already stopped"
        }
    }

    try {
        foreach ($core in $Plan.SolrCores) {
            if ($PSCmdlet.ShouldProcess($core, 'Delete Solr core')) {
                try {
                    Remove-Item -LiteralPath $core -Recurse -Force -ErrorAction Stop
                    Write-Ok (Split-Path $core -Leaf)
                }
                catch {
                    Write-Warn "$core -> $($_.Exception.Message)"
                }
            }
        }
    }
    finally {
        # Always bring Solr back up, even if a delete threw.
        if ($wasRunning -and $PSCmdlet.ShouldProcess($SolrService, 'Start Solr service')) {
            Start-Service -Name $SolrService
            (Get-Service $SolrService).WaitForStatus('Running', '00:02:00')
            Write-Ok "started service '$SolrService'"
        }
    }
}

function Remove-Databases {
    param($Plan)

    Write-Section 'SQL databases'
    if (-not $IncludeDatabases) { Write-Skip 'not requested (-Full / -IncludeDatabases)'; return }
    if (-not $Plan.Databases)   { Write-Skip 'nothing to remove' }

    if (-not (Get-Command sqlcmd.exe -ErrorAction SilentlyContinue)) {
        Write-Warn 'sqlcmd.exe not found'
        return
    }

    foreach ($db in $Plan.Databases) {
        if ($PSCmdlet.ShouldProcess($db, "Drop database on $SqlServer")) {
            $id = $db.Replace(']', ']]')   # names come from sys.databases: escape them as identifiers
            $q = "ALTER DATABASE [$id] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$id];"
            $r = Invoke-SqlQuery -Query $q
            if ($r.ExitCode -eq 0) { Write-Ok $db } else { Write-Warn "$db -> $($r.Output)" }
        }
    }

    Write-Section 'SQL logins'
    if (-not $Plan.SqlLogins) { Write-Skip 'nothing to remove'; return }

    foreach ($login in $Plan.SqlLogins) {
        if ($PSCmdlet.ShouldProcess($login, "Drop login on $SqlServer")) {
            $r = Invoke-SqlQuery -Query "DROP LOGIN [$($login.Replace(']', ']]'))];"
            if ($r.ExitCode -eq 0) { Write-Ok $login } else { Write-Warn "$login -> $($r.Output)" }
        }
    }
}

function Test-Result {
    param([string] $Prefix)

    Write-Section 'Verification'
    $after = Get-Plan -Prefix $Prefix

    $counts = [ordered]@{
        'Services'      = @($after.Services).Count
        'IIS sites'     = @($after.Sites).Count
        'IIS app pools' = @($after.AppPools).Count
        'Folders'       = @($after.Folders).Count
        'Certificates'  = @($after.Certs).Count
        'Hosts entries' = @($after.HostsLines).Count
        'Solr cores'    = @($after.SolrCores).Count
        'SQL databases' = @($after.Databases).Count
        'SQL logins'    = @($after.SqlLogins).Count
    }

    $remaining = 0
    foreach ($k in $counts.Keys) {
        $v = $counts[$k]
        $remaining += $v
        $colour = if ($v -eq 0) { 'Green' } else { 'Yellow' }
        Write-Host ("  {0,-16} {1}" -f ($k + ':'), $v) -ForegroundColor $colour
    }

    Write-Host ''
    if ($remaining -eq 0) {
        Write-Host "  Clean. Prefix '$Prefix' has no remaining artifacts." -ForegroundColor Green
    }
    else {
        Write-Host "  $remaining item(s) still present - see the warnings above." -ForegroundColor Yellow
    }
}

# --------------------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------------------

Assert-Elevated

Write-Host ''
Write-Host "Sitecore instance cleanup" -ForegroundColor White
Write-Host "  Prefix       : $Prefix"
Write-Host "  Mode         : $(if ($IncludeDatabases) { 'full uninstall (includes SQL)' } else { 'uninstall without SQL' })"
Write-Host "  Solr root    : $SolrRoot"
Write-Host "  Solr service : $SolrService"
Write-Host "  Site roots   : $($SiteRoot -join ', ')"
if ($IncludeDatabases) { Write-Host "  SQL Server   : $SqlServer" }

$plan  = Get-Plan -Prefix $Prefix
$total = Show-Plan -Plan $plan

if ($total -eq 0) {
    Write-Host ''
    Write-Host "Nothing found for prefix '$Prefix'. Nothing to do." -ForegroundColor Green
    return
}

if ($WhatIfPreference) {
    Write-Host ''
    Write-Host '-WhatIf specified; no changes were made.' -ForegroundColor Yellow
    return
}

if (-not $Force) {
    Write-Host ''
    Write-Host "This will permanently delete the $total item(s) listed above." -ForegroundColor Yellow
    $answer = Read-Host "Type the prefix '$Prefix' to confirm"
    if ($answer -ne $Prefix) {
        Write-Host 'Cancelled - nothing was changed.' -ForegroundColor Yellow
        return
    }
}

Remove-Services     -Plan $plan
Remove-IisArtifacts -Plan $plan
Remove-Folders      -Plan $plan
Remove-Certificates -Plan $plan
Remove-HostsEntries -Plan $plan
Remove-SolrCores    -Plan $plan
Remove-Databases    -Plan $plan

Test-Result -Prefix $Prefix

Write-Host ''
