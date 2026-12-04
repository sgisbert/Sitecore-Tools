<#
.SYNOPSIS
    Starts one Sitecore instance's IIS application pools and stops every other instance's,
    so that only one environment consumes resources at a time.

.DESCRIPTION
    This machine hosts several Sitecore instances side by side. Running them all at once
    exhausts memory and CPU. This script switches to a single "active" instance:

        * starts every application pool belonging to the requested instance
        * stops  every application pool belonging to all other instances

    It operates on IIS APPLICATION POOLS ONLY. Web sites, Solr services, SQL Server and
    Windows services are deliberately left alone. A site whose pool is stopped simply
    returns HTTP 503 until you switch back to it.

    Instances are discovered from the pool naming convention used by SIF, which is
    "<instance><role>.dev.local", for example:

        contoso10identityserver.dev.local  -> instance 'contoso10', role 'identityserver'
        contoso10xconnect.dev.local        -> instance 'contoso10', role 'xconnect'
        contoso10sc.dev.local              -> instance 'contoso10', role 'sc'
        fabrikam.dev.local                 -> instance 'fabrikam', role 'cm'

    Because discovery is driven by that ".dev.local" convention, the IIS built-in pools
    (DefaultAppPool, .NET v4.5, Classic .NET AppPool, ...) and any unrelated application
    pool are never stopped. Pass -IncludeNonSitecorePools to also stop those extras.

.PARAMETER Instance
    The instance to keep running, e.g. 'contoso10'. Case-insensitive. Partial names are
    accepted as long as they resolve to exactly one instance.

.PARAMETER List
    Show the discovered instances, their pools and current states, then exit without
    changing anything.

.PARAMETER IncludeNonSitecorePools
    Also stop application pools that do not follow the '<instance>.dev.local' convention
    and are not IIS built-ins (for example 'FabrikamApi'). Off by default.

.PARAMETER StopOnly
    Stop the other instances but do not start the requested one. Useful for freeing
    resources without bringing anything up.

.EXAMPLE
    .\Switch-SitecoreInstance.ps1 -List
    Shows every instance and which pools are currently running.

.EXAMPLE
    .\Switch-SitecoreInstance.ps1 contoso10
    Starts the contoso10 pools and stops all other Sitecore pools.

.EXAMPLE
    .\Switch-SitecoreInstance.ps1 contoso10 -WhatIf
    Shows exactly which pools would start and stop, and changes nothing.

.EXAMPLE
    .\Switch-SitecoreInstance.ps1 -Instance contoso10 -IncludeNonSitecorePools
    As above, and also stops non-convention pools such as 'FabrikamApi'.

.NOTES
    Must be run elevated (Administrator).

    Works in Windows PowerShell 5.1 and PowerShell 7.x. IIS is driven through appcmd.exe
    rather than the WebAdministration module, because under PowerShell 7 that module loads
    in a compatibility session and never creates the IIS: drive.

    Do not run this while a Sitecore installation is in progress - stopping pools mid-install
    will break it.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low', DefaultParameterSetName = 'Switch')]
param(
    [Parameter(ParameterSetName = 'Switch', Mandatory, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string] $Instance,

    [Parameter(ParameterSetName = 'List', Mandatory)]
    [switch] $List,

    [Parameter(ParameterSetName = 'Switch')]
    [switch] $IncludeNonSitecorePools,

    [Parameter(ParameterSetName = 'Switch')]
    [switch] $StopOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# --------------------------------------------------------------------------------------
# Configuration
# --------------------------------------------------------------------------------------

$script:AppCmd = Join-Path $env:SystemRoot 'System32\inetsrv\appcmd.exe'

# Suffix that identifies a SIF-created pool.
$script:SiteSuffix = '.dev.local'

# Role tokens stripped from the end of a pool name to derive the instance name.
# Ordered longest-first so 'identityserver' is matched before 'sc' etc.
$script:RoleTokens = @('identityserver', 'xconnect', 'sc', 'cm', 'cd')

# Never touched, regardless of switches.
$script:ProtectedPools = @(
    'DefaultAppPool'
    'Classic .NET AppPool'
    '.NET v2.0'
    '.NET v2.0 Classic'
    '.NET v4.5'
    '.NET v4.5 Classic'
)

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

function Get-AppPool {
    <#  Returns every application pool as objects with Name, State, Instance, Role, IsSitecore. #>
    if (-not (Test-Path -LiteralPath $script:AppCmd)) {
        throw "appcmd.exe not found at $script:AppCmd. Is IIS installed?"
    }

    $raw = & $script:AppCmd list apppool 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "appcmd failed to list application pools: $($raw -join ' ')"
    }

    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -notmatch '^APPPOOL\s+"([^"]+)"\s+\((.*)\)\s*$') { continue }

        $name    = $Matches[1]
        $details = $Matches[2]
        $state   = if ($details -match 'state:(\w+)') { $Matches[1] } else { 'Unknown' }

        $instance  = $null
        $role      = $null
        $isSitecore = $false

        if ($name.EndsWith($script:SiteSuffix, [StringComparison]::OrdinalIgnoreCase)) {
            $isSitecore = $true
            $stem = $name.Substring(0, $name.Length - $script:SiteSuffix.Length)

            foreach ($token in $script:RoleTokens) {
                if ($stem.Length -gt $token.Length -and
                    $stem.EndsWith($token, [StringComparison]::OrdinalIgnoreCase)) {
                    $role     = $token
                    $instance = $stem.Substring(0, $stem.Length - $token.Length)
                    break
                }
            }

            if (-not $instance) {
                # No role suffix, e.g. 'fabrikam.dev.local' - this is the CM pool.
                $instance = $stem
                $role     = 'cm'
            }
        }

        [pscustomobject]@{
            Name       = $name
            State      = $state
            Instance   = $instance
            Role       = $role
            IsSitecore = $isSitecore
            IsProtected= ($script:ProtectedPools -contains $name)
        }
    }
}

function Show-Instances {
    param([object[]] $Pools)

    $sitecore = @($Pools | Where-Object { $_.IsSitecore })
    $other    = @($Pools | Where-Object { -not $_.IsSitecore -and -not $_.IsProtected })

    Write-Section 'Sitecore instances'

    if (-not $sitecore) {
        Write-Warn "No pools matching '*$script:SiteSuffix' were found."
        return
    }

    $groups = $sitecore | Group-Object Instance | Sort-Object Name
    foreach ($g in $groups) {
        $running = @($g.Group | Where-Object { $_.State -eq 'Started' }).Count
        $colour  = if ($running -gt 0) { 'Green' } else { 'DarkGray' }
        $tag     = if ($running -gt 0) { "RUNNING ($running/$($g.Count))" } else { 'stopped' }

        Write-Host ("  {0,-22} {1}" -f $g.Name, $tag) -ForegroundColor $colour
        foreach ($p in ($g.Group | Sort-Object Role)) {
            $pc = if ($p.State -eq 'Started') { 'Green' } else { 'DarkGray' }
            Write-Host ("      {0,-14} {1,-9} {2}" -f $p.Role, $p.State, $p.Name) -ForegroundColor $pc
        }
    }

    if ($other) {
        Write-Section 'Other (non-convention) pools'
        foreach ($p in ($other | Sort-Object Name)) {
            $pc = if ($p.State -eq 'Started') { 'Yellow' } else { 'DarkGray' }
            Write-Host ("  {0,-9} {1}" -f $p.State, $p.Name) -ForegroundColor $pc
        }
        Write-Host '  (stopped only with -IncludeNonSitecorePools)' -ForegroundColor DarkGray
    }
}

function Resolve-Instance {
    param([object[]] $Pools, [string] $Requested)

    $names = @($Pools | Where-Object { $_.IsSitecore } |
               Select-Object -ExpandProperty Instance -Unique)

    if (-not $names) { throw "No Sitecore application pools ('*$script:SiteSuffix') found on this machine." }

    $exact = @($names | Where-Object { $_ -eq $Requested })
    if ($exact.Count -eq 1) { return $exact[0] }

    $partial = @($names | Where-Object { $_ -like "*$Requested*" })
    if ($partial.Count -eq 1) {
        Write-Warn "'$Requested' matched instance '$($partial[0])'."
        return $partial[0]
    }
    if ($partial.Count -gt 1) {
        throw "'$Requested' is ambiguous - it matches: $($partial -join ', ')"
    }

    throw "Instance '$Requested' not found. Available: $(($names | Sort-Object) -join ', ')"
}

function Set-PoolState {
    <#  Starts or stops a pool, skipping it when it is already in the desired state. #>
    param(
        [Parameter(Mandatory)] [object] $Pool,
        [Parameter(Mandatory)] [ValidateSet('start', 'stop')] [string] $Action
    )

    $desired = if ($Action -eq 'start') { 'Started' } else { 'Stopped' }

    if ($Pool.State -eq $desired) {
        Write-Skip "$($Pool.Name) (already $($desired.ToLower()))"
        return
    }

    if (-not $PSCmdlet.ShouldProcess($Pool.Name, "$Action application pool")) { return }

    $out = & $script:AppCmd $Action apppool "/apppool.name:$($Pool.Name)" 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Ok "$($Pool.Name) -> $desired"
    }
    else {
        # appcmd returns non-zero for benign races too, so surface the text rather than throwing.
        Write-Warn "$($Pool.Name) -> $($out -join ' ')"
    }
}

# --------------------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------------------

Assert-Elevated

$pools = @(Get-AppPool)

if ($List) {
    Show-Instances -Pools $pools
    Write-Host ''
    return
}

$target = Resolve-Instance -Pools $pools -Requested $Instance

$keep = @($pools | Where-Object { $_.IsSitecore -and $_.Instance -eq $target })

$stop = @($pools | Where-Object {
    -not $_.IsProtected -and
    -not ($_.IsSitecore -and $_.Instance -eq $target) -and
    ($_.IsSitecore -or $IncludeNonSitecorePools)
})

Write-Host ''
Write-Host "Switching to Sitecore instance '$target'" -ForegroundColor White
Write-Host ("  start : {0} pool(s)" -f $(if ($StopOnly) { 0 } else { $keep.Count }))
Write-Host ("  stop  : {0} pool(s)" -f $stop.Count)

Write-Section "Stopping other instances"
if (-not $stop) { Write-Skip 'nothing to stop' }
foreach ($p in ($stop | Sort-Object Name)) { Set-PoolState -Pool $p -Action 'stop' }

Write-Section "Starting '$target'"
if ($StopOnly) {
    Write-Skip '-StopOnly specified; not starting anything'
}
elseif (-not $keep) {
    Write-Warn "no pools found for '$target'"
}
else {
    foreach ($p in ($keep | Sort-Object Name)) { Set-PoolState -Pool $p -Action 'start' }
}

if (-not $WhatIfPreference) {
    Show-Instances -Pools @(Get-AppPool)
}

Write-Host ''
