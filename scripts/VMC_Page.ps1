<#
.SYNOPSIS
    Index Maintenance Command Center (VMC) - Fast v1 - the landing page and the index selection page.

.DESCRIPTION
    Serves local web pages at http://localhost:<port>/ (default 8765, from vmc.Config 'Page.Port').

    /  (landing page)
      - the instances on the list (vmc.MonitoredInstance in VLDBMaint on -SqlInstance, the instance this page runs on):
        add any instance (its status is checked and shown: reachable? VMC installed?) or remove any, including the
        one this page runs on (removing only takes it off the list; nothing on that instance is touched)
      - the databases: every online user database of the instance, watched by VMC or not
      - pick an instance, a database (or all) and a time range: three pie charts, Rebuild, Reorganize and
        Update statistics, each split into healthy / done in the range / needs it and NOT done in the range (red).
        Every number comes from that instance's own VLDBMaint (vmc.usp_HealthSummary, Step 11).
      - click a pie to open the index selection page for that instance, filtered to that category

    /indexes?instance=...&db=...  (index selection page)

      - lists the indexes of the latest capture, per index or per partition, each with:
          what it needs (Rebuild / Reorganize / OK, from the vmc.Config thresholds the planner uses),
          expected time (from rebuilds and reorganizes measured on this database, labelled as an estimate),
          when VMC last rebuilt or reorganized it, and when its index statistic was last updated
      - filters: table, minimum pages, minimum size, minimum fragmentation, maximum page density,
        partitioned or not
      - tick indexes (or single partitions), choose the action, add a ticket, "Add to queue":
          Auto (the planner decides), Rebuild, Reorganize -> vmc.usp_RequestIndex
          Update statistics only                         -> vmc.usp_RequestStatistics on the index's statistic
        each tick writes ONE queue item with who and when. The planner still checks space and log and
        records why; a Rebuild that does not fit is skipped with the reason, never quietly downgraded.
        Ticking runs nothing: the Agent job "VMC - Run queue" plans and runs it.
      - statistics list: every statistic of the latest capture with last update, % sampled, rows changed,
        and whether it meets the planner's update thresholds; tick and "Add statistics to queue"
      - "Refresh capture" takes a new capture (vmc.usp_Capture, Purpose Adhoc)
      - the queue below the list, with status, method, reason and live percent (refreshes every 15 s)
      - /report opens the HTML report (vmc.usp_Report) for a period; "Open report" and "View Report" first ask
        how far back to go and check /api/reportscope, so a report with no data is never opened

    No installs: PowerShell 5.1 and .NET only. Listens on localhost only.
    Every database call uses parameters (no SQL built from page input).
    Stop with Ctrl+C or by closing the window.
#>
[CmdletBinding()]
param(
    [string]$SqlInstance = 'CHIEF_LUI\SQL01',
    [int]$Port = 0,               # 0 = vmc.Config 'Page.Port'
    [switch]$NoBrowser
)

$ErrorActionPreference = 'Stop'
$script:curInst = $SqlInstance          # the instance the current request is about (validated per request)

# ------------------------------------------------------------------ SQL helpers (parameters only)
function Get-ConnString([string]$Instance, [string]$Database = 'VLDBMaint', [int]$ConnectTimeout = 15) {
    # built with SqlConnectionStringBuilder: an instance name can never inject connection-string keywords
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $b['Data Source'] = $Instance
    $b['Initial Catalog'] = $Database
    $b['Integrated Security'] = $true
    $b['Application Name'] = 'VMC_Page'
    $b['Connect Timeout'] = $ConnectTimeout
    return $b.ConnectionString
}

function Invoke-VmcQuery {
    param([string]$Sql, [hashtable]$Params = @{}, [int]$Timeout = 60, [System.Collections.Generic.List[string]]$Messages = $null,
          [string]$Instance = $script:curInst, [string]$Database = 'VLDBMaint', [int]$ConnectTimeout = 15)
    $cn = New-Object System.Data.SqlClient.SqlConnection((Get-ConnString $Instance $Database $ConnectTimeout))
    if ($Messages -ne $null) {
        $sink = $Messages
        $handler = [System.Data.SqlClient.SqlInfoMessageEventHandler] ({ param($s, $e) foreach ($m in $e.Errors) { $sink.Add($m.Message) } }.GetNewClosure())
        $cn.add_InfoMessage($handler)
    }
    $cn.Open()
    try {
        $cmd = $cn.CreateCommand()
        $cmd.CommandText = $Sql
        $cmd.CommandTimeout = $Timeout
        foreach ($k in $Params.Keys) {
            $v = $Params[$k]
            [void]$cmd.Parameters.AddWithValue($k, $(if ($null -eq $v) { [DBNull]::Value } else { $v }))
        }
        $da = New-Object System.Data.SqlClient.SqlDataAdapter($cmd)
        $dt = New-Object System.Data.DataTable
        [void]$da.Fill($dt)
        return , $dt
    }
    finally { $cn.Dispose() }
}

function ConvertTo-Rows($dt) {
    $cols = @($dt.Columns | ForEach-Object { $_.ColumnName })
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($r in $dt.Rows) {
        $o = [ordered]@{}
        foreach ($c in $cols) {
            $v = $r[$c]
            if ($v -is [DBNull]) { $v = $null }
            elseif ($v -is [datetime]) { $v = $v.ToString('yyyy-MM-dd HH:mm:ss') }
            elseif ($v -is [decimal]) { $v = [double]$v }
            $o[$c] = $v
        }
        $out.Add([pscustomobject]$o)
    }
    return , $out
}

function Send-Response($ctx, [int]$Status, [string]$ContentType, [string]$Body) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $ctx.Response.StatusCode = $Status
    $ctx.Response.ContentType = $ContentType
    $ctx.Response.Headers['Cache-Control'] = 'no-store'
    $ctx.Response.ContentLength64 = $bytes.Length
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $ctx.Response.OutputStream.Close()
}
function Send-Json($ctx, $Obj, [int]$Status = 200) {
    Send-Response $ctx $Status 'application/json; charset=utf-8' (ConvertTo-Json -InputObject $Obj -Depth 6 -Compress)
}
# only the home instance or an instance on the list may be queried
function Resolve-Instance([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name) -or $Name -eq $SqlInstance) { return $SqlInstance }
    $r = Invoke-VmcQuery -Instance $SqlInstance -Params @{ '@n' = $Name } -Sql 'SELECT InstanceName FROM vmc.MonitoredInstance WHERE InstanceName = @n;'
    if ($r.Rows.Count -eq 0) { throw "Instance '$Name' is not on the VMC instance list. Add it on the landing page first." }
    return [string]$r.Rows[0][0]
}

# reachable? VLDBMaint and Step 11 installed? (asks master, so a missing VLDBMaint is reported, not an error)
function Test-VmcInstance([string]$Name) {
    try {
        $r = Invoke-VmcQuery -Instance $Name -Database 'master' -ConnectTimeout 5 -Timeout 15 -Sql @"
SELECT @@SERVERNAME AS ServerName, CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(50)) AS Version,
       CAST(SERVERPROPERTY('Edition') AS nvarchar(100)) AS Edition,
       CASE WHEN DB_ID(N'VLDBMaint') IS NULL THEN 0 ELSE 1 END AS HasVmc,
       CASE WHEN OBJECT_ID(N'VLDBMaint.vmc.usp_HealthSummary', N'P') IS NULL THEN 0 ELSE 1 END AS HasHealth;
"@
        $row = $r.Rows[0]
        $status = if ([int]$row.HasVmc -eq 0) { 'VMC not installed (no VLDBMaint database)' }
                  elseif ([int]$row.HasHealth -eq 0) { 'VLDBMaint found, but Step 11 (vmc.usp_HealthSummary) is not installed' }
                  else { 'OK' }
        return [pscustomobject]@{ ok = ($status -eq 'OK'); status = $status; server = [string]$row.ServerName
                                  version = [string]$row.Version; edition = [string]$row.Edition }
    }
    catch {
        $m = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
        return [pscustomobject]@{ ok = $false; status = "Unreachable: $m"; server = $null; version = $null; edition = $null }
    }
}

function Start-VmcRunQueue {
    # Starts the SQL Agent job "VMC - Run queue" right after work is queued (vmc.Config Queue.StartJobOnRequest),
    # so reorganize and statistics begin at once. The runner still decides: rebuilds wait for the window.
    $r = Invoke-VmcQuery -Sql @"
DECLARE @state varchar(20) = 'off';
IF ISNULL(TRY_CONVERT(int, vmc.fn_Config('Queue.StartJobOnRequest')), 0) = 1
BEGIN
    IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs AS j
               JOIN msdb.dbo.sysjobactivity AS a ON a.job_id = j.job_id
               WHERE j.name = N'VMC - Run queue'
                 AND a.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)
                 AND a.start_execution_date IS NOT NULL AND a.stop_execution_date IS NULL)
        SET @state = 'running';
    ELSE
    BEGIN
        BEGIN TRY
            EXEC msdb.dbo.sp_start_job @job_name = N'VMC - Run queue';
            SET @state = 'started';
        END TRY
        BEGIN CATCH
            SET @state = 'error: ' + LEFT(ERROR_MESSAGE(), 200);
        END CATCH;
    END;
END;
SELECT @state AS JobState;
"@
    return [string]$r.Rows[0].JobState
}
function Get-JobNote([string]$State) {
    switch -Wildcard ($State) {
        'started' { 'The VMC - Run queue job was started now: reorganize and statistics begin within seconds; a rebuild waits for the maintenance window.' }
        'running' { 'The VMC - Run queue job is already running: it picks these up as soon as the current item finishes (a rebuild waits for the window).' }
        'off'     { 'Queue.StartJobOnRequest = 0: the VMC - Run queue job picks these up at its next scheduled check.' }
        default   { "Could not start the VMC - Run queue job ($State). Check that SQL Server Agent is running; the items stay queued." }
    }
}
function Get-InstanceEnv {
    # environment of the instance this request is for (vmc.MonitoredInstance on the home instance)
    $r = Invoke-VmcQuery -Instance $SqlInstance -Params @{ '@n' = $script:curInst } -Sql 'SELECT Environment FROM vmc.MonitoredInstance WHERE InstanceName = @n;'
    if ($r.Rows.Count -and -not ($r.Rows[0][0] -is [DBNull])) { return [string]$r.Rows[0][0] } else { return $null }
}
function Get-DbWindowName([string]$Db) {
    # the window that belongs to one database: "DB-" + its name, letters, digits, - and _ only, 50 at most
    $n = 'DB-' + ($Db -replace '[^A-Za-z0-9_\-]', '_')
    if ($n.Length -gt 50) { $n = $n.Substring(0, 50) }
    return $n
}
function Test-WindowSpec($w) {
    # validates a window definition sent by the page; returns the values ready for SQL
    $mask = [int]$w.mask
    if ($mask -lt 1 -or $mask -gt 127) { throw 'Choose at least one day.' }
    if ([string]$w.start -notmatch '^\d{2}:\d{2}$' -or [string]$w.end -notmatch '^\d{2}:\d{2}$') { throw 'Start and end must be HH:MM.' }
    if ([string]$w.start -eq [string]$w.end) { throw 'Start and end cannot be the same time.' }
    $ar = [int][bool]$w.allowRebuild; $ao = [int][bool]$w.allowReorg; $as = [int][bool]$w.allowStats
    if (($ar + $ao + $as) -eq 0) { throw 'Allow at least one kind of work (rebuild, reorganize or statistics).' }
    return @{ mask = $mask; start = [string]$w.start + ':00'; end = [string]$w.end + ':00'; ar = $ar; ao = $ao; as = $as;
              en = $(if ($null -eq $w.enabled) { 1 } else { [int][bool]$w.enabled }) }
}
# a From/To value from the report dialog (yyyy-MM-ddTHH:mm, with or without seconds) -> [datetime], or $null when empty
function ConvertTo-PeriodDate([string]$Text, [string]$Name) {
    $t = $Text.Trim()
    if (-not $t) { return $null }
    $formats = [string[]]@("yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mm:ss", 'yyyy-MM-dd HH:mm', 'yyyy-MM-dd HH:mm:ss', 'yyyy-MM-dd')
    $d = [datetime]::MinValue
    if ([datetime]::TryParseExact($t, $formats, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$d)) { return $d }
    throw "$Name must be a date and time (yyyy-mm-dd hh:mm); got '$t'."
}
function Read-Body($ctx) {
    $sr = New-Object System.IO.StreamReader($ctx.Request.InputStream, $ctx.Request.ContentEncoding)
    $t = $sr.ReadToEnd(); $sr.Dispose()
    if ($t) { return ($t | ConvertFrom-Json) } else { return $null }
}

# ------------------------------------------------------------------ the page
$html = @'
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>VMC - select indexes</title>
<style>
  tfoot.endrow td { text-align:center; color:#475569; font-weight:600; font-size:12px; padding:10px 8px; background:#f1f5f9; border-top:2px solid var(--line); letter-spacing:.02em; }
  tfoot.endrow b { color:#334155; }
  #dbs tr.came td { background:#ecfdf5; box-shadow:inset 0 0 0 9999px rgba(74,222,128,.10); }
  #dbs tr.came td:first-child { border-left:4px solid #22c55e; font-weight:600; }
  :root { --ink:#0f172a; --muted:#64748b; --line:#e2e8f0; --bg:#f8fafc; --accent:#2563eb; --good:#047857; --flat:#b45309; --bad:#b91c1c; }
  * { box-sizing:border-box; }
  body { margin:0; background:var(--bg); color:var(--ink); font:14px/1.45 "Segoe UI", Arial, sans-serif; }
  header { background:var(--ink); color:#fff; padding:18px 24px; display:flex; align-items:center; gap:18px; flex-wrap:wrap; }
  header .brand { font-size:12px; letter-spacing:.08em; text-transform:uppercase; color:#93c5fd; }
  header h1 { margin:2px 0 0; font-size:20px; font-weight:600; }
  header .right { margin-left:auto; display:flex; gap:10px; align-items:center; }
  main { padding:16px 24px 40px; max-width:1400px; margin:0 auto; }
  .bar { display:flex; flex-wrap:wrap; gap:10px 16px; align-items:flex-end; background:#fff; border:1px solid var(--line); border-radius:10px; padding:12px 14px; }
  .bar label { display:flex; flex-direction:column; font-size:12px; color:var(--muted); gap:3px; }
  input, select, button { font:inherit; }
  input[type=number], input[type=text], select { border:1px solid #cbd5e1; border-radius:6px; padding:5px 8px; min-width:90px; background:#fff; }
  button { border:1px solid #cbd5e1; background:#fff; border-radius:6px; padding:6px 12px; cursor:pointer; }
  button.primary { background:var(--accent); color:#fff; border-color:var(--accent); font-weight:600; }
  button:disabled { opacity:.5; cursor:default; }
  header select, header button { background:#1e293b; color:#fff; border-color:#334155; }
  h2 { font-size:16px; margin:22px 0 6px; }
  .muted { color:var(--muted); font-size:12px; }
  table { width:100%; border-collapse:collapse; background:#fff; border:1px solid var(--line); border-radius:10px; overflow:hidden; font-size:13px; }
  th { text-align:left; background:#f1f5f9; color:#334155; font-weight:600; padding:7px 9px; border-bottom:1px solid var(--line); white-space:nowrap; cursor:pointer; user-select:none; }
  td { padding:6px 9px; border-bottom:1px solid var(--line); vertical-align:top; }
  #ix th, #ix td { padding-left:7px; padding-right:7px; }
  #ix td { white-space:nowrap; }
  .sd { white-space:nowrap; }
  .ixlegend { font-size:12px; margin:6px 0 0; }
  td.n, th.n { text-align:right; font-variant-numeric:tabular-nums; white-space:nowrap; }
  tr.queued td { color:var(--muted); }
  .okdone { color:#6b21a8; font-weight:600; }
  .recentbar { margin:4px 0 10px; display:flex; flex-wrap:wrap; gap:6px 14px; align-items:center; font-size:13px; }
  .recentbar label { display:flex; gap:6px; align-items:center; cursor:pointer; }
  tr.recent td { background:#f0fdf4; }
  .upd { display:inline-block; margin-left:6px; padding:0 6px; border-radius:8px; font-size:11px; font-weight:600; background:#dcfce7; color:#166534; }
  .upd.vmc { background:#f3e8ff; color:#6b21a8; }
  tr:hover td { background:#f8fafc; }
  .tag { display:inline-block; padding:1px 8px; border-radius:999px; font-size:12px; font-weight:600; white-space:nowrap; background:#f1f5f9; color:#475569; }
  .s-Queued { background:#e0f2fe; color:#075985; } .s-Planned { background:#ede9fe; color:#5b21b6; } .s-Running { background:#dbeafe; color:#1e40af; }
  .s-Paused { background:#fef3c7; color:#92400e; } .s-Done { background:#dcfce7; color:#166534; } .s-Failed { background:#fee2e2; color:#991b1b; }
  .s-Skipped, .s-Cancelled { background:#f1f5f9; color:#475569; }
  .c-Update { background:#e0f2fe; color:#075985; } .c-Rebuild { background:#fee2e2; color:#991b1b; } .c-Reorganize { background:#fef3c7; color:#92400e; } .c-OK { background:#dcfce7; color:#166534; } .c-Done { background:#f3e8ff; color:#6b21a8; }
  .activity-panel { background:#fff; border:1px solid var(--line); border-radius:12px; padding:14px 16px; }
  .ap-head { display:flex; justify-content:space-between; align-items:flex-end; gap:16px; margin-bottom:10px; flex-wrap:wrap; }
  .ap-ticket { display:flex; flex-direction:column; font-size:12px; color:var(--muted); gap:3px; min-width:240px; }
  .activity { display:grid; grid-template-columns:repeat(4, 1fr); gap:12px; }
  .act { text-align:left; border:1px solid #cbd5e1; border-top:5px solid #94a3b8; border-radius:10px; padding:12px 14px; background:#fff; cursor:pointer;
         display:block; transition:box-shadow .15s, transform .15s; }
  .act:hover { box-shadow:0 4px 14px rgba(15,23,42,.12); transform:translateY(-1px); }
  .act.on { outline:3px solid var(--accent); background:#eff6ff; }
  .act .t { font-size:15px; font-weight:700; display:flex; justify-content:space-between; align-items:center; }
  .act .big { font-size:24px; font-weight:700; margin-top:4px; }
  .act .l { font-size:12.5px; color:#334155; margin-top:3px; }
  .act-Rebuild { border-top-color:#dc2626; } .act-Reorganize { border-top-color:#f59e0b; }
  .act-Statistics { border-top-color:#0284c7; } .act-OK { border-top-color:#16a34a; }
  .pick { margin:14px 0; padding:22px; border:2px dashed #cbd5e1; border-radius:12px; color:#475569; font-size:13.5px; background:#fff; }
  .pickgrid { display:grid; grid-template-columns:repeat(4, 1fr); gap:14px; text-align:left; }
  .pickgrid b { color:#0f172a; }
  .pop { position:fixed; inset:0; background:rgba(15,23,42,.45); display:none; align-items:center; justify-content:center; z-index:30; }
  .popbox { background:#fff; border-radius:12px; padding:22px 24px; width:480px; max-width:92vw; box-shadow:0 20px 50px rgba(15,23,42,.3); font-size:14px; color:#334155; }
  .popbox h3 { margin:0 0 10px; font-size:18px; color:#0f172a; }
  #ix.okmode .c-est, #ix.okmode .c-prog, #ix.okmode thead th:first-child, #ix.okmode tbody td:first-child { display:none; }
  #ix.actmode .c-need, #ix.actmode .c-prog, #st.actmode .c-need, #st.actmode .c-prog { display:none; }
  .prog { min-width:150px; } .prog .pct { width:90px; }
  .pickbar { display:flex; align-items:flex-end; gap:18px; background:#fff; border:1px solid var(--line); border-radius:10px; padding:12px 14px; margin-top:10px; }
  .pickbar label { display:flex; flex-direction:column; font-size:12px; color:var(--muted); gap:3px; min-width:280px; }
  .pickbar select { font-size:14px; padding:6px 8px; }
  .addrow { display:flex; align-items:center; gap:14px; margin:12px 0 4px; }
  .addrow button { padding:9px 20px; font-size:14px; }
  #q.statmode .q-ix { display:none; }
  .empty { margin:14px 0; padding:22px 24px; border-radius:12px; background:#fdf2f8; border:1px solid #f5d0fe; color:#86198f; font-size:14.5px; }
  .empty b { color:#701a75; }
  .stcrit { margin:6px 0 0; padding:9px 12px; border-radius:8px; background:#f0f9ff; border:1px solid #bae6fd; color:#075985; font-size:13px; font-weight:400; }
  .act:disabled { opacity:.45; cursor:not-allowed; transform:none; box-shadow:none; }
  .nocap { margin-bottom:12px; padding:14px 16px; border-radius:10px; background:#fffbeb; border:1px solid #fde68a; color:#78350f; font-size:14px; }
  .measure { margin:14px 0; padding:20px 22px; border-radius:12px; background:#fff; border:2px solid #f59e0b; font-size:14px; color:#78350f; }
  .measure button { margin-top:10px; background:#f59e0b; color:#1f2937; border:none; font-weight:700; padding:8px 16px; }
  .act .big.none { color:#94a3b8; }
  .hot { color:var(--bad); font-weight:600; } .warm { color:var(--flat); font-weight:600; }
  .msg { margin:10px 0 0; padding:8px 12px; border-radius:8px; display:none; white-space:pre-wrap; }
  .msg.ok { display:block; background:#dcfce7; color:#14532d; } .msg.err { display:block; background:#fee2e2; color:#7f1d1d; }
  .why { color:#334155; font-size:12px; max-width:520px; }
  .pct { display:inline-block; width:70px; height:7px; background:#e2e8f0; border-radius:4px; vertical-align:middle; margin-right:6px; }
  .pct span { display:block; height:7px; background:var(--accent); border-radius:4px; }
  .env { display:inline-block; padding:2px 10px; border-radius:999px; font-size:12px; font-weight:700; letter-spacing:.04em; vertical-align:middle; margin-left:8px; }
  .env-Prod { background:#dc2626; color:#fff; } .env-QA { background:#f59e0b; color:#1f2937; }
  .env-Dev { background:#2563eb; color:#fff; } .env-Lab { background:#7c3aed; color:#fff; } .env-none { background:#475569; color:#fff; }
  .prodbar { background:#dc2626; color:#fff; padding:8px 24px; font-weight:600; display:none; }
  .nwbar { display:none; margin:24px auto; max-width:900px; background:#dc2626; color:#fff; padding:22px 26px; border-radius:12px; font-size:15px; }
  .nwbar h2 { margin:0 0 8px; font-size:20px; color:#fff; }
  .nwbar a button { margin-top:12px; background:#fff; color:#991b1b; border:none; font-weight:700; padding:8px 16px; }
  .runinfo { margin:10px 0 0; padding:9px 12px; border-radius:8px; background:#eff6ff; border:1px solid #bfdbfe; color:#1e3a8a; font-size:13px; display:none; }
  .runinfo.closed { background:#fffbeb; border-color:#fde68a; color:#78350f; }
  .custrange { display:flex; gap:8px; align-items:flex-end; }
  .live { margin-top:4px; font-size:12px; color:var(--muted); display:flex; align-items:center; gap:6px; }
  .live .dot { width:7px; height:7px; border-radius:50%; background:#22c55e; }
  .live.busy .dot { background:#f59e0b; animation:pulse 1s infinite; }
  .live a { color:var(--accent); cursor:pointer; text-decoration:none; } .live a:hover { text-decoration:underline; }
  @keyframes pulse { 50% { opacity:.3; } }
  .custrange input { min-width:190px; }
  .tk { display:inline-block; margin-top:2px; padding:0 6px; border-radius:6px; font-size:11px; font-weight:600; background:#eef2ff; color:#3730a3; white-space:nowrap; }
  .tk.none { background:#f1f5f9; color:#64748b; font-weight:400; }
  /* Add to queue: ticket dialog */
  .tkm { position:fixed; inset:0; background:rgba(15,23,42,.45); display:none; align-items:center; justify-content:center; z-index:40; }
  .tkm .box { background:#fff; border-radius:12px; padding:22px 24px; width:560px; max-width:94vw; box-shadow:0 20px 50px rgba(15,23,42,.3); }
  .tkm h3 { margin:0 0 6px; font-size:18px; }
  .tkm ul { margin:6px 0 10px; padding-left:18px; max-height:160px; overflow:auto; font-size:13px; }
  .tkm label { display:flex; flex-direction:column; gap:4px; font-size:13px; color:#334155; margin-top:8px; }
  .tkm input { border:1px solid #cbd5e1; border-radius:6px; padding:7px 9px; font:inherit; }
  .tkgroup { display:flex; align-items:stretch; }
  .tkpre { display:flex; align-items:center; padding:0 10px; background:#eef2ff; color:#3730a3; font-weight:700; border:1px solid #cbd5e1;
           border-right:none; border-radius:6px 0 0 6px; font-size:14px; }
  .tkgroup input { flex:1; border-radius:0 6px 6px 0 !important; font-size:14px; }
  .tkm .when { background:#f8fafc; border:1px solid #e2e8f0; border-radius:8px; padding:8px 12px; font-size:13px; }
  .tkm .actions { display:flex; gap:10px; justify-content:flex-end; margin-top:16px; }
  /* where you are: the database, in a soft luminous green (calm on the dark header) */
  .here { display:inline-flex; align-items:center; gap:8px; padding:6px 14px; border:1px solid rgba(74,222,128,.55); border-radius:8px;
          background:rgba(74,222,128,.07); color:#86efac; font-weight:500; font-size:14px;
          text-shadow:0 0 6px rgba(74,222,128,.25); }
  .here .lbl { color:#a7f3d0; opacity:.75; font-weight:400; }
  .here .dot { width:8px; height:8px; border-radius:50%; background:#4ade80; box-shadow:0 0 6px rgba(74,222,128,.7); }
</style></head>
<body>
<header>
  <div><div class="brand">SQL-IT-Tech Solutions &middot; Index Maintenance Command Center</div><h1>Select indexes to maintain <span id="instname" style="font-weight:400;color:#93c5fd;font-size:15px"></span><span id="envBadge"></span></h1></div>
  <div class="right">
    <select id="db" title="Target database" style="display:none"></select>
    <span class="here" id="dbHere" title="You are working on this database. To work on another one, use Back to databases list."><span class="dot"></span><span id="dbHereName"></span></span>
    <a id="report" href="#" target="_blank"><button>Open report</button></a>
    <button id="capture" title="Take a new capture (vmc.usp_Capture)">Refresh capture</button>
    <a href="/" id="dbListLink"><button title="Back to this instance's databases list, where you opened this database">&#8617; Back to databases list</button></a>
    <a href="/" id="homeLink"><button title="Home: the instances page">&#8962; Home</button></a>
  </div>
</header>
<div class="prodbar" id="prodBar">&#9888; PRODUCTION Environment - Exercise caution, and get the necessary approvals (change ticket) before you queue any work.</div>
<div class="nwbar" id="nwBar"></div>
<main id="workArea">
  <div class="activity-panel">
    <div class="ap-head">
      <div><b>Choose an activity</b> <span class="muted" id="capinfo2"></span>
        <div class="live" id="live"><span class="dot"></span><span id="liveTxt">loading...</span> &middot; <a id="liveNow" title="Refresh the window, the lists and the queue now">&#10227; Refresh now</a></div></div>
      <div style="display:flex;gap:12px">
        <label class="ap-ticket" style="min-width:150px">Look back<select id="period">
          <option value="7">7 days</option><option value="14">14 days</option><option value="30" selected>30 days</option>
          <option value="60">60 days</option><option value="90">90 days</option><option value="custom">Custom range...</option></select></label>
        <div class="custrange" id="custRange" style="display:none">
          <label class="ap-ticket">From<input type="datetime-local" id="rFrom"></label>
          <label class="ap-ticket">To<input type="datetime-local" id="rTo"></label>
          <button id="rApply" title="Use this date and time range">Apply</button>
        </div>
      </div>
    </div>
    <div class="nocap" id="capNotice" style="display:none"></div>
    <div class="activity" id="summary"></div>
  </div>
  <div class="runinfo" id="runInfo"></div>
  <div class="msg" id="msg"></div>
  <div class="measure" id="measureBox" style="display:none"></div>
  <div class="pick" id="pickHint">
    <div style="font-size:16px;font-weight:700;color:#0f172a;margin-bottom:10px">What would you like to do?</div>
    <div class="pickgrid">
      <div><b>Rebuild</b><br>Indexes whose fragmentation or page density calls for a full rebuild. VMC picks the method that fits the space and the log
        (in place, move to a spare filegroup, or partition by partition), online and resumable where it can.</div>
      <div><b>Reorganize</b><br>Indexes that are fragmented but still have dense pages. Compacts them in place, in small transactions, without a new copy.</div>
      <div><b>Update statistics</b><br>Statistics with enough rows changed, too old, or never built, so the optimizer works from current numbers.</div>
      <div><b>OK</b><br>Indexes below every threshold. Nothing needs doing: listed so you can see them and choose to leave them alone.</div>
    </div>
    <div style="margin-top:12px">Choosing an activity only lists the candidates. Nothing runs until you tick items and add them to the queue,
      and then only inside the database's maintenance window.</div>
  </div>

  <div id="ixSection" style="display:none">
  <div class="recentbar" id="iRecentBar" style="display:none"><label><input type="checkbox" id="iRecent"> also show indexes <b><span id="iRecentWhat">reorganized</span> <span id="iRecentDays">in the last 30 days</span></b>, to confirm the work</label>
    <span class="muted">one row per index (its latest run), in green below the ones that need it now. You can tick one to run it again; Select all leaves them out.</span></div>
  <div class="empty" id="ixEmpty" style="display:none"></div>
  <div id="ixBody">
  <div class="pickbar">
    <label>Table<select id="tSel"><option value="">All tables</option></select></label>
    <span class="muted">VMC has already measured page density, fragmentation, pages and partitions and decided which indexes need this work. Pick a table to narrow the list.</span>
  </div>
  <div class="bar" style="display:none">
    <label>Table contains<input type="text" id="fTable" placeholder="e.g. OrderLine"></label>
    <label>Min pages<input type="number" id="fPages" value="1000" min="0"></label>
    <label>Min size (GB)<input type="number" id="fSize" value="0" min="0" step="0.1"></label>
    <label>Min fragmentation %<input type="number" id="fFrag" value="0" min="0" max="100"></label>
    <label>Max page density %<input type="number" id="fDens" value="100" min="0" max="100"></label>
    <label>Partitioned<select id="fPart"><option value="all">all</option><option value="yes">yes</option><option value="no">no</option></select></label>
    <label>Needs<select id="fCat"><option value="all">all</option><option>Rebuild</option><option>Reorganize</option><option>OK</option></select></label>
    <label>Rows<select id="fGroup"><option value="index">one per index</option><option value="partition">one per partition</option></select></label>
    <label>Action<select id="action" title="What the queue item asks for. The planner still checks space and log.">
      <option value="Auto">Auto (planner decides)</option><option value="Rebuild">Rebuild</option>
      <option value="Reorganize">Reorganize</option><option value="Statistics">Update statistics only</option></select></label>
  </div>
  <div class="msg err" id="watchNote" style="display:none"></div>

  <h2>Indexes <span class="muted" id="ixCount"></span> <span class="muted" id="capinfo"></span></h2>
  <div class="stcrit" id="okCrit" style="display:none"></div>
  <table id="ix"><thead><tr>
    <th style="width:28px"><input type="checkbox" id="all" title="Select all shown"></th>
    <th data-k="table">Table</th><th data-k="index">Index</th><th data-k="type" title="Type: CI = clustered, NCI = nonclustered">Type</th><th data-k="part" title="Partition">Part.</th>
    <th data-k="fg" title="Filegroup">FG</th><th class="n" data-k="rows">Rows</th><th class="n" data-k="pages">Pages</th>
    <th class="n" data-k="size" title="Size now, GB">GB</th><th class="n" data-k="frag" title="Fragmentation %">Frag %</th><th class="n" data-k="dens" title="Page density %">Dens. %</th>
    <th class="c-need" data-k="cat">Needs</th><th class="n c-est" data-k="est" title="Expected time: estimate from work measured on this database">Est. time</th>
    <th class="n" data-k="pred" title="Size after a rebuild, GB (predicted from the measured page density)">After GB</th><th data-k="lastRb" title="Last rebuild by VMC">Last rebuild</th><th data-k="lastRo" title="Last reorganize by VMC">Last reorg</th>
    <th data-k="statsAt" title="When SQL Server last updated the index's statistic (a rebuild updates it, a reorganize does not), and the % sampled">Stats updated</th><th class="c-prog" data-k="qstatus">In progress</th>
  </tr></thead><tbody></tbody></table>
  <p class="muted ixlegend">CI = clustered, NCI = nonclustered &middot; Part. = partition &middot; FG = filegroup &middot; GB = size now &middot; Frag = fragmentation &middot; Dens. = page density &middot;
    After GB = predicted size after a rebuild &middot; dates are month-day time (hover for the full date) &middot; hover any heading for its full name</p>
  <div class="addrow" id="ixAddRow"><button class="primary" id="add" disabled>Add to queue</button>
    <span class="muted" id="sel">0 selected</span>
    <span class="muted">Tick the indexes, then add them: they move to the queue below.</span></div>
  <p class="muted" id="ixFoot">Adding to the queue writes one item per index with who, when and the ticket. The page does no maintenance itself: it starts the SQL Agent job
  <b>VMC - Run queue</b>, which plans each item (method and reason) and runs it: rebuilds inside the maintenance window, reorganize and statistics at once. "Rebuilt GB (pred.)" is predicted from the
  measured page density; "Expected time" is estimated from runs measured on this database; "Statistics last updated" is SQL Server's own date
  (a rebuild updates the index statistic, a reorganize does not).</p>
  </div>
  </div>

  <div id="stSection" style="display:none">
  <h2>Statistics <span class="muted" id="stinfo"></span></h2>
  <div class="recentbar"><label><input type="checkbox" id="sRecent"> also show statistics <b>updated <span id="sRecentDays">in the last 30 days</span></b>, to confirm the work</label>
    <span class="muted">shown in green below the ones that need an update. They need nothing now, but you can tick one to update it again; Select all leaves them out.</span></div>
  <div class="empty" id="stEmpty" style="display:none"></div>
  <div id="stBody">
  <div class="pickbar">
    <label>Table<select id="sSel"><option value="">All tables</option></select></label>
    <span class="muted">VMC has already checked when each statistic was last updated and how many rows changed. Pick a table to narrow the list.</span>
  </div>
  <div class="bar" style="display:none">
    <label>Show<select id="sNeed"><option value="all">all</option><option value="Update">needs update</option><option value="OK">OK</option></select></label>
    <label>Kind<select id="sKind"><option value="all">all</option><option value="index">index statistics</option><option value="column">column statistics</option></select></label>
  </div>
  <table id="st" style="margin-top:8px"><thead><tr>
    <th style="width:28px"><input type="checkbox" id="sall" title="Select all shown"></th>
    <th data-k="table">Table</th><th data-k="name">Statistic</th><th data-k="kind">Kind</th>
    <th class="n" data-k="rows">Rows</th><th data-k="updated">Last updated</th><th class="n" data-k="age">Age (days)</th>
    <th class="n" data-k="pct">% sampled</th><th class="n" data-k="mods">Rows changed since</th><th class="n" data-k="modPct">Changed %</th>
    <th class="c-need" data-k="need">Needs</th><th data-k="vmc">Last update by VMC</th><th class="c-prog" data-k="queued">In progress</th>
  </tr></thead><tbody></tbody></table>
  <div class="addrow"><button class="primary" id="addStats" disabled>Add statistics to queue</button>
    <span class="muted" id="ssel">0 selected</span>
    <span class="muted">Tick the statistics, then add them: they move to the queue below.</span></div>
  <p class="muted" id="stnote"></p>
  </div>
  </div>

  <div id="qSection" style="display:none">
  <h2>Queue<span id="qTitle"></span> <span class="muted">(in progress; live, see the counter at the top)</span>
    <label style="font-size:13px;font-weight:400;margin-left:12px"><input type="checkbox" id="qFinished"> also show finished in the look-back period</label></h2>
  <div class="muted" id="qEmpty" style="display:none;margin:6px 0 10px"></div>
  <table id="q"><thead><tr>
    <th>#</th><th>Object</th><th>Status</th><th class="q-ix">Method</th><th class="q-ix">From &rarr; to</th><th class="n q-ix">Copy GB (pred.)</th>
    <th>Progress</th><th>Requested</th><th>Ticket</th><th>Started</th><th>Ended</th><th class="n">Duration</th><th class="q-ix">Why / status</th>
  </tr></thead><tbody></tbody></table>
  </div>
</main>
<div class="tkm" id="tkModal"><div class="box">
  <h3 id="tkTitle">Add to queue</h3>
  <div class="prodbar" id="tkProd" style="display:none;margin:8px 0">&#9888; PRODUCTION Environment - a change ticket is required to queue work here.</div>
  <div id="tkWhat"></div>
  <div class="when" id="tkWhen"></div>
  <label>Change ticket <span class="muted" id="tkReq"></span>
    <span class="tkgroup"><span class="tkpre" id="tkPre">CHG-</span><input type="text" id="tkTicket" inputmode="numeric" placeholder="number, e.g. 1234" maxlength="40" autocomplete="off"></span></label>
  <div class="msg" id="tkMsg"></div>
  <p class="muted" style="font-size:12px;margin:8px 0 0">The ticket is written with every item (vmc.AuditLog) and shown in the queue while it waits and runs,
  and afterwards next to the last rebuild, reorganize or statistics update.</p>
  <div class="actions"><button id="tkCancel">Cancel</button><button class="primary" id="tkOk">Add to queue</button></div>
</div></div>
<div class="pop" id="pop"><div class="popbox">
  <h3>&#9432; No report available</h3>
  <p id="popText"></p>
  <div style="text-align:right"><button class="primary" id="popOk">OK</button></div>
</div></div>
<script>
const $ = s => document.querySelector(s);
const QP = new URLSearchParams(location.search), INST = QP.get('instance') || '';
const withInst = p => INST ? p + (p.includes('?') ? '&' : '?') + 'instance=' + encodeURIComponent(INST) : p;
let dbList = [];
const watched = () => { const d = dbList.find(x => x.DatabaseName === $('#db').value); return !!(d && d.IsWatched); };
let win = null;
const ts = d => d ? new Date(String(d).replace(' ', 'T')).getTime() : null;
// done by VMC after the latest capture: no longer counted as needing work (it is re-measured at the next capture)
const doneSince = d => !!(d && capAt && ts(d) > capAt);
const DAYN = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
async function loadWindow() {
  let w = null;
  if (watched()) { try { w = await api('/api/window?db=' + encodeURIComponent($('#db').value)); } catch (e) { w = null; } }
  win = w;
  runInfo();
}
function needsWindow(act) {
  if (!win) return true;
  return act === 'Rebuild' || (act === 'Reorganize' && !!win.ReorgNeedsWindow) || (act === 'Statistics' && !!win.StatsNeedWindow);
}
// what a queued item is waiting for, in words
function waitText(act) {
  if (!win || !win.WindowName) return 'waiting for the Run queue job';
  if (!needsWindow(act)) return 'next in line: starts as soon as the Run queue job is free (no window needed)';
  if (!win.IsEnabled) return 'waits: the maintenance window is disabled';
  if (win.MinutesLeft == null) return 'waits for the maintenance window: opens ' + esc(win.NextStart || 'later');
  return 'window open: next in line for the Run queue job';
}
function runInfo() {
  const el = $('#runInfo');
  if (!watched() || !win || !win.WindowName || !activity || activity === 'OK') { el.style.display = 'none'; return; }
  const a = $('#action').value, act = a === 'Statistics' ? 'Statistics' : a === 'Reorganize' ? 'Reorganize' : 'Rebuild';
  const what = act === 'Statistics' ? 'statistics update' : act === 'Reorganize' ? 'reorganize' : 'rebuild';
  const allowed = act === 'Statistics' ? win.AllowStatistics : act === 'Reorganize' ? win.AllowReorganize : win.AllowRebuild;
  const days = win.DaysMask === 127 ? 'every day' : DAYN.filter((d, i) => win.DaysMask & (1 << i)).join(', ');
  const span = `${days}, ${win.StartTime.slice(0,5)} to ${win.EndTime.slice(0,5)}`;
  const kick = win.StartJobOnRequest ? 'Adding to the queue starts the SQL Agent job <b>VMC - Run queue</b> at once'
                                     : `The SQL Agent job <b>VMC - Run queue</b> checks every ${win.RunEveryMinutes} minutes`;
  let html, closed = false;
  if (!needsWindow(act)) {
    html = `&#128339; <b>When it runs: now.</b> A ${what} does not wait for the maintenance window: it is online and light.
      ${kick}, so it starts within seconds${win.StartJobOnRequest ? '' : ' of the next check'}. If another item is running, it starts right after it.
      Rebuilds are different: they wait for this database's maintenance window (<b>${esc(span)}</b>).`;
  } else {
    let when;
    if (!win.IsEnabled) { when = `<b>the window is disabled</b>, so queued items wait until it is enabled.`; closed = true; }
    else if (!allowed) { when = `<b>this window does not allow a ${what}</b>, so the item would wait. Choose another action or change the window.`; closed = true; }
    else if (win.MinutesLeft != null) when = `the window is <b>open now</b> (${win.MinutesLeft} min left), so it starts within seconds (after any item already running).`;
    else { when = `the window is <b>closed now</b>: it opens <b>${esc(win.NextStart || 'later')}</b>; until then the item stays Queued.`; closed = true; }
    html = `&#128339; <b>When it runs.</b> A ${what} runs only inside this database's maintenance window (<b>${esc(span)}</b>).
      ${kick}. For this ${what}: ${when} A resumable rebuild still running when the window ends pauses and continues in the next window.`;
  }
  html += ` <span class="muted">To change this database's window: <b>Back to databases list</b> &rarr; <b>Manage maintenance windows</b> on the instance card.</span>`;
  el.className = 'runinfo' + (closed ? ' closed' : '');
  el.innerHTML = html;
  el.style.display = 'block';
}
$('#action').addEventListener('change', runInfo);
function watchNote() {
  const w = watched(), db = $('#db').value;
  $('#workArea').style.display = w ? 'block' : 'none';
  $('#capture').style.display = w && activity ? '' : 'none';
  $('#report').style.display = w ? '' : 'none';
  $('#nwBar').style.display = w ? 'none' : 'block';
  $('#nwBar').innerHTML = w ? '' : `<h2>&#9888; ${esc(db)} is NOT WATCHED</h2>
    VMC does not capture, plan or maintain this database, so there is nothing to select here.
    To watch it, go back to the instances page and press its <b>Not Watched</b> button: you choose the maintenance window it may run in.
    <br><a href="/"><button>&larr; Back to the instances page</button></a>`;
}
let rows = [], view = [], sortKey = 'size', sortDir = -1, selected = new Set(), th = null, rates = {}, catFilter = 'all';
const fmtDur = s => s == null ? '' : s < 60 ? `${Math.round(s)} s` : s < 3600 ? `${Math.floor(s/60)} min ${Math.round(s%60)} s` : `${Math.floor(s/3600)} h ${Math.round((s%3600)/60)} min`;
// a closing row under every table, so the reader knows the list ends there
function endOf(sel, n, one, many) {
  const t = document.querySelector(sel); if (!t) return;
  let f = t.querySelector('tfoot.endrow');
  if (!f) { f = document.createElement('tfoot'); f.className = 'endrow'; t.appendChild(f); }
  f.innerHTML = `<tr><td colspan="40">&mdash; End of list &middot; <b>${Number(n).toLocaleString()}</b> ${n === 1 ? one : many} &mdash;</td></tr>`;
}
// the change ticket of a VMC run, under its date
const tkTag = t => t ? `<br><span class="tk" title="change ticket">&#127915; ${esc(t)}</span>` : '';
function category(r) {
  if (!th || r.frag == null) return 'OK';
  if (r.frag >= th.RebuildFrag || (r.dens != null && r.dens < th.RebuildDens)) return 'Rebuild';
  if (r.frag >= th.ReorgFrag) return 'Reorganize';
  return 'OK';
}
function estimate(r) {
  if (r.cat === 'OK') return { sec:null, note:'' };
  const k = rates[r.cat];
  if (!k || !k.Sec) return { sec:null, note:'no measured runs yet' };
  return { sec: (r.size * 1024) / (k.MB / k.Sec), note:`estimate from ${k.Runs} ${r.cat.toLowerCase()} run(s) measured on this database (${fmt(k.MB/k.Sec,1)} MB/s)` };
}
const fmt = (v, d) => v == null ? '' : Number(v).toLocaleString(undefined, { minimumFractionDigits: d, maximumFractionDigits: d });
const esc = s => String(s ?? '').replace(/[&<>"]/g, c => ({ '&':'&amp;', '<':'&lt;', '>':'&gt;', '"':'&quot;' }[c]));
function showMsg(t, ok) { const m = $('#msg'); m.textContent = t; m.className = 'msg ' + (ok ? 'ok' : 'err'); }

async function api(path, body) {
  path = withInst(path);
  const r = await fetch(path, body ? { method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify(body) } : {});
  const j = await r.json();
  if (!r.ok) throw new Error(j.error || r.statusText);
  return j;
}

async function loadDbs() {
  const dbs = await api('/api/databases');
  dbList = dbs;
  $('#db').innerHTML = dbs.map(d => `<option value="${esc(d.DatabaseName)}">${esc(d.DatabaseName)}${d.IsWatched ? '' : ' (not watched)'}</option>`).join('');
  if (QP.get('db') && dbs.some(d => d.DatabaseName === QP.get('db'))) $('#db').value = QP.get('db');
  $('#dbHereName').innerHTML = '<span class="lbl">Database:</span> ' + esc($('#db').value);
  // Back to databases list: this instance's page, scrolled to its databases table, with this database marked
  $('#dbListLink').href = '/?' + (INST ? 'instance=' + encodeURIComponent(INST) + '&' : '') + 'from=' + encodeURIComponent($('#db').value) + '#databases';
  $('#report').href = withInst('/report?db=' + encodeURIComponent($('#db').value));
  $('#instname').textContent = '\u00B7 ' + (INST || '');
  loadWindow();
  try {
    const info = await api('/api/instance');
    $('#instname').textContent = '\u00B7 ' + info.name;
    $('#envBadge').innerHTML = `<span class="env env-${info.env || 'none'}">${info.env ? (info.env === 'Prod' ? '&#9888; ' : '') + info.env : 'environment not set'}</span>`;
    $('#prodBar').style.display = info.env === 'Prod' ? 'block' : 'none';
    isProd = info.env === 'Prod';
    renderActivities();
    document.title = `${info.env ? '[' + info.env + '] ' : ''}VMC - ${info.name}`;
  } catch (e) { }
  watchNote();
}

async function loadIndexes() {
  const db = $('#db').value; if (!db) return;
  const data = await api('/api/indexes?db=' + encodeURIComponent(db));
  rows = data.rows; th = data.thresholds; rates = {}; for (const k of data.rates) rates[k.Category] = k;
  const c = data.capture;
  hasCapture = !!c; capAt = c ? ts(c.EndedAt) : null; capId = c ? c.CaptureRunId : null;
  $('#capinfo2').innerHTML = c ? `measured by capture ${c.CaptureRunId}, ${esc(c.EndedAt)}` + (c.Stale ? ' <span class="muted">&middot; work finished after this capture is counted as done; Refresh capture re-measures it</span>' : '') : '';
  $('#capinfo').innerHTML = !c ? '(no capture yet: press Refresh capture)'
    : `from capture ${c.CaptureRunId}, ${esc(c.EndedAt)}` + (c.Stale ? ' <span class="muted">&middot; work finished after this capture is counted as done; Refresh capture re-measures it</span>' : '');
  render();
}

function build() {
  const byIndex = $('#fGroup').value === 'index';
  if (!byIndex) return rows.map(r => ({ key:`${r.SchemaName}|${r.TableName}|${r.IndexName}|${r.PartitionNumber}`,
      schema:r.SchemaName, tableName:r.TableName, table:`${r.SchemaName}.${r.TableName}`, index:r.IndexName, type:r.IndexType,
      part: r.PartitionCount > 1 ? r.PartitionNumber : null, parts:r.PartitionCount, fg:r.Filegroup, rows:r.RowCount, pages:r.PageCount,
      size:r.SizeMB/1024, frag:r.AvgFragmentationPct, dens:r.AvgPageDensityPct, pred:r.PredictedRebuiltMB/1024, queued:r.IsQueued,
      lastAction:r.LastAction, lastAt:r.LastAt, statsAt:r.StatsUpdated, statsPct:r.StatsSamplePct,
      lastRb:r.LastRebuildAt, lastRo:r.LastReorgAt, rbTk:r.LastRebuildTicket, roTk:r.LastReorgTicket, qstatus:r.QueueStatus, qact:r.QueueAct,
      afterAt:r.AfterAt, afterFrag:r.AfterFrag, afterDens:r.AfterDens, afterGB:r.AfterSizeMB != null ? r.AfterSizeMB / 1024 : null }));
  const m = new Map();
  for (const r of rows) {
    const k = `${r.SchemaName}|${r.TableName}|${r.IndexName}|`;
    let g = m.get(k);
    if (!g) { g = { key:k, schema:r.SchemaName, tableName:r.TableName, table:`${r.SchemaName}.${r.TableName}`, index:r.IndexName, type:r.IndexType,
                    part:null, parts:r.PartitionCount, fgs:new Set(), rows:0, pages:0, size:0, fragW:0, densW:0, pw:0, pred:0, queued:0,
                    lastAction:null, lastAt:null, statsAt:r.StatsUpdated, statsPct:r.StatsSamplePct,
                    lastRb:null, lastRo:null, rbTk:null, roTk:null, qstatus:null, qact:null,
                    afterAt:r.AfterAt, afterFrag:r.AfterFrag, afterDens:r.AfterDens, afterGB:r.AfterSizeMB != null ? r.AfterSizeMB / 1024 : null }; m.set(k, g); }
    if (r.LastRebuildAt && (!g.lastRb || r.LastRebuildAt > g.lastRb)) { g.lastRb = r.LastRebuildAt; g.rbTk = r.LastRebuildTicket; }
    if (r.LastReorgAt && (!g.lastRo || r.LastReorgAt > g.lastRo)) { g.lastRo = r.LastReorgAt; g.roTk = r.LastReorgTicket; }
    if (r.QueueStatus && !g.qstatus) { g.qstatus = r.QueueStatus; g.qact = r.QueueAct; }
    if (r.LastAt && (!g.lastAt || r.LastAt > g.lastAt)) { g.lastAt = r.LastAt; g.lastAction = r.LastAction; }
    g.fgs.add(r.Filegroup); g.rows += r.RowCount || 0; g.pages += r.PageCount || 0; g.size += (r.SizeMB || 0) / 1024;
    g.pred += (r.PredictedRebuiltMB || 0) / 1024; g.queued = Math.max(g.queued, r.IsQueued || 0);
    if (r.PageCount) { g.pw += r.PageCount; g.fragW += r.PageCount * (r.AvgFragmentationPct || 0);
                       if (r.AvgPageDensityPct != null) g.densW += r.PageCount * r.AvgPageDensityPct; }
  }
  return [...m.values()].map(g => ({ ...g, fg:[...g.fgs].join(', '), frag: g.pw ? g.fragW / g.pw : null, dens: g.pw ? g.densW / g.pw : null }));
}

/* ---------------------------------------------------------------- activities */
let capAt = null, capId = null, qsig = null;
let activity = null, lastAll = [], hasCapture = false, doneCount = 0, isProd = false, periodSet = false, qrows = [];
// Look back: a number of days, or a custom From - To range (date and time)
let custom = null;                                   // { from: ms, to: ms } once Apply is pressed
function getRange() {
  if ($('#period').value === 'custom' && custom) return { from: custom.from, to: custom.to, custom: true };
  const d = +$('#period').value || 30;
  return { from: Date.now() - d * 86400000, to: Date.now(), custom: false, days: d };
}
const periodDays = () => Math.max(1, Math.ceil((Date.now() - getRange().from) / 86400000));
const shortDt = ms => { const d = new Date(ms), p = n => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`; };
// "in the last 30 days" or "between 2026-12-10 22:00 and 2026-12-11 06:00"
function rangeText() { const r = getRange(); return r.custom ? `between ${shortDt(r.from)} and ${shortDt(r.to)}` : `in the last ${r.days} days`; }
function rangeTitle() { const r = getRange(); return r.custom ? `${shortDt(r.from)} to ${shortDt(r.to)}` : `the last ${r.days} days`; }
const inRange = d => { if (!d) return false; const t = ts(d), r = getRange(); return t >= r.from && t <= r.to; };
const olderThan = (d, days) => !d || (Date.now() - new Date(String(d).replace(' ', 'T')).getTime()) > days * 86400000;
// not updated since the start of the look-back range
const notSinceStart = d => !d || ts(d) < getRange().from;
function renderActivities() {
  const db = esc($('#db').value);
  const notes = [];
  if (!hasCapture) notes.push(`<b>${db}</b> has not been captured yet, so its indexes and statistics have not been measured.
    Choose the activity you want below; you will then be asked to measure it.`);
  $('#capNotice').style.display = notes.length ? 'block' : 'none';
  $('#capNotice').innerHTML = notes.map(n => '&#9888; ' + n).join('<br>');
  if (!hasCapture) {
    const c = (k, title, tag) => `<button class="act act-${k} ${activity === k ? 'on' : ''}" data-act="${k}">
      <div class="t">${title} <span class="tag c-${tag}">${tag}</span></div><div class="big none">&mdash;</div><div class="l">not measured yet</div></button>`;
    $('#summary').innerHTML = c('Rebuild', 'Rebuild', 'Rebuild') + c('Reorganize', 'Reorganize', 'Reorganize')
                            + c('Statistics', 'Update statistics', 'Update') + c('OK', 'OK', 'OK');
      $('#pickHint').style.display = activity ? 'none' : 'block';
    syncChrome(); return;
  }
  const a = lastAll, pick = c => a.filter(r => r.cat === c);
  // a card counts what still needs the work: measured as needing it, minus what VMC finished since that measurement
  const rb = pick('Rebuild').filter(r => !r.done), ro = pick('Reorganize').filter(r => !r.done), ok = pick('OK');
  const dRb = a.filter(r => r.doneRb).length, dRo = a.filter(r => r.doneRo && !r.doneRb).length;
  const dSt = srows.filter(r => statNeed(r) === 'Done').length;
  const dn = k => k ? `<span class="okdone">&#10003; ${k} done since measured</span>` : '0 done since measured';
  const prog = c => a.filter(r => r.qstatus && (r.qact || r.cat) === c).length;
  const gb = x => x.reduce((s, r) => s + (r.size || 0), 0), pred = x => x.reduce((s, r) => s + (r.pred || 0), 0);
  const sec = x => x.reduce((s, r) => s + (r.est || 0), 0), unk = x => x.some(r => r.est == null);
  const t = x => sec(x) ? '&asymp; ' + fmtDur(sec(x)) + (unk(x) ? ' + unmeasured' : '') : 'no time estimate yet (no measured runs)';
  const ns = srows.filter(r => statNeed(r) === 'Update');
  const n = (k, w) => `${fmt(k,0)} ${w}${k === 1 ? '' : (w === 'index' ? 'es' : 's')}`;
  const card = (c, title, big, lines) => `<button class="act act-${c} ${activity === c ? 'on' : ''}" data-act="${c}">
      <div class="t">${title} <span class="tag c-${c === 'Statistics' ? 'Update' : c}">${c === 'Statistics' ? 'Update' : c}</span></div>
      <div class="big">${big}</div>${lines.map(l => `<div class="l">${l}</div>`).join('')}</button>`;
  $('#summary').innerHTML =
    card('Rebuild', 'Rebuild', n(rb.length, 'index'), [`${fmt(gb(rb),2)} GB now &rarr; &asymp; ${fmt(pred(rb),2)} GB after (pred.)`,
         `&asymp; ${fmt(Math.max(0, gb(rb) - pred(rb)),2)} GB freed inside the files`, t(rb), `${prog('Rebuild')} in progress`, dn(dRb)]) +
    card('Reorganize', 'Reorganize', n(ro.length, 'index'), [`${fmt(gb(ro),2)} GB to compact in place`, t(ro), `${prog('Reorganize')} in progress`, dn(dRo)]) +
    card('Statistics', 'Update statistics', n(ns.length, 'statistic'), [`of ${fmt(srows.length,0)}: not updated ${getRange().custom ? 'since ' + shortDt(getRange().from) : rangeText()}, or enough rows changed`,
         `${fmt(ns.filter(r => r.LastUpdated == null).length,0)} never built`,
         `${srows.filter(r => r.QueueStatus && statNeed(r) === 'Update').length} in progress`, dn(dSt)]) +
    card('OK', 'OK', n(ok.length, 'index'), [`${fmt(gb(ok),2)} GB in total`, 'below the rebuild and reorganize thresholds']);
  $('#pickHint').style.display = activity ? 'none' : 'block';
  syncChrome();
}
// what shows depends on the activity: nothing below the cards (no lists, no queue, no Refresh capture) until one is chosen
function syncChrome() {
  const on = !!activity, w = watched();
  $('#capture').style.display = w && on ? '' : 'none';
  $('#qSection').style.display = on && activity !== 'OK' ? 'block' : 'none';
  const need = on && !hasCapture;
  $('#measureBox').style.display = need ? 'block' : 'none';
  $('#measureBox').innerHTML = need ? `<b>Measure ${esc($('#db').value)} first.</b> To list what needs a
    ${activity === 'Statistics' ? 'statistics update' : activity === 'OK' ? 'check' : activity.toLowerCase()}, VMC has to capture the database:
    fragmentation, page density and statistics. It only reads, and takes a minute or more on a large database.
    <br><button id="measureNow">Refresh capture now</button>` : '';
  if (need) { $('#ixSection').style.display = 'none'; $('#stSection').style.display = 'none'; }
}
$('#report').addEventListener('click', e => {
  e.preventDefault(); e.stopPropagation();
  vmcOpenReport($('#db').value, INST);    // asks for the period, opens the report only when it has data
});
$('#popOk').addEventListener('click', () => { $('#pop').style.display = 'none'; });
$('#pop').addEventListener('click', e => { if (e.target.id === 'pop') $('#pop').style.display = 'none'; });
$('#measureBox').addEventListener('click', e => { if (e.target.id === 'measureNow') $('#capture').click(); });
// an activity with nothing to list shows only a short "nothing to show" note: no table, no filters, no queue
function applyEmpty() {
  if (!activity || !hasCapture) return;
  const isStats = activity === 'Statistics', days = rangeTitle();
  const ixConf = !isStats && $('#iRecent').checked ? view.filter(r => r.recent).length : 0;
  const n = isStats ? sview.filter(r => !r.recent || r.need === 'Update').length : view.length - ixConf, empty = n === 0;
  const confirmRows = isStats ? sview.length - n : ixConf;
  const cap = esc(($('#capinfo2').textContent || '').replace(/^measured by /, ''));
  const msg = {
    Rebuild: `&#10003; <b>Nothing to show for ${days}.</b> No index needs a rebuild in the latest measurement${cap ? ' (' + cap + ')' : ''}, and no rebuild is in progress.`,
    Reorganize: `&#10003; <b>Nothing to show for ${days}.</b> No index is in the reorganize band in the latest measurement${cap ? ' (' + cap + ')' : ''}, and no reorganize is in progress.`,
    Statistics: `&#10003; <b>Nothing to show for ${days}.</b> Every statistic was updated since ${shortDt(getRange().from)}, none has enough rows changed since, and no statistics update is in progress.`,
    OK: `<b>No index is in the OK band</b> in the latest measurement${cap ? ' (' + cap + ')' : ''}: every index needs a rebuild or a reorganize, or is in progress.`
  }[activity];
  const anyOpen0 = qrows.some(r => OPEN.includes(r.Status) && qAct(r) === activity);
  const what = isStats ? 'statistic that needs an update' : 'index that needs a ' + activity.toLowerCase();
  const finalMsg = empty && anyOpen0 && activity !== 'OK'
    ? `&#10003; <b>Every ${what} is already in the queue.</b> Follow it in the queue below; when it finishes and is measured again, anything still needing work comes back to this list.`
    : msg;
  if (isStats) { $('#stEmpty').style.display = empty ? 'block' : 'none'; $('#stEmpty').innerHTML = empty ? finalMsg : ''; $('#stBody').style.display = empty && !confirmRows ? 'none' : 'block'; }
  else { $('#ixEmpty').style.display = empty ? 'block' : 'none'; $('#ixEmpty').innerHTML = empty ? finalMsg : ''; $('#ixBody').style.display = empty && !confirmRows ? 'none' : 'block'; }
  const anyOpen = qrows.some(r => OPEN.includes(r.Status) && qAct(r) === activity);
  $('#qSection').style.display = activity !== 'OK' && anyOpen ? 'block' : 'none';
  if (empty || activity === 'OK') $('#runInfo').style.display = 'none';
}
function chooseActivity(a) {
  activity = a; selected.clear(); ssel.clear();
  const isStats = a === 'Statistics';
  $('#ixSection').style.display = isStats ? 'none' : 'block';
  $('#stSection').style.display = isStats ? 'block' : 'none';
  if (isStats) { $('#sNeed').value = 'Update'; $('#action').value = 'Statistics'; renderStats(); }
  else { $('#fCat').value = a; $('#action').value = a === 'OK' ? 'Auto' : a; render(); }
  renderActivities(); runInfo(); renderQueue(); applyEmpty();
  if (hasCapture) (isStats ? $('#stSection') : $('#ixSection')).scrollIntoView({ behavior: 'smooth', block: 'start' });
}

function render() {
  const tPick = $('#tSel').value;
  const t = '', minP = +$('#fPages').value || 0, minS = +$('#fSize').value || 0,
        minF = +$('#fFrag').value || 0, maxD = $('#fDens').value === '' ? 100 : +$('#fDens').value, fp = $('#fPart').value;
  const all = build().map(r => { r.cat = category(r); r.doneRb = doneSince(r.lastRb); r.doneRo = doneSince(r.lastRo); r.done = r.doneRb || r.doneRo;
      const e = estimate(r); r.est = e.sec; r.estNote = e.note; return r; })
    .filter(r => (!t || r.table.toLowerCase().includes(t)) && (r.pages || 0) >= minP && (r.size || 0) >= minS
              && (r.frag || 0) >= minF && (r.dens == null || r.dens <= maxD)
              && (fp === 'all' || (fp === 'yes') === (r.parts > 1)));
  const cf = $('#fCat').value;
  // an activity lists the indexes that need it, plus those already in progress for it
  const inAct0 = r => cf === 'all' || (cf === 'OK' ? r.cat === 'OK' && !r.qstatus : r.cat === cf && !r.qstatus && !r.queued && !r.done);
  // Rebuild / Reorganize: optionally add the indexes VMC already did in the look-back period (to confirm the work)
  const recentAct = activity === 'Rebuild' || activity === 'Reorganize';
  const showRecent = recentAct && $('#iRecent').checked;
  for (const r of all) {
    const at = activity === 'Rebuild' ? r.lastRb : r.lastRo;
    r.recent = recentAct && !inAct0(r) && !r.qstatus && !r.queued && inRange(at);
    r.recentAt = r.recent ? at : null;
    r.redone = r.recent && (activity === 'Rebuild' ? r.doneRb : r.doneRo);   // done after the capture: its numbers are from before the work
  }
  const inAct = r => inAct0(r) || (showRecent && r.recent);
  $('#iRecentBar').style.display = recentAct ? 'flex' : 'none';
  $('#iRecentWhat').textContent = activity === 'Rebuild' ? 'rebuilt' : 'reorganized';
  $('#iRecentDays').textContent = rangeText();
  const tabs = [...new Set(all.filter(inAct).map(r => r.table))].sort();
  $('#tSel').innerHTML = `<option value="">All tables (${tabs.length})</option>` + tabs.map(x => `<option ${x === tPick ? 'selected' : ''}>${esc(x)}</option>`).join('');
  view = all.filter(r => inAct(r) && (!tPick || r.table === tPick));
  lastAll = all;
  renderActivities();
  const conf = r => showRecent && r.recent;
  view.sort((a, b) => { const x = a[sortKey], y = b[sortKey];
    return (conf(a) - conf(b)) || (x == null) - (y == null) || (x > y ? 1 : x < y ? -1 : 0) * sortDir; });
  for (const k of [...selected]) if (!view.some(r => r.key === k)) selected.delete(k);
  const later = `<span class="muted" title="${activity === 'Rebuild' ? 'Rebuilt' : 'Reorganized'} after capture ${capId}, so the old value no longer applies. Refresh capture measures it again.">not re-measured</span>`;
  // VMC measures every index right after its own run (vmc.ItemOutcome): show that value, marked "after run"
  const afterCell = (r, k) => {
    const v = k === 'frag' ? r.afterFrag : r.afterDens;
    if (v == null || !r.afterAt || ts(r.afterAt) < capAt) return later;
    return `<span title="measured by VMC right after its run at ${esc(r.afterAt)}; before it was ${fmt(k === 'frag' ? r.frag : r.dens,1)}">${fmt(v,1)}</span>`;
  };
  const vmcTag = '<span class="upd vmc">&#10003; by VMC</span>';
  // short date: month-day and time; the full value is in the tooltip
  const sd = d => `<span class="sd" title="${esc(d)}">${esc(String(d).slice(5, 16))}</span>`;
  $('#ix tbody').innerHTML = view.map(r => `<tr class="${r.queued ? 'queued' : conf(r) ? 'recent' : ''}">
    <td><input type="checkbox" data-key="${esc(r.key)}" ${selected.has(r.key) ? 'checked' : ''} ${r.queued ? 'disabled title="already in the queue"' : conf(r) ? `title="done recently: tick it only if you want to ${activity.toLowerCase()} it again"` : ''}></td>
    <td>${esc(r.table)}</td><td>${esc(r.index)}</td><td title="${esc(r.type)}">${/^CLUSTERED/i.test(r.type || '') ? 'CI' : /^NONCLUSTERED/i.test(r.type || '') ? 'NCI' : esc(r.type)}</td>
    <td ${r.parts > 1 ? '' : 'title="not partitioned: one partition"'}>${r.part != null ? r.part : (r.parts > 1 ? `all ${r.parts}` : '1')}</td><td>${esc(r.fg)}</td>
    <td class="n">${fmt(r.rows,0)}</td><td class="n">${fmt(r.pages,0)}</td><td class="n">${conf(r) && r.redone && r.afterGB != null && r.afterAt && ts(r.afterAt) >= capAt ? `<span title="measured by VMC right after its run; before it was ${fmt(r.size,2)} GB">${fmt(r.afterGB,2)}</span>` : fmt(r.size,2)}</td>
    <td class="n ${!r.redone && r.frag >= 30 ? 'hot' : !r.redone && r.frag >= 10 ? 'warm' : ''}">${conf(r) && r.redone ? afterCell(r, 'frag') : fmt(r.frag,1)}</td>
    <td class="n ${!r.redone && r.dens != null && r.dens < 70 ? 'hot' : ''}">${conf(r) && r.redone ? afterCell(r, 'dens') : r.dens == null ? '<span class="muted">not measured (LIMITED)</span>' : fmt(r.dens,1)}</td>
    <td class="c-need"><span class="tag c-${r.cat}">${r.cat}</span></td>
    <td class="n c-est" title="${esc(r.estNote || 'no measured runs yet')}">${r.est != null ? '&asymp; ' + fmtDur(r.est) : '<span class="muted">no runs yet</span>'}</td>
    <td class="n">${fmt(r.pred,2)}</td>
    <td>${r.lastRb ? sd(r.lastRb) + tkTag(r.rbTk) + (conf(r) && activity === 'Rebuild' ? '<br>' + vmcTag : '') : '<span class="muted" title="never by VMC">never</span>'}</td>
    <td>${r.lastRo ? sd(r.lastRo) + tkTag(r.roTk) + (conf(r) && activity === 'Reorganize' ? '<br>' + vmcTag : '') : '<span class="muted" title="never by VMC">never</span>'}</td>
    <td>${r.statsAt ? sd(r.statsAt) + (r.statsPct != null ? '<br><span class="muted">' + fmt(r.statsPct,1) + '% sampled</span>' : '') : '<span class="muted">never built</span>' + (activity === 'OK' ? '<br><span class="muted">see Update statistics</span>' : '')}</td>
    <td class="prog c-prog">${progCell(r.tableName, r.index, r.qstatus || (r.queued ? 'Queued' : null))}</td></tr>`).join('');
  endOf('#ix', view.length, 'index', 'indexes');
  $('#ix').classList.toggle('okmode', activity === 'OK');
  // OK: nothing to queue, so no tick boxes and no Add to queue; say plainly what OK means
  const isOk = activity === 'OK';
  $('#ixAddRow').style.display = isOk ? 'none' : ''; $('#ixFoot').style.display = isOk ? 'none' : '';
  $('#okCrit').style.display = isOk && th ? 'block' : 'none';
  if (isOk && th) $('#okCrit').innerHTML = `Listed as <b>OK</b>: index partitions of at least <b>${fmt(th.MinPages ?? 0,0)} pages</b> whose
    <b>fragmentation is below ${fmt(th.ReorgFrag,0)}%</b> (a reorganize starts at ${fmt(th.ReorgFrag,0)}%, a rebuild at ${fmt(th.RebuildFrag,0)}%)
    and whose <b>page density is at least ${fmt(th.RebuildDens,0)}%</b> (below that, a rebuild is needed to give back space), in the latest capture.
    An index is never maintained just because it is old or was never rebuilt: with almost no fragmentation and full pages, a rebuild or a
    reorganize would only burn log and time. <b>Statistics are judged separately</b>: an OK index whose statistic is never built or out of date
    is listed under <b>Update statistics</b>. Nothing here needs to be queued. Smaller indexes are not captured (vmc.Config Capture.MinPageCount).`;
  $('#ix').classList.toggle('actmode', activity === 'Rebuild' || activity === 'Reorganize');
  const nConf = view.filter(conf).length;
  $('#ixCount').textContent = activity && activity !== 'OK'
    ? `${view.length - nConf} need a ${activity.toLowerCase()}` + (nConf ? ` \u00B7 ${nConf} ${activity === 'Rebuild' ? 'rebuilt' : 'reorganized'} ${rangeText()}` : '') + (all.some(r => r.qstatus && (r.qact || r.cat) === activity) ? ' \u00B7 queued and running items are in the queue below' : '') : `${view.length} shown`;
  updateSel(); applyEmpty();
}
function updateSel() { $('#sel').textContent = `${selected.size} selected`; $('#add').disabled = selected.size === 0 || !watched(); }

$('#tSel').addEventListener('change', () => { selected.clear(); render(); });
$('#sSel').addEventListener('change', () => { ssel.clear(); renderStats(); });
$('#ix tbody').addEventListener('change', e => { const k = e.target.dataset.key; if (!k) return; e.target.checked ? selected.add(k) : selected.delete(k); updateSel(); });
$('#all').addEventListener('change', e => { for (const r of view) if (!r.queued && !(r.recent && $('#iRecent').checked)) e.target.checked ? selected.add(r.key) : selected.delete(r.key); render(); });
document.querySelectorAll('#ix th[data-k]').forEach(h => h.addEventListener('click', () => {
  const k = h.dataset.k; sortDir = sortKey === k ? -sortDir : (['table','index','type','fg','cat'].includes(k) ? 1 : -1); sortKey = k; render(); }));
$('#summary').addEventListener('click', e => { const b = e.target.closest('button.act'); if (b) chooseActivity(b.dataset.act); });
['#fTable','#fPages','#fSize','#fFrag','#fDens','#fPart','#fGroup','#fCat','#iRecent'].forEach(s => $(s).addEventListener('input', () => { selected.clear(); render(); }));
$('#db').addEventListener('change', () => { selected.clear(); ssel.clear(); activity = null;
  $('#ixSection').style.display = 'none'; $('#stSection').style.display = 'none'; $('#msg').className = 'msg'; watchNote(); loadWindow(); $('#report').href = withInst('/report?db=' + encodeURIComponent($('#db').value)); loadIndexes(); loadStats(); loadQueue(); });

// asks for the change ticket (required on production) before anything is queued; resolves to the ticket, '' or null (cancelled)
function askTicket(names, act) {
  return new Promise(resolve => {
    const what = act === 'Statistics' ? 'statistics update' : act.toLowerCase();
    $('#tkTitle').textContent = `Add ${names.length} ${names.length === 1 ? 'item' : 'items'} to the queue: ${what}`;
    $('#tkProd').style.display = isProd ? 'block' : 'none';
    $('#tkWhat').innerHTML = `<ul>${names.slice(0, 12).map(n => `<li>${esc(n)}</li>`).join('')}${names.length > 12 ? `<li class="muted">and ${names.length - 12} more</li>` : ''}</ul>`;
    $('#tkWhen').innerHTML = '&#128339; ' + (needsWindow(act === 'Auto' ? 'Rebuild' : act)
        ? `Waits for this database's maintenance window${win && win.MinutesLeft != null ? ': it is open now, so it starts within seconds' : win && win.NextStart ? ': it opens ' + esc(win.NextStart) : ''}.`
        : 'Starts at once: it does not wait for the maintenance window.');
    $('#tkReq').textContent = isProd ? '(required for production)' : '(optional outside production)';
    const pre = (win && win.TicketPrefix != null) ? String(win.TicketPrefix) : 'CHG-';
    $('#tkPre').textContent = pre; $('#tkPre').style.display = pre ? 'flex' : 'none';
    $('#tkTicket').placeholder = pre ? 'number, e.g. 1234' : 'e.g. CHG-1234';
    $('#tkTicket').value = ''; $('#tkMsg').className = 'msg';
    $('#tkModal').style.display = 'flex'; setTimeout(() => $('#tkTicket').focus(), 50);
    const done = v => { $('#tkModal').style.display = 'none'; $('#tkOk').onclick = $('#tkCancel').onclick = $('#tkTicket').onkeydown = $('#tkTicket').oninput = null; resolve(v); };
    $('#tkCancel').onclick = () => done(null);
    $('#tkOk').onclick = () => {
      // people type only the number; the prefix (vmc.Config Page.TicketPrefix) makes every ticket the same form
      let t = $('#tkTicket').value.trim();
      if (pre && t.toUpperCase().startsWith(pre.toUpperCase())) t = t.slice(pre.length).trim();
      if (pre && t && !/^\d+$/.test(t)) { $('#tkMsg').textContent = `Enter only the number: ${pre} is added for you.`; $('#tkMsg').className = 'msg err'; return; }
      if (isProd && !t) { $('#tkMsg').textContent = 'This is a production instance: enter the change ticket number.'; $('#tkMsg').className = 'msg err'; return; }
      done(t ? pre + t : '');
    };
    $('#tkTicket').onkeydown = e => { if (e.key === 'Enter') $('#tkOk').click(); if (e.key === 'Escape') done(null); };
    $('#tkTicket').oninput = () => { if (pre) $('#tkTicket').value = $('#tkTicket').value.replace(/[^0-9]/g, ''); };
  });
}
$('#add').addEventListener('click', async () => {
  const items = view.filter(r => selected.has(r.key)).map(r => ({ schema:r.schema, table:r.tableName, index:r.index, partition:r.part }));
  const ticket = await askTicket(view.filter(r => selected.has(r.key)).map(r => `${r.table}.${r.index}`), $('#action').value);
  if (ticket === null) return;
  $('#add').disabled = true;
  try {
    const res = await api('/api/request', { db: $('#db').value, ticket: ticket || null, action: $('#action').value, items });
    selected.clear();
    showMsg(res.results.map(x => `${x.object}: ${x.result}`).join('\n') + (res.job ? '\n' + res.job : ''), true);
    await loadIndexes(); await loadStats(); await loadQueue();
  } catch (e) { showMsg(e.message, false); updateSel(); }
});

/* ---------------------------------------------------------------- statistics */
let srows = [], sview = [], sth = null, ssel = new Set(), sKey = 'need', sDir = 1;
function statNeed(r) {
  if (!sth) return 'OK';
  if (doneSince(r.LastVmcUpdate)) return 'Done';                    // VMC updated it after the latest capture
  if (notSinceStart(r.LastUpdated)) return 'Update';     // not updated since the start of the look-back range (or never)
  const never = r.LastUpdated == null && (r.TableRows || 0) >= sth.MinMods;
  const changed = (r.ModificationCounter || 0) >= sth.MinMods
                  && ((r.ModificationPct || 0) >= sth.ModPct || r.Rows === 0 || (r.AgeDays != null && r.AgeDays >= sth.MaxAgeDays));
  return never || changed ? 'Update' : 'OK';
}
async function loadStats() {
  const db = $('#db').value; if (!db) return;
  const d = await api('/api/stats?db=' + encodeURIComponent(db));
  srows = d.rows; sth = d.thresholds;
  if (!periodSet && sth && [7,14,30,60,90].includes(sth.RangeDays)) { $('#period').value = String(sth.RangeDays); periodSet = true; }

  renderStats();
}
function renderStats() {
  $('#stinfo').innerHTML = sth ? `<div class="stcrit">Listed for <b>Update statistics</b>: statistics <b>not updated ${getRange().custom ? 'since ' + shortDt(getRange().from) : rangeText()}</b> (or never built),
    or with at least <b>${fmt(sth.MinMods,0)} rows</b> and <b>${fmt(sth.ModPct,1)}%</b> of rows changed since their last update, or older than ${sth.MaxAgeDays} days with changes.
    Statistics already in the queue are listed too. Sample used: ${sth.Sample ? sth.Sample + '%' : 'engine default'}. Change the period with <b>Look back</b> above.</div>` : '';
  const sPick = $('#sSel').value, t = '', need = $('#sNeed').value, kind = $('#sKind').value;
  const showRecent = $('#sRecent').checked, rg = getRange(), since = rg.from;
  $('#sRecentDays').textContent = rangeText();
  sview = srows.map(r => ({ key:`${r.SchemaName}|${r.TableName}|${r.StatsName}`, schema:r.SchemaName, tableName:r.TableName,
      table:`${r.SchemaName}.${r.TableName}`, name:r.StatsName,
      kind: r.IsIndexStatistic ? 'index' : (r.IsAutoCreated ? 'column (auto)' : 'column (user)'),
      rows:(r.Rows ?? r.TableRows), updated:r.LastUpdated, age:r.AgeDays, pct:r.SamplePct, mods:r.ModificationCounter, modPct:r.ModificationPct,
      queued:r.IsQueued, need:statNeed(r), vmc:r.LastVmcUpdate, vmcTk:r.LastVmcTicket, qstatus:r.QueueStatus }))
    .map(r => { r.recent = !r.qstatus && !r.queued && ((r.need === 'Done' && inRange(r.vmc)) || (r.need === 'OK' && inRange(r.updated))); return r; })
    .filter(r => (!t || r.table.toLowerCase().includes(t))
              && (need === 'all' || (r.need === need && !(activity === 'Statistics' && need === 'Update' && (r.qstatus || r.queued)))
                  || (showRecent && activity === 'Statistics' && r.recent))
              && (kind === 'all' || (kind === 'index') === (r.kind === 'index')));
  const stabs = [...new Set(sview.map(r => r.table))].sort();
  $('#sSel').innerHTML = `<option value="">All tables (${stabs.length})</option>` + stabs.map(x => `<option ${x === sPick ? 'selected' : ''}>${esc(x)}</option>`).join('');
  if (sPick) sview = sview.filter(r => r.table === sPick);
  // the ones to confirm always come after the ones that need work
  const isConf = r => activity === 'Statistics' && r.recent && r.need !== 'Update';
  sview.sort((a, b) => { const x = a[sKey], y = b[sKey];
    return (isConf(a) - isConf(b)) || (x == null) - (y == null) || (x > y ? 1 : x < y ? -1 : 0) * sDir; });
  for (const k of [...ssel]) if (!sview.some(r => r.key === k)) ssel.delete(k);
  const later = `<span class="muted" title="Updated after capture ${capId}, so the old value no longer applies. Refresh capture measures it again.">not re-measured</span>`;
  $('#st tbody').innerHTML = sview.map(r => { const conf = isConf(r), vd = r.need === 'Done';
    // a statistic VMC updated after the capture: the capture's numbers are from before the update, so show VMC's date
    const upd = vd ? esc(r.vmc) + '<span class="upd vmc">&#10003; by VMC</span>'
              : r.updated ? esc(r.updated) + (!conf ? '' : inRange(r.vmc) ? '<span class="upd vmc">&#10003; by VMC</span>'
                                                                  : '<span class="upd" title="updated by SQL Server auto-update or another job, not by VMC">&#10003; updated</span>')
              : '<span class="muted">never built</span>';
    const age = vd ? Math.max(0, Math.floor((Date.now() - ts(r.vmc)) / 86400000)) : r.age;
    return `<tr class="${r.queued ? 'queued' : conf ? 'recent' : ''}">
    <td><input type="checkbox" data-skey="${esc(r.key)}" ${ssel.has(r.key) ? 'checked' : ''} ${r.queued ? 'disabled title="already in the queue"' : conf ? 'title="updated recently: tick it only if you want to update it again"' : ''}></td>
    <td>${esc(r.table)}</td><td>${esc(r.name)}</td><td>${esc(r.kind)}</td>
    <td class="n">${fmt(r.rows ?? 0,0)}</td><td>${upd}</td>
    <td class="n">${age != null ? age : '<span class="muted">n/a (never built)</span>'}</td>
    <td class="n ${!vd && r.pct != null && r.pct < 1 ? 'warm' : ''}">${vd ? later : r.pct != null ? fmt(r.pct,1) : '<span class="muted">n/a (never built)</span>'}</td>
    <td class="n">${vd ? later : r.mods != null ? fmt(r.mods,0) : '<span class="muted">n/a (never built)</span>'}</td>
    <td class="n">${vd ? later : r.modPct != null ? fmt(r.modPct,1) : '<span class="muted">n/a (never built)</span>'}</td>
    <td class="c-need"><span class="tag c-${r.need}">${r.need}</span></td>
    <td>${r.vmc ? esc(r.vmc) + tkTag(r.vmcTk) : '<span class="muted">never by VMC</span>'}</td>
    <td class="prog c-prog">${progCell(r.tableName, r.name, r.qstatus || (r.queued ? 'Queued' : null))}</td></tr>`; }).join('');
  endOf('#st', sview.length, 'statistic', 'statistics');
  $('#st').classList.toggle('actmode', activity === 'Statistics');
  const n = sview.filter(r => r.need === 'Update').length, nc = sview.filter(isConf).length;
  renderActivities();
  applyEmpty();
  $('#stnote').textContent = `${sview.length} statistics shown, ${n} meet the update thresholds${nc ? `, ${nc} updated ${rangeText()} (to confirm)` : ''}. "% sampled" below 1 is highlighted: a resumable rebuild or a default-sample update leaves it there.`;
  updateSSel();
}
function updateSSel() { $('#ssel').textContent = `${ssel.size} selected`; $('#addStats').disabled = ssel.size === 0 || !watched(); }
$('#st tbody').addEventListener('change', e => { const k = e.target.dataset.skey; if (!k) return; e.target.checked ? ssel.add(k) : ssel.delete(k); updateSSel(); });
$('#sall').addEventListener('change', e => { for (const r of sview) if (!r.queued && !r.recent) e.target.checked ? ssel.add(r.key) : ssel.delete(r.key); renderStats(); });
document.querySelectorAll('#st th[data-k]').forEach(h => h.addEventListener('click', () => {
  const k = h.dataset.k; sDir = sKey === k ? -sDir : (['table','name','kind','need','updated'].includes(k) ? 1 : -1); sKey = k; renderStats(); }));
['#sNeed','#sKind','#fTable','#sRecent'].forEach(x => $(x).addEventListener('input', () => { ssel.clear(); renderStats(); }));
$('#addStats').addEventListener('click', async () => {
  const items = sview.filter(r => ssel.has(r.key)).map(r => ({ schema:r.schema, table:r.tableName, stat:r.name }));
  const ticket = await askTicket(sview.filter(r => ssel.has(r.key)).map(r => `${r.table} (${r.name})`), 'Statistics');
  if (ticket === null) return;
  $('#addStats').disabled = true;
  try {
    const res = await api('/api/requeststats', { db: $('#db').value, ticket: ticket || null, items });
    ssel.clear();
    showMsg(res.results.map(x => `${x.object}: ${x.result}`).join('\n') + (res.job ? '\n' + res.job : ''), true);
    await loadStats(); await loadQueue();
  } catch (e) { showMsg(e.message, false); updateSSel(); }
});

$('#capture').addEventListener('click', async (ev) => {
  if (!activity) { ev.stopImmediatePropagation(); $('#summary').scrollIntoView({ behavior: 'smooth', block: 'center' });
    showMsg('Choose an activity first.', false); return; }
  const b = $('#capture'); b.disabled = true; b.textContent = 'Capturing...';
  try { const r = await api('/api/capture', { db: $('#db').value }); showMsg(`Capture ${r.CaptureRunId} done: ${r.IndexRows} index partitions, ${r.StatsRows} statistics, ${r.Seconds} s.`, true); await loadIndexes(); await loadStats(); if (activity) chooseActivity(activity); }
  catch (e) { showMsg(e.message, false); }
  b.disabled = false; b.textContent = 'Refresh capture';
});

async function loadQueue() {
  const db = $('#db').value; if (!db) return;
  const rg = getRange(), iso = ms => shortDt(ms).replace(' ', 'T') + ':00';
  const q = await api('/api/queue?db=' + encodeURIComponent(db) + '&from=' + encodeURIComponent(iso(rg.from)) + '&to=' + encodeURIComponent(iso(rg.to)));
  doneCount = q.filter(r => r.Status === 'Done').length;
  const sig = db + '|' + q.map(r => r.QueueItemId + ':' + r.Status).join(',');
  const changed = qsig !== null && qsig !== sig && qsig.split('|')[0] === db;
  qsig = sig; qrows = q;
  if (changed) { await loadIndexes(); await loadStats(); }   // an item started or finished: lists and cards follow
  renderQueue();
}
const OPEN = ['Queued', 'Planned', 'Running', 'Paused'];
// "In progress" cell: Not in progress, or status + progress bar + percent + estimate to complete
function progCell(table, name, status) {
  const q = qrows.find(r => OPEN.includes(r.Status) && r.TableName === table && r.ObjectName === name);
  const st = (q && q.Status) || status;
  if (!st) return '<span class="muted">Not in progress</span>';
  let h = `<span class="tag s-${esc(st)}">${esc(st)}</span>`;
  if (q && q.PercentComplete != null) {
    h += `<br><span class="pct"><span style="width:${Math.min(100, q.PercentComplete)}%"></span></span>${fmt(q.PercentComplete,1)}%`;
    if (q.PercentComplete > 0 && q.PercentComplete < 100 && q.PhaseSec)
      h += `<br><span class="muted">&asymp; ${fmtDur(q.PhaseSec * (100 - q.PercentComplete) / q.PercentComplete)} to complete (estimate)</span>`;
  } else if (st === 'Queued' || st === 'Planned') h += '<br><span class="muted">' + waitText(q ? qAct(q) : activity) + '</span>';
  else if (st === 'Paused') h += '<br><span class="muted">paused; resumes in the next window</span>';
  else if (st === 'Running') h += '<br><span class="muted">starting, no sample yet</span>';
  return h;
}
function qAct(r) {
  if (r.ItemType === 'Statistics') return 'Statistics';
  if (r.Method === 'Reorganize' || (!r.Method && r.RequestedAction === 'Reorganize')) return 'Reorganize';
  if (['InPlace', 'SpareFilegroup', 'PartitionByPartition'].includes(r.Method) || (!r.Method && r.RequestedAction === 'Rebuild')) return 'Rebuild';
  const ix = lastAll.find(x => x.table.endsWith('.' + r.TableName) && x.index === r.ObjectName);
  return ix ? ix.cat : 'Rebuild';
}
// Duration: how long it has been running, how long it took, or how long it has been waiting
function durCell(r) {
  const now = Date.now();
  if (r.Status === 'Running' && r.StartedAt) return '<b>' + fmtDur((now - ts(r.StartedAt)) / 1000) + '</b><br><span class="muted">so far</span>';
  if (r.EndedAt && r.StartedAt) return fmtDur(r.WorkSec != null && r.WorkSec > 0 ? r.WorkSec : (ts(r.EndedAt) - ts(r.StartedAt)) / 1000);
  if (r.Status === 'Paused') return (r.WorkSec != null ? fmtDur(r.WorkSec) : '') + '<br><span class="muted">paused</span>';
  if (r.RequestedAt) return '<span class="muted">waiting ' + fmtDur(Math.max(0, (now - ts(r.RequestedAt)) / 1000)) + '</span>';
  return '<span class="muted">not started</span>';
}
function renderQueue() {
  const fin = $('#qFinished').checked, rg = getRange();
  const q = qrows.filter(r => (!activity || activity === 'OK' || qAct(r) === activity)
                           // finished items whose run overlaps the look-back range (it was running, or ended, inside it)
                           && (OPEN.includes(r.Status) || (fin && (ts(r.EndedAt) || Date.now()) >= rg.from && (ts(r.StartedAt || r.RequestedAt)) <= rg.to)));
  $('#qTitle').textContent = activity && activity !== 'OK' ? ` \u00B7 ${activity === 'Statistics' ? 'statistics updates' : activity.toLowerCase() + 's'}` : '';
  $('#qEmpty').style.display = q.length ? 'none' : 'block';
  $('#qEmpty').textContent = fin ? `Nothing in progress, or running or finished ${rangeText()}, for this activity.` : 'Nothing in progress for this activity.';
  $('#q tbody').innerHTML = q.map(r => `<tr>
    <td class="n">${r.QueueItemId}</td>
    <td>${esc(r.TableName)}.${esc(r.ObjectName)}${r.PartitionNumber != null ? ' <span class="muted">p' + r.PartitionNumber + '</span>' : ''}${r.ItemType === 'Statistics' ? ' <span class="muted">(statistic)</span>' : ''}</td>
    <td><span class="tag s-${esc(r.Status)}">${esc({ Queued:'Queued', Planned:'Queued (planned)', Running:'In progress', Paused:'Paused', Done:'Done', Failed:'Failed', Skipped:'Skipped', Cancelled:'Cancelled' }[r.Status] || r.Status)}</span></td>
    <td class="q-ix">${esc(r.Method)}${r.Resumable === 'Y' ? ' <span class="muted">resumable</span>' : r.TempdbSort === 'Y' ? ' <span class="muted">sort in tempdb</span>' : ''}${r.RequestedAction ? '<br><span class="muted">asked: ' + esc(r.RequestedAction) + '</span>' : ''}</td>
    <td class="q-ix">${r.Method === 'Reorganize' ? esc(r.FromFilegroup || '') + '<br><span class="muted">in place</span>'
                      : r.FromFilegroup ? esc(r.FromFilegroup) + ' &rarr; ' + esc(r.ToFilegroup) : ''}</td>
    <td class="n q-ix">${r.Method === 'Reorganize' ? '<span class="muted" title="a reorganize compacts in place: no new copy">none</span>' : fmt(r.PredictedCopyGB,2)}</td>
    <td>${r.PercentComplete != null ? `<span class="pct"><span style="width:${Math.min(100, r.PercentComplete)}%"></span></span>${fmt(r.PercentComplete,1)}% <span class="muted">${esc(r.ProgressSource)}${r.IsEstimate ? ', estimate' : ''}</span>`
           + (r.PercentComplete > 0 && r.PercentComplete < 100 && r.PhaseSec ? `<br><span class="muted">&asymp; ${fmtDur(r.PhaseSec * (100 - r.PercentComplete) / r.PercentComplete)} left (estimate from this phase's pace)</span>` : '')
         : r.Status === 'Running' ? (r.ItemType === 'Statistics' ? '<span class="muted">running (SQL Server gives no percentage for UPDATE STATISTICS)</span>' : '<span class="muted">starting / no sample yet</span>')
         : (r.Status === 'Queued' || r.Status === 'Planned') ? '<span class="muted">' + waitText(qAct(r)) + '</span>'
         : r.Status === 'Done' && r.WorkSec != null ? `<span class="pct"><span style="width:100%"></span></span>done in ${fmtDur(r.WorkSec)}`
         : r.Status === 'Paused' && r.WorkSec != null ? `paused after ${fmtDur(r.WorkSec)} of work` : ''}</td>
    <td>${esc(r.RequestedBy)}<br><span class="muted">${esc(r.RequestedAt)} &middot; ${esc(r.RequestSource)}</span></td>
    <td>${r.Ticket ? `<span class="tk" title="change ticket">&#127915; ${esc(r.Ticket)}</span>` : '<span class="tk none">none</span>'}</td>
    <td>${r.StartedAt ? esc(r.StartedAt) : '<span class="muted">not yet</span>'}</td>
    <td>${r.EndedAt ? esc(r.EndedAt) : '<span class="muted">' + (r.StartedAt ? 'running' : 'not yet') + '</span>'}</td>
    <td class="n">${durCell(r)}</td>
    <td class="why q-ix" title="${esc(r.Why)}">${esc(r.Method === 'Reorganize' ? String(r.Why || '').replace(/Predicted: .*?(?=REORGANIZE)/, '') : r.Why)}</td></tr>`).join('');
  endOf('#q', q.length, 'queue item', 'queue items');
  $('#q').classList.toggle('statmode', activity === 'Statistics');
  applyEmpty();
}
$('#qFinished').addEventListener('change', renderQueue);
function rangeChanged() { if (hasCapture) render(); renderStats(); loadQueue(); }
$('#period').addEventListener('change', () => {
  const c = $('#period').value === 'custom';
  $('#custRange').style.display = c ? 'flex' : 'none';
  if (c) {
    const loc = ms => shortDt(ms).replace(' ', 'T');
    if (!$('#rFrom').value) $('#rFrom').value = loc(Date.now() - 86400000);
    if (!$('#rTo').value) $('#rTo').value = loc(Date.now());
    $('#rFrom').focus();
    if (!custom) return;                       // wait for Apply
  } else custom = null;
  rangeChanged();
});
$('#rApply').addEventListener('click', () => {
  const f = new Date($('#rFrom').value).getTime(), t = new Date($('#rTo').value).getTime();
  if (!f || !t || f >= t) { showMsg('Custom range: give a From that is earlier than To.', false); return; }
  custom = { from: f, to: t };
  showMsg(`Look back: ${shortDt(f)} to ${shortDt(t)}.`, true);
  rangeChanged();
});

(async () => {
  try {
    await loadDbs();
    await loadIndexes(); await loadStats(); await loadQueue();
    const want = QP.get('focus') === 'stats' ? 'Statistics' : QP.get('cat');
    if (hasCapture && ['Rebuild', 'Reorganize', 'OK', 'Statistics'].includes(want)) chooseActivity(want);
  }
  catch (e) { showMsg(e.message, false); }
  liveStart();
})();

/* ---------------------------------------------------------------- live refresh: every 15 s, with a counter and Refresh now */
const LIVE_SEC = 15;
let liveNext = 0, liveAt = null, liveBusy = false, lastKick = 0;
async function liveTick(full) {
  if (liveBusy) return; liveBusy = true; $('#live').classList.add('busy'); $('#liveTxt').textContent = 'refreshing...';
  try {
    await loadWindow();                                  // the window may have opened or closed since the last look
    if (full) { await loadIndexes(); await loadStats(); }
    await loadQueue();
    // a rebuild is waiting and its window is open: start the Run queue job now rather than at its next scheduled check
    const waiting = qrows.some(r => (r.Status === 'Queued' || r.Status === 'Planned') && qAct(r) === 'Rebuild');
    const running = qrows.some(r => r.Status === 'Running');
    if (waiting && !running && win && win.IsEnabled && win.MinutesLeft != null && win.AllowRebuild && Date.now() - lastKick > 60000) {
      lastKick = Date.now();
      try { const k = await api('/api/kick', {}); if (k.job === 'started') showMsg('The maintenance window is open: the VMC - Run queue job was started for the waiting rebuild.', true); } catch (e) { }
    }
    if (activity === 'Rebuild' || activity === 'Reorganize' || activity === 'Statistics') runInfo();
    liveAt = new Date();
  } catch (e) { }
  liveBusy = false; $('#live').classList.remove('busy');
  liveNext = LIVE_SEC; liveShow();
}
function liveShow() {
  if (liveBusy) return;
  const p = n => String(n).padStart(2, '0');
  $('#liveTxt').textContent = liveAt
    ? `Live: updated ${p(liveAt.getHours())}:${p(liveAt.getMinutes())}:${p(liveAt.getSeconds())} \u00B7 next refresh in ${liveNext} s`
    : `Live: refreshes every ${LIVE_SEC} s`;
}
function liveStart() {
  liveAt = new Date(); liveNext = LIVE_SEC; liveShow();
  setInterval(() => { if (liveBusy) return; liveNext -= 1; if (liveNext <= 0) liveTick(false); else liveShow(); }, 1000);
}
$('#liveNow').addEventListener('click', () => liveTick(true));
</script>
</body></html>
'@

# ------------------------------------------------------------------ the landing page
$landing = @'
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Index Maintenance Command Center</title>
<style>
  tfoot.endrow td { text-align:center; color:#475569; font-weight:600; font-size:12px; padding:10px 8px; background:#f1f5f9; border-top:2px solid var(--line); letter-spacing:.02em; }
  tfoot.endrow b { color:#334155; }
  #dbs tr.came td { background:#ecfdf5; box-shadow:inset 0 0 0 9999px rgba(74,222,128,.10); }
  #dbs tr.came td:first-child { border-left:4px solid #22c55e; font-weight:600; }
  :root { --ink:#0f172a; --muted:#64748b; --line:#e2e8f0; --bg:#f8fafc; --accent:#2563eb;
          --good:#0aac23; --done:#8fd99a; --red:#dc3c3d; }
  * { box-sizing:border-box; }
  body { margin:0; background:var(--bg); color:var(--ink); font:14px/1.45 "Segoe UI", Arial, sans-serif; }
  header { background:var(--ink); color:#fff; padding:18px 24px; }
  header .brand { font-size:12px; letter-spacing:.08em; text-transform:uppercase; color:#93c5fd; }
  header h1 { margin:2px 0 0; font-size:20px; font-weight:600; }
  .layout { display:grid; grid-template-columns:320px 1fr; gap:20px; padding:18px 24px 40px; max-width:1500px; margin:0 auto; }
  .panel { background:#fff; border:1px solid var(--line); border-radius:10px; padding:14px; }
  h2 { font-size:15px; margin:0 0 10px; }
  .inst { position:relative; border:1px solid #cbd5e1; border-left:6px solid #94a3b8; border-radius:10px; padding:14px 14px 12px 16px;
          margin-bottom:10px; cursor:pointer; background:#fff; box-shadow:0 1px 3px rgba(15,23,42,.08);
          transition:box-shadow .15s, transform .15s, background .15s; }
  .inst:hover { box-shadow:0 4px 14px rgba(15,23,42,.14); transform:translateY(-1px); }
  .inst.ready { border-left-color:var(--good); } .inst.issue { border-left-color:var(--red); }
  .inst.sel { background:#eff6ff; border-color:var(--accent); border-left-color:var(--accent); box-shadow:0 0 0 2px var(--accent); }
  .inst .name { font-weight:700; font-size:16px; color:var(--ink); word-break:break-all; }
  .inst .sub { color:var(--muted); font-size:12px; margin-top:2px; }
  .inst .row { display:flex; justify-content:space-between; align-items:center; gap:8px; margin-top:10px; }
  .pill { display:inline-block; padding:3px 10px; border-radius:999px; font-size:12px; font-weight:600; }
  .pill.ok { background:#dcfce7; color:#166534; } .pill.bad { background:#fee2e2; color:#991b1b; white-space:normal; }
  .inst .go { font-size:12px; font-weight:600; color:var(--accent); }
  .inst .envtxt { font-weight:600; font-size:14px; color:#475569; }
  .inst.prod .envtxt { color:#b91c1c; }
  .inst .envrow select { width:auto; padding:3px 8px; font-size:12px; }
  .grp { display:flex; align-items:center; gap:8px; margin:14px 0 8px; padding:5px 10px; border-radius:6px; font-size:12px;
         font-weight:700; letter-spacing:.06em; text-transform:uppercase; }
  .grp:first-child { margin-top:0; }
  .grp .cnt { margin-left:auto; font-weight:600; opacity:.8; }
  .grp-Prod { background:#fee2e2; color:#991b1b; } .grp-QA { background:#fef3c7; color:#92400e; }
  .grp-Dev { background:#dbeafe; color:#1e40af; } .grp-Lab { background:#ede9fe; color:#5b21b6; } .grp-none { background:#f1f5f9; color:#475569; }
  .env { display:inline-block; padding:3px 10px; border-radius:999px; font-size:12px; font-weight:700; letter-spacing:.04em; }
  .env-Prod { background:#dc2626; color:#fff; } .env-QA { background:#f59e0b; color:#1f2937; }
  .env-Dev { background:#2563eb; color:#fff; } .env-Lab { background:#7c3aed; color:#fff; } .env-none { background:#e2e8f0; color:#475569; }
  .prodbar { background:#dc2626; color:#fff; padding:8px 14px; border-radius:8px; font-weight:600; margin-bottom:12px; display:none; }
  .st { font-size:12px; } .st.ok { color:#166534; } .st.bad { color:#991b1b; }
  input, select, button { font:inherit; }
  input[type=text], select { border:1px solid #cbd5e1; border-radius:6px; padding:5px 8px; background:#fff; width:100%; }
  button { border:1px solid #cbd5e1; background:#fff; border-radius:6px; padding:5px 12px; cursor:pointer; }
  button.primary { background:var(--accent); color:#fff; border-color:var(--accent); font-weight:600; }
  button.rm { border:1px solid #fca5a5; background:#fff; color:#991b1b; padding:4px 12px; font-size:12px; font-weight:600; }
  button.rm:hover { background:#fee2e2; }
  code { background:#f1f5f9; padding:1px 5px; border-radius:4px; font-size:12px; }
  label { display:flex; flex-direction:column; gap:3px; font-size:12px; color:var(--muted); margin-bottom:8px; }
  .msg { margin:8px 0 0; padding:8px 10px; border-radius:8px; display:none; white-space:pre-wrap; font-size:13px; }
  .msg.ok { display:block; background:#dcfce7; color:#14532d; } .msg.err { display:block; background:#fee2e2; color:#7f1d1d; }
  .controls { display:flex; gap:14px; align-items:flex-end; flex-wrap:wrap; margin-bottom:12px; }
  .controls label { margin:0; min-width:180px; }
  .note { color:var(--muted); font-size:12px; }
  .welcome { padding:26px 28px; }
  .welcome .lead { font-size:15px; color:#334155; margin:0 0 18px; }
  .welcome .cards { display:grid; grid-template-columns:repeat(3, 1fr); gap:14px; margin-bottom:16px; }
  .welcome .cards > div { border:1px solid var(--line); border-radius:10px; padding:14px; background:#f8fafc; }
  .welcome .cards p { margin:6px 0 0; color:#334155; font-size:13px; }
  .welcome .ic { width:26px; height:26px; border-radius:50%; background:var(--accent); color:#fff; font-weight:600;
                 display:flex; align-items:center; justify-content:center; margin-bottom:8px; }
  .warn { color:#92400e; font-size:12px; }
  .pies { display:grid; grid-template-columns:repeat(3, 1fr); gap:14px; }
  .pie { background:#fff; border:1px solid var(--line); border-radius:10px; padding:14px; cursor:pointer; transition:box-shadow .15s; }
  .pie:hover { box-shadow:0 2px 10px rgba(15,23,42,.10); }
  .pie h3 { margin:0 0 2px; font-size:15px; } .pie .q { color:var(--muted); font-size:12px; margin-bottom:6px; }
  .pie svg { display:block; margin:4px auto 6px; }
  .pie svg path { stroke:#fff; stroke-width:2; }
  .legend { list-style:none; margin:0; padding:0; font-size:13px; }
  .legend li { display:grid; grid-template-columns:14px 18px 1fr auto auto; gap:6px; align-items:center; padding:3px 0; }
  .sw { width:12px; height:12px; border-radius:3px; }
  .legend .n { font-variant-numeric:tabular-nums; text-align:right; min-width:34px; }
  .legend .p { font-variant-numeric:tabular-nums; color:var(--muted); text-align:right; min-width:44px; }
  .open { margin-top:10px; font-size:13px; color:var(--accent); font-weight:600; }
  table { width:100%; border-collapse:collapse; background:#fff; border:1px solid var(--line); border-radius:10px; overflow:hidden; font-size:13px; margin-top:16px; }
  th { text-align:left; background:#f1f5f9; color:#334155; font-weight:600; padding:7px 9px; border-bottom:1px solid var(--line); white-space:nowrap; }
  td { padding:6px 9px; border-bottom:1px solid var(--line); }
  td.n, th.n { text-align:right; font-variant-numeric:tabular-nums; }
  .red { color:var(--red); font-weight:600; }
  button.nw { border:1px solid #dc2626; background:#fff; color:#b91c1c; font-weight:700; padding:3px 12px; font-size:12px; border-radius:999px; }
  button.nw:hover { background:#dc2626; color:#fff; }
  a.tostart { margin-left:auto; align-self:center; font-size:13px; font-weight:600; color:var(--accent); text-decoration:none; white-space:nowrap; }
  a.tostart:hover { text-decoration:underline; }
  .emptyinst h3 { margin:0 0 6px; font-size:18px; }
  .emptyinst p { margin:6px 0; }
  .emptyinst .efound { background:#f8fafc; border:1px solid var(--line); border-radius:8px; padding:10px 14px; margin:10px 0; }
  .emptyinst ul { margin:6px 0 0; padding-left:20px; }
  .emptyinst li { margin:3px 0; }
  .emptyinst .ehead { font-weight:600; margin-top:12px; }
  .emptyinst .eagent { background:#fffbeb; border:1px solid #fde68a; color:#92400e; border-radius:8px; padding:9px 12px; margin-top:12px; }
  .emptyinst .actions { display:flex; gap:10px; margin-top:16px; }
  .modal { position:fixed; inset:0; background:rgba(15,23,42,.45); display:none; align-items:center; justify-content:center; z-index:20; }
  .modal .box { background:#fff; border-radius:12px; padding:22px 24px; width:520px; max-width:94vw; box-shadow:0 20px 50px rgba(15,23,42,.3); }
  .modal h3 { margin:0 0 4px; font-size:18px; }
  .modal .days { display:flex; gap:8px; flex-wrap:wrap; font-size:13px; }
  .modal .days label { flex-direction:row; align-items:center; gap:4px; color:var(--ink); margin:0; }
  .modal .two { display:grid; grid-template-columns:1fr 1fr; gap:10px; }
  .modal .actions { display:flex; gap:10px; justify-content:flex-end; margin-top:14px; }
  .wspan2 { font-size:13px; white-space:nowrap; } .wspan { color:var(--muted); font-size:12px; white-space:nowrap; }
  a.wbtn, a.rbtn { display:inline-block; padding:4px 12px; border-radius:999px; font-size:12px; font-weight:700; text-decoration:none; white-space:nowrap;
                   transition:background .15s, color .15s, box-shadow .15s; }
  a.wbtn { background:#dcfce7; color:#166534; border:1px solid #86efac; }
  a.wbtn:hover { background:#16a34a; color:#fff; border-color:#16a34a; box-shadow:0 2px 8px rgba(22,163,74,.3); }
  a.rbtn { background:#fce7f3; color:#9d174d; border:1px solid #f9a8d4; }
  a.rbtn:hover { background:#db2777; color:#fff; border-color:#db2777; box-shadow:0 2px 8px rgba(219,39,119,.3); }
  .live { margin-top:6px; font-size:12px; color:var(--muted); display:flex; align-items:center; gap:6px; }
  .live .dot { width:7px; height:7px; border-radius:50%; background:#22c55e; }
  .live.busy .dot { background:#f59e0b; animation:pulse 1s infinite; }
  .live a { color:var(--accent); cursor:pointer; text-decoration:none; } .live a:hover { text-decoration:underline; }
  @keyframes pulse { 50% { opacity:.3; } }
  a.mw { color:var(--accent); cursor:pointer; text-decoration:none; font-size:13px; } a.mw:hover { text-decoration:underline; }
  .wclosed { color:#b45309; font-size:12px; } .wopen { color:#15803d; font-size:12px; }
  a.chg { font-size:12px; margin-left:6px; cursor:pointer; color:var(--accent); text-decoration:underline; }
  .cwnow { background:#f8fafc; border:1px solid var(--line); border-radius:8px; padding:8px 12px; margin-bottom:10px; font-size:13px; }
  .cwmode { display:flex; flex-direction:column; gap:4px; margin-bottom:8px; font-size:13px; }
  .cwmode label { flex-direction:row; align-items:center; gap:6px; color:var(--ink); margin:0; }
  .cwwarn { background:#fffbeb; border:1px solid #fde68a; color:#78350f; border-radius:8px; padding:8px 12px; margin-bottom:8px; font-size:13px; }
  .cwhist { margin-top:10px; font-size:13px; } .cwhist summary { cursor:pointer; color:var(--accent); }
  .cwhist table { margin-top:6px; font-size:12px; }
  #tip { position:fixed; pointer-events:none; background:var(--ink); color:#fff; font-size:12px; padding:6px 9px; border-radius:6px; display:none; max-width:280px; z-index:9; }
  @media (max-width:1100px) { .layout { grid-template-columns:1fr; } .pies { grid-template-columns:1fr; } }
</style></head>
<body>
<header>
  <div class="brand">SQL-IT-Tech Solutions &middot; Index Maintenance Command Center</div>
  <h1>Instances and index health</h1>
</header>
<div class="layout">
  <aside>
    <div class="panel">
      <h2>Add an instance</h2>
      <label>Instance (SERVER, SERVER\INSTANCE or SERVER,PORT)<input type="text" id="newName" placeholder="e.g. PRODSQL01\SALES"></label>
      <label>Environment<select id="newEnv"><option value="">Choose...</option><option>Prod</option><option>QA</option><option>Dev</option><option>Lab</option></select></label>
      <button class="primary" id="addBtn">Add instance</button>
      <div class="msg" id="addMsg"></div>
      <p class="note">The page checks the instance with your Windows login and shows what it finds (reachable,
      VMC installed). Its pies fill once VMC (VLDBMaint with Step 11) is installed there.
      Removing an instance only takes it off this list.</p>
    </div>
    <div class="panel" style="margin-top:14px">
      <h2>Instances</h2>
      <div id="list"><span class="note">Checking instances...</span></div>
      <p class="note" style="margin-bottom:0">Click an instance to see its health.</p>
    </div>
  </aside>

  <main>
    <div id="welcome" class="panel welcome">
      <h2 style="font-size:20px;margin-bottom:6px">Welcome to the Index Maintenance Command Center</h2>
      <p class="lead">One place to see, instance by instance, whether index and statistics maintenance is keeping up,
      and to act on it without guesswork.</p>
      <div class="cards">
        <div><div class="ic">1</div><b>Pick an instance</b><p>Choose one from the list on the left, or add one at the top.
          The page connects with your Windows login and checks that VMC is installed there.</p></div>
        <div><div class="ic">2</div><b>Read three pie charts</b><p><b>Rebuild</b>, <b>Reorganize</b> and <b>Update statistics</b>:
          green is healthy or maintained in your time range; <span style="color:var(--red);font-weight:600">red</span> is work
          the latest measurement says is needed and has not been done since.</p></div>
        <div><div class="ic">3</div><b>Act on the red</b><p>Click a chart to open the index page for that instance, already filtered.
          Tick what to maintain; a SQL Agent job plans it (space, log, method, with the reason written down) and runs it in the maintenance window.</p></div>
      </div>
      <p class="note">Every number comes from measurements stored on that instance (captures of fragmentation, page density and statistics)
      and from the work VMC recorded. Nothing on this page changes a database: it reads, and it lets you queue requests.
      Healthy indexes are never flagged just because time has passed.</p>
    </div>

    <div id="healthView" style="display:none">
    <div class="prodbar" id="prodBar">&#9888; PRODUCTION Environment - Exercise caution, and get the necessary approvals before you queue any work.</div>
    <div class="panel">
      <div class="controls">
        <div><div class="note">Instance</div><div style="display:flex;gap:10px;align-items:center"><span id="instTitle" style="font-size:17px;font-weight:600">&mdash;</span><span id="instEnv"></span></div></div>
        <label>Database<select id="db"><option value="">All databases</option></select></label>
        <label>Time range<select id="days">
          <option value="7">Last 7 days</option><option value="14">Last 14 days</option><option value="30">Last 30 days</option>
          <option value="60">Last 60 days</option><option value="90">Last 90 days</option></select></label>
        <button id="refresh">Refresh</button>
        <a id="toStart" class="tostart" href="/" title="Back to the start page">&larr; Start page</a>
      </div>
      <div id="capNote" class="note"></div>
      <div class="live" id="live"><span class="dot"></span><span id="liveTxt">loading...</span> &middot; <a id="liveNow" title="Refresh the pies and the databases list now">&#10227; Refresh now</a></div>
      <div class="msg" id="msg"></div>
    </div>

    <div class="panel emptyinst" id="hvEmpty" style="display:none;margin-top:14px"></div>
    <div id="hvData">
    <div class="pies" style="margin-top:14px">
      <div class="pie" data-cat="Rebuild"><h3>Rebuild</h3><div class="q">Indexes whose fragmentation or page density calls for a rebuild</div><div class="chart"></div></div>
      <div class="pie" data-cat="Reorganize"><h3>Reorganize</h3><div class="q">Indexes in the reorganize band (fragmented, pages still dense)</div><div class="chart"></div></div>
      <div class="pie" data-cat="Statistics"><h3>Update statistics</h3><div class="q">Statistics that meet the update thresholds</div><div class="chart"></div></div>
    </div>

    <table id="dbs"><thead><tr>
      <th>Database</th><th>Measured (capture)</th><th class="n">Indexes</th>
      <th class="n">Rebuild: red</th><th class="n">Reorganize: red</th><th class="n">Statistics</th><th class="n">Statistics: red</th>
      <th class="n">Open queue items</th><th>Watched by VMC</th><th></th>
    </tr></thead><tbody></tbody></table>
    <p class="note">Red = the latest capture measured that the work is needed, and VMC has not done it since that capture
    (work done earlier does not count: the index changed again after it). The time range sets what counts as "done in range",
    and how many of the red were not touched at all in that time.
    "Done in range" for indexes counts work VMC recorded (SQL Server keeps no date of the last rebuild or reorganize);
    for statistics it is SQL Server's own last-updated date. Healthy indexes stay green however long ago they were touched:
    an index that does not need work is not maintained just because time passed.</p>
    </div>
    </div>
  </main>
</div>
<div id="tip"></div>
<div class="modal" id="cwModal"><div class="box" style="width:600px">
  <h3>Maintenance window</h3>
  <div class="note" id="cwInst" style="margin-bottom:10px"></div>
  <div class="prodbar" id="cwProd" style="display:none;margin-bottom:12px">&#9888; PRODUCTION Environment - Exercise caution. Setting a window runs nothing; the change ticket is asked when work is queued.</div>
  <label>Database<select id="cwDbSel"></select></label>
  <div class="cwnow" id="cwNow"></div>
  <div class="note" style="margin-bottom:4px">Days</div>
  <div class="days" id="cwDays"></div>
  <div class="two" style="margin-top:8px">
    <label>Starts<input type="time" id="cwStart" value="22:00"></label>
    <label>Ends (earlier than start = crosses midnight)<input type="time" id="cwEnd" value="04:00"></label>
  </div>
  <div class="days" style="margin-top:8px">
    <label><input type="checkbox" id="cwAr" checked> allows rebuild</label>
    <label><input type="checkbox" id="cwAo" checked> allows reorganize</label>
    <label><input type="checkbox" id="cwAs" checked> allows statistics</label>
    <label><input type="checkbox" id="cwEn" checked> enabled</label>
  </div>
  <p class="note">This sets the window of the database chosen above only. Rebuilds run only inside it; reorganize and statistics do not wait
  for it (vmc.Config). Items already queued follow the new window at the runner's next check: nothing is re-queued. Setting a window runs nothing,
  so no change ticket is asked here: it is asked when someone queues a rebuild, reorganize or statistics update. Every change is written to
  <code>vmc.AuditLog</code> with who, when and the old and new window.</p>
  <div class="msg" id="cwMsg"></div>
  <details class="cwhist"><summary>Recent window changes for this database</summary><div id="cwHist" class="note">loading...</div></details>
  <div class="actions"><button id="cwCancel">Cancel</button><button class="primary" id="cwSave">Save window</button></div>
</div></div>
<div class="modal" id="watchModal"><div class="box">
  <h3>Watch <span id="wDb"></span></h3>
  <div class="note" id="wInst" style="margin-bottom:12px"></div>
  <div class="prodbar" id="wProd" style="display:none;margin-bottom:12px">&#9888; PRODUCTION Environment - Exercise caution, and get the necessary approvals before you watch a production database. Watching runs nothing; the change ticket is asked when work is queued.</div>
  <label>Maintenance window (VMC only starts work for this database inside it)<select id="wWin"></select></label>
  <div id="wNew" style="display:none">
    <input type="hidden" id="wName" value="">
    <div class="note" style="margin-bottom:4px">Days</div>
    <div class="days" id="wDays"></div>
    <div class="two" style="margin-top:8px">
      <label>Starts<input type="time" id="wStart" value="22:00"></label>
      <label>Ends (earlier than start = crosses midnight)<input type="time" id="wEnd" value="04:00"></label>
    </div>
  </div>
  <input type="hidden" id="wTicket" value="">
  <p class="note">Watching only registers the database (<code>vmc.TargetDatabase</code>, enabled). Nothing runs until someone queues work for it;
  then the SQL Agent job runs it only inside this window. Spare filegroups FG_Spare_A / FG_Spare_B are created only when a move needs them.</p>
  <div class="msg" id="wMsg"></div>
  <div class="actions"><button id="wCancel">Cancel</button><button class="primary" id="wSave">Start watching</button></div>
</div></div>
<script>
const $ = s => document.querySelector(s);
const esc = s => String(s ?? '').replace(/[&<>"]/g, c => ({ '&':'&amp;', '<':'&lt;', '>':'&gt;', '"':'&quot;' }[c]));
const fmt = (v, d) => v == null ? '' : Number(v).toLocaleString(undefined, { minimumFractionDigits: d, maximumFractionDigits: d });
let instances = [], cur = null, home = '', health = [], found = null, agentXps = null;
const C = { good:'#0aac23', done:'#8fd99a', red:'#dc3c3d', empty:'#e2e8f0' };

function show(id, t, ok) { const m = $(id); m.textContent = t; m.className = 'msg ' + (ok ? 'ok' : 'err'); }
async function api(path, body) {
  const r = await fetch(path, body ? { method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify(body) } : {});
  const j = await r.json();
  if (!r.ok) throw new Error(j.error || r.statusText);
  return j;
}

/* ------------------------------------------------ instances */
async function loadInstances(selectName) {
  const d = await api('/api/instances');
  instances = d.instances; home = d.home;
  if (!cur) $('#days').value = String([7,14,30,60,90].includes(d.defaultDays) ? d.defaultDays : 30);
  // nothing is selected until the user clicks one, except when coming back to the databases list
  const want = selectName || (cur && cur.name) || (location.hash === '#databases' ? d.home : null);
  renderList();
  const pick = want && instances.find(i => i.name === want);
  if (pick) select(pick.name); else { cur = null; showWelcome(); }
}
const ENVS = ['Prod', 'QA', 'Dev', 'Lab'];
const envBadge = e => e ? `<span class="env env-${e}">${e === 'Prod' ? '&#9888; ' : ''}${e}</span>` : '<span class="env env-none">not set</span>';
function renderList() {
  const groups = [...ENVS, null].map(e => ({ env: e, items: instances.filter(i => (i.env || null) === e) })).filter(g => g.items.length);
  $('#list').innerHTML = groups.map(g => `
    <div class="grp grp-${g.env || 'none'}">${g.env ? g.env + (g.env === 'Prod' ? ' &middot; production' : '') : 'Environment not set'}
      <span class="cnt">${g.items.length}</span></div>` + g.items.map(i => {
    const sel = cur && cur.name === i.name;
    return `
    <div class="inst ${i.ok ? 'ready' : 'issue'} ${sel ? 'sel' : ''} ${i.env === 'Prod' ? 'prod' : ''}" data-name="${esc(i.name)}" title="Show the health of ${esc(i.name)}">
      <div class="name">${esc(i.name)} <span class="envtxt">(${esc(i.env || 'environment not set')})</span></div>
      <div class="sub">${i.version ? 'SQL Server ' + esc(i.version) + (i.edition ? ' &middot; ' + esc(i.edition) : '') : ''}</div>
      <div class="row">
        <span class="pill ${i.ok ? 'ok' : 'bad'}">${i.ok ? '&#10003; VMC ready' : '&#9888; ' + esc(i.status)}</span>
        <button class="rm" data-remove="${esc(i.name)}">Remove</button>
      </div>
      <div class="row envrow"><span class="note">Environment</span>
          <select data-env="${esc(i.name)}">${i.env ? '' : '<option value="">Choose...</option>'}${ENVS.map(e => `<option ${e === i.env ? 'selected' : ''}>${e}</option>`).join('')}</select></div>
      ${i.ok ? `<a class="go mw" data-mw="${esc(i.name)}" style="margin-top:8px;display:inline-block" title="Set the maintenance window of each database on ${esc(i.name)}">&#128339; Manage maintenance windows &rarr;</a>` : ''}
    </div>`; }).join('')).join('') || '<span class="note">No instances yet. Add one above.</span>';
}
$('#list').addEventListener('change', async e => {
  const n = e.target.dataset.env; if (!n || !e.target.value) return;
  const i = instances.find(x => x.name === n);
  if (e.target.value === 'Prod' || (i && i.env === 'Prod')) {
    if (!window.confirm(`Mark ${n} as ${e.target.value}?`)) { renderList(); return; }
  }
  try { const r = await api('/api/instances/env', { name: n, env: e.target.value }); show('#addMsg', r.result, true); await loadInstances(cur && cur.name); }
  catch (err) { show('#addMsg', err.message, false); }
});
$('#list').addEventListener('click', async e => {
  const rm = e.target.dataset.remove;
  if (rm) {
    e.stopPropagation();
    if (!window.confirm(`Remove ${rm} from this list?\n\nOnly the list changes: nothing on ${rm} is touched, and you can add it back at any time.`)) return;
    try { const r = await api('/api/instances/remove', { name: rm }); show('#addMsg', r.result, true); if (cur && cur.name === rm) cur = null; await loadInstances(); }
    catch (err) { show('#addMsg', err.message, false); }
    return;
  }
  if (e.target.closest('select')) return;
  const mw = e.target.closest('[data-mw]');
  if (mw) { e.stopPropagation(); if (!cur || cur.name !== mw.dataset.mw) await select(mw.dataset.mw); openWindowDialog(null); return; }
  const card = e.target.closest('.inst'); if (card) select(card.dataset.name);
});
$('#addBtn').addEventListener('click', async () => {
  const name = $('#newName').value.trim(), env = $('#newEnv').value;
  if (!name) { show('#addMsg', 'Type the instance name.', false); return; }
  if (!env) { show('#addMsg', 'Choose the environment (Prod, QA, Dev or Lab) so the instance is grouped and labelled correctly.', false); return; }
  const b = $('#addBtn'); b.disabled = true; b.textContent = 'Checking...';
  try {
    const r = await api('/api/instances', { name, env });
    show('#addMsg', r.result, true); $('#newName').value = ''; $('#newEnv').value = '';
    await loadInstances(name);
  } catch (err) { show('#addMsg', err.message, false); }
  b.disabled = false; b.textContent = 'Add instance';
});

/* ------------------------------------------------ health */
function showWelcome() { $('#welcome').style.display = 'block'; $('#healthView').style.display = 'none'; renderList(); }
function toStart() { cur = null; health = []; found = null; agentXps = null; history.replaceState(null, '', location.pathname); showWelcome(); window.scrollTo(0, 0); }
document.addEventListener('click', e => {
  if (e.target.closest('#toStart') || e.target.closest('#ebHome')) { e.preventDefault(); toStart(); }
  else if (e.target.closest('#ebRefresh')) { e.preventDefault(); $('#refresh').click(); }
});
async function select(name) {
  cur = instances.find(i => i.name === name); renderList();
  $('#welcome').style.display = 'none'; $('#healthView').style.display = 'block';
  $('#instTitle').textContent = cur ? cur.name : '\u2014';
  $('#instEnv').innerHTML = cur ? envBadge(cur.env) : '';
  $('#prodBar').style.display = cur && cur.env === 'Prod' ? 'block' : 'none';
  $('#msg').className = 'msg';
  if (!cur || !cur.ok) {
    health = []; draw();
    if (cur) {
      const m = $('#msg'); m.className = 'msg err';
      m.innerHTML = `<b>${esc(cur.name)}</b>: ${esc(cur.status)}` + (/^Unreachable/.test(cur.status) ? '' :
        `<br>To install VMC there, run Step 4, Step 7, Step 8 and Step 11 against it, for example:<br>
         <code>powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\\VMC_Install_Instance.ps1 -SqlInstance '${esc(cur.name)}'</code><br>
         then press Refresh.`);
      $('#db').innerHTML = '<option value="">All databases</option>';
    }
    return;
  }
  await loadHealth(true);
  // came back from a database page: show the databases table and mark the database you were on
  if (location.hash === '#databases') {
    const from = LQ.get('from');
    const row = from && [...document.querySelectorAll('#dbs tbody tr')].find(tr => tr.cells[0] && tr.cells[0].textContent.trim() === from);
    if (row) row.classList.add('came');
    ($('#dbs')).scrollIntoView({ behavior: 'smooth', block: 'start' });
    history.replaceState(null, '', location.pathname + (cur ? '?instance=' + encodeURIComponent(cur.name) : ''));
  }
}
async function loadHealth(resetDb) {
  if (!cur) return;
  try {
    const [d] = await Promise.all([api(`/api/health?instance=${encodeURIComponent(cur.name)}&days=${$('#days').value}`), loadWindows()]);
    health = d.rows; found = d.found || null; agentXps = d.agentXps; liveAt = new Date(); liveNext = LIVE_SEC; liveShow();
    if (resetDb) {
      $('#db').innerHTML = '<option value="">All databases</option>' +
        health.map(r => `<option value="${esc(r.DatabaseName)}">${esc(r.DatabaseName)}${r.IsWatched ? '' : ' (not watched)'}</option>`).join('');
    }
    draw();
  } catch (err) { show('#msg', err.message, false); }
}
$('#days').addEventListener('change', () => loadHealth(false));
$('#db').addEventListener('change', draw);
$('#refresh').addEventListener('click', async () => { await loadInstances(); });

function rowsShown() { const db = $('#db').value; return health.filter(r => !db || r.DatabaseName === db); }
function sum(rows, k) { return rows.reduce((a, r) => a + (r[k] || 0), 0); }

function agentNote(name) {
  return agentXps === 0 ? `&#9888; <b>SQL Server Agent is not running on ${esc(name)}</b> (Agent XPs disabled). VMC runs queued work, captures and
    progress sampling through SQL Agent jobs, so they will wait until Agent is started (SQL Server Configuration Manager &rarr; SQL Server Agent &rarr; Start).` : '';
}
function emptyInstance() {
  const n = esc(cur.name), f = found || [];
  const engine = f.filter(x => x.Reason === 'engine'), sys = f.filter(x => x.Reason === 'system'),
        snap = f.filter(x => x.Reason === 'snapshot'), state = f.filter(x => x.Reason === 'state');
  const items = []
    .concat(engine.map(x => `<li><b>${esc(x.DatabaseName)}</b>: VMC's own engine database (its captures, queue and reports). VMC never maintains it, so it is not listed.</li>`))
    .concat(sys.length ? [`<li>${sys.length} system database${sys.length === 1 ? '' : 's'} (${sys.map(x => esc(x.DatabaseName)).join(', ')}): not maintained by VMC.</li>`] : [])
    .concat(snap.map(x => `<li><b>${esc(x.DatabaseName)}</b>: a database snapshot (read-only copy): not maintained.</li>`))
    .concat(state.map(x => `<li><b>${esc(x.DatabaseName)}</b>: ${esc(x.State)}. It is listed once it is ONLINE.</li>`));
  $('#hvEmpty').innerHTML = `<h3>&#9432; No databases for VMC to maintain on ${n}</h3>
    <p>VMC lists the user databases on an instance that are ONLINE. ${n} has none right now, so there is nothing to measure, show or report.</p>
    ${f.length ? `<div class="efound"><b>What VMC found on ${n}:</b><ul>${items.join('')}</ul></div>` : ''}
    <div class="ehead">Why there may be no data</div>
    <ul>
      <li>The instance holds only the system databases and VLDBMaint (a new or lab instance).</li>
      <li>A database is OFFLINE, RESTORING, RECOVERING or SUSPECT: only ONLINE databases are listed.</li>
      <li>Your Windows login cannot see the database: it needs VIEW ANY DATABASE (on by default) or access to the database.</li>
    </ul>
    <div class="ehead">What to do</div>
    <p>Create, restore or attach a user database on ${n}, or bring it ONLINE, then press <b>Refresh</b>. To look at another instance, go back to the start page.</p>
    ${agentNote(cur.name) ? `<div class="eagent">${agentNote(cur.name)}</div>` : ''}
    <div class="actions"><button class="primary" id="ebHome">&larr; Back to the start page</button><button id="ebRefresh">Refresh</button></div>`;
}
function draw() {
  const rows = rowsShown(), days = $('#days').value;
  const none = !!(cur && cur.ok && !health.length);
  $('#hvEmpty').style.display = none ? 'block' : 'none';
  $('#hvData').style.display = none ? 'none' : '';
  if (none) { emptyInstance(); $('#capNote').innerHTML = ''; return; }
  const caps = rows.filter(r => r.CapturedAt);
  const oldest = caps.reduce((a, r) => Math.max(a, r.CaptureAgeHours || 0), 0);
  const stale = rows.some(r => r.CaptureStale);
  $('#capNote').innerHTML = (agentNote(cur ? cur.name : '') ? `<div class="warn" style="margin-bottom:4px">${agentNote(cur.name)}</div>` : '') + (!rows.length ? '' :
    (caps.length ? `Measured state from the latest capture of ${caps.length} of ${rows.length} database(s) (oldest ${fmt(oldest,1)} h ago). Range: work done since ${esc((rows[0].RangeStart || '').slice(0,16))}.`
       + (caps.length < rows.length ? ` ${rows.length - caps.length} database(s) have no capture yet and count as empty: open one and press Refresh capture.` : '')
       : 'No capture yet: open a database and press Refresh capture.')
    + (stale ? ' <span class="warn">&#9888; Some indexes were maintained after their capture: take a new capture for the current state.</span>' : ''));
  const pies = [
    { cat:'Rebuild', noun:'index', red: sum(rows,'RebuildRed'), old: sum(rows,'RebuildRedOld'), done: sum(rows,'RebuildDone'), good: sum(rows,'RebuildHealthy'), gb: sum(rows,'RebuildRedGB'),
      lred:'Needs a rebuild now, not rebuilt since it was measured', ldone:`Rebuilt in the last ${days} days, healthy now`, lgood:'Healthy (measured)' },
    { cat:'Reorganize', noun:'index', red: sum(rows,'ReorgRed'), old: sum(rows,'ReorgRedOld'), done: sum(rows,'ReorgDone'), good: sum(rows,'ReorgHealthy'), gb: sum(rows,'ReorgRedGB'),
      lred:'Needs a reorganize now, not done since it was measured', ldone:`Reorganized or rebuilt in the last ${days} days`, lgood:'Not in the reorganize band' },
    { cat:'Statistics', noun:'statistic', red: sum(rows,'StatsRed'), old: sum(rows,'StatsRedOld'), done: sum(rows,'StatsDone'), good: sum(rows,'StatsHealthy'), gb:null,
      lred:'Needs an update now, not updated since it was measured', ldone:`Updated in the last ${days} days`, lgood:'Below the update thresholds' }
  ];
  document.querySelectorAll('.pie').forEach((el, i) => {
    const p = pies[i], tot = p.red + p.done + p.good;
    const parts = [ { v:p.good, c:C.good, l:p.lgood, icon:'&#10003;' }, { v:p.done, c:C.done, l:p.ldone, icon:'&#8635;' }, { v:p.red, c:C.red, l:p.lred, icon:'&#10007;' } ];
    const okPct = tot ? 100 * (p.good + p.done) / tot : null;
    el.querySelector('.chart').innerHTML = donut(parts, tot, okPct) +
      `<ul class="legend">${parts.map(x => `<li><span class="sw" style="background:${x.c}"></span><span>${x.icon}</span><span>${esc(x.l)}</span>
        <span class="n">${fmt(x.v,0)}</span><span class="p">${tot ? fmt(100 * x.v / tot, 1) + '%' : ''}</span></li>`).join('')}</ul>` +
      (p.red ? `<div class="note" style="margin-top:6px">${fmt(p.old,0)} of the red ${p.old === 1 ? 'was' : 'were'} not touched at all in the last ${days} days.</div>` : '') +
      `<div class="open">${p.red ? `${fmt(p.red,0)} ${p.noun}${p.red === 1 ? '' : (p.noun === 'index' ? 'es' : 's')} in red${p.gb ? ' (' + fmt(p.gb,2) + ' GB)' : ''} &middot; ` : ''}Open the ${p.cat === 'Statistics' ? 'statistics' : p.cat.toLowerCase()} list &rarr;</div>`;
    el.dataset.red = p.red;
  });
  $('#dbs tbody').innerHTML = rows.map(r => `<tr>
    <td>${esc(r.DatabaseName)}</td>
    <td>${r.CapturedAt ? esc(r.CapturedAt.slice(0,16)) + ` <span class="note">(${fmt(r.CaptureAgeHours,1)} h ago)</span>` : '<span class="note">no capture yet</span>'}</td>
    <td class="n">${fmt(r.Indexes,0)}</td>
    <td class="n ${r.RebuildRed ? 'red' : ''}">${fmt(r.RebuildRed,0)}</td>
    <td class="n ${r.ReorgRed ? 'red' : ''}">${fmt(r.ReorgRed,0)}</td>
    <td class="n">${fmt(r.StatsCount,0)}</td>
    <td class="n ${r.StatsRed ? 'red' : ''}">${fmt(r.StatsRed,0)}</td>
    <td class="n">${fmt(r.OpenQueueItems,0)}</td>
    <td>${r.IsWatched ? `<a class="wbtn" href="${link('', r.DatabaseName)}" title="Open ${esc(r.DatabaseName)}: choose rebuild, reorganize or update statistics">&#10003; Watched &rarr;</a>` : `<button class="nw" data-watch="${esc(r.DatabaseName)}" title="Start watching this database">Not Watched</button>`}</td>
    <td style="white-space:nowrap">${r.IsWatched ? `<a class="rbtn" href="#" data-rep="${esc(r.DatabaseName)}" title="Choose a period and open the maintenance report of ${esc(r.DatabaseName)}">&#128196; View Report</a>` : ''}</td></tr>`).join('');
  { const t = document.querySelector('#dbs'); let f = t.querySelector('tfoot.endrow');
    if (!f) { f = document.createElement('tfoot'); f.className = 'endrow'; t.appendChild(f); }
    f.innerHTML = `<tr><td colspan="40">&mdash; End of list &middot; <b>${rows.length}</b> ${rows.length === 1 ? 'database' : 'databases'} &mdash;</td></tr>`; }
}

function donut(parts, tot, okPct) {
  const cx = 90, cy = 90, R = 78, r = 50;
  const mid = `<text x="${cx}" y="${cy - 2}" text-anchor="middle" font-size="24" font-weight="600" fill="#0f172a">${okPct == null ? '&mdash;' : fmt(okPct, 0) + '%'}</text>
               <text x="${cx}" y="${cy + 18}" text-anchor="middle" font-size="11" fill="#64748b">${okPct == null ? 'no data' : 'green'}</text>`;
  if (!tot) return `<svg width="180" height="180" viewBox="0 0 180 180" role="img" aria-label="no data"><circle cx="${cx}" cy="${cy}" r="${(R + r) / 2}" fill="none" stroke="${C.empty}" stroke-width="${R - r}"/>${mid}</svg>`;
  const nz = parts.filter(p => p.v > 0);
  const label = parts.map(p => `${p.l}: ${p.v}`).join('; ');
  if (nz.length === 1)
    return `<svg width="180" height="180" viewBox="0 0 180 180" role="img" aria-label="${esc(label)}"><circle cx="${cx}" cy="${cy}" r="${(R + r) / 2}" fill="none" stroke="${nz[0].c}" stroke-width="${R - r}"
             data-tip="${esc(nz[0].l)}: ${nz[0].v} (100%)"/>${mid}</svg>`;
  let a0 = -Math.PI / 2, out = '';
  for (const p of parts) {
    if (!p.v) continue;
    const a1 = a0 + 2 * Math.PI * p.v / tot, big = a1 - a0 > Math.PI ? 1 : 0;
    const P = (rad, a) => `${(cx + rad * Math.cos(a)).toFixed(2)} ${(cy + rad * Math.sin(a)).toFixed(2)}`;
    out += `<path d="M ${P(R, a0)} A ${R} ${R} 0 ${big} 1 ${P(R, a1)} L ${P(r, a1)} A ${r} ${r} 0 ${big} 0 ${P(r, a0)} Z" fill="${p.c}"
              data-tip="${esc(p.l)}: ${p.v} (${fmt(100 * p.v / tot, 1)}%)"/>`;
    a0 = a1;
  }
  return `<svg width="180" height="180" viewBox="0 0 180 180" role="img" aria-label="${esc(label)}">${out}${mid}</svg>`;
}

/* ------------------------------------------------ maintenance window per database: column + Change dialog */
let winRows = [], winOf = {};
async function loadWindows() {
  if (!cur || !cur.ok) { winRows = []; winOf = {}; return; }
  try {
    const d = await api(`/api/windows?instance=${encodeURIComponent(cur.name)}`);
    winRows = d.rows || []; winOf = {};
    for (const x of (d.dbs || [])) winOf[x.DatabaseName] = x.WindowName;
  } catch (e) { winRows = []; winOf = {}; }
}
function winCell(r) {
  if (!r.IsWatched) return '<span class="note">not watched</span>';
  const w = winRows.find(x => x.WindowName === winOf[r.DatabaseName]);
  if (!w) return '<span class="note">loading...</span>';
  return `<span class="wspan2">${esc(w.Span)}</span>${w.IsEnabled ? '' : ' <span class="wclosed">disabled</span>'}
    <a class="chg" data-chwin="${esc(r.DatabaseName)}" title="Change the maintenance window of ${esc(r.DatabaseName)}">Change</a>`;
}
const DAYS2 = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
$('#cwDays').innerHTML = DAYS2.map((d, i) => `<label><input type="checkbox" value="${i}"> ${d}</label>`).join('');
let cwDbName = null;
function cwLoadDb(db) {
  cwDbName = db;
  const w = winRows.find(x => x.WindowName === winOf[db]);
  $('#cwNow').innerHTML = w ? `Now: <b>${esc(w.Span)}</b>${w.IsEnabled ? '' : ' &middot; <span class="wclosed">disabled</span>'}` : 'Now: no window';
  document.querySelectorAll('#cwDays input').forEach(c => c.checked = w ? !!(w.DaysMask & (1 << Number(c.value))) : Number(c.value) >= 5);
  $('#cwStart').value = w ? w.StartTime : '22:00'; $('#cwEnd').value = w ? w.EndTime : '04:00';
  $('#cwAr').checked = w ? !!w.AllowRebuild : true; $('#cwAo').checked = w ? !!w.AllowReorganize : true; $('#cwAs').checked = w ? !!w.AllowStatistics : true;
  $('#cwEn').checked = w ? !!w.IsEnabled : true;
  $('#cwMsg').className = 'msg';
  cwHistory();
}
async function cwHistory() {
  $('#cwHist').textContent = 'loading...';
  try {
    const h = (await api(`/api/window/history?instance=${encodeURIComponent(cur.name)}&db=${encodeURIComponent(cwDbName)}`)).rows || [];
    $('#cwHist').innerHTML = !h.length ? 'No window changes recorded yet.' :
      `<table><thead><tr><th>When</th><th>Who</th><th>Ticket</th><th>What</th></tr></thead><tbody>${h.map(x =>
        `<tr><td style="white-space:nowrap">${esc(x.EventAt)}</td><td>${esc(x.EventBy)}</td><td>${esc(x.Ticket) || '<span class="note">none</span>'}</td><td>${esc(x.Detail)}</td></tr>`).join('')}</tbody></table>`;
  } catch (e) { $('#cwHist').textContent = e.message; }
}
// open from a row's Change (db given) or from the instance card (db = null: first watched database, picker shown)
async function openWindowDialog(db) {
  if (!cur || !cur.ok) return;
  await loadWindows();
  const watchedDbs = Object.keys(winOf).sort((a, b) => a.localeCompare(b));
  $('#cwInst').textContent = `on ${cur.name}${cur.env ? ' (' + cur.env + ')' : ''}`;
  $('#cwProd').style.display = cur.env === 'Prod' ? 'block' : 'none';
  if (!watchedDbs.length) { show('#msg', `No database on ${cur.name} is watched yet: use Not Watched in the databases table first.`, false); return; }
  $('#cwDbSel').innerHTML = watchedDbs.map(d => `<option ${d === (db || watchedDbs[0]) ? 'selected' : ''}>${esc(d)}</option>`).join('');
  cwLoadDb(db || watchedDbs[0]);
  $('#cwModal').style.display = 'flex';
}
$('#cwDbSel').addEventListener('change', () => cwLoadDb($('#cwDbSel').value));
document.addEventListener('click', e => {
  const db = e.target.dataset && e.target.dataset.chwin; if (!db) return;
  e.preventDefault(); openWindowDialog(db);
});
$('#cwCancel').addEventListener('click', () => { $('#cwModal').style.display = 'none'; });
$('#cwSave').addEventListener('click', async () => {
  const ticket = null;   // no change ticket for a window: it is asked when work is queued
  const spec = { mask: [...document.querySelectorAll('#cwDays input:checked')].reduce((a, c) => a | (1 << Number(c.value)), 0),
                 start: $('#cwStart').value, end: $('#cwEnd').value,
                 allowRebuild: $('#cwAr').checked, allowReorg: $('#cwAo').checked, allowStats: $('#cwAs').checked, enabled: $('#cwEn').checked };
  if (!spec.mask) { show('#cwMsg', 'Choose at least one day.', false); return; }
  if (!spec.start || !spec.end || spec.start === spec.end) { show('#cwMsg', 'Give a start and an end that are not the same time.', false); return; }
  if (!(spec.allowRebuild || spec.allowReorg || spec.allowStats)) { show('#cwMsg', 'Allow at least one kind of work.', false); return; }
  if (cur.env === 'Prod' && !window.confirm(`PRODUCTION instance ${cur.name}: change the maintenance window of ${cwDbName}?`)) return;
  const b = $('#cwSave'); b.disabled = true;
  try {
    const r = await api(`/api/window/change?instance=${encodeURIComponent(cur.name)}`, { db: cwDbName, mode: 'set', ticket, edit: spec });
    $('#cwModal').style.display = 'none';
    show('#msg', r.result, true);
    await loadHealth(false);
  } catch (err) { show('#cwMsg', err.message, false); }
  b.disabled = false;
});

/* ------------------------------------------------ Not Watched -> watch dialog */
const DAYS = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
let wDbName = null, windows = [];
$('#wDays').innerHTML = DAYS.map((d, i) => `<label><input type="checkbox" value="${i}" ${i >= 5 ? 'checked' : ''}> ${d}</label>`).join('');
document.addEventListener('click', async e => {
  const db = e.target.dataset && e.target.dataset.watch; if (!db) return;
  wDbName = db;
  $('#wDb').textContent = db; $('#wInst').textContent = `on ${cur.name}${cur.env ? ' (' + cur.env + ')' : ''}`;
  $('#wProd').style.display = cur.env === 'Prod' ? 'block' : 'none';
  $('#wMsg').className = 'msg'; $('#wTicket').value = '';
  try {
    windows = (await api(`/api/windows?instance=${encodeURIComponent(cur.name)}`)).rows || [];
  } catch (err) { windows = []; }
  $('#wWin').innerHTML = windows.filter((w, i, a) => a.findIndex(x => x.Span === w.Span) === i)     // one choice per schedule
      .map(w => `<option value="${esc(w.WindowName)}">${esc(w.Span)}${w.IsEnabled ? '' : ' (disabled)'}</option>`).join('')
    + '<option value="__new">+ Another schedule...</option>';
  $('#wNew').style.display = windows.length ? 'none' : 'block';
  if (!windows.length) $('#wWin').value = '__new';
  $('#watchModal').style.display = 'flex';
});
$('#wWin').addEventListener('change', () => { $('#wNew').style.display = $('#wWin').value === '__new' ? 'block' : 'none'; });
$('#wCancel').addEventListener('click', () => { $('#watchModal').style.display = 'none'; });
$('#wSave').addEventListener('click', async () => {
  const body = { db: wDbName, window: $('#wWin').value, ticket: $('#wTicket').value.trim() || null };
  if (body.window === '__new') {
    const mask = [...document.querySelectorAll('#wDays input:checked')].reduce((a, c) => a | (1 << Number(c.value)), 0);
    body.newWindow = { name: $('#wName').value.trim(), mask, start: $('#wStart').value, end: $('#wEnd').value };
    if (!mask || !body.newWindow.start || !body.newWindow.end) { show('#wMsg', 'Give the window at least one day, a start and an end.', false); return; }
  }
  if (cur.env === 'Prod' && !window.confirm(`Start watching ${wDbName} on PRODUCTION instance ${cur.name}?`)) return;
  const b = $('#wSave'); b.disabled = true;
  try {
    const r = await api(`/api/watch?instance=${encodeURIComponent(cur.name)}`, body);
    $('#watchModal').style.display = 'none';
    show('#msg', r.result, true);
    await loadHealth(false);
  } catch (err) { show('#wMsg', err.message, false); }
  b.disabled = false;
});

/* tooltip on slices */
document.addEventListener('mousemove', e => {
  const t = e.target.closest('[data-tip]'), tip = $('#tip');
  if (!t) { tip.style.display = 'none'; return; }
  tip.textContent = t.dataset.tip; tip.style.display = 'block';
  tip.style.left = (e.clientX + 12) + 'px'; tip.style.top = (e.clientY + 12) + 'px';
});

/* click a pie: open the index page for this instance, filtered */
document.addEventListener('click', e => {
  const a = e.target.closest('a.rbtn[data-rep]'); if (!a) return;
  e.preventDefault(); vmcOpenReport(a.dataset.rep, cur && cur.name !== home ? cur.name : '');
});
function repLink(db) {
  const q = new URLSearchParams(); q.set('db', db);
  if (cur && cur.name !== home) q.set('instance', cur.name);
  return '/report?' + q.toString();
}
function link(cat, db) {
  const q = new URLSearchParams();
  if (cur && cur.name !== home) q.set('instance', cur.name);
  if (db) q.set('db', db);
  if (cat === 'Rebuild' || cat === 'Reorganize') q.set('cat', cat);
  if (cat === 'Statistics') q.set('focus', 'stats');
  return '/indexes' + (q.toString() ? '?' + q : '');
}
document.querySelectorAll('.pie').forEach(el => el.addEventListener('click', () => {
  if (!cur || !cur.ok) return;
  const cat = el.dataset.cat, rows = rowsShown();
  const key = cat === 'Rebuild' ? 'RebuildRed' : cat === 'Reorganize' ? 'ReorgRed' : 'StatsRed';
  // all databases: open the one with the most red in this category
  const db = $('#db').value || (rows.slice().sort((a, b) => (b[key] || 0) - (a[key] || 0))[0] || {}).DatabaseName;
  location.href = link(cat, db);
}));

/* live refresh of the pies and the databases list: every 60 s, with a counter and Refresh now (paused while a dialog is open) */
const LIVE_SEC = 60;
let liveNext = LIVE_SEC, liveAt = null, liveBusy = false;
const dialogOpen = () => [...document.querySelectorAll('.modal')].some(m => m.style.display === 'flex');
async function liveTick() {
  if (liveBusy || !cur || !cur.ok) { liveNext = LIVE_SEC; return; }
  liveBusy = true; $('#live').classList.add('busy'); $('#liveTxt').textContent = 'refreshing...';
  try { await loadHealth(false); liveAt = new Date(); } catch (e) { }
  liveBusy = false; $('#live').classList.remove('busy'); liveNext = LIVE_SEC; liveShow();
}
function liveShow() {
  if (liveBusy) return;
  const p = n => String(n).padStart(2, '0');
  $('#liveTxt').textContent = !cur || !cur.ok ? 'Live: refreshes every 60 s once an instance is open'
    : liveAt ? `Live: updated ${p(liveAt.getHours())}:${p(liveAt.getMinutes())}:${p(liveAt.getSeconds())} \u00B7 next refresh in ${liveNext} s`
    : `Live: refreshes every ${LIVE_SEC} s`;
}
setInterval(() => { if (liveBusy || dialogOpen()) return; liveNext -= 1; if (liveNext <= 0) liveTick(); else liveShow(); }, 1000);
$('#liveNow').addEventListener('click', () => liveTick());
const LQ = new URLSearchParams(location.search);
loadInstances(LQ.get('instance') || undefined).catch(err => show('#msg', err.message, false));
</script>
</body></html>
'@

# ------------------------------------------------------------------ the report dialog, shared by both pages
# "Open report" (index page) and "View Report" (landing page) open it: it names the instance and the database,
# asks how far back to go, checks /api/reportscope, and opens the report only when the period has data.
$reportDlg = @'
<style>
  .rpm { position:fixed; inset:0; background:rgba(15,23,42,.5); display:none; align-items:center; justify-content:center; z-index:60; }
  .rpbox { background:#fff; color:#0f172a; border-radius:12px; padding:22px 24px; width:560px; max-width:94vw; max-height:92vh; overflow-y:auto;
           box-shadow:0 20px 50px rgba(15,23,42,.35); font:14px/1.45 "Segoe UI", Arial, sans-serif; }
  .rpbox h3 { margin:0 0 12px; font-size:18px; }
  .rpmeta { display:grid; grid-template-columns:1fr 1fr; gap:8px; margin-bottom:14px; }
  .rpmeta div { background:#0f172a; border-radius:8px; padding:7px 11px; }
  .rpmeta span { display:block; font-size:11px; letter-spacing:.06em; text-transform:uppercase; color:#93c5fd; }
  .rpmeta b { display:block; color:#fff; font-weight:600; word-break:break-word; }
  .rplbl { font-weight:600; margin:2px 0 8px; }
  .rpchoices { display:flex; flex-wrap:wrap; gap:8px; }
  .rpbox .rpchoices label { display:inline-flex; flex-direction:row; margin:0; color:#0f172a; align-items:center; gap:6px; border:1px solid #cbd5e1; border-radius:999px; padding:5px 12px; cursor:pointer; font-size:13px; }
  .rpbox .rpchoices label:has(input:checked) { border-color:#2563eb; background:#eff6ff; color:#1e3a8a; font-weight:600; }
  .rpchoices input { margin:0; }
  .rpcustom { display:none; gap:10px; margin-top:10px; flex-wrap:wrap; }
  .rpbox .rpcustom label { display:flex; flex-direction:column; gap:3px; margin:0; font-size:12px; color:#64748b; }
  .rpbox .rpcustom input { width:auto; border:1px solid #cbd5e1; border-radius:6px; padding:5px 8px; font:inherit; color:#0f172a; }
  .rpstat { margin-top:14px; padding:10px 12px; border-radius:8px; font-size:13px; background:#f1f5f9; color:#334155; min-height:20px; }
  .rpstat.ok { background:#ecfdf5; color:#065f46; border:1px solid #a7f3d0; }
  .rpstat.warn { background:#fffbeb; color:#92400e; border:1px solid #fde68a; }
  .rpstat.none { background:#eff6ff; color:#1e3a8a; border:1px solid #bfdbfe; }
  .rpstat.bad { background:#fef2f2; color:#991b1b; border:1px solid #fecaca; }
  .rpstat button { margin-top:8px; }
  .rpact { display:flex; gap:10px; justify-content:flex-end; margin-top:16px; }
  .rpbox button { border:1px solid #cbd5e1; background:#fff; border-radius:8px; padding:7px 14px; font:inherit; font-weight:600; cursor:pointer; color:#0f172a; }
  .rpbox button.rpgo { background:#2563eb; border-color:#2563eb; color:#fff; }
  .rpbox button:disabled { opacity:.45; cursor:not-allowed; }
  @media (max-width:560px) { .rpmeta { grid-template-columns:1fr; } }
</style>
<div class="rpm" id="rpModal" role="dialog" aria-modal="true" aria-labelledby="rpTitle"><div class="rpbox">
  <h3 id="rpTitle">&#128196; Open the maintenance report</h3>
  <div class="rpmeta"><div><span>Instance</span><b id="rpInst"></b></div><div><span>Database</span><b id="rpDb"></b></div></div>
  <div id="rpAsk">
    <div class="rplbl">How far back do you want to go?</div>
    <div class="rpchoices" id="rpChoices"></div>
    <div class="rpcustom" id="rpCustom">
      <label>From <input type="datetime-local" id="rpFrom"></label>
      <label>To <input type="datetime-local" id="rpTo"></label>
    </div>
  </div>
  <div class="rpstat" id="rpStat"></div>
  <div class="rpact"><button id="rpBack">&larr; Back</button><button class="rpgo" id="rpGo" disabled>Open report</button></div>
</div></div>
<script>
(() => {
  const REPORT = '/report', SCOPE = '/api/reportscope';
  const g = id => document.getElementById(id);
  const e = s => String(s == null ? '' : s).replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
  const p2 = n => String(n).padStart(2, '0');
  const local = d => d.getFullYear() + '-' + p2(d.getMonth() + 1) + '-' + p2(d.getDate()) + 'T' + p2(d.getHours()) + ':' + p2(d.getMinutes());
  const nice = s => s ? String(s).replace('T', ' ').slice(0, 16) : '';
  let ctx = null, seq = 0, built = false;

  function pick() { const r = document.querySelector('input[name=rpPick]:checked'); return r ? r.value : 'all'; }
  function range() {
    const v = pick(), now = new Date();
    if (v === 'all') return { from: '', to: '', text: 'everything recorded' };
    if (v === 'custom') { const f = g('rpFrom').value, t = g('rpTo').value;
      return { from: f, to: t, text: (f ? nice(f) : 'the first record') + ' to ' + (t ? nice(t) : 'now') }; }
    const f = new Date(now.getTime() - Number(v) * 864e5);
    return { from: local(f), to: local(now), text: nice(local(f)) + ' to ' + nice(local(now)) };
  }
  function url(base, r) {
    const q = new URLSearchParams(); q.set('db', ctx.db);
    if (r.from) q.set('from', r.from); if (r.to) q.set('to', r.to); if (ctx.inst) q.set('instance', ctx.inst);
    return base + '?' + q.toString();
  }
  function stat(kind, html) { const s = g('rpStat'); s.className = 'rpstat' + (kind ? ' ' + kind : ''); s.innerHTML = html; }
  function build(presets, def) {
    const lbl = d => Number(d) === 1 ? 'Last 24 hours' : 'Last ' + d + ' days';
    const opts = presets.map(d => ({ v: String(d), t: lbl(d) })).concat([{ v: 'all', t: 'Everything recorded' }, { v: 'custom', t: 'Custom range' }]);
    g('rpChoices').innerHTML = opts.map(o => '<label><input type="radio" name="rpPick" value="' + e(o.v) + '"' + (o.v === String(def) ? ' checked' : '') + '>' + e(o.t) + '</label>').join('');
    if (!document.querySelector('input[name=rpPick]:checked')) document.querySelector('input[name=rpPick]').checked = true;
    built = true;
  }
  async function check() {
    const my = ++seq, r = range();
    g('rpGo').disabled = true;
    g('rpCustom').style.display = pick() === 'custom' ? 'flex' : 'none';
    if (pick() === 'custom' && r.from && r.to && r.from > r.to) { stat('warn', 'The period starts after it ends: choose a <b>From</b> that is before <b>To</b>.'); return; }
    stat('', 'Checking what VMC recorded for this period&hellip;');
    let d;
    try { const res = await fetch(url(SCOPE, r), { cache: 'no-store' }); d = await res.json(); if (!res.ok || d.error) throw new Error(d.error || res.statusText); }
    catch (x) { if (my === seq) stat('bad', 'Could not check the period: ' + e(x.message)); return; }
    if (my !== seq) return;
    g('rpInst').textContent = d.Instance || ctx.inst || '';
    if (!built) { build(d.Presets || [], d.DefaultDays); if (pick() !== 'all') return check(); }
    if (!d.AllItems) {
      g('rpAsk').style.display = 'none'; g('rpGo').style.display = 'none';
      stat('none', '&#9432; <b>There is no data to report.</b> VMC has not recorded any maintenance for <b>' + e(ctx.db) + '</b> on <b>' + e(d.Instance) +
        '</b> yet. Queue work from the index page; the report becomes available once items have run.');
      return;
    }
    g('rpAsk').style.display = ''; g('rpGo').style.display = '';
    if (!d.Items) {
      stat('warn', '&#9888; <b>No data for this period</b> (' + e(r.text) + '). Please choose another range.<br>Recorded work for <b>' + e(ctx.db) +
        '</b> runs from <b>' + e(nice(d.AllFirstAt)) + '</b> to <b>' + e(nice(d.AllLastAt)) + '</b>.<br><button id="rpUseAll">Use that range</button>');
      g('rpUseAll').onclick = () => {
        document.querySelector('input[name=rpPick][value=custom]').checked = true;
        g('rpFrom').value = String(d.AllFirstAt).replace(' ', 'T').slice(0, 16);
        const t = new Date(String(d.AllLastAt).replace(' ', 'T')); t.setMinutes(t.getMinutes() + 1);
        g('rpTo').value = local(t); check();
      };
      return;
    }
    stat('ok', '&#10003; <b>' + d.Items + ' item' + (d.Items === 1 ? '' : 's') + '</b> in this period (' + e(r.text) + '): ' + (d.Done || 0) + ' done &middot; ' +
      (d.Skipped || 0) + ' skipped &middot; ' + (d.Failed || 0) + ' failed &middot; ' + (d.Open || 0) + ' open.<br>Work in the period: ' +
      e(nice(d.FirstAt)) + ' to ' + e(nice(d.LastAt)) + '.');
    g('rpGo').disabled = false;
  }
  function close() { g('rpModal').style.display = 'none'; seq++; }
  window.vmcOpenReport = (db, inst) => {
    ctx = { db: db, inst: inst || '' };
    g('rpDb').textContent = db; g('rpInst').textContent = inst || '';
    g('rpAsk').style.display = ''; g('rpGo').style.display = '';
    g('rpModal').style.display = 'flex';
    if (!g('rpTo').value) { const n = new Date(); g('rpTo').value = local(n); g('rpFrom').value = local(new Date(n.getTime() - 7 * 864e5)); }
    check();
  };
  g('rpChoices').addEventListener('change', check);
  g('rpFrom').addEventListener('change', check);
  g('rpTo').addEventListener('change', check);
  g('rpBack').addEventListener('click', close);
  g('rpModal').addEventListener('click', ev => { if (ev.target.id === 'rpModal') close(); });
  document.addEventListener('keydown', ev => { if (ev.key === 'Escape' && g('rpModal').style.display === 'flex') close(); });
  g('rpGo').addEventListener('click', () => { if (g('rpGo').disabled) return; window.open(url(REPORT, range()), '_blank'); close(); });
})();
</script>
'@
$html = $html.Replace('</body></html>', $reportDlg + "`n</body></html>")
$landing = $landing.Replace('</body></html>', $reportDlg + "`n</body></html>")

# ------------------------------------------------------------------ port from config
try {
    [void](Invoke-VmcQuery -Sql @"
INSERT vmc.Config (ConfigKey, ConfigValue, DataType, Category, Description)
SELECT 'Page.Port', N'8765', 'int', 'Page', N'Local port of the VMC index selection page (VMC_Page.ps1). It listens on localhost only.'
WHERE NOT EXISTS (SELECT 1 FROM vmc.Config WHERE ConfigKey = 'Page.Port');
"@)
    if ($Port -eq 0) { $Port = [int](Invoke-VmcQuery -Sql "SELECT ConfigValue FROM vmc.Config WHERE ConfigKey = 'Page.Port';").Rows[0][0] }
    # the landing page needs Step 11 on the home instance; the home instance is always on its own list
    if ((Invoke-VmcQuery -Sql "SELECT OBJECT_ID(N'vmc.MonitoredInstance', N'U');").Rows[0][0] -is [DBNull] -or
        (Invoke-VmcQuery -Sql "SELECT vmc.fn_Config('Page.HomeListed');").Rows[0][0] -is [DBNull] -or
        (Invoke-VmcQuery -Sql "SELECT COL_LENGTH(N'vmc.MonitoredInstance', N'Environment');").Rows[0][0] -is [DBNull]) {
        throw 'Step 11 is missing or old on this instance: run VMC_Step11_Health.sql first.'
    }
    # first start only: put this instance on the list. If you remove it later it stays removed (Page.HomeListed = 1).
    [void](Invoke-VmcQuery -Params @{ '@n' = $SqlInstance } -Sql @"
UPDATE vmc.MonitoredInstance SET DisplayName = NULL WHERE DisplayName = N'Home (runs this page)';   -- old default label
IF ISNULL(vmc.fn_Config('Page.HomeListed'), N'0') <> N'1'
BEGIN
    IF NOT EXISTS (SELECT 1 FROM vmc.MonitoredInstance WHERE InstanceName = @n)
        INSERT vmc.MonitoredInstance (InstanceName) VALUES (@n);
    UPDATE vmc.Config SET ConfigValue = N'1' WHERE ConfigKey = 'Page.HomeListed';
END;
"@)
}
catch {
    Write-Host ("Cannot reach VLDBMaint on {0}: {1}" -f $SqlInstance, $_.Exception.Message) -ForegroundColor Red
    return
}

# ------------------------------------------------------------------ listener
$prefix = "http://localhost:$Port/"
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($prefix)
try { $listener.Start() }
catch {
    Write-Host ("Cannot listen on {0}: {1}" -f $prefix, $_.Exception.Message) -ForegroundColor Red
    Write-Host 'Run this window as Administrator, or choose another port with -Port.' -ForegroundColor Yellow
    return
}

Write-Host ''
Write-Host ("VMC index selection page: {0}" -f $prefix) -ForegroundColor Green
Write-Host ("SQL instance: {0}   (Ctrl+C or close this window to stop)" -f $SqlInstance)
Write-Host ''
if (-not $NoBrowser) { Start-Process $prefix }

try {
    while ($listener.IsListening) {
        $ar = $listener.BeginGetContext($null, $null)
        while (-not $ar.AsyncWaitHandle.WaitOne(500)) { }      # lets Ctrl+C stop the loop
        $ctx = $listener.EndGetContext($ar)
        $path = $ctx.Request.Url.AbsolutePath
        $method = $ctx.Request.HttpMethod
        $db = $ctx.Request.QueryString['db']
        Write-Host ("{0}  {1} {2}" -f (Get-Date -Format 'HH:mm:ss'), $method, $ctx.Request.Url.PathAndQuery)

        try {
            $script:curInst = $SqlInstance
            if ($path -notin '/', '/indexes', '/favicon.ico' -and $path -notlike '/api/instances*') {
                $script:curInst = Resolve-Instance $ctx.Request.QueryString['instance']
            }
            switch ("$method $path") {
                'GET /'        { Send-Response $ctx 200 'text/html; charset=utf-8' $landing }
                'GET /indexes' { Send-Response $ctx 200 'text/html; charset=utf-8' $html }
                'GET /favicon.ico' { Send-Response $ctx 204 'text/plain' '' }

                'GET /api/instances' {
                    $list = ConvertTo-Rows (Invoke-VmcQuery -Instance $SqlInstance -Sql @"
SELECT InstanceName, Environment, AddedBy, AddedAt FROM vmc.MonitoredInstance
ORDER BY CASE Environment WHEN 'Prod' THEN 1 WHEN 'QA' THEN 2 WHEN 'Dev' THEN 3 WHEN 'Lab' THEN 4 ELSE 5 END, InstanceName;
"@ -Params @{ '@home' = $SqlInstance })
                    $out = foreach ($i in $list) {
                        $t = Test-VmcInstance $i.InstanceName
                        [pscustomobject]@{ name = $i.InstanceName; env = $i.Environment; addedBy = $i.AddedBy; addedAt = $i.AddedAt
                                           home = ($i.InstanceName -eq $SqlInstance); ok = $t.ok; status = $t.status
                                           server = $t.server; version = $t.version; edition = $t.edition }
                    }
                    $days = [string](Invoke-VmcQuery -Instance $SqlInstance -Sql "SELECT vmc.fn_Config('Page.DefaultRangeDays');").Rows[0][0]
                    Send-Json $ctx ([pscustomobject]@{ home = $SqlInstance; defaultDays = $(if ($days) { [int]$days } else { 30 }); instances = @($out) })
                }

                'POST /api/instances' {
                    $body = Read-Body $ctx
                    $name = ([string]$body.name).Trim()
                    $envr = ([string]$body.env).Trim()
                    if ($name -notmatch '^[A-Za-z0-9_.\-]+(\\[A-Za-z0-9_$\-]+)?(,\d{1,5})?$') {
                        throw "'$name' is not a valid instance name. Use SERVER, SERVER\INSTANCE or SERVER,PORT."
                    }
                    if ($envr -notin 'Prod', 'QA', 'Dev', 'Lab') { throw 'Choose the environment: Prod, QA, Dev or Lab.' }
                    $exists = Invoke-VmcQuery -Instance $SqlInstance -Params @{ '@n' = $name } -Sql 'SELECT 1 FROM vmc.MonitoredInstance WHERE InstanceName = @n;'
                    if ($exists.Rows.Count) { throw "$name is already on the list." }
                    $t = Test-VmcInstance $name
                    [void](Invoke-VmcQuery -Instance $SqlInstance -Params @{ '@n' = $name; '@e' = $envr; '@st' = $t.status } -Sql @"
INSERT vmc.MonitoredInstance (InstanceName, Environment) VALUES (@n, @e);
INSERT vmc.AuditLog (Action, ObjectName, Detail)
VALUES ('InstanceAdded', @n, CONCAT(N'Added to the landing page list as ', @e, N'. Status when added: ', @st, N'.'));
"@)
                    $res = if ($t.ok) { "Added $name ($envr, SQL Server $($t.version)). VMC is ready there." }
                           else { "Added $name. Status: $($t.status). The pies fill once VMC is installed there (see the instructions on its card)." }
                    Send-Json $ctx ([pscustomobject]@{ result = $res; ok = $t.ok })
                }

                'POST /api/instances/env' {
                    $body = Read-Body $ctx
                    $name = [string]$body.name; $envr = [string]$body.env
                    if ($envr -notin 'Prod', 'QA', 'Dev', 'Lab') { throw 'Choose the environment: Prod, QA, Dev or Lab.' }
                    $r = Invoke-VmcQuery -Instance $SqlInstance -Params @{ '@n' = $name; '@e' = $envr } -Sql @"
DECLARE @old varchar(10) = (SELECT Environment FROM vmc.MonitoredInstance WHERE InstanceName = @n), @c int;
UPDATE vmc.MonitoredInstance SET Environment = @e WHERE InstanceName = @n;
SET @c = @@ROWCOUNT;
IF @c > 0
    INSERT vmc.AuditLog (Action, ObjectName, Detail)
    VALUES ('InstanceEnvironment', @n, CONCAT(N'Environment changed from ', ISNULL(@old, N'(not set)'), N' to ', @e, N'.'));
SELECT @c AS Changed;
"@
                    if ([int]$r.Rows[0].Changed -eq 0) { throw "$name is not on the list." }
                    Send-Json $ctx ([pscustomobject]@{ result = "$name is now marked $envr." })
                }

                'POST /api/instances/remove' {
                    $body = Read-Body $ctx
                    $name = [string]$body.name
                    $r = Invoke-VmcQuery -Instance $SqlInstance -Params @{ '@n' = $name } -Sql @"
DECLARE @c int;
DELETE vmc.MonitoredInstance WHERE InstanceName = @n;
SET @c = @@ROWCOUNT;
IF @c > 0
    INSERT vmc.AuditLog (Action, ObjectName, Detail)
    VALUES ('InstanceRemoved', @n, N'Removed from the landing page list only. Nothing on that instance was changed.');
SELECT @c AS Removed;
"@
                    if ([int]$r.Rows[0].Removed -eq 0) { throw "$name is not on the list." }
                    Send-Json $ctx ([pscustomobject]@{ result = "Removed $name from the list. Nothing on that instance was changed." })
                }

                'GET /api/windows' {
                    $r = Invoke-VmcQuery -Sql @"
SELECT w.WindowName, CAST(w.IsEnabled AS int) AS IsEnabled, CAST(w.DaysMask AS int) AS DaysMask,
       CONVERT(char(5), w.StartTime, 108) AS StartTime, CONVERT(char(5), w.EndTime, 108) AS EndTime,
       CAST(w.AllowRebuild AS int) AS AllowRebuild, CAST(w.AllowReorganize AS int) AS AllowReorganize, CAST(w.AllowStatistics AS int) AS AllowStatistics,
       (SELECT STRING_AGG(CAST(t.DatabaseName AS nvarchar(max)), N', ') WITHIN GROUP (ORDER BY t.DatabaseName)
        FROM vmc.TargetDatabase AS t WHERE t.WindowName = w.WindowName AND t.IsEnabled = 1) AS UsedBy,
       CONCAT(CASE WHEN w.DaysMask = 127 THEN N'every day'
                   ELSE STUFF(CONCAT(CASE WHEN w.DaysMask & 1  > 0 THEN N', Mon' END, CASE WHEN w.DaysMask & 2  > 0 THEN N', Tue' END,
                                     CASE WHEN w.DaysMask & 4  > 0 THEN N', Wed' END, CASE WHEN w.DaysMask & 8  > 0 THEN N', Thu' END,
                                     CASE WHEN w.DaysMask & 16 > 0 THEN N', Fri' END, CASE WHEN w.DaysMask & 32 > 0 THEN N', Sat' END,
                                     CASE WHEN w.DaysMask & 64 > 0 THEN N', Sun' END), 1, 2, N'') END,
              N', ', CONVERT(char(5), w.StartTime, 108), N' to ', CONVERT(char(5), w.EndTime, 108)) AS Span
FROM vmc.MaintenanceWindow AS w
ORDER BY w.IsEnabled DESC, w.WindowName;
"@
                    $d = Invoke-VmcQuery -Sql 'SELECT DatabaseName, WindowName FROM vmc.TargetDatabase WHERE IsEnabled = 1;'
                    Send-Json $ctx ([pscustomobject]@{ rows = (ConvertTo-Rows $r); dbs = (ConvertTo-Rows $d) })
                }

                'GET /api/window/history' {
                    # the last window changes for this database and for the window it uses (vmc.AuditLog)
                    $r = Invoke-VmcQuery -Params @{ '@db' = $db } -Sql @"
DECLARE @w varchar(50) = (SELECT WindowName FROM vmc.TargetDatabase WHERE DatabaseName = @db);
SELECT TOP (10) CONVERT(char(16), EventAt, 120) AS EventAt, EventBy, Action, ObjectName, ISNULL(Ticket, N'') AS Ticket, Detail
FROM vmc.AuditLog
WHERE Action IN ('WindowAssigned', 'WindowEdited', 'WindowCreated', 'DatabaseWatched')
  AND (ObjectName = @db OR ObjectName = @w)
ORDER BY AuditId DESC;
"@
                    Send-Json $ctx ([pscustomobject]@{ rows = (ConvertTo-Rows $r) })
                }

                'POST /api/window/change' {
                    # mode assign: give the database another window (an existing one, or a new one created here)
                    # mode edit:   change the days, hours and allowed work of the window the database uses (all its databases follow)
                    $body = Read-Body $ctx
                    $dbn  = [string]$body.db
                    $mode = [string]$body.mode
                    $tick = $(if ($body.ticket) { ([string]$body.ticket).Trim() } else { $null })
                    $curRow = Invoke-VmcQuery -Params @{ '@db' = $dbn } -Sql 'SELECT WindowName FROM vmc.TargetDatabase WHERE DatabaseName = @db AND IsEnabled = 1;'
                    if ($curRow.Rows.Count -eq 0) { throw "$dbn is not watched by VMC: watch it first." }
                    $oldWin = [string]$curRow.Rows[0][0]
                    $spanSql = @"
CONCAT(CASE WHEN w.DaysMask = 127 THEN N'every day'
            ELSE STUFF(CONCAT(CASE WHEN w.DaysMask & 1  > 0 THEN N', Mon' END, CASE WHEN w.DaysMask & 2  > 0 THEN N', Tue' END,
                              CASE WHEN w.DaysMask & 4  > 0 THEN N', Wed' END, CASE WHEN w.DaysMask & 8  > 0 THEN N', Thu' END,
                              CASE WHEN w.DaysMask & 16 > 0 THEN N', Fri' END, CASE WHEN w.DaysMask & 32 > 0 THEN N', Sat' END,
                              CASE WHEN w.DaysMask & 64 > 0 THEN N', Sun' END), 1, 2, N'') END,
       N', ', CONVERT(char(5), w.StartTime, 108), N' to ', CONVERT(char(5), w.EndTime, 108),
       N' (', CONCAT_WS(N'/', CASE WHEN w.AllowRebuild = 1 THEN N'rebuild' END, CASE WHEN w.AllowReorganize = 1 THEN N'reorganize' END,
                        CASE WHEN w.AllowStatistics = 1 THEN N'statistics' END), N')', CASE WHEN w.IsEnabled = 0 THEN N', DISABLED' END)
"@
                    if ($mode -eq 'assign') {
                        $win = [string]$body.window
                        if ($win -eq '__new') {
                            $nw = $body.newWindow
                            $wname = ([string]$nw.name).Trim()
                            if ($wname -notmatch '^[A-Za-z0-9_\-]{1,50}$') { throw 'Window name: letters, digits, - and _ only (50 at most).' }
                            $v = Test-WindowSpec $nw
                            [void](Invoke-VmcQuery -Params @{ '@w' = $wname; '@m' = $v.mask; '@s' = $v.start; '@e' = $v.end; '@ar' = $v.ar; '@ao' = $v.ao; '@as' = $v.as; '@t' = $tick } -Sql @"
IF EXISTS (SELECT 1 FROM vmc.MaintenanceWindow WHERE WindowName = @w)
    THROW 50211, N'A window with that name already exists: choose it from the list.', 1;
INSERT vmc.MaintenanceWindow (WindowName, DaysMask, StartTime, EndTime, AllowRebuild, AllowReorganize, AllowStatistics, Notes)
VALUES (@w, @m, CAST(@s AS time(0)), CAST(@e AS time(0)), @ar, @ao, @as, N'Created from the landing page.');
INSERT vmc.AuditLog (Action, ObjectName, Ticket, Detail)
SELECT 'WindowCreated', @w, @t, CONCAT(N'Maintenance window created from the landing page: ', $spanSql, N'.')
FROM vmc.MaintenanceWindow AS w WHERE w.WindowName = @w;
"@)
                            $win = $wname
                        }
                        if ($win -eq $oldWin) { throw "$dbn already uses $win." }
                        $r = Invoke-VmcQuery -Params @{ '@db' = $dbn; '@w' = $win; '@old' = $oldWin; '@t' = $tick } -Sql @"
IF NOT EXISTS (SELECT 1 FROM vmc.MaintenanceWindow WHERE WindowName = @w)
    THROW 50212, N'That maintenance window does not exist.', 1;
DECLARE @oldSpan nvarchar(400) = (SELECT $spanSql FROM vmc.MaintenanceWindow AS w WHERE w.WindowName = @old),
        @newSpan nvarchar(400) = (SELECT $spanSql FROM vmc.MaintenanceWindow AS w WHERE w.WindowName = @w);
UPDATE vmc.TargetDatabase SET WindowName = @w, ModifiedBy = SUSER_SNAME(), ModifiedAt = SYSDATETIME() WHERE DatabaseName = @db;
INSERT vmc.AuditLog (Action, ObjectName, Ticket, Detail)
VALUES ('WindowAssigned', @db, @t, CONCAT(N'Maintenance window changed from ', @old, N' (', @oldSpan, N') to ', @w, N' (', @newSpan, N').'));
"@
                        Send-Json $ctx ([pscustomobject]@{ result = "$dbn now uses window $win (was $oldWin). Queued rebuilds follow the new window at the runner's next check." })
                    }
                    elseif ($mode -eq 'set') {
                        # one schedule per database: if its window is shared with other databases, it gets a window of its own
                        # (named for it) so the others are never changed; if the window is its own, it is edited in place
                        $v = Test-WindowSpec $body.edit
                        $own = Get-DbWindowName $dbn
                        $r = Invoke-VmcQuery -Params @{ '@db' = $dbn; '@old' = $oldWin; '@own' = $own; '@m' = $v.mask; '@s' = $v.start; '@e' = $v.end;
                                                        '@ar' = $v.ar; '@ao' = $v.ao; '@as' = $v.as; '@en' = $v.en; '@t' = $tick } -Sql @"
SET XACT_ABORT ON;
BEGIN TRANSACTION;
DECLARE @oldSpan nvarchar(400) = (SELECT $spanSql FROM vmc.MaintenanceWindow AS w WHERE w.WindowName = @old);
DECLARE @shared int = (SELECT COUNT(*) FROM vmc.TargetDatabase WHERE WindowName = @old AND DatabaseName <> @db AND IsEnabled = 1);
DECLARE @w varchar(50) = CASE WHEN @shared = 0 THEN @old ELSE @own END;
IF EXISTS (SELECT 1 FROM vmc.MaintenanceWindow WHERE WindowName = @w)
    UPDATE vmc.MaintenanceWindow
    SET DaysMask = @m, StartTime = CAST(@s AS time(0)), EndTime = CAST(@e AS time(0)),
        AllowRebuild = @ar, AllowReorganize = @ao, AllowStatistics = @as, IsEnabled = @en,
        ModifiedBy = SUSER_SNAME(), ModifiedAt = SYSDATETIME()
    WHERE WindowName = @w;
ELSE
    INSERT vmc.MaintenanceWindow (WindowName, DaysMask, StartTime, EndTime, AllowRebuild, AllowReorganize, AllowStatistics, IsEnabled, Notes)
    VALUES (@w, @m, CAST(@s AS time(0)), CAST(@e AS time(0)), @ar, @ao, @as, @en, CONCAT(N'Window of ', @db, N' (set on the landing page).'));
IF @w <> @old
    UPDATE vmc.TargetDatabase SET WindowName = @w, ModifiedBy = SUSER_SNAME(), ModifiedAt = SYSDATETIME() WHERE DatabaseName = @db;
DECLARE @newSpan nvarchar(400) = (SELECT $spanSql FROM vmc.MaintenanceWindow AS w WHERE w.WindowName = @w);
INSERT vmc.AuditLog (Action, ObjectName, Ticket, Detail)
VALUES ('WindowAssigned', @db, @t, CONCAT(N'Maintenance window of ', @db, N' changed from ', @oldSpan, N' to ', @newSpan,
        CASE WHEN @w <> @old THEN CONCAT(N'. Its old window was shared with ', @shared, N' other database(s), which keep it unchanged') ELSE N'' END, N'.'));
COMMIT;
SELECT @newSpan AS NewSpan;
"@
                        Send-Json $ctx ([pscustomobject]@{ result = "$dbn now uses: $([string]$r.Rows[0].NewSpan). Queued rebuilds follow it at the runner's next check." })
                    }
                    elseif ($mode -eq 'edit') {
                        $v = Test-WindowSpec $body.edit
                        $r = Invoke-VmcQuery -Params @{ '@w' = $oldWin; '@m' = $v.mask; '@s' = $v.start; '@e' = $v.end; '@ar' = $v.ar; '@ao' = $v.ao; '@as' = $v.as; '@en' = $v.en; '@t' = $tick } -Sql @"
DECLARE @oldSpan nvarchar(400) = (SELECT $spanSql FROM vmc.MaintenanceWindow AS w WHERE w.WindowName = @w);
UPDATE vmc.MaintenanceWindow
SET DaysMask = @m, StartTime = CAST(@s AS time(0)), EndTime = CAST(@e AS time(0)),
    AllowRebuild = @ar, AllowReorganize = @ao, AllowStatistics = @as, IsEnabled = @en,
    ModifiedBy = SUSER_SNAME(), ModifiedAt = SYSDATETIME()
WHERE WindowName = @w;
DECLARE @newSpan nvarchar(400) = (SELECT $spanSql FROM vmc.MaintenanceWindow AS w WHERE w.WindowName = @w),
        @used nvarchar(max) = (SELECT STRING_AGG(CAST(DatabaseName AS nvarchar(max)), N', ') FROM vmc.TargetDatabase WHERE WindowName = @w AND IsEnabled = 1);
INSERT vmc.AuditLog (Action, ObjectName, Ticket, Detail)
VALUES ('WindowEdited', @w, @t, CONCAT(N'Window ', @w, N' changed from ', @oldSpan, N' to ', @newSpan, N'. Databases using it: ', ISNULL(@used, N'none'), N'.'));
SELECT ISNULL(@used, N'none') AS UsedBy;
"@
                        Send-Json $ctx ([pscustomobject]@{ result = "Window $oldWin changed. It applies to: $([string]$r.Rows[0].UsedBy)." })
                    }
                    else { throw 'Unknown change.' }
                }

                'POST /api/watch' {
                    $body = Read-Body $ctx
                    $dbn = [string]$body.db
                    $win = [string]$body.window
                    $tick = $(if ($body.ticket) { [string]$body.ticket } else { $null })
                    $nw = $body.newWindow
                    if ($win -eq '__new') {
                        $wname = ([string]$nw.name).Trim()
                        if (-not $wname) { $wname = Get-DbWindowName $dbn }     # windows are named for their database; the page shows only the schedule
                        if ($wname -notmatch '^[A-Za-z0-9_\-]{1,50}$') { throw 'Window name: letters, digits, - and _ only (50 at most).' }
                        $mask = [int]$nw.mask
                        if ($mask -lt 1 -or $mask -gt 127) { throw 'Choose at least one day.' }
                        if ([string]$nw.start -notmatch '^\d{2}:\d{2}$' -or [string]$nw.end -notmatch '^\d{2}:\d{2}$') { throw 'Start and end must be HH:MM.' }
                        [void](Invoke-VmcQuery -Params @{ '@w' = $wname; '@m' = $mask; '@s' = [string]$nw.start + ':00'; '@e' = [string]$nw.end + ':00'; '@t' = $tick } -Sql @"
IF EXISTS (SELECT 1 FROM vmc.MaintenanceWindow WHERE WindowName = @w)
    UPDATE vmc.MaintenanceWindow SET DaysMask = @m, StartTime = CAST(@s AS time(0)), EndTime = CAST(@e AS time(0)),
           ModifiedBy = SUSER_SNAME(), ModifiedAt = SYSDATETIME() WHERE WindowName = @w;
ELSE
    INSERT vmc.MaintenanceWindow (WindowName, DaysMask, StartTime, EndTime, Notes)
    VALUES (@w, @m, CAST(@s AS time(0)), CAST(@e AS time(0)), N'Created from the landing page.');
INSERT vmc.AuditLog (Action, ObjectName, Ticket, Detail)
VALUES ('WindowCreated', @w, @t, CONCAT(N'Maintenance window created from the landing page: days mask ', @m, N', ', @s, N' to ', @e, N'.'));
"@)
                        $win = $wname
                    }
                    $r = Invoke-VmcQuery -Params @{ '@db' = $dbn; '@w' = $win; '@t' = $tick } -Sql @"
IF NOT EXISTS (SELECT 1 FROM sys.databases WHERE name = @db AND database_id > 4 AND name <> N'VLDBMaint'
                                             AND state_desc = N'ONLINE' AND source_database_id IS NULL)
    THROW 50202, N'That database is not an online user database on this instance.', 1;
IF NOT EXISTS (SELECT 1 FROM vmc.MaintenanceWindow WHERE WindowName = @w)
    THROW 50203, N'That maintenance window does not exist.', 1;
IF EXISTS (SELECT 1 FROM vmc.TargetDatabase WHERE DatabaseName = @db)
    UPDATE vmc.TargetDatabase SET IsEnabled = 1, WindowName = @w, ModifiedBy = SUSER_SNAME(), ModifiedAt = SYSDATETIME()
    WHERE DatabaseName = @db;
ELSE
    INSERT vmc.TargetDatabase (DatabaseName, IsEnabled, WindowName, SpareFilegroupA, SpareFilegroupB, Notes)
    VALUES (@db, 1, @w, N'FG_Spare_A', N'FG_Spare_B', N'Watched from the landing page.');
INSERT vmc.AuditLog (Action, ObjectName, Ticket, Detail)
VALUES ('DatabaseWatched', @db, @t, CONCAT(N'Watched from the landing page; maintenance window ', @w, N'. Nothing runs until work is queued.'));
SELECT @w AS WindowName;
"@
                    Send-Json $ctx ([pscustomobject]@{ result = "$dbn is now watched (window $win). Open it and press Refresh capture to measure it; nothing runs until you queue work." })
                }

                'GET /api/window' {
                    $r = Invoke-VmcQuery -Params @{ '@db' = $db } -Sql @"
DECLARE @now datetime2(0) = SYSDATETIME();
DECLARE @today int = DATEDIFF(DAY, '19000101', CAST(@now AS date)) % 7;      -- 0 = Monday (same rule as the runner)
SELECT w.WindowName, CAST(w.DaysMask AS int) AS DaysMask,
       CONVERT(varchar(8), w.StartTime, 108) AS StartTime, CONVERT(varchar(8), w.EndTime, 108) AS EndTime,
       CAST(w.AllowRebuild AS int) AS AllowRebuild, CAST(w.AllowReorganize AS int) AS AllowReorganize,
       CAST(w.AllowStatistics AS int) AS AllowStatistics, CAST(w.IsEnabled AS int) AS IsEnabled,
       vmc.fn_WindowMinutesLeft(w.WindowName, @now) AS MinutesLeft,
       TRY_CONVERT(int, vmc.fn_Config('Queue.RunEveryMinutes')) AS RunEveryMinutes,
       ISNULL(TRY_CONVERT(int, vmc.fn_Config('Queue.ReorganizeNeedsWindow')), 1) AS ReorgNeedsWindow,
       ISNULL(TRY_CONVERT(int, vmc.fn_Config('Queue.StatisticsNeedWindow')), 1) AS StatsNeedWindow,
       ISNULL(TRY_CONVERT(int, vmc.fn_Config('Queue.StartJobOnRequest')), 0) AS StartJobOnRequest,
       ISNULL(vmc.fn_Config('Page.TicketPrefix'), N'CHG-') AS TicketPrefix,
       (SELECT TOP (1) FORMAT(DATEADD(SECOND, DATEDIFF(SECOND, CAST('00:00:00' AS time(0)), w.StartTime), DATEADD(DAY, n.n, CAST(CAST(@now AS date) AS datetime2(0)))), 'ddd dd MMM HH:mm')
        FROM (VALUES (0), (1), (2), (3), (4), (5), (6), (7)) AS n (n)
        WHERE w.DaysMask & POWER(2, (@today + n.n) % 7) > 0
          AND DATEADD(SECOND, DATEDIFF(SECOND, CAST('00:00:00' AS time(0)), w.StartTime), DATEADD(DAY, n.n, CAST(CAST(@now AS date) AS datetime2(0)))) > @now
        ORDER BY n.n) AS NextStart
FROM vmc.TargetDatabase AS t
JOIN vmc.MaintenanceWindow AS w ON w.WindowName = t.WindowName
WHERE t.DatabaseName = @db;
"@
                    $o = ConvertTo-Rows $r
                    Send-Json $ctx $(if ($o.Count) { $o[0] } else { [pscustomobject]@{ WindowName = $null } })
                }

                'GET /api/instance' {
                    $r = Invoke-VmcQuery -Instance $SqlInstance -Params @{ '@n' = $script:curInst } -Sql 'SELECT Environment FROM vmc.MonitoredInstance WHERE InstanceName = @n;'
                    $e = if ($r.Rows.Count -and -not ($r.Rows[0][0] -is [DBNull])) { [string]$r.Rows[0][0] } else { $null }
                    Send-Json $ctx ([pscustomobject]@{ name = $script:curInst; env = $e })
                }

                'GET /api/health' {
                    $d = 0; [void][int]::TryParse([string]$ctx.Request.QueryString['days'], [ref]$d)
                    $r = Invoke-VmcQuery -Timeout 120 -Params @{ '@days' = $(if ($d -gt 0) { $d } else { $null }) } -Sql 'EXEC vmc.usp_HealthSummary @Days = @days;'
                    # every database the login can see, with the reason it is or is not listed (the page explains an empty instance)
                    $found = Invoke-VmcQuery -Sql @"
SELECT d.name AS DatabaseName, d.state_desc AS State,
       CASE WHEN d.database_id <= 4 THEN 'system'
            WHEN d.name = N'VLDBMaint' THEN 'engine'
            WHEN d.source_database_id IS NOT NULL THEN 'snapshot'
            WHEN d.state_desc <> N'ONLINE' THEN 'state'
            ELSE 'listed' END AS Reason
FROM sys.databases AS d
ORDER BY d.database_id;
"@
                    # queued work runs through SQL Server Agent jobs: say so when Agent cannot run them
                    $ax = (Invoke-VmcQuery -Sql "SELECT CAST(value_in_use AS int) FROM sys.configurations WHERE name = N'Agent XPs';").Rows
                    $agentXps = if ($ax.Count -and -not ($ax[0][0] -is [DBNull])) { [int]$ax[0][0] } else { $null }
                    Send-Json $ctx ([pscustomobject]@{ instance = $script:curInst; rows = (ConvertTo-Rows $r); found = (ConvertTo-Rows $found); agentXps = $agentXps })
                }

                'GET /api/databases' {
                    Send-Json $ctx (ConvertTo-Rows (Invoke-VmcQuery -Sql @"
SELECT d.name AS DatabaseName, CASE WHEN t.IsEnabled = 1 THEN 1 ELSE 0 END AS IsWatched
FROM sys.databases AS d
LEFT JOIN vmc.TargetDatabase AS t ON t.DatabaseName = d.name COLLATE DATABASE_DEFAULT
WHERE d.database_id > 4 AND d.name <> N'VLDBMaint' AND d.state_desc = N'ONLINE' AND d.source_database_id IS NULL
ORDER BY CASE WHEN t.IsEnabled = 1 THEN 0 ELSE 1 END, d.name;
"@))
                }

                'GET /api/indexes' {
                    $rowsDt = Invoke-VmcQuery -Params @{ '@db' = $db } -Sql @"
SELECT c.SchemaName, c.TableName, c.IndexName, c.IndexType, c.PartitionNumber, c.PartitionCount, c.Filegroup, c.DataSpaceType,
       c.[RowCount], c.PageCount, c.SizeMB, c.AvgFragmentationPct, c.AvgPageDensityPct, c.PredictedRebuiltMB, c.IsQueued,
       lm.LastAction, lm.LastAt, st.LastUpdated AS StatsUpdated, st.SamplePct AS StatsSamplePct,
       rb.LastRebuildAt, rb.Ticket AS LastRebuildTicket, ro.LastReorgAt, ro.Ticket AS LastReorgTicket, oq.QueueStatus, oq.QueueAct,
       ao.AfterAt, ao.AfterFrag, ao.AfterDens, ao.AfterSizeMB
FROM vmc.vw_IndexCandidate AS c
OUTER APPLY (SELECT TOP (1) q.EndedAt AS AfterAt, o.AfterFragmentationPct AS AfterFrag, o.AfterPageDensityPct AS AfterDens, o.AfterSizeMB
             FROM vmc.QueueItem AS q
             JOIN vmc.ItemOutcome AS o ON o.QueueItemId = q.QueueItemId
             WHERE q.DatabaseName = c.DatabaseName AND q.ItemType = 'Index' AND q.SchemaName = c.SchemaName
               AND q.TableName = c.TableName AND q.IndexName = c.IndexName AND q.Status = 'Done'
               AND o.AfterCaptureRunId IS NOT NULL AND q.PartitionNumber IS NULL
             ORDER BY q.EndedAt DESC) AS ao
OUTER APPLY (SELECT TOP (1) p.EndedAt AS LastRebuildAt, (SELECT TOP (1) a.Ticket FROM vmc.AuditLog AS a WHERE a.QueueItemId = q.QueueItemId AND a.Ticket IS NOT NULL ORDER BY a.AuditId) AS Ticket
             FROM vmc.QueuePhase AS p
             JOIN vmc.QueueItem AS q ON q.QueueItemId = p.QueueItemId
             WHERE q.DatabaseName = c.DatabaseName AND q.ItemType = 'Index' AND q.SchemaName = c.SchemaName
               AND q.TableName = c.TableName AND q.IndexName = c.IndexName AND p.Status = 'Done'
               AND p.PhaseName IN ('Move', 'Return', 'Rebuild', 'Resume')
               AND (p.PartitionNumber IS NULL OR p.PartitionNumber = c.PartitionNumber)
             ORDER BY p.EndedAt DESC) AS rb
OUTER APPLY (SELECT TOP (1) p.EndedAt AS LastReorgAt, (SELECT TOP (1) a.Ticket FROM vmc.AuditLog AS a WHERE a.QueueItemId = q.QueueItemId AND a.Ticket IS NOT NULL ORDER BY a.AuditId) AS Ticket
             FROM vmc.QueuePhase AS p
             JOIN vmc.QueueItem AS q ON q.QueueItemId = p.QueueItemId
             WHERE q.DatabaseName = c.DatabaseName AND q.ItemType = 'Index' AND q.SchemaName = c.SchemaName
               AND q.TableName = c.TableName AND q.IndexName = c.IndexName AND p.Status = 'Done'
               AND p.PhaseName = 'Reorganize'
               AND (p.PartitionNumber IS NULL OR p.PartitionNumber = c.PartitionNumber)
             ORDER BY p.EndedAt DESC) AS ro
OUTER APPLY (SELECT TOP (1) q.Status AS QueueStatus,
                    CASE WHEN q.Method = 'Reorganize' OR (q.Method IS NULL AND q.RequestedAction = 'Reorganize') THEN 'Reorganize'
                         WHEN q.Method IN ('InPlace', 'SpareFilegroup', 'PartitionByPartition') OR (q.Method IS NULL AND q.RequestedAction = 'Rebuild') THEN 'Rebuild'
                    END AS QueueAct
             FROM vmc.QueueItem AS q
             WHERE q.DatabaseName = c.DatabaseName AND q.ItemType = 'Index' AND q.SchemaName = c.SchemaName
               AND q.TableName = c.TableName AND q.IndexName = c.IndexName
               AND (q.PartitionNumber IS NULL OR q.PartitionNumber = c.PartitionNumber)
               AND q.Status IN ('Queued', 'Planned', 'Running', 'Paused')
             ORDER BY q.QueueItemId DESC) AS oq
OUTER APPLY (SELECT TOP (1)
                    CASE WHEN p.PhaseName IN ('Move', 'Return') THEN CONCAT(N'Rebuilt (moved to ', p.ToFilegroup, N')')
                         WHEN p.PhaseName = 'Reorganize' THEN N'Reorganized'
                         ELSE N'Rebuilt' END AS LastAction,
                    p.EndedAt AS LastAt
             FROM vmc.QueuePhase AS p
             JOIN vmc.QueueItem AS q ON q.QueueItemId = p.QueueItemId
             WHERE q.DatabaseName = c.DatabaseName AND q.ItemType = 'Index' AND q.SchemaName = c.SchemaName
               AND q.TableName = c.TableName AND q.IndexName = c.IndexName
               AND p.Status = 'Done' AND p.PhaseName IN ('Move', 'Return', 'Rebuild', 'Resume', 'Reorganize')
               AND (p.PartitionNumber IS NULL OR p.PartitionNumber = c.PartitionNumber)
             ORDER BY p.EndedAt DESC) AS lm
OUTER APPLY (SELECT TOP (1) s.LastUpdated, s.SamplePct FROM vmc.StatsSnapshot AS s
             WHERE s.CaptureRunId = c.CaptureRunId AND s.SchemaName = c.SchemaName
               AND s.TableName = c.TableName AND s.StatsName = c.IndexName) AS st
WHERE c.DatabaseName = @db;
"@
                    $thDt = Invoke-VmcQuery -Sql @"
SELECT TRY_CONVERT(float, vmc.fn_Config('Plan.ReorganizeFragmentationPct')) AS ReorgFrag,
       TRY_CONVERT(float, vmc.fn_Config('Plan.RebuildFragmentationPct'))   AS RebuildFrag,
       TRY_CONVERT(float, vmc.fn_Config('Plan.RebuildPageDensityPct'))     AS RebuildDens,
       TRY_CONVERT(bigint, vmc.fn_Config('Capture.MinPageCount'))         AS MinPages;
"@
                    # measured speed on this database: GB maintained per second of work (Done and Paused phases)
                    $rateDt = Invoke-VmcQuery -Params @{ '@db' = $db } -Sql @"
SELECT CASE WHEN q.Method = 'Reorganize' THEN 'Reorganize' ELSE 'Rebuild' END AS Category,
       SUM(o.BeforeSizeMB) AS MB, SUM(w.Sec) AS Sec, COUNT(*) AS Runs
FROM vmc.QueueItem AS q
JOIN vmc.ItemOutcome AS o ON o.QueueItemId = q.QueueItemId
CROSS APPLY (SELECT SUM(p.DurationSec) AS Sec FROM vmc.QueuePhase AS p
             WHERE p.QueueItemId = q.QueueItemId AND p.Status IN ('Done', 'Paused')) AS w
WHERE q.DatabaseName = @db AND q.ItemType = 'Index' AND q.Status = 'Done'
  AND q.Method IN ('InPlace', 'SpareFilegroup', 'PartitionByPartition', 'Reorganize')
  AND w.Sec > 0 AND o.BeforeSizeMB > 0
GROUP BY CASE WHEN q.Method = 'Reorganize' THEN 'Reorganize' ELSE 'Rebuild' END;
"@
                    $capDt = Invoke-VmcQuery -Params @{ '@db' = $db } -Sql @"
SELECT TOP (1) c.CaptureRunId, c.EndedAt,
       CASE WHEN EXISTS (SELECT 1 FROM vmc.QueueItem AS q
                         WHERE q.DatabaseName = @db AND q.ItemType = 'Index' AND q.Status = 'Done' AND q.EndedAt > c.EndedAt)
            THEN 1 ELSE 0 END AS Stale
FROM vmc.CaptureRun AS c
WHERE c.DatabaseName = @db AND c.Status = 'Done' AND c.Purpose IN ('Plan', 'Adhoc') ORDER BY c.CaptureRunId DESC;
"@
                    $cap = ConvertTo-Rows $capDt
                    Send-Json $ctx ([pscustomobject]@{
                        capture    = $(if ($cap.Count) { $cap[0] } else { $null })
                        thresholds = (ConvertTo-Rows $thDt)[0]
                        rates      = (ConvertTo-Rows $rateDt)
                        rows       = (ConvertTo-Rows $rowsDt) })
                }

                'GET /api/queue' {
                    $qf = [string]$ctx.Request.QueryString['from']; $qt = [string]$ctx.Request.QueryString['to']
                    Send-Json $ctx (ConvertTo-Rows (Invoke-VmcQuery -Params @{ '@db' = $db; '@from' = $qf; '@to' = $qt } -Sql @"
SELECT TOP (500) p.QueueItemId, p.ItemType, p.TableName, p.ObjectName, p.PartitionNumber, p.Status, p.Method, p.Resumable, p.TempdbSort,
       p.FromFilegroup, p.ToFilegroup, p.PredictedCopyGB, p.RequestedBy, p.RequestedAt, p.RequestSource, p.RequestedAction,
       q.StartedAt, q.EndedAt, (SELECT TOP (1) a.Ticket FROM vmc.AuditLog AS a WHERE a.QueueItemId = q.QueueItemId AND a.Ticket IS NOT NULL ORDER BY a.AuditId) AS Ticket,
       (SELECT SUM(ph.DurationSec) FROM vmc.QueuePhase AS ph WHERE ph.QueueItemId = q.QueueItemId AND ph.Status IN ('Done', 'Paused')) AS WorkSec,
       CASE WHEN q.Status IN ('Skipped', 'Failed', 'Paused', 'Cancelled') OR (q.Status = 'Planned' AND q.StatusReason IS NOT NULL)
            THEN q.StatusReason ELSE p.MethodReason END AS Why,
       pr.PercentComplete, pr.Source AS ProgressSource, CAST(pr.IsEstimate AS int) AS IsEstimate, pr.PhaseSec
FROM vmc.vw_Plan AS p
JOIN vmc.QueueItem AS q ON q.QueueItemId = p.QueueItemId
OUTER APPLY (SELECT TOP (1) s.PercentComplete, s.Source, s.IsEstimate, DATEDIFF(SECOND, ph.StartedAt, SYSDATETIME()) AS PhaseSec
             FROM vmc.QueuePhase AS ph JOIN vmc.ProgressSample AS s ON s.PhaseId = ph.PhaseId
             WHERE ph.QueueItemId = q.QueueItemId AND ph.Status = 'Running' AND q.Status = 'Running'
             ORDER BY s.SampleId DESC) AS pr
WHERE p.DatabaseName = @db
  AND (   q.Status IN ('Queued', 'Planned', 'Running', 'Paused')
       OR (    ISNULL(q.EndedAt, SYSDATETIME()) >= ISNULL(TRY_CONVERT(datetime2(0), @from), DATEADD(DAY, -90, SYSDATETIME()))
           AND ISNULL(q.StartedAt, q.RequestedAt)  <= ISNULL(TRY_CONVERT(datetime2(0), @to), SYSDATETIME())))
ORDER BY p.QueueItemId DESC;
"@))
                }

                'POST /api/request' {
                    $body = Read-Body $ctx
                    if ((Get-InstanceEnv) -eq 'Prod' -and -not ([string]$body.ticket).Trim()) { throw 'This is a production instance: a change ticket is required to queue work.' }
                    $results = New-Object System.Collections.Generic.List[object]
                    $action = if ($body.action) { [string]$body.action } else { 'Auto' }
                    if ($action -notin 'Auto', 'Rebuild', 'Reorganize', 'Statistics') { throw "Unknown action '$action'." }
                    $seenStats = @{}
                    foreach ($it in @($body.items)) {
                        $msgs = New-Object System.Collections.Generic.List[string]
                        $obj = '{0}.{1}.{2}{3}' -f $it.schema, $it.table, $it.index, $(if ($null -ne $it.partition) { " (partition $($it.partition))" } else { '' })
                        try {
                            if ($action -eq 'Statistics') {
                                # the index's own statistic (same name); one per index even if partitions were ticked
                                $sk = '{0}|{1}|{2}' -f $it.schema, $it.table, $it.index
                                if ($seenStats.ContainsKey($sk)) { continue }
                                $seenStats[$sk] = 1
                                $obj = '{0}.{1}.{2} (statistic)' -f $it.schema, $it.table, $it.index
                                $r = Invoke-VmcQuery -Messages $msgs -Params @{
                                        '@db' = [string]$body.db; '@s' = [string]$it.schema; '@t' = [string]$it.table; '@n' = [string]$it.index
                                        '@ticket' = $(if ($body.ticket) { [string]$body.ticket } else { $null }) } -Sql @"
DECLARE @id int;
EXEC vmc.usp_RequestStatistics @DatabaseName = @db, @SchemaName = @s, @TableName = @t, @StatsName = @n,
     @RequestSource = 'Page', @Ticket = @ticket, @QueueItemId = @id OUTPUT;
SELECT @id AS QueueItemId;
"@
                            }
                            else {
                                $r = Invoke-VmcQuery -Messages $msgs -Params @{
                                        '@db' = [string]$body.db; '@s' = [string]$it.schema; '@t' = [string]$it.table; '@i' = [string]$it.index
                                        '@p' = $(if ($null -ne $it.partition) { [int]$it.partition } else { $null })
                                        '@a' = $action
                                        '@ticket' = $(if ($body.ticket) { [string]$body.ticket } else { $null }) } -Sql @"
DECLARE @id int;
EXEC vmc.usp_RequestIndex @DatabaseName = @db, @SchemaName = @s, @TableName = @t, @IndexName = @i,
     @PartitionNumber = @p, @Action = @a, @RequestSource = 'Page', @Ticket = @ticket, @QueueItemId = @id OUTPUT;
SELECT @id AS QueueItemId;
"@
                            }
                            $id = $r.Rows[0].QueueItemId
                            $res = if ($msgs.Count) { $msgs -join ' ' } else { "queued as item $id, action $action (who: you, when: now)" }
                        }
                        catch { $res = 'refused: ' + $_.Exception.InnerException.Message; if (-not $_.Exception.InnerException) { $res = 'refused: ' + $_.Exception.Message } }
                        $results.Add([pscustomobject]@{ object = $obj; result = $res })
                    }
                    $jobNote = $null
                    if (@($results | Where-Object { $_.result -like 'queued as item*' }).Count) {
                        try { $jobNote = Get-JobNote (Start-VmcRunQueue) } catch { $jobNote = Get-JobNote ('error: ' + $_.Exception.Message) }
                    }
                    Send-Json $ctx ([pscustomobject]@{ results = $results; job = $jobNote })
                }

                'GET /api/stats' {
                    $rowsDt = Invoke-VmcQuery -Params @{ '@db' = $db } -Sql @"
SELECT SchemaName, TableName, StatsName, CAST(IsIndexStatistic AS int) AS IsIndexStatistic, CAST(IsAutoCreated AS int) AS IsAutoCreated,
       LastUpdated, AgeDays, [Rows], RowsSampled, SamplePct, ModificationCounter, ModificationPct, TableRows, CAST(IsQueued AS int) AS IsQueued,
       (SELECT MAX(p.EndedAt) FROM vmc.QueuePhase AS p JOIN vmc.QueueItem AS q ON q.QueueItemId = p.QueueItemId
        WHERE q.DatabaseName = s.DatabaseName AND q.ItemType = 'Statistics' AND q.SchemaName = s.SchemaName
          AND q.TableName = s.TableName AND q.StatsName = s.StatsName AND p.Status = 'Done') AS LastVmcUpdate,
       (SELECT TOP (1) (SELECT TOP (1) a.Ticket FROM vmc.AuditLog AS a WHERE a.QueueItemId = q.QueueItemId AND a.Ticket IS NOT NULL ORDER BY a.AuditId) FROM vmc.QueuePhase AS p JOIN vmc.QueueItem AS q ON q.QueueItemId = p.QueueItemId
        WHERE q.DatabaseName = s.DatabaseName AND q.ItemType = 'Statistics' AND q.SchemaName = s.SchemaName
          AND q.TableName = s.TableName AND q.StatsName = s.StatsName AND p.Status = 'Done' ORDER BY p.EndedAt DESC) AS LastVmcTicket,
       (SELECT TOP (1) q.Status FROM vmc.QueueItem AS q
        WHERE q.DatabaseName = s.DatabaseName AND q.ItemType = 'Statistics' AND q.SchemaName = s.SchemaName
          AND q.TableName = s.TableName AND q.StatsName = s.StatsName AND q.Status IN ('Queued', 'Planned', 'Running', 'Paused')
        ORDER BY q.QueueItemId DESC) AS QueueStatus
FROM vmc.vw_StatsCandidate AS s
WHERE s.DatabaseName = @db;
"@
                    $thDt = Invoke-VmcQuery -Sql @"
SELECT TRY_CONVERT(float, vmc.fn_Config('Stats.MinModifications')) AS MinMods,
       TRY_CONVERT(float, vmc.fn_Config('Stats.ModificationPct'))  AS ModPct,
       TRY_CONVERT(int,   vmc.fn_Config('Stats.MaxAgeDays'))       AS MaxAgeDays,
       TRY_CONVERT(int,   vmc.fn_Config('Stats.SamplePercent'))    AS Sample,
       TRY_CONVERT(int,   vmc.fn_Config('Page.DefaultRangeDays'))  AS RangeDays;
"@
                    Send-Json $ctx ([pscustomobject]@{ thresholds = (ConvertTo-Rows $thDt)[0]; rows = (ConvertTo-Rows $rowsDt) })
                }

                'POST /api/kick' {
                    # the page saw a rebuild waiting while its window is open: start the Run queue job now
                    # instead of waiting for its next scheduled check (it does nothing if the job is already running)
                    $st = Start-VmcRunQueue
                    Send-Json $ctx ([pscustomobject]@{ job = $st })
                }

                'POST /api/requeststats' {
                    $body = Read-Body $ctx
                    if ((Get-InstanceEnv) -eq 'Prod' -and -not ([string]$body.ticket).Trim()) { throw 'This is a production instance: a change ticket is required to queue work.' }
                    $results = New-Object System.Collections.Generic.List[object]
                    foreach ($it in @($body.items)) {
                        $msgs = New-Object System.Collections.Generic.List[string]
                        $obj = '{0}.{1}.{2} (statistic)' -f $it.schema, $it.table, $it.stat
                        try {
                            $r = Invoke-VmcQuery -Messages $msgs -Params @{
                                    '@db' = [string]$body.db; '@s' = [string]$it.schema; '@t' = [string]$it.table; '@n' = [string]$it.stat
                                    '@ticket' = $(if ($body.ticket) { [string]$body.ticket } else { $null }) } -Sql @"
DECLARE @id int;
EXEC vmc.usp_RequestStatistics @DatabaseName = @db, @SchemaName = @s, @TableName = @t, @StatsName = @n,
     @RequestSource = 'Page', @Ticket = @ticket, @QueueItemId = @id OUTPUT;
SELECT @id AS QueueItemId;
"@
                            $id = $r.Rows[0].QueueItemId
                            $res = if ($msgs.Count) { $msgs -join ' ' } else { "queued as item $id (who: you, when: now)" }
                        }
                        catch { $res = 'refused: ' + $(if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }) }
                        $results.Add([pscustomobject]@{ object = $obj; result = $res })
                    }
                    $jobNote = $null
                    if (@($results | Where-Object { $_.result -like 'queued as item*' }).Count) {
                        try { $jobNote = Get-JobNote (Start-VmcRunQueue) } catch { $jobNote = Get-JobNote ('error: ' + $_.Exception.Message) }
                    }
                    Send-Json $ctx ([pscustomobject]@{ results = $results; job = $jobNote })
                }

                'POST /api/capture' {
                    $body = Read-Body $ctx
                    $r = Invoke-VmcQuery -Timeout 900 -Params @{ '@db' = [string]$body.db } -Sql @"
DECLARE @id int;
EXEC vmc.usp_Capture @DatabaseName = @db, @Purpose = 'Adhoc', @CaptureRunId = @id OUTPUT;
SELECT CaptureRunId, IndexRows, StatsRows, DATEDIFF(SECOND, StartedAt, EndedAt) AS Seconds FROM vmc.CaptureRun WHERE CaptureRunId = @id;
"@
                    Send-Json $ctx (ConvertTo-Rows $r)[0]
                }

                'GET /api/reportscope' {
                    # how much recorded work the database has in the period (the report dialog checks it before opening the report)
                    if ((Invoke-VmcQuery -Sql "SELECT OBJECT_ID(N'vmc.usp_ReportScope', N'P');").Rows[0][0] -is [DBNull]) {
                        throw 'The report period needs the latest Step 9 on this instance: run VMC_Step9_Report.sql, then try again.'
                    }
                    $rf = ConvertTo-PeriodDate ([string]$ctx.Request.QueryString['from']) 'From'
                    $rt = ConvertTo-PeriodDate ([string]$ctx.Request.QueryString['to']) 'To'
                    $sc = Invoke-VmcQuery -Params @{ '@db' = $db; '@f' = $rf; '@t' = $rt } -Sql 'EXEC vmc.usp_ReportScope @DatabaseName = @db, @From = @f, @To = @t;'
                    $row = (ConvertTo-Rows $sc)[0]
                    $cfg = (Invoke-VmcQuery -Sql "SELECT vmc.fn_Config('Report.DefaultLookbackDays') AS d, vmc.fn_Config('Report.LookbackPresetsDays') AS p;").Rows[0]
                    if ($cfg['d'] -is [DBNull] -or $cfg['p'] -is [DBNull]) { throw 'vmc.Config has no Report.DefaultLookbackDays / Report.LookbackPresetsDays: run VMC_Step9_Report.sql.' }
                    $presets = @(([string]$cfg['p']).Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ })
                    Send-Json $ctx ([pscustomobject]@{
                        Instance = $script:curInst; Database = $db
                        Items = [int]$row.Items; Done = [int]$row.Done; Skipped = [int]$row.Skipped; Failed = [int]$row.Failed; Open = [int]$row.Open
                        FirstAt = $row.FirstAt; LastAt = $row.LastAt
                        AllItems = [int]$row.AllItems; AllFirstAt = $row.AllFirstAt; AllLastAt = $row.AllLastAt
                        Presets = $presets; DefaultDays = [int]$cfg['d'] })
                }

                'GET /report' {
                    # the period comes from the report dialog; with no work in it, vmc.usp_Report returns a short "no data" page
                    $rf = ConvertTo-PeriodDate ([string]$ctx.Request.QueryString['from']) 'From'
                    $rt = ConvertTo-PeriodDate ([string]$ctx.Request.QueryString['to']) 'To'
                    $r = Invoke-VmcQuery -Timeout 300 -Params @{ '@db' = $db; '@f' = $rf; '@t' = $rt; '@inst' = $script:curInst } -Sql 'EXEC vmc.usp_Report @DatabaseName = @db, @From = @f, @To = @t, @InstanceLabel = @inst;'
                    Send-Response $ctx 200 'text/html; charset=utf-8' ([string]$r.Rows[0][0])
                }

                default { Send-Json $ctx ([pscustomobject]@{ error = "Not found: $method $path" }) 404 }
            }
        }
        catch {
            $m = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
            Write-Host ("   error: {0}" -f $m) -ForegroundColor Red
            try { Send-Json $ctx ([pscustomobject]@{ error = $m }) 500 } catch { }
        }
    }
}
finally {
    $listener.Stop()
    $listener.Close()
    Write-Host 'Page stopped.'
}
