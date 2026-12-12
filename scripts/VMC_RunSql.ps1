<#
.SYNOPSIS
    VLDB Maintenance Command Center - reusable SQL runner for the lab steps.

.DESCRIPTION
    Runs a .sql file against SQL01 batch by batch (GO separators), the way sqlcmd does:
      - :setvar Name "Value" lines in the file define $(Name) tokens
      - -Vars "Name=Value;Name2=Value2" overrides them from the command line
      - every PRINT / RAISERROR ... WITH NOWAIT message is shown as it arrives
      - every result set is shown as a table
      - a result set with a "Result" column is treated as checks: any FAIL is counted
      - the first error stops the run and shows the batch and SQL Server's message

    The same .sql files also run in SSMS with Query > SQLCMD Mode, or with sqlcmd.exe.

    A transcript is saved next to this script as <SqlFileName>_Result_<timestamp>.txt

.PARAMETER SqlFile
    The .sql file to run. A bare file name is looked up next to this script.
.PARAMETER Vars
    Overrides for :setvar values, e.g. "DataFolder=M:\SQLData;LogFileSizeGB=8"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$SqlFile,
    [string]$SqlInstance    = 'CHIEF_LUI\SQL01',
    [string]$Database       = 'master',
    [string]$Vars           = '',
    [int]   $TimeoutSeconds = 0     # 0 = no timeout (long data loads)
)

$ErrorActionPreference = 'Stop'

$scriptFolder = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$script:runFailed = $false
if (-not [IO.Path]::IsPathRooted($SqlFile)) { $SqlFile = Join-Path $scriptFolder $SqlFile }
$baseName   = [IO.Path]::GetFileNameWithoutExtension($SqlFile)
$resultFile = Join-Path $scriptFolder ("{0}_Result_{1}.txt" -f $baseName, (Get-Date -Format 'yyyyMMdd_HHmmss'))
Start-Transcript -Path $resultFile | Out-Null

$failChecks = 0
$passChecks = 0

try {
    Write-Host ("VMC SQL runner   {0}   {1}   on {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $SqlInstance, $env:COMPUTERNAME)
    Write-Host ("File: {0}" -f $SqlFile)
    if (-not (Test-Path $SqlFile)) { throw "Cannot find $SqlFile" }

    # ---------------------------------------------------- :setvar and overrides
    $varTable = [ordered]@{}
    $bodyLines = New-Object System.Collections.Generic.List[string]
    foreach ($line in (Get-Content -Path $SqlFile)) {
        if ($line -match '^\s*:setvar\s+(\w+)\s+"?([^"]*)"?\s*$') { $varTable[$Matches[1]] = $Matches[2] }
        else { $bodyLines.Add($line) }
    }
    if ($Vars) {
        foreach ($pair in ($Vars -split ';' | Where-Object { $_.Trim() })) {
            $k, $val = $pair -split '=', 2
            $varTable[$k.Trim()] = $val.Trim()
        }
    }
    if ($varTable.Count) {
        Write-Host 'Variables:'
        foreach ($k in $varTable.Keys) { Write-Host ("  {0} = {1}" -f $k, $varTable[$k]) }
    }

    $sql = $bodyLines -join "`r`n"
    foreach ($k in $varTable.Keys) { $sql = $sql.Replace('$(' + $k + ')', $varTable[$k]) }
    $unresolved = [regex]::Matches($sql, '\$\((\w+)\)') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
    if ($unresolved) { throw ("Unresolved variables: {0}" -f ($unresolved -join ', ')) }

    $batches = @([regex]::Split($sql, '(?im)^[ \t]*GO[ \t]*\r?$') | Where-Object { $_.Trim() })
    Write-Host ("Batches: {0}" -f $batches.Count)
    Write-Host ''

    # ---------------------------------------------------- connection
    $cs = "Server=$SqlInstance;Database=$Database;Integrated Security=True;" +
          "Application Name=VMC_RunSql;Connect Timeout=15"
    $cn = New-Object System.Data.SqlClient.SqlConnection($cs)
    $cn.add_InfoMessage({
        param($s, $e)
        foreach ($m in $e.Errors) { Write-Host ("  {0}" -f $m.Message) }
    })
    $cn.Open()

    try {
        $n = 0
        foreach ($b in $batches) {
            $n++
            $cmd = $cn.CreateCommand()
            $cmd.CommandText = $b
            $cmd.CommandTimeout = $TimeoutSeconds
            $da = New-Object System.Data.SqlClient.SqlDataAdapter($cmd)
            $ds = New-Object System.Data.DataSet
            $sw = [Diagnostics.Stopwatch]::StartNew()
            try { [void]$da.Fill($ds) }
            catch {
                $ex = $_.Exception
                while ($ex.InnerException -and -not ($ex -is [System.Data.SqlClient.SqlException])) { $ex = $ex.InnerException }
                $first = ($b -split "`r?`n" | Where-Object { $_.Trim() -and $_.Trim() -notmatch '^(--|/\*|\*)' } | Select-Object -First 1)
                $detail = if ($ex -is [System.Data.SqlClient.SqlException]) {
                    ($ex.Errors | ForEach-Object { "Msg {0}, Level {1}, Line {2}: {3}" -f $_.Number, $_.Class, $_.LineNumber, $_.Message }) -join "`r`n  "
                } else { $ex.Message }
                throw ("Batch {0} failed (starts: {1})`r`n  {2}" -f $n, $first.Trim(), $detail)
            }
            $sw.Stop()
            if ($sw.Elapsed.TotalSeconds -ge 5) { Write-Host ("  (batch {0} took {1:N0} s)" -f $n, $sw.Elapsed.TotalSeconds) -ForegroundColor DarkGray }

            foreach ($t in $ds.Tables) {
                if ($t.Columns.Count -eq 0) { continue }
                $cols = @($t.Columns | ForEach-Object { $_.ColumnName })
                Write-Host ''
                $t.Rows | Select-Object $cols | Format-Table -AutoSize | Out-String -Width 300 | Write-Host
                if ($cols -contains 'Result') {
                    foreach ($r in $t.Rows) {
                        if ([string]$r['Result'] -eq 'FAIL') { $failChecks++ }
                        elseif ([string]$r['Result'] -eq 'PASS') { $passChecks++ }
                    }
                }
            }
        }
    }
    finally { $cn.Dispose() }

    Write-Host ''
    Write-Host ("OK   All {0} batches ran." -f $n) -ForegroundColor Green
    if ($failChecks -gt 0) {
        Write-Host ("Checks: {0} PASS, {1} FAIL. Paste this output into the chat." -f $passChecks, $failChecks) -ForegroundColor Yellow
    }
    elseif ($passChecks -gt 0) {
        Write-Host ("Checks: all {0} PASS." -f $passChecks) -ForegroundColor Green
    }
}
catch {
    Write-Host ''
    Write-Host ("STOPPED: {0}" -f $_.Exception.Message) -ForegroundColor Red
    Write-Host 'Paste this output into the chat.' -ForegroundColor Red
    $script:runFailed = $true
}
finally {
    Stop-Transcript | Out-Null
    Write-Host ''
    Write-Host ("Saved to: {0}" -f $resultFile)
}
if ($script:runFailed) { exit 1 }   # callers (install scripts) stop on a failed batch
exit 0
