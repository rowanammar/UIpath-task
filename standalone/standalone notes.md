# UiPath Orchestrator – Windows Server Prerequisites

## 1. Required Downloads

### IIS URL Rewrite Module
- **Download:** https://www.iis.net/downloads/microsoft/url-rewrite
- **Purpose:** Provides URL rewriting functionality for IIS.

### ASP.NET Core Hosting Bundle
- **Download:** https://dotnet.microsoft.com/en-us/download/dotnet/10.0
- **Required component:** ASP.NET Core Module (ANCM) – Hosting Bundle.
- **Installer:** `dotnet-hosting-10.0.15-win.exe`
- **Installation option:** Install without the .NET Runtime.

```powershell
dotnet-hosting-10.0.15-win.exe OPT_NO_RUNTIME=1
```

## 2. Existing Components

The following component is already installed on Windows Server 2019:

| Component | Installed Version |
|---|---|
| .NET Framework | 4.7.2 |

## 3. Verification Commands

Run the following commands in **PowerShell as Administrator** to verify the installed components.

### 3.1. .NET Framework Version

Check the installed .NET Framework release:

```powershell
Get-ItemProperty `
  'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' |
  Select-Object Release
```

Get the complete registry information:

```powershell
Get-ItemProperty `
  'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full'
```

### 3.2. IIS Installation

Check whether IIS is installed:

```powershell
Get-WindowsFeature Web-Server
```

**Expected result:**

```text
Display Name                    Install State
Web Server (IIS)                Installed
```

Check the installed IIS version:

```powershell
Get-ItemProperty `
  'HKLM:\SOFTWARE\Microsoft\InetStp' |
  Select-Object VersionString
```

**Expected version:** IIS 10.0

### 3.3. IIS Features

List all installed IIS-related features:

```powershell
Get-WindowsFeature Web-*
```

Check ASP.NET 4.x IIS support:

```powershell
Get-WindowsFeature Web-Asp-Net45
```

### 3.4. ASP.NET Core Hosting Bundle

Check the ASP.NET Core Module V2 registry entry:

```powershell
Get-ItemProperty `
  'HKLM:\SOFTWARE\Microsoft\IIS Extensions\IIS AspNetCore Module V2' `
  -ErrorAction SilentlyContinue
```

Check whether the module DLL exists:

```powershell
Test-Path "$env:ProgramFiles\IIS\Asp.Net Core Module\V2\aspnetcorev2.dll"
```

**Expected result:**

```text
True
```

Check the installed module version:

```powershell
$path = "$env:ProgramFiles\IIS\Asp.Net Core Module\V2\aspnetcorev2.dll"

(Get-Item $path).VersionInfo |
    Select-Object FileVersion, ProductVersion
```

### 3.5. IIS URL Rewrite Module

Check the URL Rewrite registry entry:

```powershell
Get-ItemProperty `
  'HKLM:\SOFTWARE\Microsoft\IIS Extensions\URL Rewrite' `
  -ErrorAction SilentlyContinue
```

### 3.6. PowerShell Version

Check the installed PowerShell version:

```powershell
$PSVersionTable.PSVersion
```

**Minimum required version:** 5.1

### 3.7. Client for NFS

Check whether the NFS Client feature is installed:

```powershell
Get-WindowsFeature NFS-Client
```

---
