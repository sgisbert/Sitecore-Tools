# Sitecore server migration scripts

These scripts move Sitecore XP instances (IIS sites, SQL databases, certificates, xConnect services, Identity Server and Solr) from one Windows server to another. Paths, host names and certificate thumbprints stay the same, so no Sitecore config changes are needed. The logic is in `common\` and is shared by every project. Each project only needs a config file under `projects\<Project>\project.psd1`.

```
C:\Migration
  scripts\
    common\SitecoreMigration.psm1   shared functions (no project names in here)
    common\Prerequisites.psd1       IIS features and installers for Sitecore 10.x XP
    projects\_template\project.psd1 starting point for a new project
    projects\Contoso, Fabrikam\     fictional example configs
    projects\<Project>\project.psd1 one file per project
    Invoke-Inventory.ps1            read-only dry run on the old server
    Export-Project.ps1              old server  -> bundle
    Install-Prerequisites.ps1       new server: IIS, runtimes, SQL settings
    Import-Project.ps1              bundle      -> new server
    Test-Project.ps1                smoke test (run on both servers)
  installers\                       downloaded installers for Install-Prerequisites.ps1
  bundle\<Project>\                 created by the export (secrets inside, see below)
```

Run every script from an elevated **Windows PowerShell 5.1** prompt:

```powershell
cd C:\Migration\scripts
powershell -ExecutionPolicy Bypass -File .\Invoke-Inventory.ps1 -Project Contoso
```

## Steps

On the **old server**:

1. Copy `C:\Migration\scripts` to the old server, if it isn't there already.
2. Run `.\Invoke-Inventory.ps1 -Project <Project>`. Read the Warnings section and fix anything it flags.
3. Run `.\Test-Project.ps1 -Project <Project>` to record a baseline. The app pools must be started.
4. Run `.\Export-Project.ps1 -Project <Project>`.
   - It asks for a password, which protects the exported PFX files.
   - The project's Solr cores are copied while Solr is briefly stopped. Every project on that Solr instance is unavailable for that time. Use `-SolrLiveCopy` to copy without stopping, and rebuild the indexes afterwards if the copy is inconsistent.
   - To write straight to the new server, pass `-BundleRoot \\<newserver>\Migration\bundle`.

On the **new server**:

1. Install SQL Server 2019 or later. Developer edition is fine for a dev server. The version must be the same as or later than the old server's.
2. Put the installers listed in `common\Prerequisites.psd1` into `C:\Migration\installers` (see [Prerequisites](#prerequisites)).
3. Run `.\Install-Prerequisites.ps1 -EnableSqlMixedMode`. Run it again until it reports nothing missing; restart the server if a feature asks for it.
4. Copy the bundle to `C:\Migration\bundle\<Project>`, or pass `-BundleRoot`.
5. Run `.\Import-Project.ps1 -Project <Project>`. It asks for the PFX password. It's safe to re-run: existing items are skipped unless you pass `-Force`.
6. Run `.\Test-Project.ps1 -Project <Project>`. The first CM request warms the site up and can take a few minutes.
7. For a dev box, set up the build tooling too: Git, the repo, VS Build Tools, TDS, and Node via nvm. Then run the project's own publish script once.

## Claude Code configuration

`Export-ClaudeConfig.ps1` and `Import-ClaudeConfig.ps1` move the current user's Claude Code setup: `~\.claude` (CLAUDE.md, settings, skills, agents, plugins, memory, session history, orchestrator lessons) and `~\.claude.json`, plus each repo's gitignored `.claude\settings.local.json` and `CLAUDE.local.md`. They don't need elevation.

1. Old VM: `.\Export-ClaudeConfig.ps1` writes `C:\Migration\bundle\Claude` (`-BundleRoot` to change it).
2. New VM: clone the repos, close every Claude Code session, then run `.\Import-ClaudeConfig.ps1`. It merges into `~\.claude`, keeps the old `.claude.json` as `.claude.json.pre-import-<time>`, and rewrites paths if the user folder differs.
3. Start `claude` and run `/login`. The login token is never exported.

## Prerequisites

`Install-Prerequisites.ps1` installs these from `C:\Migration\installers` and checks them. Download each file from its source into that folder. Install IIS first: a hosting bundle installed before IIS doesn't register its ASP.NET Core Module.

| Prerequisite | File | Needed by |
| --- | --- | --- |
| IIS role and features | Windows features, no download | Every site |
| Visual C++ 2015-2022 Redistributable (x64) | `vc_redist.x64.exe` from https://aka.ms/vs/17/release/vc_redist.x64.exe | Sitecore, Solr helpers, image tools |
| IIS URL Rewrite 2.1 | `rewrite_amd64_en-US.msi` from https://www.iis.net/downloads/microsoft/url-rewrite | Every CM site |
| Web Deploy 3.6 | `WebDeploy_amd64_en-US.msi` from https://www.iis.net/downloads/microsoft/web-deploy | Local publish scripts |
| ASP.NET Core 3.1 Hosting Bundle (3.1.32) | `dotnet-hosting-3.1.*-win.exe` from https://dotnet.microsoft.com/download/dotnet/3.1 | Identity Server in Sitecore 10.0 to 10.2 |
| ASP.NET Core 6.0 Hosting Bundle (6.0.36) | `dotnet-hosting-6.0.*-win.exe` from https://dotnet.microsoft.com/download/dotnet/6.0 | Identity Server in Sitecore 10.3 and 10.4 |
| ASP.NET Core 2.1 Hosting Bundle (2.1.30) | `dotnet-hosting-2.1.*-win.exe` from https://dotnet.microsoft.com/download/dotnet/2.1 | Non-Sitecore .NET Core 2.1 sites on the V1 AspNetCoreModule, such as a project's API |
| .NET Framework 4.8 | Built into Windows Server 2022 and 2025 | Sitecore CM and xConnect |
| SQL Server 2019 or later | Installed by hand | Every project; mixed-mode and contained authentication are switched on by the script |

The Solr instances bring their own Java runtime, so Java isn't a prerequisite.

`Import-Project.ps1` reads each site's `web.config` before it changes anything, and stops if it names an ASP.NET Core Module (`AspNetCoreModule` or `AspNetCoreModuleV2`) that isn't registered in IIS.

ASP.NET Core 2.1, 3.1 and 6.0 are all out of Microsoft support. They still install and run, but they get no security fixes.

## What gets moved

| Item | How |
| --- | --- |
| SQL databases | Copy-only `BACKUP` (compressed), then `RESTORE ... MOVE` into the new server's default data and log folders |
| SQL logins | Only server logins mapped into the project databases, recreated with their original SID and password hash. Contained users travel inside the databases (contained authentication is switched on) |
| IIS | `appcmd` XML for each app pool and site, imported as-is. App pool passwords are never exported |
| HTTPS | Each http.sys `hostname:port` certificate binding is recreated with `netsh`. xConnect bindings get `clientcertnegotiation=enable`, because TLS 1.3 on Server 2022 and later can't ask for the client certificate later and xConnect would answer 401 |
| Certificates | Binding certificates, plus any certificate whose thumbprint appears in the sites' config files (xConnect client certificate, Identity Server signing certificate), plus their issuers and the Solr keystore certificate. Exported as PFX (with key) or CER (trusted roots) |
| Permissions | App pool identities and service accounts get Modify on their site folder and Read on the private keys they use |
| Services | Every Windows service whose executable sits inside a project web root (xConnect jobs), plus the Solr service. Its procrun settings go into the manifest, and the import reinstalls it with `prunsrv //IS//` |
| Solr | The instance folder without cores is copied once; later projects only add their cores. Only cores matching the project's `CorePatterns` are copied |
| Files | Web roots copied with robocopy, leaving out `FolderExcludeDirs` (logs, media cache), then unblocked so .NET will load DLLs that came through a zip or share. Add `ExtraFolders` for anything outside the web roots |
| Hosts file | Every binding host name points to 127.0.0.1 |

## Adding another project

1. Copy `projects\_template\project.psd1` to `projects\<NewProject>\project.psd1`. Start from the template; `projects\Contoso` and `projects\Fabrikam` are fictional examples (a standard XP project, and one with a suffix-less CM host plus a .NET Core API site).
2. Set:
   - the site names and roles: `CM`, `IdentityServer`, `XConnect` or `Other`
   - the database name patterns
   - the Solr service, root and core patterns. Take the core names from that repo's index configs, not from a prefix guess.
3. Run `Invoke-Inventory.ps1 -Project <NewProject>` and check that it picks up only that project's items.

## Security

The bundle holds private keys (in PFX files protected by your password) and SQL login password hashes (`sql\logins.json`). Keep it on a share only administrators can read, never commit it, and delete it once the new server is live.

## Known limits

- The scripts parse `netsh` output in English. On a localised Windows the SSL binding export finds nothing; the inventory warns about this.
- When a later project is imported onto a Solr instance that already exists on the new server, any core with the same name is skipped with a warning, not merged. Check for clashes, especially generic names such as `global_*`, before importing.
- Windows Server 2025 blocks guest access to SMB shares and requires SMB signing by default. Share `C:\Migration` with a named account and restrict it to administrators.
- Services and app pools that run as named accounts are created with a built-in account, and you set the password by hand. The inventory lists them.
- Sitecore 10.2 and earlier are not supported on Windows Server 2022 (outside containers) or 2025. They usually run, but Sitecore Support may decline issues.
