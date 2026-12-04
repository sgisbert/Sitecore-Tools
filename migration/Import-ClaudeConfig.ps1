#Requires -Version 5.1
<#
.SYNOPSIS
    Imports a Claude Code configuration bundle made by Export-ClaudeConfig.ps1 onto this machine.

.DESCRIPTION
    Merges <BundleRoot>\Claude\home\.claude into ~\.claude (files in the bundle win, nothing is deleted),
    replaces ~\.claude.json (the old one is kept as .claude.json.pre-import-<time>), and puts each repo's
    local files back if that repo folder exists. If the user folder differs from the old machine's,
    paths in the JSON files are rewritten to the new one.

    Close every Claude Code session (CLI, VS Code, desktop) first: a running session rewrites
    ~\.claude.json when it exits and would undo the import.

    Afterwards: install Claude Code if needed, run claude, then /login. Clone the repos before
    importing, or re-run the import once they exist to restore their local files.

.EXAMPLE
    .\Import-ClaudeConfig.ps1
    .\Import-ClaudeConfig.ps1 -BundleRoot \\oldvm\Migration\bundle
#>
param(
    [string]$BundleRoot = (Join-Path (Split-Path $PSScriptRoot -Parent) 'bundle'),
    [string]$TargetHome = $HOME,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$bundle = Join-Path $BundleRoot 'Claude'
$manifestPath = Join-Path $bundle 'manifest.json'
if (-not (Test-Path -LiteralPath $manifestPath)) { throw "No bundle at $bundle. Run Export-ClaudeConfig.ps1 on the old machine first." }
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json

if ($TargetHome -eq $HOME -and -not $Force -and (Get-Process -Name claude -ErrorAction SilentlyContinue)) {
    throw 'Claude Code is running. Close every session and try again, or pass -Force.'
}

# --- ~\.claude ---------------------------------------------------------------------------------
$dest = Join-Path $TargetHome '.claude'
Write-Host "Copying into $dest"
robocopy "$bundle\home\.claude" $dest /E /R:1 /W:1 /NFL /NDL /NP | Out-Host
if ($LASTEXITCODE -ge 8) { throw "robocopy failed with exit code $LASTEXITCODE." }

# --- ~\.claude.json ----------------------------------------------------------------------------
$userJson = Join-Path $TargetHome '.claude.json'
if (Test-Path -LiteralPath "$bundle\home\.claude.json") {
    if (Test-Path -LiteralPath $userJson) {
        $backup = "$userJson.pre-import-{0:yyyyMMdd-HHmmss}" -f (Get-Date)
        Copy-Item -LiteralPath $userJson $backup
        Write-Host "Kept the existing file as $backup"
    }
    Copy-Item -LiteralPath "$bundle\home\.claude.json" $userJson -Force
}

# --- Home folder rewrite -----------------------------------------------------------------------
$old = $manifest.SourceHome.TrimEnd('\')
$new = $TargetHome.TrimEnd('\')
if ($old -ne $new) {
    Write-Host "Rewriting $old -> $new in the JSON files"
    $pairs = @(
        @($old.Replace('\', '\\'), $new.Replace('\', '\\')),   # JSON-escaped C:\\Users\\X
        @($old.Replace('\', '/'), $new.Replace('\', '/'))      # C:/Users/X
    )
    $files = @(Get-Item -LiteralPath $userJson -ErrorAction SilentlyContinue) +
             @(Get-ChildItem -Path "$dest\*.json", "$dest\plugins\*.json" -File -ErrorAction SilentlyContinue)
    $utf8 = New-Object System.Text.UTF8Encoding $false
    foreach ($f in $files) {
        $text = [IO.File]::ReadAllText($f.FullName)
        $updated = $text
        foreach ($p in $pairs) { $updated = [regex]::Replace($updated, [regex]::Escape($p[0]), $p[1].Replace('$', '$$'), 'IgnoreCase') }
        if ($updated -ne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); Write-Host "  $($f.FullName)" }
    }
}

# --- Gitignored files in each repo -------------------------------------------------------------
foreach ($f in @($manifest.RepoFiles)) {
    if (-not $f) { continue }
    $repo = if ((Split-Path (Split-Path $f -Parent) -Leaf) -eq '.claude') { Split-Path (Split-Path $f -Parent) -Parent } else { Split-Path $f -Parent }
    if (-not (Test-Path -LiteralPath $repo)) { Write-Warning "Skipped $f : $repo does not exist yet. Re-run after cloning it."; continue }
    New-Item -ItemType Directory -Path (Split-Path $f -Parent) -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path "$bundle\repos" ($f -replace '^([A-Za-z]):', '$1')) $f -Force
    Write-Host "Restored $f"
}

Write-Host 'Done. Start claude and run /login.'
