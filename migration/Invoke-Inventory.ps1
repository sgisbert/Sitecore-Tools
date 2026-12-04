#Requires -Version 5.1
<#
.SYNOPSIS
    Read-only dry run: shows everything Export-Project.ps1 would take for a project.

.EXAMPLE
    .\Invoke-Inventory.ps1 -Project Contoso
    .\Invoke-Inventory.ps1 -Project Contoso -OutFile C:\Migration\bundle\Contoso-inventory.txt
#>
param(
    [Parameter(Mandatory)][string]$Project,
    [string]$OutFile
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'common\SitecoreMigration.psm1') -Force -DisableNameChecking
Assert-SmAdmin

$config = Get-SmProjectConfig -Project $Project -ScriptsRoot $PSScriptRoot
Write-SmLog "Inventory for $Project on $env:COMPUTERNAME (read-only)" 'STEP'
$plan = Get-SmProjectPlan -Config $config

$report = New-Object Text.StringBuilder
function Add-Section([string]$Title, $Data) {
    [void]$report.AppendLine('')
    [void]$report.AppendLine("== $Title ==")
    if ($null -eq $Data -or @($Data).Count -eq 0) { [void]$report.AppendLine('(none)'); return }
    [void]$report.AppendLine(($Data | Format-Table -AutoSize -Wrap | Out-String -Width 220).TrimEnd())
}

Add-Section 'IIS sites' ($plan.Sites | Select-Object Name, Role, @{ n = 'AppPool'; e = { $_.AppPool.Name } }, @{ n = 'Identity'; e = { $_.AppPool.IdentityType } }, Path)
Add-Section 'Host names (hosts file)' ($plan.Hostnames | ForEach-Object { [pscustomobject]@{ Host = $_ } })
Add-Section 'HTTPS certificate bindings (http.sys)' ($plan.SslBindings | Select-Object Endpoint, Thumbprint, Store)
Add-Section 'Certificates' ($plan.Certificates | Select-Object Store, Thumbprint, Subject, @{ n = 'Key'; e = { if ($_.WithPrivateKey) { if ($_.Exportable -eq $false) { 'NOT exportable' } else { 'exportable' } } else { '-' } } }, @{ n = 'GrantKeyTo'; e = { $_.GrantTo -join ', ' } }, @{ n = 'Why'; e = { $_.Reasons -join '; ' } })
Add-Section 'Windows services' ($plan.Services | Select-Object Name, StartName, StartMode)
Add-Section "SQL databases on $($plan.Sql.Instance) (SQL $($plan.Sql.Server.Version), $($plan.Sql.Server.Edition), contained auth = $($plan.Sql.Server.ContainedAuth))" $plan.Sql.Databases
Add-Section 'SQL server logins mapped into those databases' ($plan.Sql.Logins | Select-Object Name, Type, @{ n = 'Databases'; e = { $_.Databases -join ', ' } })
if ($plan.Solr) {
    Add-Section "Solr $($plan.Solr.ServiceName) ($($plan.Solr.Root), port $($plan.Solr.Port), runs as $($plan.Solr.Service.StartName))" $plan.Solr.Cores
}
Add-Section 'Folders to copy' ($plan.Folders | ForEach-Object { [pscustomobject]@{ Source = $_.Source; SizeMB = (Get-SmFolderSizeMB -Path $_.Source -ExcludeDirs $config.FolderExcludeDirs) } })
Add-Section 'Warnings' ($plan.Warnings | ForEach-Object { [pscustomobject]@{ Warning = $_ } })

$text = $report.ToString()
Write-Host $text
if ($OutFile) {
    $dir = Split-Path -Path $OutFile -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Set-Content -LiteralPath $OutFile -Value $text -Encoding UTF8
    Write-SmLog "Saved to $OutFile" 'OK'
}
