@{
    # Server prerequisites for Sitecore 10.x XP on IIS (CM, Identity Server, xConnect).
    # Shared by every project. SQL Server itself is installed by hand (edition and version are your call);
    # Install-Prerequisites.ps1 then checks and configures it.

    WindowsFeatures = @(
        'Web-Server', 'Web-WebServer', 'Web-Common-Http', 'Web-Default-Doc', 'Web-Dir-Browsing', 'Web-Http-Errors',
        'Web-Static-Content', 'Web-Http-Redirect', 'Web-Health', 'Web-Http-Logging', 'Web-Performance',
        'Web-Stat-Compression', 'Web-Dyn-Compression', 'Web-Security', 'Web-Filtering',
        'Web-App-Dev', 'Web-Net-Ext45', 'Web-Asp-Net45', 'Web-ISAPI-Ext', 'Web-ISAPI-Filter',
        'Web-AppInit', 'Web-Mgmt-Tools', 'Web-Mgmt-Console', 'Web-Scripting-Tools', 'NET-Framework-45-ASPNET'
    )

    # Installers are looked for in the -InstallersPath folder (default C:\Migration\installers).
    # Download them from Source and drop them there. Order matters: the hosting bundle must
    # go in after IIS so it registers the ASP.NET Core Module.
    Installers      = @(
        @{
            Name           = 'Visual C++ 2015-2022 Redistributable (x64)'
            File           = 'vc_redist.x64.exe'
            Type           = 'exe'
            Arguments      = '/install /quiet /norestart'
            DetectRegistry = 'HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64'
            Source         = 'https://aka.ms/vs/17/release/vc_redist.x64.exe'
        }
        @{
            Name           = 'IIS URL Rewrite 2.1'
            File           = 'rewrite_amd64_en-US.msi'
            Type           = 'msi'
            Arguments      = ''
            DetectRegistry = 'HKLM:\SOFTWARE\Microsoft\IIS Extensions\URL Rewrite'
            Source         = 'https://www.iis.net/downloads/microsoft/url-rewrite'
        }
        @{
            Name           = 'Web Deploy 3.6'
            File           = 'WebDeploy_amd64_en-US.msi'
            Type           = 'msi'
            Arguments      = 'ADDLOCAL=ALL'
            DetectRegistry = 'HKLM:\SOFTWARE\Microsoft\IIS Extensions\MSDeploy\3'
            Source         = 'https://www.iis.net/downloads/microsoft/web-deploy'
        }
        @{
            Name       = 'ASP.NET Core 3.1 Hosting Bundle (Identity Server 10.x)'
            File       = 'dotnet-hosting-3.1.*-win.exe'
            Type       = 'exe'
            Arguments  = '/install /quiet /norestart'
            DetectFile = 'C:\Program Files\dotnet\shared\Microsoft.AspNetCore.App\3.1.*'
            Source     = 'https://dotnet.microsoft.com/download/dotnet/3.1 (Hosting Bundle 3.1.32)'
        }
        @{
            # Identity Server in Sitecore 10.3 and 10.4 targets net6.0, which doesn't roll forward to 7+.
            Name       = 'ASP.NET Core 6.0 Hosting Bundle (Identity Server 10.3/10.4)'
            File       = 'dotnet-hosting-6.0.*-win.exe'
            Type       = 'exe'
            Arguments  = '/install /quiet /norestart'
            DetectFile = 'C:\Program Files\dotnet\shared\Microsoft.AspNetCore.App\6.0.*'
            Source     = 'https://dotnet.microsoft.com/download/dotnet/6.0 (Hosting Bundle 6.0.36)'
        }
        @{
            # Non-Sitecore .NET Core 2.1 sites (for example a project's API). Also registers the V1 AspNetCoreModule.
            Name       = 'ASP.NET Core 2.1 Hosting Bundle (.NET Core 2.1 sites)'
            File       = 'dotnet-hosting-2.1.*-win.exe'
            Type       = 'exe'
            Arguments  = '/install /quiet /norestart'
            DetectFile = 'C:\Program Files\dotnet\shared\Microsoft.AspNetCore.App\2.1.*'
            Source     = 'https://dotnet.microsoft.com/download/dotnet/2.1 (Hosting Bundle 2.1.30)'
        }
    )
}
