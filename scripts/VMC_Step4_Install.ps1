#Requires -RunAsAdministrator
<#
.SYNOPSIS
    VLDB Maintenance Command Center - Fast v1 - Step 4: install the VLDBMaint engine database.

.DESCRIPTION
    Runs VMC_Step4_Install_VLDBMaint.sql (which must be in the same folder) against SQL01,
    batch by batch, showing every PRINT message. Then verifies:
      - VLDBMaint exists, its files are on the default C: paths (not on the lab drives)
      - all 13 vmc tables exist, with row counts
      - vmc.fn_Config and vmc.usp_SetConfig exist and fn_Config returns the version
      - config keys per category, the lab window and the VLDBLab target row

    Safe to re-run: the SQL script never drops, truncates or overwrites changed config.
    A transcript is saved next to this script as VMC_Step4_Result_<timestamp>.txt
#>
[CmdletBinding()]
param(
    [string]$SqlInstance = 'CHIEF_LUI\SQL01',
    [string]$SqlFile     = 'VMC_Step4_Install_VLDBMaint.sql'
)

$ErrorActionPreference = 'Stop'

$scriptFolder = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$resultFile = Join-Path $scriptFolder ("VMC_Step4_Result_{0}.txt" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
Start-Transcript -Path $resultFile | Out-Null

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor Cyan
    Write-Host $Text -ForegroundColor Cyan
    Write-Host ('=' * 78) -ForegroundColor Cyan
}
function Write-Ok([string]$Text) { Write-Host ("  OK   {0}" -f $Text) -ForegroundColor Green }

function New-SqlConnection([string]$Database) {
    $cs = "Server=$SqlInstance;Database=$Database;Integrated Security=True;" +
          "Application Name=VMC_Step4_Install;Connect Timeout=15"
    $cn = New-Object System.Data.SqlClient.SqlConnection($cs)
    $cn.add_InfoMessage({ param($s, $e) foreach ($m in $e.Errors) { Write-Host ("  {0}" -f $m.Message) } })
    $cn.Open()
    return $cn
}

function Get-Rows($Connection, [string]$Query) {
    $cmd = $Connection.CreateCommand()
    $cmd.CommandText = $Query
    $cmd.CommandTimeout = 60
    $da = New-Object System.Data.SqlClient.SqlDataAdapter($cmd)
    $dt = New-Object System.Data.DataTable
    [void]$da.Fill($dt)
    return , $dt
}

function Show-Rows($DataTable, [string[]]$Columns) {
    $DataTable.Rows | Select-Object $Columns | Format-Table -AutoSize | Out-String -Width 250 | Write-Host
}

try {
    Write-Host ("VMC Step 4 - install VLDBMaint   {0}   on {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $env:COMPUTERNAME)

    # ======================================================== 1. run the SQL script
    Write-Step '1. Run the install script'
    $sqlPath = Join-Path $scriptFolder $SqlFile
    if (-not (Test-Path $sqlPath)) { throw "Cannot find $sqlPath. Save it in the same folder as this script." }
    Write-Host ("  Script: {0}" -f $sqlPath)

    $sql = Get-Content -Path $sqlPath -Raw
    $batches = [regex]::Split($sql, '(?im)^[ \t]*GO[ \t]*\r?$') | Where-Object { $_.Trim() }
    Write-Host ("  Batches: {0}" -f $batches.Count)
    Write-Host ''

    $cn = New-SqlConnection 'master'
    try {
        $n = 0
        foreach ($b in $batches) {
            $n++
            $cmd = $cn.CreateCommand()
            $cmd.CommandText = $b
            $cmd.CommandTimeout = 300
            try { [void]$cmd.ExecuteNonQuery() }
            catch {
                $first = ($b.Trim() -split "`r?`n" | Where-Object { $_.Trim() -and $_.Trim() -notmatch '^(--|/\*)' } | Select-Object -First 1)
                throw ("Batch {0} failed ({1}): {2}" -f $n, $first.Trim(), $_.Exception.InnerException.Message)
            }
        }
    }
    finally { $cn.Dispose() }
    Write-Ok ("All {0} batches ran." -f $n)

    # ======================================================== 2. verify
    Write-Step '2. Verify'
    $cn = New-SqlConnection 'VLDBMaint'
    try {
        Write-Host '  Database files (expected on the default C: paths, not on M:, L: or S:):'
        Show-Rows (Get-Rows $cn @"
SELECT name AS logical_name, type_desc, physical_name,
       CAST(size * 8 / 1024.0 AS decimal(10, 1)) AS size_mb,
       DATABASEPROPERTYEX(DB_NAME(), 'Recovery') AS recovery_model
FROM sys.database_files;
"@) @('logical_name', 'type_desc', 'physical_name', 'size_mb', 'recovery_model')

        Write-Host '  vmc tables:'
        $tables = Get-Rows $cn @"
SELECT t.name AS table_name, SUM(p.rows) AS row_count
FROM sys.tables AS t
JOIN sys.partitions AS p ON p.object_id = t.object_id AND p.index_id IN (0, 1)
WHERE t.schema_id = SCHEMA_ID(N'vmc')
GROUP BY t.name
ORDER BY t.name;
"@
        Show-Rows $tables @('table_name', 'row_count')

        Write-Host '  vmc functions and procedures:'
        $modules = Get-Rows $cn @"
SELECT o.name, o.type_desc
FROM sys.objects AS o
WHERE o.schema_id = SCHEMA_ID(N'vmc') AND o.type IN ('FN', 'P')
ORDER BY o.type_desc, o.name;
"@
        Show-Rows $modules @('name', 'type_desc')

        Write-Host '  Config keys per category:'
        Show-Rows (Get-Rows $cn 'SELECT Category, COUNT(*) AS keys FROM vmc.Config GROUP BY Category ORDER BY Category;') @('Category', 'keys')

        Write-Host '  Window and target database:'
        Show-Rows (Get-Rows $cn 'SELECT WindowName, DaysMask, StartTime, EndTime, AllowRebuild, AllowReorganize, AllowStatistics, IsEnabled FROM vmc.MaintenanceWindow;') `
            @('WindowName', 'DaysMask', 'StartTime', 'EndTime', 'AllowRebuild', 'AllowReorganize', 'AllowStatistics', 'IsEnabled')
        Show-Rows (Get-Rows $cn 'SELECT DatabaseName, IsEnabled, WindowName, SpareFilegroupA, SpareFilegroupB FROM vmc.TargetDatabase;') `
            @('DatabaseName', 'IsEnabled', 'WindowName', 'SpareFilegroupA', 'SpareFilegroupB')

        $version  = (Get-Rows $cn "SELECT vmc.fn_Config('Engine.Version') AS v;").Rows[0].v
        $keyCount = (Get-Rows $cn 'SELECT COUNT(*) AS c FROM vmc.Config;').Rows[0].c
        $onLab    = (Get-Rows $cn "SELECT COUNT(*) AS c FROM sys.database_files WHERE LEFT(physical_name, 2) IN ('M:', 'L:', 'S:');").Rows[0].c

        $checks = @(
            [pscustomobject]@{ Check = 'vmc tables';                       Expected = '13';         Actual = [string]$tables.Rows.Count }
            [pscustomobject]@{ Check = 'vmc function + procedure';         Expected = '2';          Actual = [string]$modules.Rows.Count }
            [pscustomobject]@{ Check = 'Config keys';                      Expected = '30';        Actual = [string]$keyCount }
            [pscustomobject]@{ Check = 'fn_Config(Engine.Version)';        Expected = '1.0.0-fast'; Actual = [string]$version }
            [pscustomobject]@{ Check = 'VLDBMaint files on lab drives';    Expected = '0';          Actual = [string]$onLab }
        )
        $checks | ForEach-Object {
            $_ | Add-Member -NotePropertyName Result -NotePropertyValue $(if ($_.Actual -eq $_.Expected) { 'PASS' } else { 'FAIL' })
        }
        $checks | Format-Table -AutoSize | Out-String | Write-Host

        if ($checks | Where-Object { $_.Result -eq 'FAIL' }) {
            Write-Host 'Step 4 finished with a FAIL above. Paste this output into the chat.' -ForegroundColor Yellow
        }
        else {
            Write-Host 'Step 4 finished: all checks PASS.' -ForegroundColor Green
        }
    }
    finally { $cn.Dispose() }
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
    Write-Host 'Paste the whole file back into the chat for Step 5.'
}
