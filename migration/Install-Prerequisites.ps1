#Requires -Version 5.1
<#
.SYNOPSIS
    Installs and checks the server prerequisites for Sitecore 10.x XP on the new server.

.DESCRIPTION
    1. Installs the IIS role and features listed in common\Prerequisites.psd1.
    2. Runs each installer found in -InstallersPath that isn't already installed
       (VC++ runtime, URL Rewrite, Web Deploy, ASP.NET Core 3.1 Hosting Bundle).
    3. Checks SQL Server: reachable, version, contained database authentication (turned on),
       mixed-mode authentication (turned on with -EnableSqlMixedMode, which restarts SQL Server).
    4. Prints a pass/fail summary. Exit code 1 if anything is missing.

    Install SQL Server 2019 or later yourself first (Developer edition is fine for a dev server),
    and download the installers into -InstallersPath.

.EXAMPLE
    .\Install-Prerequisites.ps1 -CheckOnly
    .\Install-Prerequisites.ps1 -EnableSqlMixedMode
#>
param(
    [string]$InstallersPath,
    [string]$SqlInstance = '.',
    [string]$MinimumSqlVersion = '15.0',
    [switch]$EnableSqlMixedMode,
    [switch]$CheckOnly
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'common\SitecoreMigration.psm1') -Force -DisableNameChecking
Assert-SmAdmin
if (-not $InstallersPath) { $InstallersPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'installers' }

$prereqs = Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot 'common\Prerequisites.psd1')
$summary = New-Object Collections.Generic.List[object]
function Add-Summary([string]$Item, [bool]$Ok, [string]$Detail) {
    $summary.Add([pscustomobject]@{ Result = $(if ($Ok) { 'OK' } else { 'MISSING' }); Item = $Item; Detail = $Detail })
}

$os = Get-CimInstance Win32_OperatingSystem
Write-SmLog "$($os.Caption) $($os.Version)" 'STEP'
if ($os.Caption -match '2022|2025') {
    Write-SmLog 'Sitecore 10.2 and earlier are not supported on this Windows Server version outside containers. It usually runs, but Sitecore Support may decline issues.' 'WARN'
}

# --- IIS role and features --------------------------------------------------------------------
Write-SmLog 'Windows features' 'STEP'
$missingFeatures = @()
foreach ($name in $prereqs.WindowsFeatures) {
    $f = Get-WindowsFeature -Name $name
    if (-not $f) { Add-Summary "Feature $name" $false 'Unknown on this Windows version'; continue }
    if (-not $f.Installed) { $missingFeatures += $name }
}
if ($missingFeatures.Count -gt 0 -and -not $CheckOnly) {
    Write-SmLog "Installing: $($missingFeatures -join ', ')"
    $r = Install-WindowsFeature -Name $missingFeatures -IncludeManagementTools
    if ($r.RestartNeeded -eq 'Yes') { Write-SmLog 'A restart is needed to finish the feature install. Restart, then run this script again.' 'WARN' }
    $missingFeatures = @($missingFeatures | Where-Object { -not (Get-WindowsFeature -Name $_).Installed })
}
Add-Summary 'IIS role and features' ($missingFeatures.Count -eq 0) $(if ($missingFeatures.Count) { 'Missing: ' + ($missingFeatures -join ', ') } else { "$($prereqs.WindowsFeatures.Count) features" })

# --- Installers -------------------------------------------------------------------------------
Write-SmLog "Installers (from $InstallersPath)" 'STEP'
$iisTouched = $false
foreach ($i in $prereqs.Installers) {
    $installed = $false
    if ($i.DetectRegistry) { $installed = Test-Path -Path $i.DetectRegistry }
    if ($i.DetectFile) { $installed = Test-Path -Path $i.DetectFile }
    if ($installed) { Add-Summary $i.Name $true 'Installed'; continue }
    if ($CheckOnly) { Add-Summary $i.Name $false "Not installed. Get it from $($i.Source)"; continue }

    $file = Get-ChildItem -Path (Join-Path $InstallersPath $i.File) -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
    if (-not $file) { Add-Summary $i.Name $false "Installer $($i.File) not found in $InstallersPath. Get it from $($i.Source)"; continue }

    Write-SmLog "Installing $($i.Name) from $($file.Name)"
    if ($i.Type -eq 'msi') {
        $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList "/i `"$($file.FullName)`" /qn /norestart $($i.Arguments)" -Wait -PassThru
    }
    else {
        $p = Start-Process -FilePath $file.FullName -ArgumentList $i.Arguments -Wait -PassThru
    }
    $ok = $p.ExitCode -in 0, 3010, 1641
    if ($p.ExitCode -in 3010, 1641) { Write-SmLog "$($i.Name) asks for a restart." 'WARN' }
    Add-Summary $i.Name $ok "Installer exit code $($p.ExitCode)"
    $iisTouched = $true
}

foreach ($mod in 'AspNetCoreModuleV2', 'AspNetCoreModule') {
    $ancm = Test-SmAspNetCoreModule -Name $mod
    Add-Summary "ASP.NET Core Module ($mod)" $ancm $(if ($ancm) { 'Registered' } else { 'Missing: (re)install the Hosting Bundles after IIS' })
}
if ($iisTouched) { & iisreset.exe /noforce | Out-Null }

# --- .NET Framework ---------------------------------------------------------------------------
$release = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -Name Release -ErrorAction SilentlyContinue).Release
Add-Summary '.NET Framework 4.8 or later' ($release -ge 528040) "Release $release"

# --- SQL Server -------------------------------------------------------------------------------
Write-SmLog "SQL Server ($SqlInstance)" 'STEP'
try {
    $sql = Get-SmSqlServerInfo -Instance $SqlInstance
    Add-Summary 'SQL Server version' ([version]$sql.Version -ge [version]$MinimumSqlVersion) "$($sql.Version) $($sql.Edition) (need $MinimumSqlVersion or later)"

    if (-not $sql.ContainedAuth -and -not $CheckOnly) { Enable-SmSqlContainedAuth -Instance $SqlInstance; $sql = Get-SmSqlServerInfo -Instance $SqlInstance }
    Add-Summary 'Contained database authentication' $sql.ContainedAuth $(if ($sql.ContainedAuth) { 'On' } else { 'Off' })

    if ($sql.WindowsAuthOnly -and $EnableSqlMixedMode -and -not $CheckOnly) {
        Invoke-SmSql -Instance $SqlInstance -Query "EXEC xp_instance_regwrite N'HKEY_LOCAL_MACHINE', N'Software\Microsoft\MSSQLServer\MSSQLServer', N'LoginMode', REG_DWORD, 2" | Out-Null
        $svcName = 'MSSQLSERVER'
        if ($SqlInstance -match '\\(.+)$') { $svcName = 'MSSQL$' + $matches[1] }
        Write-SmLog "Restarting $svcName to switch to mixed-mode authentication" 'WARN'
        Restart-Service -Name $svcName -Force
        Start-Sleep -Seconds 5
        $sql = Get-SmSqlServerInfo -Instance $SqlInstance
    }
    Add-Summary 'Mixed-mode authentication' (-not $sql.WindowsAuthOnly) $(if ($sql.WindowsAuthOnly) { 'Windows only: rerun with -EnableSqlMixedMode' } else { 'On' })
}
catch { Add-Summary 'SQL Server' $false "Can't connect to $SqlInstance : $($_.Exception.Message)" }

# --- Summary ----------------------------------------------------------------------------------
Write-Host ''
Write-Host ($summary | Format-Table -AutoSize -Wrap | Out-String -Width 220)
$missing = @($summary | Where-Object { $_.Result -ne 'OK' }).Count
if ($missing -gt 0) { Write-SmLog "$missing prerequisite(s) still missing." 'ERROR'; exit 1 }
Write-SmLog 'All prerequisites are in place.' 'OK'
exit 0
