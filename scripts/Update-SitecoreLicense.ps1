<#
.SYNOPSIS
    Replaces license.xml in every Sitecore instance and xConnect service on this machine,
    then restarts whatever was running so the new licence is picked up.

.DESCRIPTION
    Finds every license.xml under the IIS web root (CM/sc, xConnect, the xConnect jobs
    IndexWorker / AutomationEngine / ProcessingEngine, and IdentityServer's sitecoreruntime),
    and for each one that differs from the new licence:

        * backs it up to <BackupRoot>\<timestamp>\<path relative to Root>
        * stops the site's Windows services (xConnect jobs) that are running
        * copies the new licence over it
        * starts those services again and recycles the site's app pool if it was started

    Stopped services and stopped app pools are left stopped.

.PARAMETER LicensePath
    The new license.xml.

.PARAMETER Root
    Where the Sitecore sites live. Default C:\inetpub\wwwroot.

.PARAMETER BackupRoot
    Where the old licences are backed up. Default C:\Sitecore\backups\licenses.

.PARAMETER NoRestart
    Only replace the files; do not touch services or app pools.

.EXAMPLE
    .\Update-SitecoreLicense.ps1 -LicensePath C:\Downloads\license.xml -WhatIf
    Lists every file that would be replaced, and changes nothing.

.EXAMPLE
    .\Update-SitecoreLicense.ps1 C:\Downloads\license.xml

.NOTES
    Must be run elevated. Works in Windows PowerShell 5.1 and PowerShell 7.x.
    Local repo copies (<repo>\Data\license.xml) are not touched.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string] $LicensePath,

    [string] $Root = 'C:\inetpub\wwwroot',

    [string] $BackupRoot = 'C:\Sitecore\backups\licenses',

    [switch] $NoRestart
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$AppCmd = Join-Path $env:SystemRoot 'System32\inetsrv\appcmd.exe'

function Write-Ok   { param([string] $m) Write-Host "  [ok]   $m" -ForegroundColor Green }
function Write-Skip { param([string] $m) Write-Host "  [skip] $m" -ForegroundColor DarkGray }
function Write-Warn { param([string] $m) Write-Host "  [warn] $m" -ForegroundColor Yellow }

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this script from an elevated (Administrator) PowerShell session.'
}

# --- Validate the new licence -------------------------------------------------------------

$LicensePath = (Resolve-Path -LiteralPath $LicensePath).ProviderPath
$Root        = (Resolve-Path -LiteralPath $Root).ProviderPath.TrimEnd('\')

try { $xml = [xml](Get-Content -LiteralPath $LicensePath -Raw) }
catch { throw "$LicensePath is not valid XML: $($_.Exception.Message)" }

if ($xml.DocumentElement.Name -ne 'signedlicense') {
    throw "$LicensePath is not a Sitecore licence (root element is '$($xml.DocumentElement.Name)', expected 'signedlicense')."
}

$expNode = $xml.SelectSingleNode('//expiration')
if ($expNode) {
    $expiry = [datetime]::ParseExact($expNode.InnerText.Substring(0, 8), 'yyyyMMdd', $null)
    if ($expiry -lt (Get-Date)) { throw "The new licence expired on $($expiry.ToString('dd/MM/yyyy'))." }
    Write-Host "New licence expires $($expiry.ToString('dd/MM/yyyy'))" -ForegroundColor White
}

$newHash = (Get-FileHash -LiteralPath $LicensePath).Hash

# --- Find the licences to replace ---------------------------------------------------------

# Walk each site folder so paths keep the same form as the folder (8.3 names would break Substring).
$targets = @(foreach ($siteDir in (Get-ChildItem -LiteralPath $Root -Directory)) {
    Get-ChildItem -LiteralPath $siteDir.FullName -Recurse -Filter 'license.xml' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -ne $LicensePath } |
        ForEach-Object {
            [pscustomobject]@{
                Path     = $_.FullName
                Relative = $siteDir.Name + $_.FullName.Substring($siteDir.FullName.Length)
                Site     = $siteDir.Name
                SiteDir  = $siteDir.FullName
                Current  = (Get-FileHash -LiteralPath $_.FullName).Hash -eq $newHash
            }
        }
})

if (-not $targets) { Write-Warn "No license.xml found under $Root"; return }

$toUpdate = @($targets | Where-Object { -not $_.Current })
$targets | Where-Object Current | ForEach-Object { Write-Skip "$($_.Relative) (already up to date)" }
if (-not $toUpdate) { Write-Host "`nEvery licence is already up to date." -ForegroundColor Green; return }

$sites    = @($toUpdate | Select-Object -ExpandProperty Site -Unique | Sort-Object)
$siteDirs = @($toUpdate | Select-Object -ExpandProperty SiteDir -Unique)

# Windows services (xConnect jobs) whose executable lives inside an affected site.
$services = @()
if (-not $NoRestart) {
    $services = @(Get-CimInstance Win32_Service | Where-Object {
        $svc = $_
        $svc.PathName -and $svc.State -eq 'Running' -and
            @($siteDirs | Where-Object { $svc.PathName.IndexOf("$_\", [StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count -gt 0
    })
}

# --- Replace ------------------------------------------------------------------------------

foreach ($s in $services) {
    if ($PSCmdlet.ShouldProcess($s.Name, 'Stop service')) {
        Stop-Service -Name $s.Name -Force
        Write-Ok "stopped $($s.Name)"
    }
}

$backupDir = Join-Path $BackupRoot (Get-Date -Format 'yyyyMMdd-HHmmss')
$failed = 0

try {
    foreach ($t in $toUpdate) {
        if (-not $PSCmdlet.ShouldProcess($t.Path, 'Replace license.xml')) { continue }
        try {
            $backup = Join-Path $backupDir $t.Relative
            New-Item -ItemType Directory -Path (Split-Path $backup) -Force | Out-Null
            Copy-Item -LiteralPath $t.Path -Destination $backup -Force
            Copy-Item -LiteralPath $LicensePath -Destination $t.Path -Force
            Write-Ok $t.Relative
        }
        catch {
            $failed++
            Write-Warn "$($t.Relative): $($_.Exception.Message)"
        }
    }
}
finally {
    # Always bring back the services we stopped, even if a copy failed.
    foreach ($s in $services) {
        if ($PSCmdlet.ShouldProcess($s.Name, 'Start service')) {
            try { Start-Service -Name $s.Name; Write-Ok "started $($s.Name)" }
            catch { Write-Warn "could not start $($s.Name): $($_.Exception.Message)" }
        }
    }
}

# --- Recycle the app pools that are running -----------------------------------------------

if (-not $NoRestart) {
    foreach ($site in $sites) {
        $pool = & $AppCmd list app "$site/" /text:apppool.name 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $pool) { Write-Warn "no IIS app found for site '$site'"; continue }

        $state = & $AppCmd list apppool "$pool" /text:state 2>$null
        if ($state -ne 'Started') { Write-Skip "app pool $pool ($state)"; continue }

        if ($PSCmdlet.ShouldProcess($pool, 'Recycle app pool')) {
            & $AppCmd recycle apppool "/apppool.name:$pool" | Out-Null
            if ($LASTEXITCODE -eq 0) { Write-Ok "recycled $pool" } else { Write-Warn "could not recycle $pool" }
        }
    }
}

Write-Host ''
if ($WhatIfPreference) { return }
Write-Host ("Replaced {0} of {1} licence file(s). Backups in {2}" -f ($toUpdate.Count - $failed), $toUpdate.Count, $backupDir) -ForegroundColor White
if ($failed) { exit 1 }
