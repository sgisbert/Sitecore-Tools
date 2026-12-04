#Requires -Version 5.1
<#
.SYNOPSIS
    Exports this user's Claude Code configuration into a migration bundle.

.DESCRIPTION
    Writes to <BundleRoot>\Claude:
      home\.claude\     the user folder: CLAUDE.md, settings, skills, agents, commands, plugins,
                        memory and session history (projects\), orchestrator lessons, status line scripts
      home\.claude.json user state: per-project settings, user-scope MCP servers, onboarding flags
      repos\            gitignored local files from each repo: .claude\settings.local.json, CLAUDE.local.md
      manifest.json

    Left out: the login token (.credentials.json; run /login on the new VM), caches, logs, telemetry,
    IDE lock files, shell snapshots, file checkpoints and settings the server pushes again at login.
    Only reads from this machine.

.EXAMPLE
    .\Export-ClaudeConfig.ps1
    .\Export-ClaudeConfig.ps1 -BundleRoot \\newvm\Migration\bundle
    .\Export-ClaudeConfig.ps1 -RepoRoots C:\Contoso, C:\Fabrikam
#>
param(
    [string]$BundleRoot = (Join-Path (Split-Path $PSScriptRoot -Parent) 'bundle'),
    # Repos whose gitignored Claude files are exported. Default: every C:\<folder> or C:\<folder>\<folder> with a .claude folder.
    [string[]]$RepoRoots,
    [string]$SourceHome = $HOME,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$bundle = Join-Path $BundleRoot 'Claude'
if ((Test-Path -LiteralPath (Join-Path $bundle 'manifest.json')) -and -not $Force) { throw "A bundle already exists at $bundle. Use -Force to overwrite it." }
New-Item -ItemType Directory -Path "$bundle\home", "$bundle\repos" -Force | Out-Null

# --- ~\.claude ---------------------------------------------------------------------------------
$src = Join-Path $SourceHome '.claude'
if (-not (Test-Path -LiteralPath $src)) { throw "$src not found." }
$excludeDirs = 'cache', 'daemon', 'debug', 'downloads', 'file-history', 'ide', 'paste-cache', 'session-env', 'shell-snapshots', 'statsig', 'telemetry', '.trash'
$excludeFiles = '.credentials.json', '*.tmp.*', 'daemon.log', '.last-cleanup', 'policy-limits*', 'remote-settings*', 'mcp-needs-auth-cache.json'
Write-Host "Copying $src"
# /XD with bare names matches those folders at any depth: plugins\cache holds the installed plugins, so name only top-level ones by full path.
$xd = $excludeDirs | ForEach-Object { Join-Path $src $_ }
robocopy $src "$bundle\home\.claude" /E /R:1 /W:1 /NFL /NDL /NP /XD $xd (Join-Path $src 'plugins\.trash') /XF $excludeFiles | Out-Host
if ($LASTEXITCODE -ge 8) { throw "robocopy failed with exit code $LASTEXITCODE." }

# --- ~\.claude.json ----------------------------------------------------------------------------
$userJson = Join-Path $SourceHome '.claude.json'
if (Test-Path -LiteralPath $userJson) { Copy-Item -LiteralPath $userJson "$bundle\home\.claude.json" -Force } else { Write-Warning "$userJson not found." }

# --- Gitignored files in each repo -------------------------------------------------------------
if (-not $RepoRoots) {
    $RepoRoots = Get-ChildItem -Path 'C:\*\.claude', 'C:\*\*\.claude' -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notlike 'C:\Users\*' } | ForEach-Object { $_.Parent.FullName }
}
$repoFiles = @()
foreach ($root in $RepoRoots) {
    foreach ($rel in '.claude\settings.local.json', 'CLAUDE.local.md') {
        $f = Join-Path $root $rel
        if (-not (Test-Path -LiteralPath $f)) { continue }
        $dest = Join-Path "$bundle\repos" ($f -replace '^([A-Za-z]):', '$1')   # C:\X\a.json -> repos\C\X\a.json
        New-Item -ItemType Directory -Path (Split-Path $dest) -Force | Out-Null
        Copy-Item -LiteralPath $f $dest -Force
        $repoFiles += $f
        Write-Host "Copied $f"
    }
}

[ordered]@{
    SourceMachine = $env:COMPUTERNAME
    SourceHome    = $SourceHome
    ExportedAt    = (Get-Date).ToString('s')
    RepoFiles     = $repoFiles
} | ConvertTo-Json | Set-Content -LiteralPath "$bundle\manifest.json" -Encoding UTF8

Write-Host "Done: $bundle"
Write-Host 'The bundle holds your settings, memory and session history, and any secrets in MCP server env settings. Keep it private and delete it after the import.'
