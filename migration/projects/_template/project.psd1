@{
    # Copy this folder to projects\<ProjectName>\ and fill in the placeholders.
    Name  = '<ProjectName>'

    # IIS sites to move. App pools, paths, bindings, SSL certificates and the Windows services
    # inside these folders are discovered from IIS. Role: CM, IdentityServer, XConnect or Other.
    Sites = @(
        @{ Name = '<prefix>sc.dev.local'; Role = 'CM' }
        @{ Name = '<prefix>identityserver.dev.local'; Role = 'IdentityServer' }
        @{ Name = '<prefix>xconnect.dev.local'; Role = 'XConnect' }
    )

    Sql   = @{
        Instance         = '.'
        DatabasePatterns = @('<prefix>_*')
    }

    # Take core names from the project's own index configs (search the repo for <index id="...">)
    # plus the SIF-created <prefix>_* cores. Never guess from a shared prefix: the Solr instance
    # may host other projects' cores. Remove this block if the project has no Solr.
    Solr  = @{
        ServiceName  = '<solr service name>'
        Root         = 'C:\Solr\<solr folder>'
        Port         = 8983
        CorePatterns = @(
            '<prefix>_*'
        )
    }

    # Folder names skipped when copying the web roots (runtime output that regenerates).
    # Never add 'Diagnostics': xConnect keeps its performance counter definitions and config there.
    FolderExcludeDirs = @('logs', 'Logs', 'MediaCache')

    # Absolute paths outside the web roots that must move too (for example a data folder
    # configured outside App_Data). Copied to the same path on the new server.
    ExtraFolders = @()
}
