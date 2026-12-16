<#
.SYNOPSIS
    Pre-Flight Readiness & Drift Validator for UiPath Standalone Orchestrator (Windows Server / IIS / SQL).

.DESCRIPTION
    A zero-dependency, read-only diagnostic script that verifies every Windows Server, IIS, .NET,
    SSL Certificate (including SANs, Trusted Root trust, and Private Key ACL permissions for IIS_IUSRS /
    Identity AppPool), Local Security Policy (SeBatchLogonRight), Firewall, and SQL Server connectivity
    prerequisite BEFORE running UiPathOrchestrator.msi.

    Official References:
    - Prerequisites: https://docs.uipath.com/orchestrator/standalone/2024.10/installation-guide/orchestrator-is-prerequisites-for-installation
    - Software Requirements: https://docs.uipath.com/orchestrator/standalone/2024.10/installation-guide/orchestrator-software-requirements
    - Server Roles & Features: https://docs.uipath.com/orchestrator/standalone/2022.10/installation-guide/server-roles-and-features
    - HTTPS Certificates & Private Key ACLs: https://docs.uipath.com/orchestrator/standalone/2025.10/installation-guide/using-a-certificate-for-the-https-protocol

.PARAMETER SqlServerHost
    Optional hostname or IP address of the SQL Server machine to test TCP port 1433 connectivity.

.PARAMETER SqlPort
    TCP port for SQL Server (default: 1433).

.PARAMETER CertThumbprint
    Optional thumbprint of the SSL certificate in Cert:\LocalMachine\My to inspect specifically.
    If omitted, the script scans all valid certificates matching the machine's FQDN or hostname.

.EXAMPLE
    .\Test-UiPathStandalonePrerequisites.ps1 -SqlServerHost "sql-vm01.lab.local"
#>

[CmdletBinding()]
param (
    [Parameter(Mandatory = $false)]
    [string]$SqlServerHost = "localhost",

    [Parameter(Mandatory = $false)]
    [int]$SqlPort = 1433,

    [Parameter(Mandatory = $false)]
    [string]$CertThumbprint = ""
)

$ErrorActionPreference = "Continue"
$script:PassCount = 0
$script:WarnCount = 0
$script:FailCount = 0

function Write-CheckResult {
    param (
        [Parameter(Mandatory = $true)][ValidateSet("PASS", "WARN", "FAIL")][string]$Status,
        [Parameter(Mandatory = $true)][string]$Category,
        [Parameter(Mandatory = $true)][string]$Check,
        [Parameter(Mandatory = $true)][string]$Details,
        [Parameter(Mandatory = $false)][string]$FixHint = ""
    )

    switch ($Status) {
        "PASS" {
            $script:PassCount++
            Write-Host "[PASS] " -ForegroundColor Green -NoNewline
        }
        "WARN" {
            $script:WarnCount++
            Write-Host "[WARN] " -ForegroundColor Yellow -NoNewline
        }
        "FAIL" {
            $script:FailCount++
            Write-Host "[FAIL] " -ForegroundColor Red -NoNewline
        }
    }

    Write-Host "[$Category] $Check -> " -NoNewline
    Write-Host $Details
    if ($Status -ne "PASS" -and $FixHint -ne "") {
        Write-Host "       Fix: $FixHint" -ForegroundColor Cyan
    }
}

Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host " UiPath Standalone Orchestrator - Pre-Flight Infrastructure Validator" -ForegroundColor Cyan
Write-Host " Host: $env:COMPUTERNAME | Date: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor Cyan
Write-Host "================================================================================" -ForegroundColor Cyan

# ------------------------------------------------------------------------------
# 1. Administrator Elevation & PowerShell Version
# ------------------------------------------------------------------------------
$currentPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
$isAdmin = $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if ($isAdmin) {
    Write-CheckResult -Status "PASS" -Category "OS" -Check "Administrator Privileges" -Details "Running in an elevated PowerShell session."
} else {
    Write-CheckResult -Status "FAIL" -Category "OS" -Check "Administrator Privileges" `
        -Details "Not running as Administrator. Certificate private key ACLs and IIS checks require elevation." `
        -FixHint "Right-click PowerShell and select 'Run as Administrator'."
}

$psVer = $PSVersionTable.PSVersion
if ($psVer.Major -ge 5 -and ($psVer.Major -gt 5 -or $psVer.Minor -ge 1)) {
    Write-CheckResult -Status "PASS" -Category "OS" -Check "PowerShell Version" -Details "Detected v$($psVer.ToString()) (Minimum required: 5.1)."
} else {
    Write-CheckResult -Status "FAIL" -Category "OS" -Check "PowerShell Version" `
        -Details "Detected v$($psVer.ToString()). Minimum required is 5.1." `
        -FixHint "Install Windows Management Framework 5.1."
}

# ------------------------------------------------------------------------------
# 2. Hardware Sizing (CPU, RAM, Free Disk)
# ------------------------------------------------------------------------------
$cpuCores = (Get-CimInstance Win32_Processor | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
$ramGB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
$sysDrive = Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':'))
$freeDiskGB = [math]::Round($sysDrive.Free / 1GB, 1)

if ($cpuCores -ge 4) {
    Write-CheckResult -Status "PASS" -Category "Hardware" -Check "CPU Cores" -Details "$cpuCores logical cores detected (Minimum: 4)."
} else {
    Write-CheckResult -Status "WARN" -Category "Hardware" -Check "CPU Cores" `
        -Details "$cpuCores logical cores detected (Recommended minimum is 4 vCPU)." `
        -FixHint "Increase VM vCPU allocation to at least 4 cores."
}

if ($ramGB -ge 7.5) {
    Write-CheckResult -Status "PASS" -Category "Hardware" -Check "System Memory (RAM)" -Details "$ramGB GB RAM detected (Recommended: 8+ GB)."
} elseif ($ramGB -ge 3.8) {
    Write-CheckResult -Status "WARN" -Category "Hardware" -Check "System Memory (RAM)" `
        -Details "$ramGB GB RAM detected. Meets bare minimum (4 GB) but 8+ GB is strongly recommended for Orchestrator + Identity Server." `
        -FixHint "Increase VM RAM to 8 GB to prevent IIS Application Pool memory recycling."
} else {
    Write-CheckResult -Status "FAIL" -Category "Hardware" -Check "System Memory (RAM)" `
        -Details "$ramGB GB RAM detected (Minimum required: 4 GB; Recommended: 8 GB)." `
        -FixHint "Increase VM RAM to at least 8 GB."
}

if ($freeDiskGB -ge 20) {
    Write-CheckResult -Status "PASS" -Category "Hardware" -Check "System Drive Free Space" -Details "$freeDiskGB GB free on $($env:SystemDrive)."
} else {
    Write-CheckResult -Status "WARN" -Category "Hardware" -Check "System Drive Free Space" `
        -Details "Only $freeDiskGB GB free on $($env:SystemDrive)." `
        -FixHint "Ensure at least 20-50 GB free space for IIS logs, NuGet packages, and MSI temp extraction."
}

# ------------------------------------------------------------------------------
# 3. .NET Framework, ASP.NET Core Hosting Bundle & IIS URL Rewrite
# ------------------------------------------------------------------------------
$netReg = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -ErrorAction SilentlyContinue
if ($null -ne $netReg -and $netReg.Release -ge 461808) {
    Write-CheckResult -Status "PASS" -Category ".NET" -Check ".NET Framework 4.7.2+" -Details "Release $($netReg.Release) installed."
} else {
    Write-CheckResult -Status "FAIL" -Category ".NET" -Check ".NET Framework 4.7.2+" `
        -Details ".NET Framework 4.7.2 or higher was not found." `
        -FixHint "Install .NET Framework 4.8 Runtime and reboot."
}

$ancmDllPath = "$env:ProgramFiles\IIS\Asp.Net Core Module\V2\aspnetcorev2.dll"
if (Test-Path $ancmDllPath) {
    $ancmVer = (Get-Item $ancmDllPath).VersionInfo.ProductVersion
    Write-CheckResult -Status "PASS" -Category "IIS Modules" -Check "ASP.NET Core IIS Module V2 (Hosting Bundle)" `
        -Details "aspnetcorev2.dll present (Version: $ancmVer)."
} else {
    Write-CheckResult -Status "FAIL" -Category "IIS Modules" -Check "ASP.NET Core IIS Module V2 (Hosting Bundle)" `
        -Details "aspnetcorev2.dll is MISSING. Orchestrator and Identity Server will fail with HTTP 500.19 / 502.5." `
        -FixHint "Download the ASP.NET Core Hosting Bundle, run 'dotnet-hosting-win.exe OPT_NO_RUNTIME=1', then run 'iisreset'."
}

$urlRewriteReg = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\IIS Extensions\URL Rewrite' -ErrorAction SilentlyContinue
if ($null -ne $urlRewriteReg) {
    Write-CheckResult -Status "PASS" -Category "IIS Modules" -Check "IIS URL Rewrite Module" -Details "Installed in registry."
} else {
    Write-CheckResult -Status "FAIL" -Category "IIS Modules" -Check "IIS URL Rewrite Module" `
        -Details "IIS URL Rewrite Module is MISSING." `
        -FixHint "Download and install IIS URL Rewrite 2.1 from https://www.iis.net/downloads/microsoft/url-rewrite"
}

# ------------------------------------------------------------------------------
# 4. Required Windows Server & IIS Optional Features (All 17 Official Features)
# ------------------------------------------------------------------------------
$requiredFeatures = @(
    'IIS-DefaultDocument',
    'IIS-HttpErrors',
    'IIS-StaticContent',
    'IIS-RequestFiltering',
    'IIS-CertProvider',
    'IIS-IPSecurity',
    'IIS-URLAuthorization',
    'IIS-ApplicationInit',
    'IIS-WindowsAuthentication',
    'IIS-NetFxExtensibility45',
    'IIS-ASPNET45',
    'IIS-ISAPIExtensions',
    'IIS-ISAPIFilter',
    'IIS-WebSockets',
    'IIS-ManagementConsole',
    'IIS-ManagementScriptingTools',
    'ClientForNFS-Infrastructure'
)

$missingFeatures = @()
if ($isAdmin) {
    foreach ($feat in $requiredFeatures) {
        $fObj = Get-WindowsOptionalFeature -Online -FeatureName $feat -ErrorAction SilentlyContinue
        if ($null -eq $fObj -or $fObj.State -ne 'Enabled') {
            $missingFeatures += $feat
        }
    }

    if ($missingFeatures.Count -eq 0) {
        Write-CheckResult -Status "PASS" -Category "IIS Features" -Check "All 17 Required IIS/Windows Features" `
            -Details "Every feature from InstallRolesAndFeatures.ps1 is Enabled."
    } else {
        Write-CheckResult -Status "FAIL" -Category "IIS Features" -Check "Required IIS/Windows Features" `
            -Details "Missing $($missingFeatures.Count) feature(s): $($missingFeatures -join ', ')" `
            -FixHint "Run .\InstallRolesAndFeatures.ps1 as Administrator."
    }
} else {
    Write-CheckResult -Status "WARN" -Category "IIS Features" -Check "Required IIS/Windows Features" `
        -Details "Skipped Get-WindowsOptionalFeature check because session is not elevated."
}

# ------------------------------------------------------------------------------
# 5. HTTPS SSL Certificate, SAN Match, Trusted Root, & Private Key Permissions
#    (The #1 Cause of Rollbacks at 90% During Task 2.2)
# ------------------------------------------------------------------------------
$fqdn = [System.Net.Dns]::GetHostByName($env:COMPUTERNAME).HostName
$shortName = $env:COMPUTERNAME

$personalCerts = Get-ChildItem -Path "Cert:\LocalMachine\My" -ErrorAction SilentlyContinue
if ($CertThumbprint -ne "") {
    $candidateCerts = $personalCerts | Where-Object { $_.Thumbprint -eq $CertThumbprint }
} else {
    $candidateCerts = $personalCerts | Where-Object {
        $_.HasPrivateKey -and (
            $_.Subject -match [regex]::Escape($fqdn) -or
            $_.Subject -match [regex]::Escape($shortName) -or
            ($_.DnsNameList.Unicode -contains $fqdn) -or
            ($_.DnsNameList.Unicode -contains $shortName)
        )
    }
}

if ($null -eq $candidateCerts -or @($candidateCerts).Count -eq 0) {
    Write-CheckResult -Status "FAIL" -Category "Certificate" -Check "SSL Certificate in LocalMachine\My" `
        -Details "No certificate with a Private Key matching '$fqdn' or '$shortName' found in Cert:\LocalMachine\My." `
        -FixHint "Generate or import a SAN SSL certificate into Local Computer -> Personal -> Certificates."
} else {
    $cert = @($candidateCerts)[0]
    Write-CheckResult -Status "PASS" -Category "Certificate" -Check "SSL Certificate Found" `
        -Details "Subject: '$($cert.Subject)' | Thumbprint: $($cert.Thumbprint)"

    # 5a. Validity Period
    $now = Get-Date
    if ($cert.NotAfter -gt $now -and $cert.NotBefore -le $now) {
        Write-CheckResult -Status "PASS" -Category "Certificate" -Check "Certificate Expiration" `
            -Details "Valid until $($cert.NotAfter.ToString('yyyy-MM-dd'))."
    } else {
        Write-CheckResult -Status "FAIL" -Category "Certificate" -Check "Certificate Expiration" `
            -Details "Certificate is expired or not yet valid (NotBefore: $($cert.NotBefore), NotAfter: $($cert.NotAfter))." `
            -FixHint "Reissue a valid certificate."
    }

    # 5b. Subject Alternative Name (SAN) Check
    $sanList = @($cert.DnsNameList.Unicode)
    if ($sanList -contains $fqdn) {
        Write-CheckResult -Status "PASS" -Category "Certificate" -Check "Subject Alternative Name (SAN)" `
            -Details "SAN includes machine FQDN '$fqdn' (All SANs: $($sanList -join ', '))."
    } else {
        Write-CheckResult -Status "FAIL" -Category "Certificate" -Check "Subject Alternative Name (SAN)" `
            -Details "SAN list ($($sanList -join ', ')) does NOT contain exact FQDN '$fqdn'." `
            -FixHint "Identity Server OIDC calls will fail TLS validation. Recreate certificate with -DnsName '$fqdn'."
    }

    # 5c. RSA Public Key Length >= 2048 bits (Required by Identity Server token signing)
    $keySize = $cert.PublicKey.Key.KeySize
    if ($keySize -ge 2048) {
        Write-CheckResult -Status "PASS" -Category "Certificate" -Check "RSA Key Length (Identity Server)" `
            -Details "$keySize-bit key detected (Minimum required: 2048-bit)."
    } else {
        Write-CheckResult -Status "FAIL" -Category "Certificate" -Check "RSA Key Length (Identity Server)" `
            -Details "$keySize-bit key detected. Identity Server requires at least 2048-bit." `
            -FixHint "Regenerate certificate with -KeyLength 2048."
    }

    # 5d. Trusted Root CA Chain Check
    $rootCerts = Get-ChildItem -Path "Cert:\LocalMachine\Root" -ErrorAction SilentlyContinue
    $inRoot = $rootCerts | Where-Object { $_.Thumbprint -eq $cert.Thumbprint -or $_.Subject -eq $cert.Issuer }
    if ($null -ne $inRoot) {
        Write-CheckResult -Status "PASS" -Category "Certificate" -Check "Trusted Root Certification Authorities" `
            -Details "Certificate or its issuing CA is present in Cert:\LocalMachine\Root."
    } else {
        Write-CheckResult -Status "FAIL" -Category "Certificate" -Check "Trusted Root Certification Authorities" `
            -Details "Self-signed/CA certificate is NOT trusted in Cert:\LocalMachine\Root." `
            -FixHint "Copy the certificate into Local Computer -> Trusted Root Certification Authorities."
    }

    # 5e. Private Key File ACL Check (IIS_IUSRS / ApplicationPoolIdentity Read Access)
    if ($isAdmin) {
        try {
            $rsaCert = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
            $keyName = $rsaCert.Key.UniqueName
            $keyPaths = @(
                "$env:ProgramData\Microsoft\Crypto\RSA\MachineKeys\$keyName",
                "$env:ProgramData\Microsoft\Crypto\Keys\$keyName"
            )
            $foundKeyPath = $keyPaths | Where-Object { Test-Path $_ } | Select-Object -First 1

            if ($null -ne $foundKeyPath) {
                $acl = Get-Acl -Path $foundKeyPath
                $identities = @($acl.Access | ForEach-Object { $_.IdentityReference.Value })
                $hasIisPerm = $identities | Where-Object { $_ -match "IIS_IUSRS" -or $_ -match "IIS APPPOOL" -or $_ -match "Everyone" }

                if ($null -ne $hasIisPerm) {
                    Write-CheckResult -Status "PASS" -Category "Certificate" -Check "Private Key ACL Permissions" `
                        -Details "Private key grants access to: $($hasIisPerm -join ', ')."
                } else {
                    Write-CheckResult -Status "FAIL" -Category "Certificate" -Check "Private Key ACL Permissions" `
                        -Details "IIS_IUSRS / IIS AppPool\Identity does NOT have Read permission on the certificate's Private Key! (Current ACL: $($identities -join ', '))" `
                        -FixHint "Open certlm.msc -> Personal -> Certificates -> Right-click cert -> All Tasks -> Manage Private Keys -> Add 'IIS_IUSRS' with Read & Full Control."
                }
            } else {
                Write-CheckResult -Status "WARN" -Category "Certificate" -Check "Private Key ACL Permissions" `
                    -Details "Could not locate physical key file on disk to inspect ACLs." `
                    -FixHint "Verify manually in certlm.msc -> All Tasks -> Manage Private Keys that IIS_IUSRS has Read access."
            }
        } catch {
            Write-CheckResult -Status "WARN" -Category "Certificate" -Check "Private Key ACL Permissions" `
                -Details "Unable to read CNG/CAPI key container ACL automatically: $($_.Exception.Message)" `
                -FixHint "Verify manually in certlm.msc -> All Tasks -> Manage Private Keys that IIS_IUSRS has Read access."
        }
    }
}

# ------------------------------------------------------------------------------
# 6. Local Security Policy: 'Log on as a batch job' (SeBatchLogonRight)
# ------------------------------------------------------------------------------
if ($isAdmin) {
    $tempInf = Join-Path $env:TEMP "secpol_export_$PID.inf"
    secedit /export /cfg $tempInf /areas USER_RIGHTS | Out-Null
    if (Test-Path $tempInf) {
        $batchLine = Get-Content $tempInf | Where-Object { $_ -match "^SeBatchLogonRight" }
        Remove-Item $tempInf -Force -ErrorAction SilentlyContinue
        # S-1-5-32-568 is the well-known SID for BUILTIN\IIS_IUSRS
        if ($batchLine -match "S-1-5-32-568" -or $batchLine -match "IIS_IUSRS") {
            Write-CheckResult -Status "PASS" -Category "Security Policy" -Check "Log on as a batch job (SeBatchLogonRight)" `
                -Details "IIS_IUSRS (S-1-5-32-568) is granted SeBatchLogonRight."
        } else {
            Write-CheckResult -Status "WARN" -Category "Security Policy" -Check "Log on as a batch job (SeBatchLogonRight)" `
                -Details "Could not confirm IIS_IUSRS in SeBatchLogonRight ($batchLine)." `
                -FixHint "Open secpol.msc -> Local Policies -> User Rights Assignment -> 'Log on as a batch job' and ensure IIS_IUSRS / AppPool user is listed."
        }
    }
}

# ------------------------------------------------------------------------------
# 7. Network, Firewall (Port 443), and SQL Server Reachability (Port 1433)
# ------------------------------------------------------------------------------
$fw443 = Get-NetFirewallPortFilter -Protocol TCP -ErrorAction SilentlyContinue | Where-Object { $_.LocalPort -eq 443 }
if ($null -ne $fw443) {
    Write-CheckResult -Status "PASS" -Category "Network" -Check "Windows Firewall TCP Port 443" `
        -Details "Firewall port filter for LocalPort 443 exists."
} else {
    Write-CheckResult -Status "WARN" -Category "Network" -Check "Windows Firewall TCP Port 443" `
        -Details "No explicit LocalPort 443 firewall filter found yet (note: UiPathOrchestrator.msi can add this if checked)." `
        -FixHint "Run: New-NetFirewallRule -DisplayName 'UiPath HTTPS 443' -Direction Inbound -Protocol TCP -LocalPort 443 -Action Allow"
}

Write-Host "`nTesting TCP connectivity to SQL Server ($SqlServerHost : $SqlPort)..." -ForegroundColor Gray
$tcpClient = New-Object System.Net.Sockets.TcpClient
try {
    $asyncResult = $tcpClient.BeginConnect($SqlServerHost, $SqlPort, $null, $null)
    $wait = $asyncResult.AsyncWaitHandle.WaitOne(3000, $false)
    if ($wait -and $tcpClient.Connected) {
        Write-CheckResult -Status "PASS" -Category "SQL Network" -Check "SQL Server TCP Reachability" `
            -Details "Successfully connected to $SqlServerHost on TCP port $SqlPort."
    } else {
        Write-CheckResult -Status "FAIL" -Category "SQL Network" -Check "SQL Server TCP Reachability" `
            -Details "Connection timed out or refused to $SqlServerHost on TCP port $SqlPort." `
            -FixHint "Enable TCP/IP on static port 1433 in SQL Server Configuration Manager, restart SQL service, and open TCP 1433 in Windows Firewall."
    }
} catch {
    Write-CheckResult -Status "FAIL" -Category "SQL Network" -Check "SQL Server TCP Reachability" `
        -Details "Failed to connect to $SqlServerHost on TCP port $SqlPort ($($_.Exception.Message))." `
        -FixHint "Verify SQL Server hostname/IP, SQL service status, and TCP 1433 firewall rules."
} finally {
    $tcpClient.Close()
}

Write-Host "`n================================================================================" -ForegroundColor Cyan
Write-Host (" SUMMARY: {0} PASSED | {1} WARNINGS | {2} FAILED" -f $script:PassCount, $script:WarnCount, $script:FailCount) -ForegroundColor Cyan
Write-Host "================================================================================" -ForegroundColor Cyan

if ($script:FailCount -gt 0) {
    Write-Host " Result: DO NOT run UiPathOrchestrator.msi yet. Fix the [FAIL] items above first." -ForegroundColor Red
    exit 1
} else {
    Write-Host " Result: Machine is READY for UiPathOrchestrator.msi installation!" -ForegroundColor Green
    exit 0
}
