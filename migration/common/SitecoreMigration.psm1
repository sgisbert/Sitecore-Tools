#Requires -Version 5.1
<#
    SitecoreMigration.psm1

    Reusable functions to move a Sitecore XP instance (IIS sites, SQL databases, certificates,
    Windows services, Solr cores) from one Windows server to another, keeping the same paths,
    host names and certificate thumbprints. Everything project-specific lives in
    projects\<Project>\project.psd1; nothing in this module names a project.

    Works in Windows PowerShell 5.1 (preferred) and PowerShell 7 on Windows. Run elevated.
#>

$ErrorActionPreference = 'Stop'

$script:LogFile = $null
$script:AppCmd = Join-Path $env:windir 'System32\inetsrv\appcmd.exe'
$script:IisSslAppId = '{4dc3e181-e14b-4a21-b022-59fc669b0914}'
# Folders skipped when scanning a web root for config files (large, static or runtime-only).
$script:ConfigScanExclude = '\\(sitecore\\shell|sitecore\\login|sitecore modules\\shell|temp|node_modules|App_Data\\(logs|MediaCache|packages|Diagnostics|debug|viewstate|Submit Queue|Unicorn|serialization))(\\|$)'

#region Logging and general helpers

function Start-SmLog {
    param([Parameter(Mandatory)][string]$Path)
    $dir = Split-Path -Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $script:LogFile = $Path
}

function Write-SmLog {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'OK', 'STEP')][string]$Level = 'INFO'
    )
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    $colour = @{ INFO = 'Gray'; WARN = 'Yellow'; ERROR = 'Red'; OK = 'Green'; STEP = 'Cyan' }[$Level]
    Write-Host $line -ForegroundColor $colour
    if ($script:LogFile) { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 }
}

function Assert-SmAdmin {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this script from an elevated PowerShell session (Run as administrator).'
    }
}

function Test-SmLike {
    param([string]$Value, [string[]]$Patterns)
    foreach ($p in $Patterns) { if ($Value -like $p) { return $true } }
    return $false
}

function ConvertTo-SmFileName {
    param([Parameter(Mandatory)][string]$Name)
    return ($Name -replace '[\\/:*?"<>|\s]', '_')
}

function Read-SmPassword {
    param([Parameter(Mandatory)][string]$Prompt, [switch]$Verify)
    $first = Read-Host -Prompt $Prompt -AsSecureString
    if ($Verify) {
        $second = Read-Host -Prompt 'Type it again to confirm' -AsSecureString
        $a = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($first))
        $b = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($second))
        if ($a -ne $b) { throw 'The passwords do not match.' }
        if ($a.Length -lt 8) { throw 'Use a password of at least 8 characters.' }
    }
    return $first
}

function Get-SmProjectConfig {
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$ScriptsRoot)
    $path = Join-Path $ScriptsRoot "projects\$Project\project.psd1"
    if (-not (Test-Path -LiteralPath $path)) { throw "Project config not found: $path" }
    $cfg = Import-PowerShellDataFile -Path $path
    if (-not $cfg.ContainsKey('Sql')) { $cfg.Sql = @{} }
    if (-not $cfg.Sql.Instance) { $cfg.Sql.Instance = '.' }
    if (-not $cfg.ContainsKey('FolderExcludeDirs')) { $cfg.FolderExcludeDirs = @() }
    if (-not $cfg.ContainsKey('ExtraFolders')) { $cfg.ExtraFolders = @() }
    if (-not $cfg.ContainsKey('Solr')) { $cfg.Solr = $null }
    return $cfg
}

function Get-SmBundlePath {
    # BundleRoot defaults to <scripts parent>\bundle, i.e. C:\Migration\bundle.
    param([string]$BundleRoot, [Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$ScriptsRoot)
    if (-not $BundleRoot) { $BundleRoot = Join-Path (Split-Path $ScriptsRoot -Parent) 'bundle' }
    return (Join-Path $BundleRoot $Project)
}

function Test-SmAspNetCoreModule {
    # True when the named ASP.NET Core Module is registered in IIS (installed by a Hosting Bundle after IIS).
    # AspNetCoreModuleV2 comes with the 2.2+ bundles; AspNetCoreModule (V1) with the 2.1 bundle.
    param([string]$Name = 'AspNetCoreModuleV2')
    $appHost = Join-Path $env:windir 'System32\inetsrv\config\applicationHost.config'
    if (-not (Test-Path -LiteralPath $appHost)) { return $false }
    return [bool](Select-String -LiteralPath $appHost -Pattern "name=`"$Name`"" -SimpleMatch -Quiet)
}

#endregion

#region SQL Server

function Invoke-SmSql {
    param(
        [string]$Instance = '.',
        [Parameter(Mandatory)][string]$Query,
        [string]$Database = 'master',
        [int]$Timeout = 0
    )
    $cs = "Server=$Instance;Database=$Database;Integrated Security=SSPI;TrustServerCertificate=True;Application Name=SitecoreMigration"
    $conn = New-Object System.Data.SqlClient.SqlConnection $cs
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Query
        $cmd.CommandTimeout = $Timeout
        $adapter = New-Object System.Data.SqlClient.SqlDataAdapter $cmd
        $ds = New-Object System.Data.DataSet
        [void]$adapter.Fill($ds)
        foreach ($t in $ds.Tables) { foreach ($r in $t.Rows) { $r } }
    }
    finally { $conn.Dispose() }
}

function ConvertTo-SmSqlName { param([string]$Name) return '[' + $Name.Replace(']', ']]') + ']' }
function ConvertTo-SmSqlString { param([string]$Value) return "N'" + $Value.Replace("'", "''") + "'" }

function Get-SmSqlServerInfo {
    param([string]$Instance = '.')
    $r = Invoke-SmSql -Instance $Instance -Query @"
SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128)) AS Version,
       CAST(SERVERPROPERTY('Edition') AS nvarchar(256)) AS Edition,
       CAST(SERVERPROPERTY('IsIntegratedSecurityOnly') AS int) AS WindowsAuthOnly,
       CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS nvarchar(4000)) AS DataPath,
       CAST(SERVERPROPERTY('InstanceDefaultLogPath') AS nvarchar(4000)) AS LogPath,
       CAST(SERVERPROPERTY('InstanceDefaultBackupPath') AS nvarchar(4000)) AS BackupPath,
       (SELECT CAST(value_in_use AS int) FROM sys.configurations WHERE name = 'contained database authentication') AS ContainedAuth
"@
    return [pscustomobject]@{
        Version         = $r.Version
        Edition         = $r.Edition
        WindowsAuthOnly = ($r.WindowsAuthOnly -eq 1)
        DataPath        = $r.DataPath
        LogPath         = $r.LogPath
        BackupPath      = $r.BackupPath
        ContainedAuth   = ($r.ContainedAuth -eq 1)
    }
}

function Enable-SmSqlContainedAuth {
    param([string]$Instance = '.')
    Invoke-SmSql -Instance $Instance -Query "EXEC sp_configure 'contained database authentication', 1; RECONFIGURE;" | Out-Null
}

function Get-SmSqlDatabases {
    param([string]$Instance = '.', [Parameter(Mandatory)][string[]]$Patterns)
    $rows = Invoke-SmSql -Instance $Instance -Query @"
SELECT d.name AS Name, d.state_desc AS State, CAST(SUM(CAST(f.size AS bigint)) * 8 / 1024 AS int) AS SizeMB
FROM sys.databases d JOIN sys.master_files f ON f.database_id = d.database_id
GROUP BY d.name, d.state_desc
"@
    $rows | Where-Object { Test-SmLike -Value $_.Name -Patterns $Patterns } | Sort-Object Name | ForEach-Object {
        [pscustomobject]@{ Name = $_.Name; State = $_.State; SizeMB = $_.SizeMB }
    }
}

function Get-SmSqlLogins {
    # Server logins mapped to users in the given databases (contained users need no login).
    param([string]$Instance = '.', [Parameter(Mandatory)][string[]]$Databases)
    $logins = @{}
    foreach ($db in $Databases) {
        $q = "SELECT sp.name AS LoginName, sp.type AS LoginType FROM $(ConvertTo-SmSqlName $db).sys.database_principals dp " +
             "JOIN sys.server_principals sp ON sp.sid = dp.sid " +
             "WHERE dp.principal_id > 4 AND dp.type IN ('S','U','G') AND sp.name NOT LIKE '##%' AND sp.name <> 'sa'"
        foreach ($r in (Invoke-SmSql -Instance $Instance -Query $q)) {
            if (-not $logins.ContainsKey($r.LoginName)) {
                $logins[$r.LoginName] = [pscustomobject]@{ Name = $r.LoginName; Type = ([string]$r.LoginType).Trim(); Databases = @() }
            }
            $logins[$r.LoginName].Databases += $db
        }
    }
    $logins.Values | Sort-Object Name
}

function Get-SmSqlOrphanUsers {
    param([string]$Instance = '.', [Parameter(Mandatory)][string[]]$Databases)
    foreach ($db in $Databases) {
        $q = "SELECT dp.name AS UserName FROM $(ConvertTo-SmSqlName $db).sys.database_principals dp " +
             "LEFT JOIN sys.server_principals sp ON sp.sid = dp.sid " +
             "WHERE dp.type IN ('S','U','G') AND dp.principal_id > 4 AND dp.authentication_type = 1 AND sp.sid IS NULL"
        foreach ($r in (Invoke-SmSql -Instance $Instance -Query $q)) {
            [pscustomobject]@{ Database = $db; User = $r.UserName }
        }
    }
}

function Export-SmSqlLogins {
    # Writes SQL logins with their SID and password hash (never the password). Treat the file as a secret.
    param([string]$Instance = '.', [object[]]$Logins, [Parameter(Mandatory)][string]$Path)
    $defs = @()
    foreach ($l in $Logins) {
        if ($l.Type -eq 'S') {
            $r = Invoke-SmSql -Instance $Instance -Query ("SELECT CONVERT(varchar(512), CAST(LOGINPROPERTY(name, 'PasswordHash') AS varbinary(256)), 1) AS Hash, " +
                "CONVERT(varchar(256), sid, 1) AS Sid, default_database_name AS DefaultDb, " +
                "CAST(is_policy_checked AS int) AS PolicyChecked, CAST(is_expiration_checked AS int) AS ExpirationChecked " +
                "FROM sys.sql_logins WHERE name = $(ConvertTo-SmSqlString $l.Name)")
            $defs += [pscustomobject]@{
                Name = $l.Name; Type = 'S'; Hash = $r.Hash; Sid = $r.Sid; DefaultDatabase = $r.DefaultDb
                CheckPolicy = ($r.PolicyChecked -eq 1); CheckExpiration = ($r.ExpirationChecked -eq 1)
            }
        }
        else {
            $defs += [pscustomobject]@{ Name = $l.Name; Type = $l.Type; Hash = $null; Sid = $null; DefaultDatabase = 'master'; CheckPolicy = $false; CheckExpiration = $false }
        }
    }
    ConvertTo-Json -InputObject @($defs) -Depth 3 | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Import-SmSqlLogins {
    param([string]$Instance = '.', [Parameter(Mandatory)][string]$Path)
    $defs = @(Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
    foreach ($d in $defs) {
        if (Invoke-SmSql -Instance $Instance -Query "SELECT 1 AS X FROM sys.server_principals WHERE name = $(ConvertTo-SmSqlString $d.Name)") {
            Write-SmLog "SQL login [$($d.Name)] already exists; left as it is. Check its SID matches if users show as orphaned." 'WARN'
            continue
        }
        if ($d.Type -eq 'S') {
            $defaultDb = 'master'
            if ($d.DefaultDatabase -and (Invoke-SmSql -Instance $Instance -Query "SELECT 1 AS X FROM sys.databases WHERE name = $(ConvertTo-SmSqlString $d.DefaultDatabase)")) {
                $defaultDb = $d.DefaultDatabase
            }
            $policy = 'OFF'; if ($d.CheckPolicy) { $policy = 'ON' }
            $expiry = 'OFF'; if ($d.CheckExpiration) { $expiry = 'ON' }
            Invoke-SmSql -Instance $Instance -Query ("CREATE LOGIN $(ConvertTo-SmSqlName $d.Name) WITH PASSWORD = $($d.Hash) HASHED, SID = $($d.Sid), " +
                "DEFAULT_DATABASE = $(ConvertTo-SmSqlName $defaultDb), CHECK_POLICY = $policy, CHECK_EXPIRATION = $expiry") | Out-Null
            Write-SmLog "Created SQL login [$($d.Name)] with its original SID." 'OK'
        }
        else {
            Write-SmLog "Windows login [$($d.Name)] was not recreated: local accounts and groups don't exist on the new machine. Create it by hand if it's still needed." 'WARN'
        }
    }
}

function Backup-SmSqlDatabases {
    # Copy-only backups (they don't disturb the source's backup chain), staged locally then moved to the bundle.
    param([string]$Instance = '.', [Parameter(Mandatory)][string[]]$Databases, [Parameter(Mandatory)][string]$Destination, [switch]$NoCompression)
    $info = Get-SmSqlServerInfo -Instance $Instance
    $stage = Join-Path $info.BackupPath 'SitecoreMigration'
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    $options = 'COPY_ONLY, INIT, CHECKSUM'
    if (-not $NoCompression) { $options += ', COMPRESSION' }
    foreach ($db in $Databases) {
        $staged = Join-Path $stage "$db.bak"
        Write-SmLog "Backing up [$db]"
        Invoke-SmSql -Instance $Instance -Query "BACKUP DATABASE $(ConvertTo-SmSqlName $db) TO DISK = $(ConvertTo-SmSqlString $staged) WITH $options" | Out-Null
        Move-Item -LiteralPath $staged -Destination (Join-Path $Destination "$db.bak") -Force
    }
    Remove-Item -LiteralPath $stage -Force -ErrorAction SilentlyContinue
}

function Restore-SmSqlDatabases {
    # Restores each <db>.bak into the instance's default data and log folders.
    param([string]$Instance = '.', [Parameter(Mandatory)][string]$SourceDir, [Parameter(Mandatory)][string[]]$Databases, [switch]$Force)
    $info = Get-SmSqlServerInfo -Instance $Instance
    $stage = Join-Path $info.BackupPath 'SitecoreMigration'
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    foreach ($db in $Databases) {
        $exists = [bool](Invoke-SmSql -Instance $Instance -Query "SELECT 1 AS X FROM sys.databases WHERE name = $(ConvertTo-SmSqlString $db)")
        if ($exists -and -not $Force) { Write-SmLog "Database [$db] already exists; skipped (use -Force to overwrite it)." 'WARN'; continue }
        $staged = Join-Path $stage "$db.bak"
        Copy-Item -LiteralPath (Join-Path $SourceDir "$db.bak") -Destination $staged -Force
        $files = Invoke-SmSql -Instance $Instance -Query "RESTORE FILELISTONLY FROM DISK = $(ConvertTo-SmSqlString $staged)"
        $with = @()
        foreach ($f in $files) {
            $dir = $info.DataPath
            if ($f.Type -eq 'L') { $dir = $info.LogPath }
            $target = Join-Path $dir ([IO.Path]::GetFileName($f.PhysicalName))
            $with += "MOVE $(ConvertTo-SmSqlString $f.LogicalName) TO $(ConvertTo-SmSqlString $target)"
        }
        $with += 'CHECKSUM'
        if ($exists) {
            $with += 'REPLACE'
            Invoke-SmSql -Instance $Instance -Query "ALTER DATABASE $(ConvertTo-SmSqlName $db) SET SINGLE_USER WITH ROLLBACK IMMEDIATE" | Out-Null
        }
        Write-SmLog "Restoring [$db]"
        Invoke-SmSql -Instance $Instance -Query "RESTORE DATABASE $(ConvertTo-SmSqlName $db) FROM DISK = $(ConvertTo-SmSqlString $staged) WITH $($with -join ', ')" | Out-Null
        if ($exists) { Invoke-SmSql -Instance $Instance -Query "ALTER DATABASE $(ConvertTo-SmSqlName $db) SET MULTI_USER" | Out-Null }
        Remove-Item -LiteralPath $staged -Force
    }
    Remove-Item -LiteralPath $stage -Force -ErrorAction SilentlyContinue
}

#endregion

#region IIS

function Invoke-SmAppCmd {
    param([Parameter(Mandatory)][string[]]$Arguments, [string]$InputText, [switch]$AllowFailure)
    $psi = New-Object Diagnostics.ProcessStartInfo $script:AppCmd
    $psi.Arguments = ($Arguments | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = [bool]$InputText
    $p = [Diagnostics.Process]::Start($psi)
    if ($InputText) { $p.StandardInput.Write($InputText); $p.StandardInput.Close() }
    $out = $p.StandardOutput.ReadToEnd()
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    if ($p.ExitCode -ne 0) {
        if ($AllowFailure) { return $null }
        throw "appcmd $($psi.Arguments) failed (exit $($p.ExitCode)): $out $err"
    }
    return $out
}

function Test-SmIisObject {
    param([ValidateSet('site', 'apppool')][string]$Type, [Parameter(Mandatory)][string]$Name)
    $out = Invoke-SmAppCmd -Arguments @('list', $Type, "/$Type.name:$Name") -AllowFailure
    return [bool]($out -and $out.Trim())
}

function Get-SmIisAppPoolState {
    param([Parameter(Mandatory)][string]$Name)
    $out = Invoke-SmAppCmd -Arguments @('list', 'apppool', "/apppool.name:$Name", '/text:state') -AllowFailure
    if (-not $out) { return 'Missing' }
    return $out.Trim()
}

function Get-SmIisSite {
    param([Parameter(Mandatory)][string]$Name)
    $raw = Invoke-SmAppCmd -Arguments @('list', 'site', "/site.name:$Name", '/config', '/xml') -AllowFailure
    if (-not $raw) { throw "IIS site '$Name' not found." }
    $xml = [xml]$raw
    $site = $xml.SelectSingleNode('/appcmd/SITE/site')
    if (-not $site) { throw "IIS site '$Name' not found." }
    $rootApp = $site.SelectSingleNode("application[@path='/']")
    $pool = $rootApp.GetAttribute('applicationPool')
    if (-not $pool) {
        $defaults = $site.SelectSingleNode('applicationDefaults')
        if ($defaults) { $pool = $defaults.GetAttribute('applicationPool') }
        if (-not $pool) { $pool = 'DefaultAppPool' }
    }
    $vdir = $rootApp.SelectSingleNode("virtualDirectory[@path='/']")
    $bindings = @()
    foreach ($b in $site.SelectNodes('bindings/binding')) {
        $info = $b.GetAttribute('bindingInformation')
        $parts = $info.Split(':')
        $hostName = ''
        if ($parts.Count -ge 3) { $hostName = ($parts[2..($parts.Count - 1)] -join ':') }
        $port = 0
        if ($parts.Count -ge 2) { [void][int]::TryParse($parts[1], [ref]$port) }
        $bindings += [pscustomobject]@{ Protocol = $b.GetAttribute('protocol'); Ip = $parts[0]; Port = $port; Host = $hostName; SslFlags = $b.GetAttribute('sslFlags') }
    }
    return [pscustomobject]@{
        Name     = $Name
        Id       = $site.GetAttribute('id')
        AppPool  = $pool
        Path     = [Environment]::ExpandEnvironmentVariables($vdir.GetAttribute('physicalPath'))
        Bindings = $bindings
        Xml      = $xml
    }
}

function Get-SmIisAppPool {
    param([Parameter(Mandatory)][string]$Name)
    $raw = Invoke-SmAppCmd -Arguments @('list', 'apppool', "/apppool.name:$Name", '/config', '/xml') -AllowFailure
    if (-not $raw) { throw "IIS app pool '$Name' not found." }
    $xml = [xml]$raw
    $pm = $xml.SelectSingleNode('/appcmd/APPPOOL/add/processModel')
    $identityType = 'ApplicationPoolIdentity'; $userName = ''
    if ($pm) {
        if ($pm.GetAttribute('identityType')) { $identityType = $pm.GetAttribute('identityType') }
        $userName = $pm.GetAttribute('userName')
    }
    # Never carry app pool passwords into the bundle.
    foreach ($n in $xml.SelectNodes('//processModel')) { $n.RemoveAttribute('password') }
    return [pscustomobject]@{ Name = $Name; IdentityType = $identityType; UserName = $userName; Xml = $xml }
}

function Get-SmAppPoolAclIdentity {
    param([Parameter(Mandatory)]$AppPool)
    switch ($AppPool.IdentityType) {
        'ApplicationPoolIdentity' { return "IIS AppPool\$($AppPool.Name)" }
        'LocalService' { return '*S-1-5-19' }
        'NetworkService' { return '*S-1-5-20' }
        'LocalSystem' { return $null }
        default { return $AppPool.UserName }
    }
}

function Import-SmIisAppPool {
    param([Parameter(Mandatory)][string]$XmlPath)
    $xml = [xml](Get-Content -LiteralPath $XmlPath -Raw)
    $name = $xml.SelectSingleNode('/appcmd/APPPOOL').GetAttribute('APPPOOL.NAME')
    if (Test-SmIisObject -Type apppool -Name $name) { Write-SmLog "App pool $name already exists; left as it is." 'WARN'; return }
    Invoke-SmAppCmd -Arguments @('add', 'apppool', '/in') -InputText $xml.OuterXml | Out-Null
    Write-SmLog "Created app pool $name" 'OK'
}

function Import-SmIisSite {
    param([Parameter(Mandatory)][string]$XmlPath)
    $xml = [xml](Get-Content -LiteralPath $XmlPath -Raw)
    $wrapper = $xml.SelectSingleNode('/appcmd/SITE')
    $site = $wrapper.SelectSingleNode('site')
    $name = $site.GetAttribute('name')
    if (Test-SmIisObject -Type site -Name $name) { Write-SmLog "Site $name already exists; left as it is." 'WARN'; return }
    $used = @()
    $all = Invoke-SmAppCmd -Arguments @('list', 'site', '/xml') -AllowFailure
    if ($all) { $used = @(([xml]$all).SelectNodes('/appcmd/SITE') | ForEach-Object { [int]$_.GetAttribute('SITE.ID') }) }
    $id = [int]$site.GetAttribute('id')
    if ($used -contains $id) {
        $newId = ([int](($used | Measure-Object -Maximum).Maximum)) + 1
        Write-SmLog "Site id $id is taken on this server; $name gets id $newId." 'WARN'
        $site.SetAttribute('id', [string]$newId)
        $wrapper.SetAttribute('SITE.ID', [string]$newId)
    }
    Invoke-SmAppCmd -Arguments @('add', 'site', '/in') -InputText $xml.OuterXml | Out-Null
    Write-SmLog "Created site $name" 'OK'
}

function Start-SmIisSite {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$AppPool)
    Invoke-SmAppCmd -Arguments @('start', 'apppool', "/apppool.name:$AppPool") -AllowFailure | Out-Null
    Invoke-SmAppCmd -Arguments @('start', 'site', "/site.name:$Name") -AllowFailure | Out-Null
}

function Stop-SmIisSite {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$AppPool)
    Invoke-SmAppCmd -Arguments @('stop', 'site', "/site.name:$Name") -AllowFailure | Out-Null
    Invoke-SmAppCmd -Arguments @('stop', 'apppool', "/apppool.name:$AppPool") -AllowFailure | Out-Null
}

function Get-SmSslBindings {
    # Parses 'netsh http show sslcert' (English output).
    $list = @()
    $cur = $null
    foreach ($line in (& netsh.exe http show sslcert)) {
        if ($line -match '^\s*(Hostname:port|IP:port|Central Certificate Store)\s*:\s*(.+)$') {
            if ($cur) { $list += [pscustomobject]$cur }
            $cur = @{ Kind = $matches[1]; Endpoint = $matches[2].Trim(); Thumbprint = $null; Store = 'MY' }
            continue
        }
        if ($cur -and $line -match '^\s*Certificate Hash\s*:\s*(.+)$') { $cur.Thumbprint = $matches[1].Trim().ToUpper() }
        if ($cur -and $line -match '^\s*Certificate Store Name\s*:\s*(.+)$') { $cur.Store = $matches[1].Trim() }
    }
    if ($cur) { $list += [pscustomobject]$cur }
    return $list
}

function Set-SmSslBinding {
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Endpoint, [Parameter(Mandatory)][string]$Thumbprint, [string]$Store = 'MY', [switch]$NegotiateClientCert)
    $key = 'hostnameport'
    if ($Kind -eq 'IP:port') { $key = 'ipport' }
    $extra = @()
    # TLS 1.3 (Server 2022+) can't ask for a client certificate after the handshake, so xConnect must ask during it.
    if ($NegotiateClientCert) { $extra += 'clientcertnegotiation=enable' }
    & netsh.exe http delete sslcert "$key=$Endpoint" | Out-Null
    $out = & netsh.exe http add sslcert "$key=$Endpoint" "certhash=$Thumbprint" "certstorename=$Store" "appid=$($script:IisSslAppId)" @extra
    if ($LASTEXITCODE -ne 0) { throw "netsh could not bind $Thumbprint to $Endpoint : $out" }
}

#endregion

#region Certificates

function Get-SmConfigFiles {
    param([Parameter(Mandatory)][string]$Root)
    Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { ($_.Extension -in '.config', '.xml', '.json') -and $_.Length -lt 5MB -and $_.FullName -notmatch $script:ConfigScanExclude }
}

function Find-SmConfigThumbprints {
    # Returns @{ THUMBPRINT = @(files) } for every 40-hex-character value in the root's config files.
    # Only the thumbprints are returned, never the surrounding file content.
    param([Parameter(Mandatory)][string]$Root)
    $hits = @{}
    foreach ($f in (Get-SmConfigFiles -Root $Root)) {
        foreach ($m in (Select-String -LiteralPath $f.FullName -Pattern '(?<![0-9A-Fa-f])[0-9A-Fa-f]{40}(?![0-9A-Fa-f])' -AllMatches)) {
            foreach ($v in $m.Matches) {
                $t = $v.Value.ToUpper()
                if (-not $hits.ContainsKey($t)) { $hits[$t] = @() }
                if ($hits[$t] -notcontains $f.FullName) { $hits[$t] += $f.FullName }
            }
        }
    }
    return $hits
}

function Find-SmTextInConfigFiles {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Text)
    Get-SmConfigFiles -Root $Root | Where-Object { Select-String -LiteralPath $_.FullName -Pattern $Text -SimpleMatch -Quiet } | ForEach-Object { $_.FullName }
}

function Get-SmCertificate {
    param([Parameter(Mandatory)][string]$Thumbprint, [string]$Store = 'My')
    return (Get-Item -LiteralPath "Cert:\LocalMachine\$Store\$Thumbprint" -ErrorAction SilentlyContinue)
}

function Get-SmIssuerChain {
    # Issuers of a certificate (leaf excluded) that are present in LocalMachine\Root or \CA.
    param([Parameter(Mandatory)]$Certificate)
    $chain = New-Object Security.Cryptography.X509Certificates.X509Chain
    $chain.ChainPolicy.RevocationMode = [Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
    [void]$chain.Build($Certificate)
    $result = @()
    foreach ($e in ($chain.ChainElements | Select-Object -Skip 1)) {
        $t = $e.Certificate.Thumbprint
        $store = $null
        if (Test-Path -LiteralPath "Cert:\LocalMachine\Root\$t") { $store = 'Root' }
        elseif (Test-Path -LiteralPath "Cert:\LocalMachine\CA\$t") { $store = 'CA' }
        if ($store) { $result += [pscustomobject]@{ Thumbprint = $t; Subject = $e.Certificate.Subject; Store = $store } }
    }
    return $result
}

function Get-SmPrivateKeyInfo {
    param([Parameter(Mandatory)]$Certificate)
    $info = [pscustomobject]@{ HasKey = $Certificate.HasPrivateKey; Exportable = $null; KeyPath = $null }
    if (-not $Certificate.HasPrivateKey) { return $info }
    try {
        $key = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($Certificate)
        if ($key -is [Security.Cryptography.RSACng]) {
            $policy = $key.Key.ExportPolicy
            $info.Exportable = [bool]($policy -band [Security.Cryptography.CngExportPolicies]::AllowExport) -or [bool]($policy -band [Security.Cryptography.CngExportPolicies]::AllowPlaintextExport)
            $name = $key.Key.UniqueName
            foreach ($dir in @("$env:ProgramData\Microsoft\Crypto\Keys", "$env:ProgramData\Microsoft\Crypto\RSA\MachineKeys")) {
                $p = Join-Path $dir $name
                if (Test-Path -LiteralPath $p) { $info.KeyPath = $p; break }
            }
        }
        elseif ($key -is [Security.Cryptography.RSACryptoServiceProvider]) {
            $info.Exportable = $key.CspKeyContainerInfo.Exportable
            $p = Join-Path "$env:ProgramData\Microsoft\Crypto\RSA\MachineKeys" $key.CspKeyContainerInfo.UniqueKeyContainerName
            if (Test-Path -LiteralPath $p) { $info.KeyPath = $p }
        }
    }
    catch { }
    return $info
}

function Grant-SmPrivateKeyRead {
    param([Parameter(Mandatory)][string]$Thumbprint, [string[]]$Identities)
    $cert = Get-SmCertificate -Thumbprint $Thumbprint -Store My
    if (-not $cert) { Write-SmLog "Certificate $Thumbprint is not in LocalMachine\My; no key permissions set." 'WARN'; return }
    $info = Get-SmPrivateKeyInfo -Certificate $cert
    if (-not $info.KeyPath) { Write-SmLog "Couldn't find the private key file for $($cert.Subject) ($Thumbprint). Grant read access by hand in certlm.msc (Manage Private Keys)." 'WARN'; return }
    foreach ($id in $Identities) {
        if (-not $id) { continue }
        $out = & icacls.exe $info.KeyPath /grant "${id}:R"
        if ($LASTEXITCODE -ne 0) { throw "icacls could not grant $id read access to the key of $Thumbprint : $out" }
        Write-SmLog "Granted $id read access to the private key of $($cert.Subject)" 'OK'
    }
}

function Export-SmCertificateFile {
    param([Parameter(Mandatory)]$Certificate, [Parameter(Mandatory)][string]$Path, [switch]$WithPrivateKey, [Security.SecureString]$Password)
    if ($WithPrivateKey) {
        Export-PfxCertificate -Cert $Certificate -FilePath $Path -Password $Password -ChainOption EndEntityCertOnly | Out-Null
    }
    else {
        Export-Certificate -Cert $Certificate -FilePath $Path -Type CERT | Out-Null
    }
}

function Import-SmCertificateFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Store, [Parameter(Mandatory)][string]$Thumbprint, [Security.SecureString]$Password)
    if (Test-Path -LiteralPath "Cert:\LocalMachine\$Store\$Thumbprint") { Write-SmLog "Certificate $Thumbprint already in LocalMachine\$Store" 'INFO'; return }
    if ($Path -like '*.pfx') {
        Import-PfxCertificate -FilePath $Path -CertStoreLocation "Cert:\LocalMachine\$Store" -Password $Password -Exportable | Out-Null
    }
    else {
        Import-Certificate -FilePath $Path -CertStoreLocation "Cert:\LocalMachine\$Store" | Out-Null
    }
    Write-SmLog "Imported certificate $Thumbprint into LocalMachine\$Store" 'OK'
}

#endregion

#region Windows services, folders, hosts

function ConvertTo-SmAclIdentity {
    param([string]$Account)
    if (-not $Account) { return $null }
    if ($Account -match '^(NT AUTHORITY\\)?(LocalService|LOCAL SERVICE)$') { return '*S-1-5-19' }
    if ($Account -match '^(NT AUTHORITY\\)?(NetworkService|NETWORK SERVICE)$') { return '*S-1-5-20' }
    if ($Account -match '^(LocalSystem|NT AUTHORITY\\SYSTEM)$') { return $null }
    return $Account
}

function Get-SmServiceDefinition {
    param([Parameter(Mandatory)]$Service)
    $delayed = $null
    $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$($Service.Name)"
    $prop = Get-ItemProperty -LiteralPath $regPath -Name DelayedAutostart -ErrorAction SilentlyContinue
    if ($prop) { $delayed = $prop.DelayedAutostart }
    return [pscustomobject]@{
        Name           = $Service.Name
        DisplayName    = $Service.DisplayName
        Description    = $Service.Description
        PathName       = $Service.PathName
        StartName      = $Service.StartName
        StartMode      = $Service.StartMode
        DelayedStart   = ($delayed -eq 1)
        ProcrunKey     = $null
        ProcrunArgs    = $null
    }
}

function Get-SmServicesUnder {
    # Windows services whose executable lives under one of the given folders.
    param([Parameter(Mandatory)][string[]]$Roots)
    $all = Get-CimInstance -ClassName Win32_Service
    foreach ($svc in $all) {
        $exe = ([string]$svc.PathName).TrimStart('"')
        foreach ($r in $Roots) {
            if ($exe.StartsWith($r.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { Get-SmServiceDefinition -Service $svc; break }
        }
    }
}

function Get-SmProcrunKey {
    param([Parameter(Mandatory)][string]$ServiceName)
    foreach ($k in @("HKLM\SOFTWARE\WOW6432Node\Apache Software Foundation\Procrun 2.0\$ServiceName", "HKLM\SOFTWARE\Apache Software Foundation\Procrun 2.0\$ServiceName")) {
        if (Test-Path -LiteralPath ('Registry::' + $k)) { return $k }
    }
    return $null
}

# Registry value (under Parameters\<subkey>) -> prunsrv //IS// option.
$script:ProcrunOptionMap = @{
    Start = @{ Image = 'StartImage'; WorkingPath = 'StartPath'; Params = 'StartParams'; Mode = 'StartMode'; Class = 'StartClass'; Method = 'StartMethod' }
    Stop  = @{ Image = 'StopImage'; WorkingPath = 'StopPath'; Params = 'StopParams'; Mode = 'StopMode'; Class = 'StopClass'; Method = 'StopMethod'; Timeout = 'StopTimeout' }
    Log   = @{ Path = 'LogPath'; Prefix = 'LogPrefix'; Level = 'LogLevel'; StdOutput = 'StdOutput'; StdError = 'StdError' }
    Java  = @{ Jvm = 'Jvm'; Classpath = 'Classpath'; Options = 'JvmOptions'; JvmMs = 'JvmMs'; JvmMx = 'JvmMx'; JvmSs = 'JvmSs' }
}

function Get-SmProcrunArgs {
    # Reads a procrun service's settings as prunsrv //IS// arguments; lists any it can't map.
    param([Parameter(Mandatory)][string]$Key)
    $result = @(); $unknown = @()
    $params = 'Registry::' + $Key + '\Parameters'
    foreach ($sub in (Get-ChildItem -LiteralPath $params -ErrorAction SilentlyContinue)) {
        $map = $script:ProcrunOptionMap[$sub.PSChildName]
        foreach ($name in $sub.Property) {
            if (-not $map -or -not $map[$name]) { $unknown += "$($sub.PSChildName)\$name"; continue }
            $value = $sub.GetValue($name)
            if ($value -is [array]) { $value = $value -join ';' }
            $result += "--$($map[$name])=$value"
        }
    }
    return [pscustomobject]@{ Args = $result; Unknown = $unknown }
}

function Register-SmService {
    param([Parameter(Mandatory)]$Definition)
    if (Get-Service -Name $Definition.Name -ErrorAction SilentlyContinue) { Write-SmLog "Service $($Definition.Name) already exists; left as it is." 'WARN'; return }
    $startup = 'Automatic'
    if ($Definition.StartMode -eq 'Manual') { $startup = 'Manual' }
    if ($Definition.StartMode -eq 'Disabled') { $startup = 'Disabled' }
    if ($Definition.ProcrunKey -and -not $Definition.ProcrunArgs) {
        throw "The bundle has no procrun settings for $($Definition.Name). Re-export it with the current scripts."
    }
    if ($Definition.ProcrunArgs) {
        # Install through procrun itself, so its settings land in the registry view it reads.
        if ([string]$Definition.PathName -notmatch '^"?(.+?prunsrv\.exe)"?\s') { throw "Can't find prunsrv.exe in $($Definition.PathName)" }
        $prunsrv = $matches[1]
        $procrunStartup = 'auto'; if ($startup -ne 'Automatic') { $procrunStartup = 'manual' }
        $out = & $prunsrv "//IS//$($Definition.Name)" "--DisplayName=$($Definition.DisplayName)" "--Startup=$procrunStartup" @($Definition.ProcrunArgs)
        if ($LASTEXITCODE -ne 0 -or -not (Get-Service -Name $Definition.Name -ErrorAction SilentlyContinue)) { throw "procrun couldn't install $($Definition.Name): $out" }
        if ($startup -eq 'Disabled') { Set-Service -Name $Definition.Name -StartupType Disabled }
        # procrun's default log folder; a fresh server doesn't have it.
        New-Item -ItemType Directory -Force -Path (Join-Path $env:windir 'System32\LogFiles\Apache') | Out-Null
    }
    else {
        New-Service -Name $Definition.Name -BinaryPathName $Definition.PathName -DisplayName $Definition.DisplayName -StartupType $startup | Out-Null
    }
    if ($Definition.Description) { Set-Service -Name $Definition.Name -Description $Definition.Description }
    $account = [string]$Definition.StartName
    if ($account -and $account -notmatch '^(LocalSystem|NT AUTHORITY\\SYSTEM)$') {
        if ($account -match 'LocalService|LOCAL SERVICE|NetworkService|NETWORK SERVICE') {
            $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($Definition.Name)'"
            $r = Invoke-CimMethod -InputObject $svc -MethodName Change -Arguments @{ StartName = $account; StartPassword = '' }
            if ($r.ReturnValue -ne 0) { throw "Couldn't set $($Definition.Name) to run as $account (Win32 error $($r.ReturnValue))." }
        }
        else {
            Write-SmLog "Service $($Definition.Name) ran as $account on the old server. It was created as LocalSystem; set the account and password by hand in services.msc." 'WARN'
        }
    }
    if ($Definition.DelayedStart) { & sc.exe config $Definition.Name start= delayed-auto | Out-Null }
    Write-SmLog "Registered service $($Definition.Name)" 'OK'
}

function Copy-SmFolder {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [string[]]$ExcludeDirs = @(),
        [switch]$Mirror,
        [switch]$TopLevelFilesOnly,
        [string]$LogPath
    )
    $robo = @($Source.TrimEnd('\'), $Destination.TrimEnd('\'))
    if ($TopLevelFilesOnly) { $robo += '/LEV:1' }
    elseif ($Mirror) { $robo += '/MIR' }
    else { $robo += '/E' }
    $robo += @('/COPY:DAT', '/DCOPY:DAT', '/R:1', '/W:2', '/MT:16', '/NP', '/NFL', '/NDL')
    if ($ExcludeDirs.Count -gt 0) { $robo += '/XD'; $robo += $ExcludeDirs }
    if ($LogPath) { $robo += "/LOG+:$LogPath" }
    & robocopy.exe @robo | Out-Null
    $code = $LASTEXITCODE
    if ($code -ge 8) { throw "Robocopy failed (exit $code) copying $Source to $Destination. See $LogPath" }
}

function Get-SmFolderSizeMB {
    param([Parameter(Mandatory)][string]$Path, [string[]]$ExcludeDirs = @())
    $sum = 0
    foreach ($f in (Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue)) {
        $skip = $false
        foreach ($x in $ExcludeDirs) { if ($f.DirectoryName -match ('\\' + [regex]::Escape($x) + '(\\|$)')) { $skip = $true; break } }
        if (-not $skip) { $sum += $f.Length }
    }
    return [math]::Round($sum / 1MB)
}

function Grant-SmFolderModify {
    param([Parameter(Mandatory)][string]$Path, [string[]]$Identities)
    foreach ($id in $Identities) {
        if (-not $id) { continue }
        $out = & icacls.exe $Path /grant "${id}:(OI)(CI)M" /Q
        if ($LASTEXITCODE -ne 0) { throw "icacls could not grant $id Modify on $Path : $out" }
        Write-SmLog "Granted $id Modify on $Path" 'OK'
    }
}

function Add-SmHostsEntries {
    param([Parameter(Mandatory)][string[]]$Hostnames, [string]$Ip = '127.0.0.1')
    $hostsFile = Join-Path $env:windir 'System32\drivers\etc\hosts'
    $raw = [IO.File]::ReadAllText($hostsFile)
    $existing = @()
    foreach ($l in ($raw -split "`r?`n")) {
        $t = ($l -replace '#.*', '').Trim()
        if ($t) { $existing += @(($t -split '\s+') | Select-Object -Skip 1) }
    }
    $missing = @($Hostnames | Where-Object { $_ -and ($existing -notcontains $_) } | Sort-Object -Unique)
    if ($missing.Count -eq 0) { Write-SmLog 'Hosts file already has every host name.' 'INFO'; return }
    Copy-Item -LiteralPath $hostsFile -Destination ("$hostsFile.bak-{0:yyyyMMddHHmmss}" -f (Get-Date))
    $text = ''
    if ($raw.Length -gt 0 -and -not $raw.EndsWith("`n")) { $text = "`r`n" }
    $text += (($missing | ForEach-Object { "$Ip`t$_" }) -join "`r`n") + "`r`n"
    [IO.File]::AppendAllText($hostsFile, $text, [Text.Encoding]::ASCII)
    Write-SmLog "Added $($missing.Count) host name(s) to the hosts file." 'OK'
}

#endregion

#region Solr

function Get-SmSolrSettings {
    # Reads solr.in.cmd. The keystore password is returned only for loading the keystore; never log it.
    param([Parameter(Mandatory)][string]$Root)
    $settings = @{ Port = $null; KeyStore = $null; KeyStorePassword = $null }
    $inCmd = Join-Path $Root 'bin\solr.in.cmd'
    if (-not (Test-Path -LiteralPath $inCmd)) { return [pscustomobject]$settings }
    foreach ($line in (Get-Content -LiteralPath $inCmd)) {
        if ($line -match '^\s*set\s+"?SOLR_PORT=([^"\s]+)') { $settings.Port = [int]$matches[1] }
        if ($line -match '^\s*set\s+"?SOLR_SSL_KEY_STORE=([^"]+?)"?\s*$') { $settings.KeyStore = $matches[1] }
        if ($line -match '^\s*set\s+"?SOLR_SSL_KEY_STORE_PASSWORD=([^"]*?)"?\s*$') { $settings.KeyStorePassword = $matches[1] }
    }
    return [pscustomobject]$settings
}

function Get-SmSolrCertificate {
    param([Parameter(Mandatory)][string]$Root)
    $s = Get-SmSolrSettings -Root $Root
    if (-not $s.KeyStore) { return $null }
    $path = $s.KeyStore.Replace('/', '\')
    if (-not [IO.Path]::IsPathRooted($path)) { $path = Join-Path (Join-Path $Root 'server') $path }
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $coll = New-Object Security.Cryptography.X509Certificates.X509Certificate2Collection
    # 32 = EphemeralKeySet: read the certificate without persisting its key anywhere.
    $coll.Import($path, $s.KeyStorePassword, [Security.Cryptography.X509Certificates.X509KeyStorageFlags]32)
    $leaf = $coll | Where-Object { $_.HasPrivateKey } | Select-Object -First 1
    if (-not $leaf) { $leaf = $coll | Select-Object -First 1 }
    if (-not $leaf) { return $null }
    return [pscustomobject]@{ Thumbprint = $leaf.Thumbprint; Subject = $leaf.Subject; KeyStore = $path }
}

function Get-SmSolrCores {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string[]]$Patterns)
    $solrHome = Join-Path $Root 'server\solr'
    Get-ChildItem -LiteralPath $solrHome -Directory | Where-Object {
        $_.Name -ne 'configsets' -and (Test-Path -LiteralPath (Join-Path $_.FullName 'core.properties')) -and (Test-SmLike -Value $_.Name -Patterns $Patterns)
    } | Sort-Object Name
}

function Get-SmSolrLiveCores {
    param([int]$Port = 8983, [string]$HostName = 'localhost')
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $r = Invoke-RestMethod -Uri "https://$($HostName):$Port/solr/admin/cores?action=STATUS&wt=json" -UseBasicParsing -TimeoutSec 60
    return @($r.status.PSObject.Properties | ForEach-Object { $_.Name })
}

#endregion

#region Plan (shared by inventory and export)

function Get-SmProjectPlan {
    # Discovers everything that belongs to the project on this machine. Read-only.
    param([Parameter(Mandatory)]$Config)

    $warnings = New-Object Collections.Generic.List[string]

    # IIS sites and app pools
    $sites = @()
    foreach ($s in $Config.Sites) {
        $site = Get-SmIisSite -Name $s.Name
        $pool = Get-SmIisAppPool -Name $site.AppPool
        if ($pool.IdentityType -eq 'SpecificUser') { $warnings.Add("App pool $($pool.Name) runs as $($pool.UserName). Its password is not exported; set it on the new server.") }
        $sites += [pscustomobject]@{ Name = $site.Name; Role = $s.Role; AppPool = $pool; Path = $site.Path; Bindings = $site.Bindings; Xml = $site.Xml }
    }
    $roots = @($sites | ForEach-Object { $_.Path })
    $hostnames = @($sites | ForEach-Object { $_.Bindings } | Where-Object { $_.Host } | ForEach-Object { $_.Host.ToLower() } | Sort-Object -Unique)

    # Windows services that live inside the web roots (xConnect jobs)
    $services = @(Get-SmServicesUnder -Roots $roots)
    foreach ($svc in $services) {
        if ($svc.StartName -and $svc.StartName -notmatch 'LocalService|LOCAL SERVICE|NetworkService|NETWORK SERVICE|LocalSystem|NT AUTHORITY\\SYSTEM') {
            $warnings.Add("Service $($svc.Name) runs as $($svc.StartName); you'll need its password on the new server.")
        }
    }

    # SSL bindings in http.sys
    $sslAll = Get-SmSslBindings
    $ssl = @()
    foreach ($b in ($sites | ForEach-Object { $_.Bindings } | Where-Object { $_.Protocol -eq 'https' })) {
        if ($b.Host) { $kind = 'Hostname:port'; $ep = "$($b.Host):$($b.Port)" }
        else {
            $kind = 'IP:port'
            $ip = $b.Ip; if ($ip -eq '*' -or -not $ip) { $ip = '0.0.0.0' }
            $ep = "$($ip):$($b.Port)"
            $warnings.Add("HTTPS binding on port $($b.Port) has no host name; it shares the IP:port certificate with every other site on the server.")
        }
        $match = $sslAll | Where-Object { $_.Kind -eq $kind -and $_.Endpoint -eq $ep } | Select-Object -First 1
        if (-not $match) { $warnings.Add("No http.sys certificate binding found for $ep.") ; continue }
        if (-not ($ssl | Where-Object { $_.Endpoint -eq $ep })) { $ssl += [pscustomobject]@{ Kind = $kind; Endpoint = $ep; Thumbprint = $match.Thumbprint; Store = $match.Store } }
    }

    # Certificates: binding certs, certs referenced from config files, their issuers, the Solr cert
    $certs = [ordered]@{}
    function Add-PlanCert([string]$Thumb, [string]$Store, [string]$Reason, [string[]]$Grant) {
        $key = "$Store|$Thumb"
        if (-not $certs.Contains($key)) {
            $c = Get-SmCertificate -Thumbprint $Thumb -Store $Store
            if (-not $c) { return }
            $pk = $null
            if ($Store -eq 'My') { $pk = Get-SmPrivateKeyInfo -Certificate $c }
            $certs[$key] = [pscustomobject]@{
                Thumbprint = $Thumb; Store = $Store; Subject = $c.Subject; NotAfter = $c.NotAfter
                WithPrivateKey = ($Store -eq 'My' -and $c.HasPrivateKey); Exportable = $(if ($pk) { $pk.Exportable } else { $null })
                Reasons = @(); GrantTo = @(); File = $null
            }
        }
        $entry = $certs[$key]
        if ($Reason -and $entry.Reasons -notcontains $Reason) { $entry.Reasons += $Reason }
        foreach ($g in $Grant) { if ($g -and $entry.GrantTo -notcontains $g) { $entry.GrantTo += $g } }
    }

    foreach ($b in $ssl) { Add-PlanCert $b.Thumbprint 'My' "HTTPS binding $($b.Endpoint)" @() }

    foreach ($site in $sites) {
        $grant = @(Get-SmAppPoolAclIdentity -AppPool $site.AppPool)
        foreach ($svc in ($services | Where-Object { ([string]$_.PathName).TrimStart('"').StartsWith($site.Path.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) })) {
            $grant += ConvertTo-SmAclIdentity $svc.StartName
        }
        $found = Find-SmConfigThumbprints -Root $site.Path
        foreach ($t in $found.Keys) {
            if (Test-Path -LiteralPath "Cert:\LocalMachine\My\$t") { Add-PlanCert $t 'My' "Referenced in $($site.Name) config" $grant }
            elseif (Test-Path -LiteralPath "Cert:\LocalMachine\Root\$t") { Add-PlanCert $t 'Root' "Referenced in $($site.Name) config" @() }
        }
    }

    foreach ($entry in @($certs.Values | Where-Object { $_.Store -eq 'My' })) {
        $c = Get-SmCertificate -Thumbprint $entry.Thumbprint -Store My
        if (Test-Path -LiteralPath "Cert:\LocalMachine\Root\$($entry.Thumbprint)") { Add-PlanCert $entry.Thumbprint 'Root' 'Self-signed, trusted root' @() }
        foreach ($issuer in (Get-SmIssuerChain -Certificate $c)) { Add-PlanCert $issuer.Thumbprint $issuer.Store "Issuer of $($c.Subject)" @() }
        if ($entry.WithPrivateKey -and $entry.Exportable -eq $false) { $warnings.Add("The private key of $($entry.Subject) ($($entry.Thumbprint)) is not exportable. Re-issue the certificate on the new server and update the thumbprint.") }
    }

    # SQL
    $sqlInfo = Get-SmSqlServerInfo -Instance $Config.Sql.Instance
    $dbs = @(Get-SmSqlDatabases -Instance $Config.Sql.Instance -Patterns $Config.Sql.DatabasePatterns)
    $logins = @()
    if ($dbs.Count -gt 0) { $logins = @(Get-SmSqlLogins -Instance $Config.Sql.Instance -Databases ($dbs | ForEach-Object { $_.Name })) }
    foreach ($l in ($logins | Where-Object { $_.Type -ne 'S' })) { $warnings.Add("Windows login $($l.Name) is mapped into the project databases; it won't be recreated automatically.") }

    # Solr
    $solr = $null
    if ($Config.Solr) {
        $root = $Config.Solr.Root
        $settings = Get-SmSolrSettings -Root $root
        $port = $Config.Solr.Port
        if (-not $port) { $port = $settings.Port }
        elseif ($settings.Port -and $settings.Port -ne $port) { $warnings.Add("Solr port in the project config ($port) differs from SOLR_PORT in $root\bin\solr.in.cmd ($($settings.Port)); Test-Project.ps1 will query the wrong instance.") }
        $cores = @(Get-SmSolrCores -Root $root -Patterns $Config.Solr.CorePatterns)
        $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($Config.Solr.ServiceName)'"
        $svcDef = $null
        if ($svc) {
            $svcDef = Get-SmServiceDefinition -Service $svc
            if ([string]$svc.PathName -match 'prunsrv') {
                $svcDef.ProcrunKey = Get-SmProcrunKey -ServiceName $svc.Name
                if (-not $svcDef.ProcrunKey) { $warnings.Add("Procrun settings for $($svc.Name) not found in the registry.") }
                else {
                    $pr = Get-SmProcrunArgs -Key $svcDef.ProcrunKey
                    $svcDef.ProcrunArgs = $pr.Args
                    foreach ($u in $pr.Unknown) { $warnings.Add("Procrun setting $u of $($svc.Name) is not carried over; set it by hand with prunmgr.exe.") }
                }
            }
        }
        else { $warnings.Add("Solr service $($Config.Solr.ServiceName) not found.") }
        $solrCert = Get-SmSolrCertificate -Root $root
        if ($solrCert) {
            if (Test-Path -LiteralPath "Cert:\LocalMachine\Root\$($solrCert.Thumbprint)") { Add-PlanCert $solrCert.Thumbprint 'Root' 'Solr keystore certificate (trust)' @() }
            else { $warnings.Add("The Solr keystore certificate $($solrCert.Thumbprint) is not in LocalMachine\Root here; trust it by hand on the new server.") }
        }
        $solr = [pscustomobject]@{
            ServiceName = $Config.Solr.ServiceName; Root = $root; Port = $port; Service = $svcDef
            Cores = @($cores | ForEach-Object { [pscustomobject]@{ Name = $_.Name; SizeMB = (Get-SmFolderSizeMB -Path $_.FullName) } })
            CertificateThumbprint = $(if ($solrCert) { $solrCert.Thumbprint } else { $null })
        }
    }

    # Folders and old machine name references
    $folders = @()
    foreach ($site in $sites) { $folders += [pscustomobject]@{ Source = $site.Path; Name = (ConvertTo-SmFileName $site.Name) } }
    $i = 0
    foreach ($extra in $Config.ExtraFolders) { $i++; $folders += [pscustomobject]@{ Source = $extra; Name = "extra-$i-" + (ConvertTo-SmFileName (Split-Path $extra -Leaf)) } }

    $machineRefs = @()
    foreach ($site in $sites) { $machineRefs += @(Find-SmTextInConfigFiles -Root $site.Path -Text $env:COMPUTERNAME) }
    foreach ($ref in $machineRefs) { $warnings.Add("Config mentions this machine's name ($env:COMPUTERNAME): $ref") }

    return [pscustomobject]@{
        Project        = $Config.Name
        SourceMachine  = $env:COMPUTERNAME
        Sites          = $sites
        Hostnames      = $hostnames
        Services       = $services
        SslBindings    = $ssl
        Certificates   = @($certs.Values)
        Sql            = [pscustomobject]@{ Instance = $Config.Sql.Instance; Server = $sqlInfo; Databases = $dbs; Logins = $logins }
        Solr           = $solr
        Folders        = $folders
        Warnings       = @($warnings)
    }
}

#endregion

Export-ModuleMember -Function *-Sm*
