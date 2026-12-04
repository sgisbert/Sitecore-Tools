@{
    # Example project: Contoso, Sitecore 10.2 XP (CM + Identity Server + xConnect).
    Name  = 'Contoso'

    # IIS sites to move. App pools, physical paths, bindings (the CM site may also answer on
    # extra host names), SSL certificates and the Windows services that live inside these
    # folders (xConnect jobs) are discovered from IIS.
    # Role drives the health checks in Test-Project.ps1: CM, IdentityServer, XConnect or Other.
    Sites = @(
        @{ Name = 'contoso10sc.dev.local'; Role = 'CM' }
        @{ Name = 'contoso10identityserver.dev.local'; Role = 'IdentityServer' }
        @{ Name = 'contoso10xconnect.dev.local'; Role = 'XConnect' }
    )

    Sql   = @{
        Instance         = '.'
        DatabasePatterns = @('contoso10_*')
    }

    # The source Solr instance is shared with other projects: only cores matching these
    # patterns are copied. Core names come from the SIF-created contoso10_* cores plus the
    # site search indexes in the repo's index configs (Contoso.Project.*.SiteSearch*.config).
    Solr  = @{
        ServiceName  = 'solrsolr-8.8.2'
        Root         = 'C:\Solr\solrsolr-8.8.2'
        Port         = 8983
        CorePatterns = @(
            'contoso10_*'
            'contoso_site_search_*'
        )
    }

    # Folder names skipped when copying the web roots (runtime output that regenerates).
    # Never add 'Diagnostics': xConnect keeps its performance counter definitions and config there.
    FolderExcludeDirs = @('logs', 'Logs', 'MediaCache')

    # Absolute paths outside the web roots that must move too (copied to the same path).
    # The Sitecore data folder is /App_Data inside the CM web root, so nothing extra is needed.
    # Unicorn's serialised items live in the repo, which is set up separately on the new server.
    ExtraFolders = @()
}
