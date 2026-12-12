<#
.SYNOPSIS
    VLDB Maintenance Command Center - Fast v1 - Step 1 (read-only checks)

.DESCRIPTION
    Checks the SQL Server instance and the laptop's drives before the lab is built.
    It READS ONLY: it creates, changes or deletes nothing.

    SQL Server : version, CU, edition, services and accounts, instant file
                 initialization, CPU and memory, drives used by database files,
                 whether the names VLDBMaint and VLDBLab are free.
    Windows    : edition, admin rights, Hyper-V cmdlets (New-VHD), physical disks,
                 volumes with free space and allocation unit size, free drive letters.

    The result is shown on screen and saved next to this script as
    VMC_Step1_Result_<timestamp>.txt

.PARAMETER SqlInstance
    The SQL Server instance to check. Default: CHIEF_LUI\SQL01
#>
[CmdletBinding()]
param(
    [string]$SqlInstance = 'CHIEF_LUI\SQL01'
)

$ErrorActionPreference = 'Stop'
$scriptFolder = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$outFile = Join-Path $scriptFolder ("VMC_Step1_Result_{0}.txt" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
$report = New-Object System.Text.StringBuilder
$dataRowNoise = 'RowError', 'RowState', 'Table', 'ItemArray', 'HasErrors'

# ---------------------------------------------------------------- helpers
function Add-Section([string]$Title) {
    [void]$report.AppendLine('')
    [void]$report.AppendLine(('=' * 78))
    [void]$report.AppendLine($Title)
    [void]$report.AppendLine(('=' * 78))
}
function Add-Text([string]$Text) { [void]$report.AppendLine($Text) }
function Add-Table($Data) {
    if ($null -eq $Data) { Add-Text '(no rows)'; return }
    [void]$report.AppendLine(($Data | Format-Table -AutoSize | Out-String -Width 300).TrimEnd())
}
function Add-List($Data) {
    if ($null -eq $Data) { Add-Text '(no rows)'; return }
    [void]$report.AppendLine(($Data | Format-List | Out-String -Width 300).TrimEnd())
}
function Invoke-Sql([string]$Query) {
    $cs = "Server=$SqlInstance;Database=master;Integrated Security=True;" +
          "Application Name=VMC_Step1_Check;Connect Timeout=15"
    $cn = New-Object System.Data.SqlClient.SqlConnection($cs)
    try {
        $cn.Open()
        $cmd = $cn.CreateCommand()
        $cmd.CommandText = $Query
        $cmd.CommandTimeout = 60
        $da = New-Object System.Data.SqlClient.SqlDataAdapter($cmd)
        $dt = New-Object System.Data.DataTable
        [void]$da.Fill($dt)
        return , $dt
    }
    finally { $cn.Dispose() }
}
function Get-Rows([string]$Query) {
    $dt = Invoke-Sql $Query
    $dt.Rows | Select-Object * -ExcludeProperty $dataRowNoise
}

Add-Text ("VMC Step 1 check   run at {0}   on {1}   as {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $env:COMPUTERNAME, [Environment]::UserName)
Add-Text ("SQL instance checked: {0}" -f $SqlInstance)

# ================================================================ SQL SERVER
Add-Section '1. SQL Server version'
$sqlOk = $true
try {
    $v = (Invoke-Sql 'SELECT @@VERSION AS v;').Rows[0].v
    Add-Text $v
}
catch {
    $sqlOk = $false
    Add-Text ("COULD NOT CONNECT to {0}: {1}" -f $SqlInstance, $_.Exception.Message)
    Add-Text 'Check the instance name, that the SQL Server (SQL01) service is running, and that this Windows login is sysadmin.'
}

if ($sqlOk) {
    Add-Section '2. Instance properties'
    try {
        $props = Get-Rows @"
SELECT
    CAST(SERVERPROPERTY('ServerName')             AS nvarchar(128)) AS ServerName,
    CAST(SERVERPROPERTY('MachineName')            AS nvarchar(128)) AS MachineName,
    CAST(SERVERPROPERTY('ProductMajorVersion')    AS nvarchar(10))  AS MajorVersion,
    CAST(SERVERPROPERTY('ProductVersion')         AS nvarchar(30))  AS ProductVersion,
    CAST(SERVERPROPERTY('ProductLevel')           AS nvarchar(30))  AS ProductLevel,
    CAST(SERVERPROPERTY('ProductUpdateLevel')     AS nvarchar(30))  AS UpdateLevel,
    CAST(SERVERPROPERTY('ProductUpdateReference') AS nvarchar(30))  AS UpdateKB,
    CAST(SERVERPROPERTY('Edition')                AS nvarchar(128)) AS Edition,
    CAST(SERVERPROPERTY('EngineEdition')          AS int)           AS EngineEdition,
    CAST(SERVERPROPERTY('IsHadrEnabled')          AS int)           AS IsHadrEnabled,
    CAST(SERVERPROPERTY('Collation')              AS nvarchar(128)) AS Collation,
    CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS nvarchar(260)) AS DefaultDataPath,
    CAST(SERVERPROPERTY('InstanceDefaultLogPath')  AS nvarchar(260)) AS DefaultLogPath;
"@
        Add-List $props
        if ($props.EngineEdition -eq 4) {
            Add-Text ''
            Add-Text 'WARNING: Express edition. There is no SQL Agent and ONLINE index operations are not available.'
        }
        elseif ($props.EngineEdition -eq 2) {
            Add-Text ''
            Add-Text 'NOTE: Standard edition. ONLINE and RESUMABLE index operations are Enterprise/Developer features.'
        }
    }
    catch { Add-Text ("Failed: {0}" -f $_.Exception.Message) }

    Add-Section '3. SQL services, accounts and instant file initialization'
    try {
        Add-Table (Get-Rows @"
SELECT servicename, service_account, status_desc, startup_type_desc,
       instant_file_initialization_enabled AS ifi_enabled
FROM sys.dm_server_services;
"@)
    }
    catch {
        try {
            Add-Table (Get-Rows 'SELECT servicename, service_account, status_desc, startup_type_desc FROM sys.dm_server_services;')
            Add-Text '(instant_file_initialization_enabled column not available on this version)'
        }
        catch { Add-Text ("Failed: {0}" -f $_.Exception.Message) }
    }

    Add-Section '4. CPU and memory'
    try {
        Add-Table (Get-Rows @"
SELECT si.cpu_count,
       si.physical_memory_kb / 1024 AS physical_memory_mb,
       (SELECT CAST(value_in_use AS int) FROM sys.configurations
         WHERE name = N'max server memory (MB)') AS max_server_memory_mb
FROM sys.dm_os_sys_info AS si;
"@)
    }
    catch { Add-Text ("Failed: {0}" -f $_.Exception.Message) }

    Add-Section '5. Drives already used by database files on this instance'
    try {
        Add-Table (Get-Rows @"
SELECT UPPER(LEFT(mf.physical_name, 3)) AS drive,
       mf.type_desc,
       COUNT(*) AS files,
       CAST(SUM(CAST(mf.size AS bigint)) * 8 / 1024.0 / 1024.0 AS decimal(12, 2)) AS size_gb
FROM sys.master_files AS mf
GROUP BY UPPER(LEFT(mf.physical_name, 3)), mf.type_desc
ORDER BY drive, mf.type_desc;
"@)
    }
    catch { Add-Text ("Failed: {0}" -f $_.Exception.Message) }

    Add-Section '6. Are the names VLDBMaint and VLDBLab free?'
    try {
        Add-Table (Get-Rows @"
SELECT n.name,
       CASE WHEN d.name IS NULL THEN 'free' ELSE 'ALREADY EXISTS' END AS status
FROM (VALUES (N'VLDBMaint'), (N'VLDBLab')) AS n(name)
LEFT JOIN sys.databases AS d ON d.name = n.name;
"@)
    }
    catch { Add-Text ("Failed: {0}" -f $_.Exception.Message) }
}

# ================================================================ WINDOWS
Add-Section '7. Windows edition, admin rights, Hyper-V cmdlets'
try {
    $os = Get-CimInstance Win32_OperatingSystem
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    $newVhd = Get-Command New-VHD -ErrorAction SilentlyContinue
    $hyperV = 'not checked (needs an Administrator window)'
    if ($isAdmin) {
        try {
            $f = Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -ErrorAction Stop
            $hyperV = [string]$f.State
        }
        catch { $hyperV = 'feature not found on this edition' }
    }
    Add-List ([pscustomobject]@{
        OS                 = $os.Caption
        Version            = $os.Version
        Build              = $os.BuildNumber
        RunningAsAdmin     = $isAdmin
        NewVHD_Cmdlet      = if ($newVhd) { 'available' } else { 'NOT available (diskpart will be used instead)' }
        HyperV_Feature     = $hyperV
    })
}
catch { Add-Text ("Failed: {0}" -f $_.Exception.Message) }

Add-Section '8. Physical disks'
try {
    Add-Table (Get-PhysicalDisk | Sort-Object DeviceId | Select-Object DeviceId, FriendlyName, MediaType, BusType,
        @{ n = 'SizeGB'; e = { [math]::Round($_.Size / 1GB, 1) } })
}
catch { Add-Text ("Failed: {0}" -f $_.Exception.Message) }

Add-Section '9. Volumes with drive letters (lab needs ~85 GB for the 3 fixed VHDX files, plus headroom)'
try {
    $typeName = @{ 2 = 'Removable'; 3 = 'Local'; 4 = 'Network'; 5 = 'CD/DVD'; 6 = 'RAM' }
    $vols = Get-CimInstance Win32_Volume | Where-Object { $_.DriveLetter } | Sort-Object DriveLetter |
        Select-Object @{ n = 'Drive';     e = { $_.DriveLetter } },
                      @{ n = 'Label';     e = { $_.Label } },
                      @{ n = 'Type';      e = { $typeName[[int]$_.DriveType] } },
                      @{ n = 'FS';        e = { $_.FileSystem } },
                      @{ n = 'SizeGB';    e = { if ($_.Capacity) { [math]::Round($_.Capacity / 1GB, 1) } } },
                      @{ n = 'FreeGB';    e = { if ($_.FreeSpace) { [math]::Round($_.FreeSpace / 1GB, 1) } } },
                      @{ n = 'FreePct';   e = { if ($_.Capacity) { [math]::Round(100 * $_.FreeSpace / $_.Capacity, 0) } } },
                      @{ n = 'ClusterKB'; e = { if ($_.BlockSize) { $_.BlockSize / 1KB } } },
                      @{ n = 'CanHostLab(>=150GB free)'; e = { if ($_.FreeSpace -ge 150GB -and $_.DriveType -eq 3) { 'YES' } else { '' } } }
    Add-Table $vols
}
catch { Add-Text ("Failed: {0}" -f $_.Exception.Message) }

Add-Section '10. Drive letters in use and free (D to Z)'
try {
    $used = New-Object System.Collections.Generic.HashSet[string]
    Get-CimInstance Win32_LogicalDisk       | ForEach-Object { [void]$used.Add($_.DeviceID.Substring(0, 1).ToUpper()) }
    Get-CimInstance Win32_Volume            | Where-Object { $_.DriveLetter } | ForEach-Object { [void]$used.Add($_.DriveLetter.Substring(0, 1).ToUpper()) }
    Get-PSDrive -PSProvider FileSystem      | ForEach-Object { if ($_.Name.Length -eq 1) { [void]$used.Add($_.Name.ToUpper()) } }
    Get-CimInstance Win32_NetworkConnection -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalName } | ForEach-Object { [void]$used.Add($_.LocalName.Substring(0, 1).ToUpper()) }

    $free = [char[]](68..90) | ForEach-Object { [string]$_ } | Where-Object { -not $used.Contains($_) }
    Add-Text ("In use : {0}" -f (($used | Sort-Object) -join ' '))
    Add-Text ("Free   : {0}" -f ($free -join ' '))
}
catch { Add-Text ("Failed: {0}" -f $_.Exception.Message) }

# ================================================================ OUTPUT
$text = $report.ToString()
Write-Output $text
$text | Out-File -FilePath $outFile -Encoding UTF8
Write-Output ''
Write-Output ("Saved to: {0}" -f $outFile)
Write-Output 'Paste the whole file back into the chat for Step 2.'
