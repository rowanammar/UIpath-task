**Machine:** ORCH 1 (Windows Server)  
**Assigned IP:** `192.168.6.230`  
**Domain / FQDN:** `orchestrator.lab.local`  
**SQL Partner:** SQL (192.168.6.231 / `sql.lab.local`)
  
  

## SQL Server Setup — VM 2: SQL (192.168.6.231)

  
### SQL Step 1: Install SQL Server & Enable Mixed Mode Auth

- **What was done:** Installed SQL Server (Standard/Developer edition), selected **Mixed Mode** authentication during setup, set a strong `sa` password, and added current user as SQL Administrator.

- **Why:** UiPath Orchestrator connects via SQL Authentication (not Windows Auth) since we are in a Workgroup — Mixed Mode must be enabled or logins will fail with Error 18456.

  

![SQL Server 2022 Setup Complete](screenshots/ss_SQLSetupComplete.png)

### SQL Step 2: Enable TCP/IP on Static Port 1433

- **What was done:** Opened SQL Server Configuration Manager → Protocols for MSSQLSERVER → enabled TCP/IP → set `TCP Port = 1433` under IPAll → cleared TCP Dynamic Ports → restarted the SQL Server service.

- **Why:** Orchestrator connects to SQL over the network using TCP. Dynamic Ports change on every restart, so a static port 1433 is required for a stable connection string.

  

![SQL Server Configuration Manager - TCP/IP Port 1433 Static Configuration](screenshots/SQLPorts.png)

  

### SQL Step 3: Open Firewall for TCP 1433

- **What was done:** Created an inbound Windows Firewall rule to allow TCP 1433.

- **Why:** Without this rule, the ORCH machine cannot reach SQL over the network.

  

### SQL Step 4: Create Login, Database & User (Hardening Path — db_owner)

- **What was done:** Used the hardened alternative from Mazen's guide — created the database manually and granted `db_owner` on it only (instead of `sysadmin` on the whole server).

- **Query used:**

  ```sql

  USE [master];

  GO

  

  IF NOT EXISTS (SELECT name FROM sys.server_principals WHERE name = N'uipath_admin')

  BEGIN

      CREATE LOGIN [uipath_admin]

      WITH PASSWORD = N'ChangeMe_StrongPass1',

      CHECK_POLICY = OFF,

      DEFAULT_DATABASE = [UiPath];

  END

  GO

  

  IF DB_ID(N'UiPath') IS NULL

  BEGIN

      CREATE DATABASE [UiPath];

  END

  GO

  

  USE [UiPath];

  IF NOT EXISTS (SELECT name FROM sys.database_principals WHERE name = N'uipath_admin')

  BEGIN

      CREATE USER [uipath_admin] FOR LOGIN [uipath_admin];

  END

  ALTER ROLE [db_owner] ADD MEMBER [uipath_admin];

  GO

  ```

- **Why:** `db_owner` on the specific database is the least-privilege approach. The MSI can still create tables and run migrations because it owns the database. `sysadmin` is broader and not needed for a lab that follows good security practices.

  

![SSMS Connected as uipath_admin](screenshots/SSMSConnectedAsUipath_admin.png)

![Database UiPath Security User uipath_admin with db_owner Role](screenshots/userUipath_adminCreated.png)

  

### SQL Step 5: Configure Max Server Memory

- **What was done:** Capped SQL Server RAM usage to leave headroom for the OS.

- **Query used:**

  ```sql

  EXEC sys.sp_configure N'show advanced options', 1;

  RECONFIGURE;

  EXEC sys.sp_configure N'max server memory (MB)', 4096;

  RECONFIGURE;

  EXEC sys.sp_configure N'max server memory (MB)';

  GO

  ```

- **Why:** Without a memory cap, SQL Server can consume all available RAM and starve the OS and other processes. 4096 MB was set, leaving the remainder free for Windows.

  

### SQL Step 6: Verification Queries Run

- **What was done:** Confirmed the login, role membership, and memory setting are all correct.

- **Queries used:**

  ```sql

  -- Check login exists and is not disabled

  SELECT name, is_disabled, default_database_name

  FROM sys.server_principals

  WHERE name = N'uipath_admin';

  

  -- Check db_owner role membership in the UiPath database

  USE [UiPath];

  SELECT dp.name AS db_user, r.name AS role_name

  FROM sys.database_role_members drm

  JOIN sys.database_principals r ON drm.role_principal_id = r.principal_id

  JOIN sys.database_principals dp ON drm.member_principal_id = dp.principal_id

  WHERE dp.name = N'uipath_admin';

  

  -- Confirm max memory setting

  SELECT name, value, value_in_use

  FROM sys.configurations

  WHERE name = N'max server memory (MB)';

  ```

- **Expected results:**

  - `is_disabled = 0`, login exists with `default_database_name = UiPath`

  - `role_name = db_owner` for `uipath_admin`

  - `value_in_use = 4096` for max server memory

  

![SQL Verification Queries Output in SSMS](screenshots/VerificationQueriesRun.png)

  

---

  

## 1. Network & Name Resolution (Phase 0)

  

### Step 1.1: Configure Local Hosts File

- **What I did:** Added host resolution entries so this machine knows who `orchestrator.lab.local` and `sql.lab.local` are.

- **Command:**

  ```

  notepad C:\Windows\System32\drivers\etc\hosts

  ```

  *Added lines:*

  ```

  192.168.6.230  orchestrator.lab.local

  192.168.6.231  sql.lab.local

  ```

- **Why:** We are in a Workgroup environment (no active local DNS server). Both Orchestrator and Identity Server need to resolve their own FQDN and reach SQL by name.

  

### Step 1.2: Flush DNS Resolver Cache

- **What I did:** Cleared the local DNS cache.

- **Command:**

  ```powershell

  ipconfig /flushdns

  ```

- **Why:** Forces Windows to immediately pick up the changes made in the `hosts` file without waiting.

  

### Step 1.3: Connectivity Test to SQL

- **What I did:** Pinged the SQL machine by its FQDN name.

- **Command:**

  ```powershell

  ping sql.lab.local

  ```

- **Why:** Confirmed that name resolution works and that there is active reachability to the SQL VM.

  

---

  

## 2. Directory Setup & Permissions (Phase 2 Prep)

  

### Step 2.1: Create Setup Working Directory

- **What I did:** Created a dedicated directory `C:\Setup`.

- **Command:**

  ```powershell

  New-Item -ItemType Directory -Path C:\Setup -Force

  ```

- **Why:** Keeps all installation scripts, tools, certificates, and MSIs organized in one standard location.

  

### Step 2.2: Stage Installation Scripts

- **What I did:** Placed `InstallRolesAndFeatures.ps1` and `Test-UiPathStandalonePrerequisites.ps1` into `C:\Setup`.

- **Why:** These scripts are required to enable IIS prerequisites and validate the environment before launching the MSI.

  

### Step 2.3: Unblock Downloaded Files

- **What I did:** Removed the Windows "Zone.Identifier" security lock from all files in the folder.

- **Command:**

  ```powershell

  cd C:\Setup

  Get-ChildItem | Unblock-File

  ```

- **Why:** Windows automatically marks files downloaded from the web or copied over the network as "Blocked", which prevents PowerShell scripts from running cleanly.

  

### Step 2.4: Set PowerShell Execution Policy

- **What I did:** Set the execution policy to `Bypass` for the current PowerShell process.

- **Command:**

  ```powershell

  Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force

  ```

- **Why:** Allows execution of unsigned or locally authored PowerShell scripts for the duration of this session without prompting.

  

---

  

## 3. IIS & Windows Roles Installation (Phase 2.1)

  

### Step 3.1: Run Roles and Features Installer Script

- **What I did:** Executed the feature installation script.

- **Command:**

  ```powershell

  .\Install-OrchestratorFeatures.ps1

  ```

- **Why:** Installs the core IIS Web Server role and all 17 required sub-features (ASP.NET 4.5, WebSockets, URL Authorization, Windows Authentication, etc.).

  

### Step 3.2: Verify Feature Installation Log

- **What I did:** Checked the end of the installation log to confirm it processed all features.

- **Command:**

  ```powershell

  Get-Content .\Install-OrchestratorFeatures.log | Select-Object -Last 40

  ```

- **Why:** Because the script runs with `SilentlyContinue`, checking the log verifies that all 17 features reached `Enabled` without hidden fatal errors.

  

### Step 3.3: Restart Server

- **What I did:** Rebooted the ORCH machine.

- **Command:**

  ```powershell

  Restart-Computer

  ```

- **Why:** Certain components (such as ClientForNFS and IIS kernel modules) require a reboot to finalize registration in the OS.

  

---

  

## 4. ASP.NET Core & URL Rewrite (Phase 2.2 – 2.4)

  

### Step 4.1: Move Installers to `C:\Setup`

- **What I did:** Moved `dotnet-hosting-10.0.15-win.exe` and `rewrite_amd64_en-US.msi` from `Downloads` into `C:\Setup`.

- **Command:**

  ```powershell

  Move-Item "$env:USERPROFILE\Downloads\dotnet-hosting-10.0.15-win.exe" "C:\Setup\"

  Move-Item "$env:USERPROFILE\Downloads\rewrite_amd64_en-US.msi" "C:\Setup\"

  cd C:\Setup

  Get-ChildItem | Unblock-File

  ```

- **Why:** Centralizes all installation assets in `C:\Setup` and removes file transfer blocks.

  

### Step 4.2: Install ASP.NET Core Hosting Bundle

- **What I did:** Installed the ASP.NET Core Module (ANCM) silently without installing a standalone desktop runtime.

- **Command:**

  ```powershell

  .\dotnet-hosting-10.0.15-win.exe OPT_NO_RUNTIME=1 /install /quiet /norestart

  ```

- **Why:** Orchestrator runs as an ASP.NET Core web application hosted inside IIS; it strictly requires the IIS ASP.NET Core Module v 2 (`aspnetcorev2.dll`).

  

### Step 4.3: Verify ASP.NET Core Module Registration

- **What I did:** Confirmed that the module DLL exists on the disk.

- **Command:**

  ```powershell

  Test-Path "$env:ProgramFiles\IIS\Asp.Net Core Module\V2\aspnetcorev2.dll"

  ```

- **Why:** Returned `True`, confirming the IIS module was successfully registered.

  

### Step 4.4: Install IIS URL Rewrite 2.1

- **What I did:** Installed the official Microsoft IIS URL Rewrite 2.1 module silently.

- **Command:**

  ```powershell

  Start-Process msiexec.exe -ArgumentList '/i C:\Setup\rewrite_amd64_en-US.msi /qn /norestart' -Wait

  ```

- **Why:** Orchestrator and Identity Server rely on IIS URL rewriting to handle reverse-proxying, SignalR routing, and redirect logic.

  

### Step 4.5: Reset IIS and Verify Web Services

- **What I did:** Restarted IIS and verified the state of the web services.

- **Command:**

  ```powershell

  iisreset

  Get-Service W 3 SVC, WAS | Select-Object Name, Status

  ```

- **Why:** Re-initializes IIS with the newly installed native modules and ensures both `W 3 SVC` and `WAS` are `Running`.

  

---

  

## 5. User Rights Assignment Check (Phase 2.6)

  

### Step 5.1: Export and Audit "Log on as a batch job" Right

- **What I did:** Exported the current local security policy and checked who has `SeBatchLogonRight`.

- **Command:**

  ```powershell

  secedit /export /cfg C:\Setup\secpol.inf /areas USER_RIGHTS

  Select-String -Path C:\Setup\secpol.inf -Pattern 'SeBatchLogonRight'

  ```

- **Output Verified:** Included `*S-1-5-32-568`

- **Why:** `S-1-5-32-568` is the well-known SID of the `IIS_IUSRS` group. Already present — no manual `secpol.msc` edit required.

  

---

  

## 6. SSL Certificate Generation & Configuration (Phase 3)

  

### Step 6.1: Generate Self-Signed SAN Certificate

- **What I did:** Created a 2048-bit RSA self-signed certificate with Subject Alternative Names covering the FQDN, short hostname, and localhost.

- **Command:**

  ```powershell

  $fqdn = "orchestrator.lab.local"

  $cert = New-SelfSignedCertificate `

      -Subject "CN=$fqdn" `

      -DnsName $fqdn, "ORCH 1", "localhost" `

      -FriendlyName "UiPath Orchestrator" `

      -CertStoreLocation "Cert:\LocalMachine\My" `

      -Provider "Microsoft RSA SChannel Cryptographic Provider" `

      -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA 256 `

      -KeySpec KeyExchange `

      -KeyExportPolicy Exportable `

      -NotAfter (Get-Date).AddYears(3)

  

  $thumb = $cert.Thumbprint

  Write-Host "THUMBPRINT: $thumb" -ForegroundColor Green

  ```

- **Thumbprint generated:** `645 A 7 CB 0 E 8 CDA 0 DE 4 DC 0 CE 4 C 7 A 3 E 657 E 2581 D 9 DC`

- **Why:** UiPath requires a certificate with correct SANs. The `-Provider "Microsoft RSA SChannel Cryptographic Provider"` and `-KeySpec KeyExchange` flags are mandatory — without them, the MSI rolls back at ~90% due to private key access errors.

  

### Step 6.2: Export Public `.cer` and Backup `.pfx`

- **What I did:** Exported the public certificate (to distribute to Robot VM later) and a PFX backup.

- **Command:**

  ```powershell

  New-Item -ItemType Directory -Force -Path C:\Setup\Cert | Out-Null

  Export-Certificate -Cert $cert -FilePath C:\Setup\Cert\orchestrator.cer | Out-Null

  $pfxPass = ConvertTo-SecureString "Pfx_Str 0 ngPass 1" -AsPlainText -Force

  Export-PfxCertificate -Cert $cert -FilePath C:\Setup\Cert\orchestrator.pfx -Password $pfxPass | Out-Null

  ```

- **Why:** The `.cer` (public only) will be imported on the Robot VM so it trusts this Orchestrator. The `.pfx` is a password-protected backup of the full certificate including private key.

  

### Step 6.3: Import Certificate into Trusted Root Store

- **What I did:** Made ORCH 1 trust its own certificate.

- **Command:**

  ```powershell

  Import-Certificate -FilePath C:\Setup\Cert\orchestrator.cer -CertStoreLocation Cert:\LocalMachine\Root

  ```

- **Why:** Identity Server makes HTTPS calls back to itself (`orchestrator.lab.local/identity/...`). If the cert is not in the Trusted Root store on the same machine, those internal OIDC calls fail with SSL errors.

  

### Step 6.4: Grant `IIS_IUSRS` Full Control on the Private Key

- **What I did:** Gave the IIS worker process identity access to read the certificate's private key.

- **Command:**

  ```powershell

  $keyName = $cert.PrivateKey.CspKeyContainerInfo.UniqueKeyContainerName

  $keyPath = Join-Path "$env:ProgramData\Microsoft\Crypto\RSA\MachineKeys" $keyName

  $acl = Get-Acl -Path $keyPath

  $rule = New-Object System.Security.AccessControl.FileSystemAccessRule("IIS_IUSRS","FullControl","Allow")

  $acl.AddAccessRule($rule)

  Set-Acl -Path $keyPath -AclObject $acl

  ```

- **Verified:** `BUILTIN\IIS_IUSRS — FullControl` appeared in ACL output.

- **Why:** Without this, Identity Server throws `Access Denied` / `Keyset does not exist` on startup and returns HTTP 500.

  

### Step 6.5: Open Inbound Firewall Port 443

- **What I did:** Created a Windows Firewall inbound allow rule for HTTPS.

- **Command:**

  ```powershell

  New-NetFirewallRule -DisplayName "UiPath HTTPS 443" -Direction Inbound -Protocol TCP -LocalPort 443 -Action Allow -Profile Any

  ```

- **Why:** Without this rule, browsers and robots on other machines cannot reach Orchestrator on port 443.

  

### Step 6.6: Verify Certificate with CertUtil

- **What I did:** Ran a full chain verification of the certificate.

- **Command:**

  ```powershell

  certutil -v -verifystore My 645 A 7 CB 0 E 8 CDA 0 DE 4 DC 0 CE 4 C 7 A 3 E 657 E 2581 D 9 DC

  ```

- **Result:** `Certificate is valid` / `CertUtil: -verifystore command completed successfully.`

- **Why:** Confirms the private key is attached, the provider is correct, the SANs are present, and the chain resolves cleanly before trusting the MSI with it.

  

---

  

## 7. MSI Installation Wizard (Phase 4)

  

### Step 7.1: Launch MSI with Verbose Logging

- **What I did:** Started the installer from PowerShell with full logging enabled.

- **Command:**

  ```powershell

  cd C:\Setup

  Start-Process msiexec.exe -ArgumentList '/i C:\Setup\UiPathOrchestrator.msi /L*v C:\Setup\orchestrator-install.log' -Wait

  ```

- **Why:** The `/L*v` flag writes a verbose log to `C:\Setup\orchestrator-install.log`. If the install rolls back, search that file for `Return value 3` to find the exact failure cause.

  

### Step 7.2: Wizard Screen Values Entered
  
### Step 7.2: Wizard Screen Values Entered

| Screen                   | Field                   | Value entered                                     |
| ------------------------ | ----------------------- | ------------------------------------------------- |
| IIS Website Settings     | Website Name            | `UiPath Orchestrator`                             |
| IIS Website Settings     | Port                    | `443`                                             |
| IIS Website Settings     | Certificate             | `orchestrator.lab.local` (selected from dropdown) |
| App Pool Settings        | Identity                | `Application Pool Identity` (default)             |
| Orchestrator DB Settings | SQL Server Host         | `sql.lab.local`                                   |
| Orchestrator DB Settings | Database Name           | `UiPath`                                          |
| Orchestrator DB Settings | Authentication          | SQL Server Authentication                         |
| Orchestrator DB Settings | Username                | `uipath_admin`                                    |
| Identity Server Settings | Database Name           | `UiPath`                                          |
| Identity Server Settings | Orchestrator Public URL | `https://orchestrator.lab.local`                  |
| Identity Server Settings | Signing Certificate     | `645A7CB0E8CDA0DE4DC0CE4C7A3E657E2581D9DC`        |
| Auth Settings            | Host admin password     | *(set and saved securely)*                        |
| Auth Settings            | Default tenant password | *(set and saved securely)*                        |
| Storage                  | Type                    | File System (default)                             |
| Elasticsearch            | URL                     | *(left blank — logs go to SQL)*                   |

- **Result:** Installation completed successfully with no rollback.

  

---

  

## 8. Post-Install Verification (Phase 5)

  

### Step 8.1: Verify IIS Site and AppPool

- **What I did:** Checked that the IIS website and application pool were created and running.

- **Command:**

  ```powershell

  Import-Module WebAdministration

  Get-Website | Select-Object Name, State, PhysicalPath

  Get-WebAppPoolState -Name "UiPath Orchestrator"

  Get-WebBinding -Name "UiPath Orchestrator"

  ```

- **Result:** Site `Started`, AppPool `Running`, binding `https *:443`

  

### Step 8.2: Configure IIS Feature Delegation

- **What I did:** Set Windows Authentication delegation to Read/Write in IIS Manager.

- **Steps:** Opened `inetmgr` → clicked server name → double-clicked **Feature Delegation** → right-clicked **Authentication - Windows** → selected **Read/Write**.

- **Then ran:** `iisreset`

- **Why:** Without this, UiPath's web.config cannot override Windows Authentication settings at the site level, which causes authentication failures.

  

### Step 8.3: Test Endpoints from the ORCH Machine

- **What I did:** Tested that Identity Server and the main site returned HTTP 200.

- **Commands:**

  ```powershell

  Invoke-WebRequest "https://orchestrator.lab.local/identity/.well-known/openid-configuration" -UseBasicParsing | Select-Object StatusCode

  

  Invoke-WebRequest "https://orchestrator.lab.local" -UseBasicParsing | Select-Object StatusCode

  ```

- **Result:** Both returned `StatusCode: 200`

  

![PowerShell Verification - Website Started & HTTP 200 on Both Endpoints](screenshots/TestEndpointsFromTheORCHMachine.png)

  

### Step 8.4: Browser Login — Host Tenant

- **What I did:** Opened `https://orchestrator.lab.local` in browser on ORCH 1.

- **Logged in with:** Tenant = `host`, Username = `admin`, Password = *(host admin password)*

- **Result:** Successfully reached the host administration dashboard.

  

![Host Portal - Tenants Page Showing Default Tenant Enabled](screenshots/WebBrowserOpenedToTheHostPortal.png)

  

### Step 8.5: Browser Login — Default Tenant

- **What I did:** Logged in to the Default tenant.

- **Logged in with:** Tenant = `Default`, Username = `admin`, Password = *(Default tenant password)*

- **Result:** Successfully reached the Default tenant dashboard. Orchestrator fully operational with trusted SSL connection. ✅

  

![Default Tenant Dashboard Overview](screenshots/BrowserLoginDefaultTenant.png)

![Browser Padlock - Connection is Secure orchestrator.lab.local](screenshots/HTTPS.png)

  

---

  

## 9. Upgrade to v 26.10.0-standalone (Phase 6)

> **From:** v 25.10.5-standalone → **To:** v 26.10.0-standalone  

> **Machine:** ORCH 1 (192.168.6.230)

  

### Step 9.1: Stage the v 26 Installer in `C:\Setup`

  

- **What I did:** Copied `UiPathOrchestrator_26.msi` (v 26.10.0) into `C:\Setup` and unblocked it.

- **Commands:**

  ```powershell

  # Copy MSI to C:\Setup first, then unblock:

  cd C:\Setup

  Unblock-File .\UiPathOrchestrator_26.msi

  ```

- **Why:** The MSI must be on the local disk and unblocked — Windows SmartScreen will silently block execution of files marked as downloaded-from-internet, which causes the wizard to fail or not launch.

  

### Step 9.2: Back Up the UiPath Database and Config Files

  

- **What was done:**

  - On VM 2 (SQL), opened SSMS → right-clicked `UiPath` database → **Tasks → Back Up…** → saved a `.bak` file.

  - Copied `C:\Program Files (x86)\UiPath\Orchestrator` config and certificate files to a safe location outside the install path.

- **Why:** Provides a rollback point. If the upgrade fails mid-migration, the `.bak` lets you restore the database and re-run v 25 install from scratch.

  

### Step 9.3: Run the v 26 MSI Installer (Upgrade)

  

- **What I did:** Launched the MSI from PowerShell as Administrator with logging

- **Command:**

  ```powershell

  cd C:\Setup

  msiexec /i ".\UiPathOrchestrator_26.msi" /l*v "C:\Setup\orchestrator-upgrade-26.log"

  ```

- **What happened:** The Setup Wizard detected the existing v 25 installation and switched into **Upgrade** mode automatically. Wizard screens were pre-filled with the existing settings (IIS port 443, certificate, SQL connection). Confirmed all values and clicked **Install / Upgrade**.

- **Why:** Running as Administrator is mandatory. The `/l*v` log flag captures every MSI action — if rollback occurs, search the log for `Return value 3` or `error|exception|certificate|login failed`.

  

**Upgrade in progress — copying packages:**

  

![Upgrade MSI in Progress - Status: Copying packages](screenshots/copyingImages.jpeg)

  

**Upgrade wizard completed successfully:**

  

![Completed the UiPath Orchestrator Setup Wizard v26.10.0](screenshots/setUpCompleted.jpeg)

  

### Step 9.4: Post-Upgrade Verification

  

- **What I did:** Verified the upgrade result via PowerShell registry check and browser login.

- **Commands:**

  ```powershell

  # Confirm installed version in registry

  Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*" |

    Where-Object { $_.DisplayName -like "*UiPath Orchestrator*" } |

    Select-Object DisplayName, DisplayVersion

  

  # Confirm HTTPS endpoint returns 200

  $res = Invoke-WebRequest -Uri "https://orchestrator.lab.local" -UseBasicParsing

  $res.StatusCode

  ```

- **Registry result:** `UiPath Orchestrator 26.10.0-standalone` ✅

- **HTTP result:** `200` ✅

  

**Default Tenant dashboard — Orchestrator v 26 running and accessible:**

  

![Default Tenant Dashboard - Orchestrator v26.10.0 Fully Operational](screenshots/DefaultTenant.jpeg)

  

---

  

