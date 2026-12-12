#Requires -RunAsAdministrator
<#
.SYNOPSIS
    VLDB Maintenance Command Center - Fast v1 - Step 3: prepare the SQL01 instance.

.DESCRIPTION
    1. Grants "Perform volume maintenance tasks" (SeManageVolumePrivilege) to the
       SQL Server service account, which turns on instant file initialization.
       A 40 GB data file is then allocated in seconds instead of being zero-filled.
       Existing holders of the right are kept; only the SQL service SID is added.
    2. Sets SQL Server Agent to Automatic (Delayed Start). Any other service that
       depends on SQL Server and is Automatic is also set to Delayed Start, so it
       cannot pull SQL Server up before the lab disks are attached at boot.
    3. Restarts the SQL01 service (needed for the new right to take effect), then
       starts SQL Agent and any dependent service that was running before.
    4. Verifies: instant file initialization = Y, Agent running, Agent XPs on.

    Safe to re-run. It changes nothing else: no databases, no files, no settings.
    A transcript is saved next to this script as VMC_Step3_Result_<timestamp>.txt

    NOTE: step 3 restarts SQL01 for a few seconds. Close any open queries first.
#>
[CmdletBinding()]
param(
    [string]$SqlInstance       = 'CHIEF_LUI\SQL01',
    [string]$SqlServiceName    = 'MSSQL$SQL01',
    [string]$AgentServiceName  = 'SQLAgent$SQL01',
    [string]$SqlServiceAccount = 'NT Service\MSSQL$SQL01'
)

$ErrorActionPreference = 'Stop'

$scriptFolder = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$resultFile = Join-Path $scriptFolder ("VMC_Step3_Result_{0}.txt" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
Start-Transcript -Path $resultFile | Out-Null

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor Cyan
    Write-Host $Text -ForegroundColor Cyan
    Write-Host ('=' * 78) -ForegroundColor Cyan
}
function Write-Info([string]$Text) { Write-Host ("  {0}" -f $Text) }
function Write-Ok([string]$Text)   { Write-Host ("  OK   {0}" -f $Text) -ForegroundColor Green }

function Invoke-Sql([string]$Query) {
    $cs = "Server=$SqlInstance;Database=master;Integrated Security=True;" +
          "Application Name=VMC_Step3_PrepareInstance;Connect Timeout=15"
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

function Wait-ServiceStatus([string]$Name, [string]$Status, [int]$Seconds = 120) {
    $svc = Get-Service -Name $Name
    $svc.WaitForStatus($Status, (New-TimeSpan -Seconds $Seconds))
}

function Set-DelayedAutoStart([string]$Name) {
    $out = & sc.exe config $Name start= delayed-auto 2>&1
    if ($LASTEXITCODE -ne 0) { Write-Host ($out | Out-String); throw "sc.exe could not set delayed start on $Name" }
}

try {
    Write-Host ("VMC Step 3 - prepare instance   {0}   on {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $env:COMPUTERNAME)

    # ======================================================== 0. before
    Write-Step '0. Current state'
    $before = Invoke-Sql 'SELECT servicename, status_desc, startup_type_desc, instant_file_initialization_enabled AS ifi FROM sys.dm_server_services;'
    $before.Rows | Select-Object servicename, status_desc, startup_type_desc, ifi | Format-Table -AutoSize | Out-String | Write-Host

    # ======================================================== 1. IFI right
    Write-Step '1. Grant "Perform volume maintenance tasks" to the SQL Server service account'
    $sid = (New-Object System.Security.Principal.NTAccount($SqlServiceAccount)).Translate(
                [System.Security.Principal.SecurityIdentifier]).Value
    Write-Info ("{0} = {1}" -f $SqlServiceAccount, $sid)

    $work = Join-Path $env:TEMP ("vmc_secedit_{0}" -f (Get-Date -Format 'yyyyMMddHHmmss'))
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    $exportInf = Join-Path $work 'export.inf'
    $importInf = Join-Path $work 'import.inf'
    $seceditDb = Join-Path $work 'secedit.sdb'

    $out = & secedit.exe /export /cfg $exportInf /areas USER_RIGHTS 2>&1
    if ($LASTEXITCODE -ne 0) { Write-Host ($out | Out-String); throw 'secedit export failed.' }

    $lines = [System.Collections.Generic.List[string]](Get-Content -Path $exportInf)
    $key = 'SeManageVolumePrivilege'
    $idx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match "^\s*$key\s*=") { $idx = $i; break } }

    $changed = $false
    if ($idx -ge 0) {
        $holders = ($lines[$idx] -split '=', 2)[1].Trim()
        Write-Info ("Current holders: {0}" -f $holders)
        if ($holders -split ',' | Where-Object { $_.Trim() -eq "*$sid" }) {
            Write-Ok 'The SQL service account already holds the right.'
        }
        else {
            $lines[$idx] = "$key = $holders,*$sid"
            $changed = $true
        }
    }
    else {
        $pr = -1
        for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i].Trim() -eq '[Privilege Rights]') { $pr = $i; break } }
        if ($pr -lt 0) { throw 'Could not find [Privilege Rights] in the secedit export.' }
        $lines.Insert($pr + 1, "$key = *$sid")
        $changed = $true
    }

    if ($changed) {
        Set-Content -Path $importInf -Value $lines -Encoding Unicode
        $out = & secedit.exe /configure /db $seceditDb /cfg $importInf /areas USER_RIGHTS /quiet 2>&1
        if ($LASTEXITCODE -ne 0) { Write-Host ($out | Out-String); throw 'secedit configure failed.' }
        Write-Ok 'Right granted. It takes effect when SQL Server restarts (section 3).'
    }
    Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue

    # ======================================================== 2. start modes
    Write-Step '2. Start modes: SQL Agent and dependent services to Automatic (Delayed Start)'
    $sqlSvc = Get-Service -Name $SqlServiceName
    $dependents = @($sqlSvc.DependentServices)
    if (-not ($dependents | Where-Object { $_.Name -eq $AgentServiceName })) {
        $dependents += Get-Service -Name $AgentServiceName
    }
    $wasRunning = @($dependents | Where-Object { $_.Status -eq 'Running' } | ForEach-Object { $_.Name })

    foreach ($d in $dependents) {
        $cim = Get-CimInstance Win32_Service -Filter ("Name = '{0}'" -f $d.Name)
        if ($d.Name -eq $AgentServiceName -or $cim.StartMode -eq 'Auto') {
            Set-DelayedAutoStart $d.Name
            Write-Ok ("{0} -> Automatic (Delayed Start)" -f $d.Name)
        }
        else {
            Write-Info ("{0} left as {1}" -f $d.Name, $cim.StartMode)
        }
    }

    # ======================================================== 3. restart
    Write-Step '3. Restart SQL01 and start SQL Agent'
    Write-Info ("Restarting {0} (its dependent services stop with it)..." -f $SqlServiceName)
    Restart-Service -Name $SqlServiceName -Force
    Wait-ServiceStatus $SqlServiceName 'Running'
    Write-Ok ("{0} running." -f $SqlServiceName)

    $toStart = @($wasRunning + $AgentServiceName | Select-Object -Unique)
    foreach ($name in $toStart) {
        if ((Get-Service -Name $name).Status -ne 'Running') {
            Start-Service -Name $name
            Wait-ServiceStatus $name 'Running'
        }
        Write-Ok ("{0} running." -f $name)
    }

    # SQL can take a few seconds to accept connections after the service reports Running
    $connected = $false
    for ($i = 0; $i -lt 30 -and -not $connected; $i++) {
        try { [void](Invoke-Sql 'SELECT 1 AS ok;'); $connected = $true } catch { Start-Sleep -Seconds 2 }
    }
    if (-not $connected) { throw 'SQL01 is running but does not accept connections yet. Wait a minute and re-run this script.' }

    # ======================================================== 4. verify
    Write-Step '4. Verify'
    $after = Invoke-Sql 'SELECT servicename, status_desc, startup_type_desc, instant_file_initialization_enabled AS ifi FROM sys.dm_server_services;'
    $after.Rows | Select-Object servicename, status_desc, startup_type_desc, ifi | Format-Table -AutoSize | Out-String | Write-Host

    $engine = $after.Rows | Where-Object { $_.servicename -like 'SQL Server (*' }
    $agent  = $after.Rows | Where-Object { $_.servicename -like 'SQL Server Agent*' }
    $xps    = (Invoke-Sql "SELECT CAST(value_in_use AS int) AS v FROM sys.configurations WHERE name = N'Agent XPs';").Rows[0].v

    $checks = @(
        [pscustomobject]@{ Check = 'Instant file initialization'; Expected = 'Y';       Actual = $engine.ifi }
        [pscustomobject]@{ Check = 'SQL Agent status';            Expected = 'Running'; Actual = $agent.status_desc }
        [pscustomobject]@{ Check = 'Agent XPs';                   Expected = '1';       Actual = [string]$xps }
    )
    $checks | ForEach-Object { $_ | Add-Member -NotePropertyName Result -NotePropertyValue $(if ([string]$_.Actual -eq $_.Expected) { 'PASS' } else { 'FAIL' }) }
    $checks | Format-Table -AutoSize | Out-String | Write-Host

    Write-Host 'Service start modes (Windows):'
    @($SqlServiceName) + @($dependents | ForEach-Object { $_.Name }) | Select-Object -Unique | ForEach-Object {
        $n = $_
        $cim = Get-CimInstance Win32_Service -Filter ("Name = '{0}'" -f $n)
        $delayed = (Get-ItemProperty ("HKLM:\SYSTEM\CurrentControlSet\Services\{0}" -f $n) -Name DelayedAutostart -ErrorAction SilentlyContinue).DelayedAutostart
        [pscustomobject]@{
            Service   = $n
            StartMode = $cim.StartMode + $(if ($delayed -eq 1) { ' (Delayed Start)' } else { '' })
            State     = $cim.State
        }
    } | Format-Table -AutoSize | Out-String | Write-Host

    if ($checks | Where-Object { $_.Result -eq 'FAIL' }) {
        Write-Host 'Step 3 finished with a FAIL above. Paste this output into the chat.' -ForegroundColor Yellow
    }
    else {
        Write-Host 'Step 3 finished: all checks PASS.' -ForegroundColor Green
    }
}
catch {
    Write-Host ''
    Write-Host ("STOPPED: {0}" -f $_.Exception.Message) -ForegroundColor Red
    Write-Host 'Paste this output into the chat.' -ForegroundColor Red
}
finally {
    Stop-Transcript | Out-Null
    Write-Host ''
    Write-Host ("Saved to: {0}" -f $resultFile)
    Write-Host 'Paste the whole file back into the chat for Step 4.'
}
