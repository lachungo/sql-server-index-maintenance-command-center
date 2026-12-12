#Requires -RunAsAdministrator
<#
.SYNOPSIS
    VLDB Maintenance Command Center - Fast v1 - Step 2: create the three lab disks.

.DESCRIPTION
    Creates three FIXED-size VHDX virtual disks on C:, attaches them, formats them
    NTFS with a 64 KB allocation unit, and gives them their own drive letters:

        M:  VMC_DATA   40 GB   M:\SQLData   data files
        L:  VMC_LOG    20 GB   L:\SQLLog    log files
        S:  VMC_SPARE  25 GB   S:\SQLSpare  spare filegroups A and B

    Then it:
      - grants the SQL Server service account Full Control on the three .vhdx files
        (an attached virtual disk takes its security from the file; without this,
        CREATE DATABASE on the disk fails with operating system error 5)
      - grants the SQL Server service account Full Control on the three folders
      - writes an attach script and registers a startup task, because Windows does
        not re-attach VHDX files after a reboot on its own
      - sets the SQL01 service to Automatic (Delayed Start), so the disks are
        attached before SQL Server opens databases on them
      - verifies that Windows and SQL Server both see M:, L: and S:

    Hyper-V is NOT needed: the disks are created with diskpart and attached with
    Mount-DiskImage, both built into Windows 11 Pro.

    Safe to re-run: an existing VHDX is reused, a formatted disk is not formatted
    again, and a letter already used by something else stops the script.
    It never deletes or formats anything except the new, empty VHDX disks.

    A transcript is saved next to this script as VMC_Step2_Result_<timestamp>.txt
#>
[CmdletBinding()]
param(
    [string]$DiskFolder        = 'C:\VMC_Lab\Disks',
    [string]$SqlInstance       = 'CHIEF_LUI\SQL01',
    [string]$SqlServiceName    = 'MSSQL$SQL01',
    [string]$SqlServiceAccount = 'NT Service\MSSQL$SQL01',
    [string]$StartupTaskName   = 'VMC - Attach lab disks'
)

$ErrorActionPreference = 'Stop'

# ------------------------------------------------------------ lab disk definition
$LabDisks = @(
    [pscustomobject]@{ Role = 'Data';  Letter = 'M'; SizeMB = 40960; Label = 'VMC_DATA';  File = 'VMC_DATA.vhdx';  Folder = 'SQLData'  }
    [pscustomobject]@{ Role = 'Log';   Letter = 'L'; SizeMB = 20480; Label = 'VMC_LOG';   File = 'VMC_LOG.vhdx';   Folder = 'SQLLog'   }
    [pscustomobject]@{ Role = 'Spare'; Letter = 'S'; SizeMB = 25600; Label = 'VMC_SPARE'; File = 'VMC_SPARE.vhdx'; Folder = 'SQLSpare' }
)

# ------------------------------------------------------------ transcript
$scriptFolder = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$resultFile = Join-Path $scriptFolder ("VMC_Step2_Result_{0}.txt" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
Start-Transcript -Path $resultFile | Out-Null

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor Cyan
    Write-Host $Text -ForegroundColor Cyan
    Write-Host ('=' * 78) -ForegroundColor Cyan
}
function Write-Info([string]$Text) { Write-Host ("  {0}" -f $Text) }
function Write-Ok([string]$Text)   { Write-Host ("  OK   {0}" -f $Text) -ForegroundColor Green }

function Get-AttachedDisk([string]$ImagePath) {
    for ($i = 0; $i -lt 15; $i++) {
        $d = Get-DiskImage -ImagePath $ImagePath | Get-Disk -ErrorAction SilentlyContinue
        if ($d) { return $d }
        Start-Sleep -Seconds 1
    }
    throw "Attached $ImagePath but Windows did not report a disk for it."
}

function Invoke-Sql([string]$Query) {
    $cs = "Server=$SqlInstance;Database=master;Integrated Security=True;" +
          "Application Name=VMC_Step2_CreateLabDisks;Connect Timeout=15"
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

try {
    Write-Host ("VMC Step 2 - create lab disks   {0}   on {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $env:COMPUTERNAME)

    # ======================================================== 0. pre-checks
    Write-Step '0. Pre-checks'

    $totalGB = ($LabDisks | Measure-Object -Property SizeMB -Sum).Sum / 1024
    $hostDrive = $DiskFolder.Substring(0, 1)
    $hostVol = Get-Volume -DriveLetter $hostDrive
    $hostFreeGB = [math]::Round($hostVol.SizeRemaining / 1GB, 1)
    Write-Info ("Disks to create: {0} GB in total. Free on {1}: {2} GB." -f $totalGB, $hostDrive, $hostFreeGB)
    $missing = $LabDisks | Where-Object { -not (Test-Path (Join-Path $DiskFolder $_.File)) }
    $neededGB = (($missing | Measure-Object -Property SizeMB -Sum).Sum / 1024) + 50
    if ($missing -and $hostFreeGB -lt $neededGB) {
        throw ("Not enough free space on {0}: need {1} GB (new disks + 50 GB headroom), have {2} GB." -f $hostDrive, $neededGB, $hostFreeGB)
    }
    Write-Ok 'Enough free space on the host drive.'

    foreach ($d in $LabDisks) {
        $vol = Get-Volume -DriveLetter $d.Letter -ErrorAction SilentlyContinue
        if ($vol -and $vol.FileSystemLabel -ne $d.Label) {
            throw ("Drive {0}: is already used by '{1}'. Change the letter in `$LabDisks at the top of this script." -f $d.Letter, $vol.FileSystemLabel)
        }
    }
    Write-Ok 'Drive letters M, L and S are free or already belong to the lab disks.'

    $svc = Get-Service -Name $SqlServiceName
    Write-Ok ("SQL service {0} found ({1})." -f $SqlServiceName, $svc.Status)

    New-Item -ItemType Directory -Path $DiskFolder -Force | Out-Null
    Write-Ok ("Disk folder: {0}" -f $DiskFolder)

    # ======================================================== 1-3. disks
    $n = 0
    foreach ($d in $LabDisks) {
        $n++
        $vhdx = Join-Path $DiskFolder $d.File
        Write-Step ("{0}. {1} disk  ->  {2}:  {3}  ({4} GB fixed)" -f $n, $d.Role, $d.Letter, $d.Label, ($d.SizeMB / 1024))

        # create
        if (Test-Path $vhdx) {
            Write-Info 'VHDX already exists, reusing it.'
        }
        else {
            Write-Info ("Creating {0}" -f $vhdx)
            Write-Info ("Fixed size: diskpart writes {0} GB of zeros. This can take a few minutes." -f ($d.SizeMB / 1024))
            $dpFile = Join-Path $env:TEMP ("vmc_diskpart_{0}.txt" -f $d.Role)
            ('create vdisk file="{0}" maximum={1} type=fixed' -f $vhdx, $d.SizeMB) | Set-Content -Path $dpFile -Encoding ASCII
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $dpOut = & diskpart.exe /s $dpFile 2>&1
            $sw.Stop()
            Remove-Item $dpFile -Force -ErrorAction SilentlyContinue
            if (-not (Test-Path $vhdx)) {
                Write-Host ($dpOut | Out-String)
                throw "diskpart did not create $vhdx"
            }
            Write-Ok ("Created in {0:N0} seconds." -f $sw.Elapsed.TotalSeconds)
        }

        # the SQL Server service account needs rights on the .vhdx file itself:
        # an attached virtual disk takes its security from the file, and without this
        # SQL Server can create folders on the disk but not database files
        # (CREATE FILE ... operating system error 5, Access is denied).
        $vhdxGrant = '{0}:(F)' -f $SqlServiceAccount
        $icVhdx = & icacls.exe $vhdx /grant $vhdxGrant 2>&1
        if ($LASTEXITCODE -ne 0) { Write-Host ($icVhdx | Out-String); throw "icacls failed on $vhdx" }
        Write-Ok ("Full Control for {0} on the .vhdx file" -f $SqlServiceAccount)

        # attach (re-attach if it was attached before the grant, so the disk picks it up)
        $img = Get-DiskImage -ImagePath $vhdx
        if ($img.Attached) {
            $hasDb = $false
            try {
                $chk = Invoke-Sql ("SELECT COUNT(*) AS c FROM sys.master_files WHERE LEFT(physical_name, 2) = '{0}:';" -f $d.Letter)
                $hasDb = ($chk.Rows[0].c -gt 0)
            } catch { $hasDb = $true }
            if (-not $hasDb) {
                Dismount-DiskImage -ImagePath $vhdx | Out-Null
                Start-Sleep -Seconds 2
                $img = Get-DiskImage -ImagePath $vhdx
                Write-Info 'Detached to pick up the new .vhdx permission.'
            }
        }
        if (-not $img.Attached) {
            Mount-DiskImage -ImagePath $vhdx -StorageType VHDX -NoDriveLetter | Out-Null
            Write-Ok 'Attached.'
        }
        else {
            Write-Info 'Already attached.'
        }
        $disk = Get-AttachedDisk $vhdx
        Write-Info ("Windows disk number: {0}" -f $disk.Number)

        # initialise, partition, format (only if the disk is brand new)
        if ($disk.PartitionStyle -eq 'RAW') {
            Initialize-Disk -Number $disk.Number -PartitionStyle GPT
            $part = New-Partition -DiskNumber $disk.Number -UseMaximumSize -AssignDriveLetter:$false
            Format-Volume -Partition $part -FileSystem NTFS -AllocationUnitSize 65536 `
                -NewFileSystemLabel $d.Label -Confirm:$false | Out-Null
            Write-Ok 'Initialised GPT, formatted NTFS, 64 KB allocation unit.'
        }
        else {
            Write-Info 'Disk already initialised, not formatting.'
        }

        # drive letter
        $part = Get-Partition -DiskNumber $disk.Number | Where-Object { $_.Type -eq 'Basic' } | Select-Object -First 1
        if (-not $part) { throw ("No data partition found on disk {0}." -f $disk.Number) }
        if ([string]$part.DriveLetter -ne $d.Letter) {
            Set-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber -NewDriveLetter $d.Letter
        }
        Write-Ok ("Drive letter {0}:" -f $d.Letter)

        # folder and permission for the SQL Server service account
        $folder = '{0}:\{1}' -f $d.Letter, $d.Folder
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        $grant = '{0}:(OI)(CI)F' -f $SqlServiceAccount
        $icOut = & icacls.exe $folder /grant $grant 2>&1
        if ($LASTEXITCODE -ne 0) { Write-Host ($icOut | Out-String); throw "icacls failed on $folder" }
        Write-Ok ("{0} with Full Control for {1}" -f $folder, $SqlServiceAccount)
    }

    # ======================================================== 4. startup attach
    Write-Step ('{0}. Re-attach the disks at every startup' -f ($n + 1))

    $attachScript = Join-Path $DiskFolder 'VMC_AttachLabDisks.ps1'
    $attachLog    = Join-Path $DiskFolder 'VMC_AttachLabDisks.log'
    $diskLines = ($LabDisks | ForEach-Object {
        "    @{{ File = '{0}'; Letter = '{1}' }}" -f (Join-Path $DiskFolder $_.File), $_.Letter
    }) -join "`r`n"

    $attachTemplate = @'
# VMC_AttachLabDisks.ps1 - written by VMC_Step2_CreateLabDisks.ps1
# Runs at startup as SYSTEM. Attaches the VMC lab VHDX disks and restores their drive letters.
$log = '__LOG__'
$disks = @(
__DISKS__
)
foreach ($d in $disks) {
    try {
        $img = Get-DiskImage -ImagePath $d.File -ErrorAction Stop
        if (-not $img.Attached) {
            Mount-DiskImage -ImagePath $d.File -StorageType VHDX -ErrorAction Stop | Out-Null
            Start-Sleep -Seconds 2
        }
        $disk = Get-DiskImage -ImagePath $d.File | Get-Disk
        $part = Get-Partition -DiskNumber $disk.Number | Where-Object { $_.Type -eq 'Basic' } | Select-Object -First 1
        if ([string]$part.DriveLetter -ne $d.Letter) {
            Set-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber -NewDriveLetter $d.Letter
        }
        Add-Content -Path $log -Value ("{0}  OK    {1} -> {2}:" -f (Get-Date -Format s), $d.File, $d.Letter)
    }
    catch {
        Add-Content -Path $log -Value ("{0}  FAIL  {1}: {2}" -f (Get-Date -Format s), $d.File, $_.Exception.Message)
    }
}
'@
    $attachTemplate.Replace('__LOG__', $attachLog).Replace('__DISKS__', $diskLines) |
        Set-Content -Path $attachScript -Encoding UTF8
    Write-Ok ("Attach script: {0}" -f $attachScript)

    $action    = New-ScheduledTaskAction -Execute 'powershell.exe' `
                    -Argument ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $attachScript)
    $trigger   = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                    -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    Register-ScheduledTask -TaskName $StartupTaskName -Action $action -Trigger $trigger -Principal $principal `
        -Settings $settings -Description 'Attaches the VMC lab VHDX disks (M:, L:, S:) at startup.' -Force | Out-Null
    Write-Ok ("Startup task registered: {0}" -f $StartupTaskName)

    $scOut = & sc.exe config $SqlServiceName start= delayed-auto 2>&1
    if ($LASTEXITCODE -ne 0) { Write-Host ($scOut | Out-String); throw "sc.exe could not set delayed start on $SqlServiceName" }
    Write-Ok ("{0} set to Automatic (Delayed Start), so the disks attach first." -f $SqlServiceName)

    # ======================================================== 5. verify
    Write-Step ('{0}. Verify' -f ($n + 2))

    Write-Host '  Windows volumes:'
    $LabDisks | ForEach-Object {
        $l = $_.Letter
        $v = Get-CimInstance Win32_Volume -Filter ("DriveLetter = '{0}:'" -f $l)
        [pscustomobject]@{
            Drive     = "$($l):"
            Label     = $v.Label
            FS        = $v.FileSystem
            SizeGB    = [math]::Round($v.Capacity / 1GB, 1)
            FreeGB    = [math]::Round($v.FreeSpace / 1GB, 1)
            ClusterKB = $v.BlockSize / 1KB
            Folder    = '{0}:\{1}' -f $l, $_.Folder
            SqlAccess = if ((Get-Acl ('{0}:\{1}' -f $l, $_.Folder)).Access |
                            Where-Object { $_.IdentityReference -like "*$($SqlServiceAccount.Split('\')[1])*" -and
                                           $_.FileSystemRights -match 'FullControl' }) { 'FullControl' } else { 'MISSING' }
        }
    } | Format-Table -AutoSize | Out-String -Width 250 | Write-Host

    Write-Host '  VHDX files:'
    Get-ChildItem -Path $DiskFolder -Filter '*.vhdx' |
        Select-Object Name, @{ n = 'SizeGB'; e = { [math]::Round($_.Length / 1GB, 1) } }, LastWriteTime |
        Format-Table -AutoSize | Out-String | Write-Host

    $task = Get-ScheduledTask -TaskName $StartupTaskName
    Write-Info ("Startup task state: {0}" -f $task.State)
    $startMode = (Get-CimInstance Win32_Service -Filter ("Name = '{0}'" -f $SqlServiceName)).StartMode
    $delayed = (Get-ItemProperty ("HKLM:\SYSTEM\CurrentControlSet\Services\{0}" -f $SqlServiceName) -Name DelayedAutostart -ErrorAction SilentlyContinue).DelayedAutostart
    Write-Info ("{0} start mode: {1}{2}" -f $SqlServiceName, $startMode, $(if ($delayed -eq 1) { ' (Delayed Start)' } else { '' }))

    Write-Host ''
    Write-Host '  What SQL Server sees (sys.dm_os_enumerate_fixed_drives):'
    try {
        $dt = Invoke-Sql @"
SELECT fixed_drive_path,
       drive_type_desc,
       CAST(free_space_in_bytes / 1073741824.0 AS decimal(10, 1)) AS free_gb
FROM sys.dm_os_enumerate_fixed_drives
ORDER BY fixed_drive_path;
"@
        $dt.Rows | Select-Object fixed_drive_path, drive_type_desc, free_gb |
            Format-Table -AutoSize | Out-String | Write-Host
    }
    catch { Write-Host ("  Could not query SQL Server: {0}" -f $_.Exception.Message) -ForegroundColor Yellow }

    Write-Host ''
    Write-Host 'Step 2 finished.' -ForegroundColor Green
}
catch {
    Write-Host ''
    Write-Host ("STOPPED: {0}" -f $_.Exception.Message) -ForegroundColor Red
    Write-Host 'Nothing outside the lab disks was changed. Paste this output into the chat.' -ForegroundColor Red
}
finally {
    Stop-Transcript | Out-Null
    Write-Host ''
    Write-Host ("Saved to: {0}" -f $resultFile)
    Write-Host 'Paste the whole file back into the chat for Step 3.'
}
