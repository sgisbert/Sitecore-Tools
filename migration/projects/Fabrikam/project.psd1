@{
    # Example project: Fabrikam, Sitecore 10.3 XP (CM + Identity Server + xConnect) plus a
    # non-Sitecore API site. Identity Server runs on .NET 6; the API is ASP.NET Core 2.1 on the
    # V1 AspNetCoreModule. The CM host name has no role suffix.
    Name  = 'Fabrikam'

    # IIS sites to move. App pools, physical paths, bindings, SSL certificates and the
    # xConnect Windows services are discovered from IIS.
    # Role drives the health checks in Test-Project.ps1: CM, IdentityServer, XConnect or Other.
    Sites = @(
        @{ Name = 'fabrikam.dev.local'; Role = 'CM' }
        @{ Name = 'fabrikamidentityserver.dev.local'; Role = 'IdentityServer' }
        @{ Name = 'fabrikamxconnect.dev.local'; Role = 'XConnect' }
        # Web root C:\inetpub\wwwroot\FabrikamApi. No local database: it calls external services.
        @{ Name = 'fabrikamapi.dev.local'; Role = 'Other' }
    )

    Sql   = @{
        Instance         = '.'
        DatabasePatterns = @('fabrikam_*')
    }

    # The source Solr instance is shared with other projects: only cores matching these
    # patterns are copied. Core names come from the SIF-created fabrikam_* cores plus the
    # custom indexes (with _sec cores) in the project's index configs.
    Solr  = @{
        ServiceName  = 'sc103-solr-8.11.2'
        Root         = 'C:\Solr\sc103-solr-8.11.2'
        Port         = 8984
        CorePatterns = @(
            'fabrikam_*'
        )
    }

    # Folder names skipped when copying the web roots (runtime output that regenerates).
    # Never add 'Diagnostics': xConnect keeps its performance counter definitions and config there.
    FolderExcludeDirs = @('logs', 'Logs', 'MediaCache')

    # Absolute paths outside the web roots that must move too (copied to the same path).
    # The Sitecore data folder is /App_Data inside the CM web root, so nothing extra is needed.
    ExtraFolders = @()
}
