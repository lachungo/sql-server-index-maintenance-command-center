<#
.SYNOPSIS
    VLDB Maintenance Command Center - Fast v1 - Step 9: install and produce the HTML report.

.DESCRIPTION
    1. Installs vmc.fn_Html and vmc.usp_Report by running VMC_Step9_Report.sql through VMC_RunSql.ps1
       (both must be in the same folder as this script).
    2. Calls vmc.usp_Report for the database and writes the page to the folder in
       vmc.Config 'Report.OutputFolder' (C:\VMC_Lab\Reports by default), plus a copy next to this script.
    3. Opens it in the default browser.

    Read-only against the target database: the report only reads VLDBMaint and msdb.
#>
[CmdletBinding()]
param(
    [string]$SqlInstance  = 'CHIEF_LUI\SQL01',
    [string]$DatabaseName = 'VLDBLab',
    [switch]$NoOpen
)

$ErrorActionPreference = 'Stop'
$scriptFolder = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

try {
    # ---------------------------------------------------- 1. install
    $runner = Join-Path $scriptFolder 'VMC_RunSql.ps1'
    $sqlFile = Join-Path $scriptFolder 'VMC_Step9_Report.sql'
    foreach ($f in $runner, $sqlFile) { if (-not (Test-Path $f)) { throw "Cannot find $f" } }

    Write-Host 'Installing vmc.usp_Report...' -ForegroundColor Cyan
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $runner -SqlFile $sqlFile -SqlInstance $SqlInstance
    if ($LASTEXITCODE -ne 0) { throw 'The install script returned an error. See the output above.' }

    # ---------------------------------------------------- 2. build the report
    Write-Host ''
    Write-Host ("Building the report for {0}..." -f $DatabaseName) -ForegroundColor Cyan
    $cs = "Server=$SqlInstance;Database=VLDBMaint;Integrated Security=True;Application Name=VMC_Step9_Report;Connect Timeout=15"
    $cn = New-Object System.Data.SqlClient.SqlConnection($cs)
    $cn.Open()
    try {
        $cmd = $cn.CreateCommand()
        $cmd.CommandText = 'SELECT ConfigValue FROM vmc.Config WHERE ConfigKey = ''Report.OutputFolder'';'
        $outFolder = [string]$cmd.ExecuteScalar()
        if (-not $outFolder) { $outFolder = 'C:\VMC_Lab\Reports' }

        $cmd = $cn.CreateCommand()
        $cmd.CommandText = 'vmc.usp_Report'
        $cmd.CommandType = [System.Data.CommandType]::StoredProcedure
        $cmd.CommandTimeout = 300
        [void]$cmd.Parameters.AddWithValue('@DatabaseName', $DatabaseName)
        $html = [string]$cmd.ExecuteScalar()
    }
    finally { $cn.Dispose() }

    if (-not $html) { throw 'vmc.usp_Report returned nothing.' }

    # ---------------------------------------------------- 3. write and open
    New-Item -ItemType Directory -Path $outFolder -Force | Out-Null
    $name = 'VMC_Report_{0}_{1}.html' -f $DatabaseName, (Get-Date -Format 'yyyyMMdd_HHmm')
    $path = Join-Path $outFolder $name
    [System.IO.File]::WriteAllText($path, $html, (New-Object System.Text.UTF8Encoding($false)))
    Copy-Item $path (Join-Path $scriptFolder $name) -Force

    Write-Host ''
    Write-Host ("OK   Report written: {0}" -f $path) -ForegroundColor Green
    Write-Host ("     Copy:           {0}" -f (Join-Path $scriptFolder $name)) -ForegroundColor Green
    Write-Host ("     Size:           {0:N0} KB" -f ((Get-Item $path).Length / 1KB))
    if (-not $NoOpen) { Start-Process $path }
}
catch {
    Write-Host ''
    Write-Host ("STOPPED: {0}" -f $_.Exception.Message) -ForegroundColor Red
}
