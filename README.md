<div align="center">

# 🧰 Sitecore Tools

**PowerShell tooling for running, maintaining and moving Sitecore XP developer machines.**

![PowerShell 5.1](https://img.shields.io/badge/PowerShell-5.1%20%7C%207.x-5391FE?logo=powershell&logoColor=white)
![Sitecore XP](https://img.shields.io/badge/Sitecore%20XP-10.x-EB1F1F)
![Windows](https://img.shields.io/badge/Windows-IIS%20%2B%20SQL%20%2B%20Solr-0078D4?logo=windows&logoColor=white)
![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)

[Migration](#-migration) · [Scripts](#-scripts) · [License](#-license)

</div>

---

## ✨ Introduction

A single Sitecore XP install is many pieces spread over one Windows box: IIS sites and app pools, SQL databases and logins, certificates and http.sys bindings, xConnect Windows services, Identity Server, Solr cores and hosts file entries. Several instances usually share the same IIS, SQL Server and Solr.

This repo automates the tasks you would otherwise do by hand:

| | Tool | What it does |
| --- | --- | --- |
| 🚚 | [**Migration**](#-migration) | Moves whole Sitecore instances from one server to another, keeping paths, host names and thumbprints, so no Sitecore config has to change. |
| 🔀 | [`Switch-SitecoreInstance`](#-switch-sitecoreinstanceps1) | Runs only one instance at a time, so the others don't use memory and CPU. |
| 🧹 | [`Remove-SitecoreInstance`](#-remove-sitecoreinstanceps1) | Removes everything a failed or unwanted SIF install left behind. |
| 🔑 | [`Update-SitecoreLicense`](#-update-sitecorelicenseps1) | Replaces `license.xml` in every instance and restarts what was running. |

Everything is driven by **naming conventions and per-project config**. Nothing in the shared code names a project, and every destructive action shows a plan first and supports `-WhatIf`.

```
Sitecore-Tools
├── migration\                  server-to-server migration (see below)
│   ├── common\                 shared module and prerequisites list
│   ├── projects\               one project.psd1 per project (_template, Contoso, Fabrikam)
│   └── *.ps1                   Inventory, Export, Import, Test, Prerequisites, Claude config
└── scripts\                    day-to-day machine tools
    ├── Switch-SitecoreInstance.ps1
    ├── Remove-SitecoreInstance.ps1
    └── Update-SitecoreLicense.ps1
```

> [!IMPORTANT]
> Run everything from an **elevated** prompt (the Claude config scripts are the only exception). The migration scripts need **Windows PowerShell 5.1**; the tools in `scripts\` also work in PowerShell 7.x.

---

## 🚚 Migration

Moves Sitecore XP instances (IIS, SQL, certificates, xConnect services, Identity Server and Solr) from an old Windows server to a new one. The logic lives in `migration\common\` and is shared by every project. Each project only needs a config file under `migration\projects\<Project>\project.psd1`.

Copy the `migration` folder to `C:\Migration\scripts` on both servers, then run:

```powershell
cd C:\Migration\scripts
powershell -ExecutionPolicy Bypass -File .\Invoke-Inventory.ps1 -Project Contoso
```

### The flow

```
 OLD SERVER                                              NEW SERVER
 ──────────                                              ──────────
 Invoke-Inventory   read-only dry run, warnings          Install-Prerequisites  IIS, runtimes, SQL mode
 Test-Project       baseline health check                Import-Project         bundle ──► server
 Export-Project     server ──► bundle  ═══ bundle ═══►   Test-Project           compare with baseline
```

**On the old server**

1. `.\Invoke-Inventory.ps1 -Project <Project>`: read the **Warnings** section and fix what it flags.
2. `.\Test-Project.ps1 -Project <Project>`: records a baseline. The app pools must be running.
3. `.\Export-Project.ps1 -Project <Project>`: asks for a password that protects the exported PFX files.
   - Solr is briefly stopped while its cores are copied. Pass `-SolrLiveCopy` to copy without stopping it.
   - Pass `-BundleRoot \\<newserver>\Migration\bundle` to write straight to the new server.

**On the new server**

1. Install SQL Server 2019 or later, at the same version as the old server or newer.
2. Put the installers listed in `common\Prerequisites.psd1` into `C:\Migration\installers`.
3. `.\Install-Prerequisites.ps1 -EnableSqlMixedMode`: run it again until nothing is missing.
4. Copy the bundle to `C:\Migration\bundle\<Project>`, or pass `-BundleRoot`.
5. `.\Import-Project.ps1 -Project <Project>`: asks for the PFX password. It's safe to re-run: existing items are skipped unless you pass `-Force`.
6. `.\Test-Project.ps1 -Project <Project>`: the first CM request warms the site up and can take a few minutes.

### What gets moved

| | Item | How |
| --- | --- | --- |
| 🗄️ | SQL databases | Copy-only compressed `BACKUP`, then `RESTORE ... MOVE` to the new default folders |
| 👤 | SQL logins | Only those mapped into the project databases, recreated with the original SID and password hash |
| 🌐 | IIS | `appcmd` XML for each app pool and site, imported as-is |
| 🔒 | HTTPS & certificates | http.sys bindings recreated with `netsh`; binding, config-referenced, issuer and Solr keystore certificates exported as PFX/CER |
| ⚙️ | Services | xConnect jobs and the Solr service, reinstalled from their procrun settings |
| 🔍 | Solr | Instance copied once; then only the cores matching the project's `CorePatterns` |
| 📁 | Files | Web roots copied with robocopy (minus logs and media cache), plus any `ExtraFolders` |
| 📝 | Hosts file | Every binding host name points to `127.0.0.1` |

### Adding a project

1. Copy `projects\_template` to `projects\<NewProject>`. `Contoso` and `Fabrikam` are fictional examples: a standard XP project, and one with a CM host without a role suffix plus a .NET Core API site.
2. Fill in the site names and roles (`CM`, `IdentityServer`, `XConnect`, `Other`), the database patterns and the Solr service, root and core patterns. Take the core names from the repo's index configs, not from a guessed prefix.
3. Run `Invoke-Inventory.ps1 -Project <NewProject>` and check that it picks up only that project's items.

> [!NOTE]
> Real project configs are **gitignored**: only `_template`, `Contoso` and `Fabrikam` are tracked, so client names never reach the repo.

### Claude Code configuration

`Export-ClaudeConfig.ps1` and `Import-ClaudeConfig.ps1` move the current user's Claude Code setup (`~\.claude`, `~\.claude.json` and each repo's gitignored local settings) between VMs. They don't need elevation. The login token is never exported: run `/login` on the new VM.

> [!WARNING]
> The bundle holds **private keys** and **SQL login password hashes**. Keep it on a share only administrators can read, never commit it, and delete it once the new server is live.

📖 Full details, prerequisites table and known limits: [`migration/README.md`](migration/README.md).

---

## 🛠️ Scripts

Day-to-day tools for a dev box that hosts several Sitecore instances. All three run as Administrator in Windows PowerShell 5.1 or PowerShell 7.x, and support `-WhatIf`. Run `Get-Help .\<Script>.ps1 -Full` for every parameter.

### 🔀 `Switch-SitecoreInstance.ps1`

Starts one instance's IIS app pools and stops every other instance's, so only one environment uses resources at a time. Only app pools change: sites, Solr, SQL and Windows services stay as they are, and a stopped instance returns HTTP 503 until you switch back.

Instances are discovered from the SIF pool naming convention `<instance><role>.dev.local`:

```
contoso10identityserver.dev.local  ->  instance 'contoso10', role 'identityserver'
contoso10xconnect.dev.local        ->  instance 'contoso10', role 'xconnect'
contoso10sc.dev.local              ->  instance 'contoso10', role 'sc'
fabrikam.dev.local                 ->  instance 'fabrikam',  role 'cm'
```

```powershell
.\Switch-SitecoreInstance.ps1 -List                     # instances, pools and their states
.\Switch-SitecoreInstance.ps1 contoso10 -WhatIf         # preview the switch
.\Switch-SitecoreInstance.ps1 contoso10                 # start contoso10, stop the rest
.\Switch-SitecoreInstance.ps1 contoso10 -StopOnly       # stop the others, start nothing
.\Switch-SitecoreInstance.ps1 contoso10 -IncludeNonSitecorePools   # also stop pools like 'FabrikamApi'
```

> [!CAUTION]
> Don't run it while a Sitecore install is in progress: stopping pools mid-install breaks it.

### 🧹 `Remove-SitecoreInstance.ps1`

Removes every artifact of a SIF / Sitecore Install Assistant install, found by its **instance prefix**, so a failed or abandoned install can be re-run on a clean machine. Other instances on the same IIS, Solr and SQL Server are left alone, and so are the shared SIF logins without a prefix (`sitecore`, `collectionuser`, ...).

It removes, in this order:

1. Windows services (xConnect jobs, plus any service whose binary is inside a removed site folder)
2. IIS sites, then app pools
3. Site folders under `-SiteRoot`
4. Certificates in `LocalMachine\My` and `LocalMachine\Root`
5. Hosts entries (the file is backed up first)
6. Solr cores (Solr is stopped and restarted around it)
7. SQL databases and logins, **only** with `-IncludeDatabases` or `-Full`

```powershell
.\Remove-SitecoreInstance.ps1 -Prefix contoso10 -Full -WhatIf   # show the full plan, change nothing
.\Remove-SitecoreInstance.ps1 -Prefix contoso10                 # confirm, then remove all but SQL
.\Remove-SitecoreInstance.ps1 -Prefix contoso10 -Full -Force    # unattended, including SQL
```

| Parameter | Default |
| --- | --- |
| `-SolrRoot` | `C:\Solr\sc103-solr-8.11.2\server\solr` |
| `-SolrService` | `sc103-solr-8.11.2` |
| `-SiteRoot` | `C:\inetpub\wwwroot` |
| `-SqlServer` | `localhost` |

> [!CAUTION]
> Nothing is deleted until you have seen the plan and confirmed it, unless you pass `-Force`. A dropped database can't be recovered without a backup. The prefix must be at least 3 characters, so it can't match everything by accident.

### 🔑 `Update-SitecoreLicense.ps1`

Finds every `license.xml` under the IIS web root (CM, xConnect and its jobs, Identity Server's `sitecoreruntime`). For each one that differs from the new licence, it:

1. backs up the old file to `<BackupRoot>\<timestamp>\...`
2. stops the site's running Windows services
3. copies the new licence over it
4. starts those services again and recycles the app pool if it was running

Services and pools that were stopped stay stopped. Licence copies inside your repos (`<repo>\Data\license.xml`) aren't touched.

```powershell
.\Update-SitecoreLicense.ps1 C:\Downloads\license.xml -WhatIf      # list files that would change
.\Update-SitecoreLicense.ps1 C:\Downloads\license.xml              # replace and restart
.\Update-SitecoreLicense.ps1 C:\Downloads\license.xml -NoRestart   # replace files only
```

| Parameter | Default |
| --- | --- |
| `-Root` | `C:\inetpub\wwwroot` |
| `-BackupRoot` | `C:\Sitecore\backups\licenses` |

---

## 📄 License

[MIT](LICENSE) © 2026 Sergi Gisbert
