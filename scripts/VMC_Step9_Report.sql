/*==============================================================================
  Index Maintenance Command Center (VMC) - Fast v1
  Step 9: the HTML report (vmc.usp_Report)

  Installs in VLDBMaint (CREATE OR ALTER, safe to re-run):
    vmc.fn_Html       HTML-encodes text
    vmc.fn_ItemTicket the change ticket a queue item was queued with (vmc.AuditLog)
    vmc.Config        Page.TicketPrefix (default CHG-): the page puts it in front of the number people type
                      Report.DefaultLookbackDays (30) and Report.LookbackPresetsDays (1,7,30,90): the choices
                      the page's "Open report" dialog offers
    vmc.usp_ReportScope  how much recorded work a database has in a period (the dialog checks it before
                      opening a report, so an empty report is never shown)
    vmc.usp_Report    builds one self-contained HTML page for a database and a period (@From, @To; NULL = open end).
                      An item belongs to the period when it was waiting or running at any time inside it.
                      The header names the instance, the database and the period. With no work in the period it
                      returns a short "no data" page that asks for another period, never empty tables.
                      Every item shows its change ticket:
                        - headline numbers (measured)
                        - what the planner decided and why
                        - results before and after, with a "no measurable gain" verdict
                        - log: predicted against measured, only where the measurement
                          can be attributed to one item (no other work in its window)
                        - progress of the largest move, phases, events, safety facts

  Every number comes from VLDBMaint's own records. Predictions are labelled.
  Writing the file is done by VMC_Step9_Report.ps1 (T-SQL cannot write files
  without xp_cmdshell, which VMC does not use).
==============================================================================*/
SET NOCOUNT ON;
GO
USE VLDBMaint;
GO

INSERT vmc.Config (ConfigKey, ConfigValue, DataType, Category, Description)
SELECT v.ConfigKey, v.ConfigValue, v.DataType, v.Category, v.Description
FROM (VALUES
    ('Page.TicketPrefix', N'CHG-', 'string', 'Page',
     N'Put in front of the change ticket number on the page''s Add to queue dialog, so every ticket has the same form (people type only the number). Empty = free text.'),
    ('Report.DefaultLookbackDays', N'30', 'int', 'Report',
     N'The period the page''s Open report dialog selects first, in days back from now.'),
    ('Report.LookbackPresetsDays', N'1,7,30,90', 'string', 'Report',
     N'The quick choices of the Open report dialog, in days back from now, comma-separated. The dialog also offers Everything recorded and a custom From/To.')
) AS v (ConfigKey, ConfigValue, DataType, Category, Description)
WHERE NOT EXISTS (SELECT 1 FROM vmc.Config AS c WHERE c.ConfigKey = v.ConfigKey);
GO

CREATE OR ALTER FUNCTION vmc.fn_ItemTicket (@QueueItemId int)
RETURNS nvarchar(50)
AS
BEGIN
    RETURN (SELECT TOP (1) a.Ticket FROM vmc.AuditLog AS a
            WHERE a.QueueItemId = @QueueItemId AND a.Ticket IS NOT NULL ORDER BY a.AuditId);
END;
GO

CREATE OR ALTER FUNCTION vmc.fn_Html (@s nvarchar(max))
RETURNS nvarchar(max)
AS
BEGIN
    RETURN REPLACE(REPLACE(REPLACE(REPLACE(ISNULL(@s, N''), N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'), N'"', N'&quot;');
END;
GO

/* How much recorded work a database has in a period, and over its whole history.
   An item is in the period when it was waiting or running at any time inside it. */
CREATE OR ALTER PROCEDURE vmc.usp_ReportScope
    @DatabaseName sysname,
    @From         datetime2(0) = NULL,     -- NULL = from the first record
    @To           datetime2(0) = NULL      -- NULL = up to now
AS
BEGIN
    SET NOCOUNT ON;
    SET ANSI_WARNINGS OFF;
    SELECT @@SERVERNAME AS ServerName,
           @DatabaseName AS DatabaseName,
           COUNT(*) AS Items,
           SUM(CASE WHEN q.Status = 'Done' THEN 1 ELSE 0 END) AS Done,
           SUM(CASE WHEN q.Status = 'Skipped' THEN 1 ELSE 0 END) AS Skipped,
           SUM(CASE WHEN q.Status IN ('Failed', 'Cancelled') THEN 1 ELSE 0 END) AS Failed,
           SUM(CASE WHEN q.Status IN ('Queued', 'Planned', 'Running', 'Paused') THEN 1 ELSE 0 END) AS [Open],
           MIN(ISNULL(q.StartedAt, q.RequestedAt)) AS FirstAt,
           MAX(ISNULL(q.EndedAt, ISNULL(q.StartedAt, q.RequestedAt))) AS LastAt,
           (SELECT COUNT(*) FROM vmc.QueueItem AS a WHERE a.DatabaseName = @DatabaseName) AS AllItems,
           (SELECT MIN(ISNULL(a.StartedAt, a.RequestedAt)) FROM vmc.QueueItem AS a WHERE a.DatabaseName = @DatabaseName) AS AllFirstAt,
           (SELECT MAX(ISNULL(a.EndedAt, ISNULL(a.StartedAt, a.RequestedAt))) FROM vmc.QueueItem AS a WHERE a.DatabaseName = @DatabaseName) AS AllLastAt
    FROM vmc.QueueItem AS q
    WHERE q.DatabaseName = @DatabaseName
      AND (@From IS NULL OR ISNULL(q.EndedAt, SYSDATETIME()) >= @From)
      AND (@To   IS NULL OR ISNULL(q.StartedAt, q.RequestedAt) <= @To);
END;
GO

CREATE OR ALTER PROCEDURE vmc.usp_Report
    @DatabaseName  sysname,
    @From          datetime2(0) = NULL,     -- period start; NULL = from the first record
    @To            datetime2(0) = NULL,     -- period end;   NULL = up to now
    @InstanceLabel nvarchar(256) = NULL,    -- the instance name as the caller knows it; NULL = @@SERVERNAME
    @Since         datetime2(0) = NULL,     -- older callers: the same as @From
    @Html          nvarchar(max) = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET ANSI_WARNINGS OFF;   -- aggregates over NULLs are expected here; no index work is done by this procedure

    DECLARE @gb nvarchar(10) = N' GB';
    SET @From = ISNULL(@From, @Since);
    IF @From IS NOT NULL AND @To IS NOT NULL AND @From > @To
    BEGIN
        RAISERROR('The period starts after it ends: choose a From that is before To.', 16, 1);
        RETURN;
    END;
    DECLARE @inst nvarchar(256) = ISNULL(NULLIF(@InstanceLabel, N''), @@SERVERNAME);
    DECLARE @periodText nvarchar(200) = CASE
        WHEN @From IS NULL AND @To IS NULL THEN N'everything recorded'
        WHEN @From IS NULL THEN CONCAT(N'everything recorded up to ', FORMAT(@To, 'yyyy-MM-dd HH:mm'))
        ELSE CONCAT(FORMAT(@From, 'yyyy-MM-dd HH:mm'), N' &rarr; ', FORMAT(ISNULL(@To, SYSDATETIME()), 'yyyy-MM-dd HH:mm')) END;

    /*-------------------------------------------------- scope: items waiting or running at any time in the period */
    DECLARE @items TABLE (QueueItemId int PRIMARY KEY);
    INSERT @items
    SELECT QueueItemId FROM vmc.QueueItem
    WHERE DatabaseName = @DatabaseName
      AND (@From IS NULL OR ISNULL(EndedAt, SYSDATETIME()) >= @From)
      AND (@To   IS NULL OR ISNULL(StartedAt, RequestedAt) <= @To);
    DECLARE @nItems int = (SELECT COUNT(*) FROM @items);

    DECLARE @runFrom datetime2(3), @runTo datetime2(3);
    SELECT @runFrom = MIN(p.StartedAt), @runTo = MAX(p.EndedAt)
    FROM vmc.QueuePhase AS p JOIN @items AS i ON i.QueueItemId = p.QueueItemId;

    DECLARE @nDone int, @nSkip int, @nFail int, @nOpen int, @nIdx int, @nStats int;
    SELECT @nDone = SUM(CASE WHEN q.Status = 'Done' THEN 1 ELSE 0 END),
           @nSkip = SUM(CASE WHEN q.Status = 'Skipped' THEN 1 ELSE 0 END),
           @nFail = SUM(CASE WHEN q.Status IN ('Failed', 'Cancelled') THEN 1 ELSE 0 END),
           @nOpen = SUM(CASE WHEN q.Status IN ('Queued', 'Planned', 'Running', 'Paused') THEN 1 ELSE 0 END),
           @nIdx  = SUM(CASE WHEN q.ItemType = 'Index' AND q.Status = 'Done' THEN 1 ELSE 0 END),
           @nStats = SUM(CASE WHEN q.ItemType = 'Statistics' AND q.Status = 'Done' THEN 1 ELSE 0 END)
    FROM vmc.QueueItem AS q JOIN @items AS i ON i.QueueItemId = q.QueueItemId;

    /*-------------------------------------------------- the largest move */
    DECLARE @bigId int, @bigName nvarchar(400), @bigBefore decimal(18, 2), @bigAfter decimal(18, 2),
            @bigDensB decimal(5, 2), @bigDensA decimal(5, 2), @bigFrom sysname, @bigTo sysname, @bigSec int, @bigRes bit;
    SELECT TOP (1) @bigId = q.QueueItemId, @bigName = CONCAT(q.SchemaName, N'.', q.TableName, N'.', q.IndexName),
           @bigBefore = o.BeforeSizeMB, @bigAfter = o.AfterSizeMB, @bigDensB = o.BeforePageDensityPct,
           @bigDensA = o.AfterPageDensityPct, @bigFrom = o.BeforeFilegroup, @bigTo = o.AfterFilegroup
    FROM vmc.QueueItem AS q
    JOIN @items AS i ON i.QueueItemId = q.QueueItemId
    JOIN vmc.ItemOutcome AS o ON o.QueueItemId = q.QueueItemId
    WHERE q.Method = 'SpareFilegroup' AND q.Status = 'Done'
    ORDER BY o.BeforeSizeMB DESC;

    SELECT @bigSec = SUM(DurationSec), @bigRes = MAX(CAST(IsResumable AS int))
    FROM vmc.QueuePhase WHERE QueueItemId = @bigId AND PhaseName IN ('Move', 'Resume', 'Return') AND Status = 'Done';

    DECLARE @spareDrive nvarchar(10) = (SELECT TOP (1) LEFT(PhysicalName, 2) FROM vmc.SpaceSample
                                        WHERE DatabaseName = @DatabaseName AND FilegroupName = @bigTo AND SampleKind = 'File'
                                        ORDER BY SampleId DESC);

    /*-------------------------------------------------- room in the original filegroup, before and after */
    DECLARE @fgFreeBefore decimal(18, 2), @fgFreeAfter decimal(18, 2), @fgCap nvarchar(40);
    SELECT TOP (1) @fgFreeBefore = SUM(FreeMB) OVER (PARTITION BY SampledAt)
    FROM vmc.SpaceSample
    WHERE DatabaseName = @DatabaseName AND FilegroupName = @bigFrom AND SampleKind = 'File' AND QueueItemId = @bigId
    ORDER BY SampleId;
    SELECT TOP (1) @fgFreeAfter = SUM(FreeMB) OVER (PARTITION BY SampledAt)
    FROM vmc.SpaceSample
    WHERE DatabaseName = @DatabaseName AND FilegroupName = @bigFrom AND SampleKind = 'File'
    ORDER BY SampleId DESC;

    /*-------------------------------------------------- reclaimed */
    DECLARE @sizeBefore decimal(18, 2), @sizeAfter decimal(18, 2);
    SELECT @sizeBefore = SUM(o.BeforeSizeMB), @sizeAfter = SUM(o.AfterSizeMB)
    FROM vmc.QueueItem AS q JOIN @items AS i ON i.QueueItemId = q.QueueItemId
    JOIN vmc.ItemOutcome AS o ON o.QueueItemId = q.QueueItemId
    WHERE q.ItemType = 'Index' AND q.Status = 'Done';

    DECLARE @logBackups int = (SELECT COUNT(*) FROM vmc.AuditLog WHERE Action = 'LogBackup' AND ObjectName = @DatabaseName
                                AND (@runFrom IS NULL OR EventAt >= DATEADD(HOUR, -1, @runFrom))
                                AND (@runTo IS NULL OR EventAt <= DATEADD(HOUR, 1, @runTo)));

    /*-------------------------------------------------- styles */
    DECLARE @css nvarchar(max) = N'
<style>
  :root { --ink:#0f172a; --muted:#64748b; --line:#e2e8f0; --bg:#f8fafc; --accent:#2563eb; --good:#047857; --flat:#b45309; --bad:#b91c1c; }
  * { box-sizing:border-box; }
  body { margin:0; background:var(--bg); color:var(--ink); font:14px/1.45 "Segoe UI", Arial, sans-serif; }
  .wrap { max-width:1180px; margin:0 auto; padding:0 24px 40px; }
  header { background:var(--ink); color:#fff; padding:26px 0 22px; margin-bottom:22px; }
  header .wrap { padding-bottom:0; }
  .brand { font-size:12px; letter-spacing:.08em; text-transform:uppercase; color:#93c5fd; }
  h1 { margin:6px 0 6px; font-size:26px; font-weight:600; }
  .sub { color:#cbd5e1; font-size:13px; }
  .meta { display:grid; grid-template-columns:repeat(auto-fit, minmax(200px, 1fr)); gap:8px; margin-top:12px; }
  .meta div { background:rgba(255,255,255,.07); border:1px solid rgba(147,197,253,.25); border-radius:8px; padding:7px 11px; }
  .meta span { display:block; font-size:11px; letter-spacing:.06em; text-transform:uppercase; color:#93c5fd; }
  .meta b { display:block; font-size:14px; font-weight:600; color:#fff; word-break:break-word; }
  .nodata { background:#fff; border:1px solid var(--line); border-radius:12px; padding:22px 24px; max-width:720px; margin:10px auto; }
  .nodata h2 { margin-top:0; }
  .btn { display:inline-block; margin:12px 10px 0 0; padding:7px 14px; border-radius:8px; border:1px solid #cbd5e1; background:#fff; color:var(--ink); text-decoration:none; font-weight:600; cursor:pointer; font:inherit; }
  .btn.primary { background:var(--accent); border-color:var(--accent); color:#fff; }
  h2 { font-size:17px; margin:30px 0 4px; }
  .lead { color:var(--muted); margin:0 0 10px; }
  .tiles { display:grid; grid-template-columns:repeat(4, 1fr); gap:12px; }
  .tile { background:#fff; border:1px solid var(--line); border-radius:10px; padding:14px 16px; }
  .tile .k { color:var(--muted); font-size:12px; text-transform:uppercase; letter-spacing:.04em; }
  .tile .v { font-size:24px; font-weight:600; margin-top:4px; }
  .tile .d { color:var(--muted); font-size:12px; margin-top:2px; }
  table { width:100%; border-collapse:collapse; background:#fff; border:1px solid var(--line); border-radius:10px; overflow:hidden; font-size:13px; }
  th { text-align:left; background:#f1f5f9; color:#334155; font-weight:600; padding:8px 10px; border-bottom:1px solid var(--line); white-space:nowrap; }
  td { padding:7px 10px; border-bottom:1px solid var(--line); vertical-align:top; }
  tr:last-child td { border-bottom:none; }
  td.n { text-align:right; white-space:nowrap; font-variant-numeric:tabular-nums; }
  .tag { display:inline-block; padding:1px 8px; border-radius:999px; font-size:12px; font-weight:600; white-space:nowrap; }
  .t-move { background:#dbeafe; color:#1e40af; } .t-inplace { background:#dcfce7; color:#166534; }
  .t-part { background:#ede9fe; color:#5b21b6; } .t-reorg { background:#fef3c7; color:#92400e; }
  .t-stats { background:#e0f2fe; color:#075985; } .t-skip { background:#f1f5f9; color:#475569; }
  .tk { display:inline-block; padding:1px 8px; border-radius:6px; font-size:12px; font-weight:600; background:#eef2ff; color:#3730a3; white-space:nowrap; }
  .tk0 { color:#94a3b8; font-size:12px; }
  .good { color:var(--good); font-weight:600; } .flat { color:var(--flat); font-weight:600; } .bad { color:var(--bad); font-weight:600; }
  .why { color:#334155; font-size:12.5px; }
  .bar { height:8px; background:#e2e8f0; border-radius:4px; min-width:120px; }
  .bar span { display:block; height:8px; background:var(--accent); border-radius:4px; }
  .note { color:var(--muted); font-size:12px; margin-top:6px; }
  .facts { display:grid; grid-template-columns:repeat(2, 1fr); gap:8px 24px; background:#fff; border:1px solid var(--line); border-radius:10px; padding:14px 16px; }
  .facts div { font-size:13px; } .facts b { display:inline-block; min-width:56px; }
  details { margin-top:8px; } summary { cursor:pointer; color:var(--accent); font-size:13px; margin:6px 0; }
  footer { color:var(--muted); font-size:12px; margin-top:30px; border-top:1px solid var(--line); padding-top:12px; }
  header .wrap { position:relative; }
  .closebtn { display:inline-block; padding:6px 13px; border-radius:8px; font:600 13px/1.2 "Segoe UI", Arial, sans-serif; cursor:pointer;
              border:1px solid rgba(147,197,253,.45); background:rgba(255,255,255,.08); color:#fff; }
  .closebtn:hover { background:#fff; color:var(--ink); }
  header .closebtn { position:absolute; right:24px; top:0; }
  .endrep .closebtn { margin-left:12px; border-color:#cbd5e1; background:#fff; color:var(--ink); }
  .endrep .closebtn:hover { background:var(--ink); color:#fff; }
  @media print { .closebtn { display:none; } }
  .endrep { margin:26px 0 8px; padding:12px 14px; text-align:center; background:#f1f5f9; border-top:2px solid var(--line); border-radius:8px;
            color:#475569; font-weight:600; font-size:13px; letter-spacing:.02em; }
  @media print { body { background:#fff; } .tile, table, .facts { break-inside:avoid; } }
</style>';

    /*-------------------------------------------------- header: instance, database, period */
    -- Close report: the report opens in its own tab, so closing it returns to the page; a tab the browser will not close goes back instead
    DECLARE @close nvarchar(400) = N'<button class="closebtn" onclick="window.close(); setTimeout(function () { if (!window.closed) { if (history.length > 1) history.back(); else location.href = ''/''; } }, 200);">&#10005; Close report</button>';
    DECLARE @head nvarchar(max) = CONCAT(
        N'<header><div class="wrap">', @close, N'<div class="brand">SQL-IT-Tech Solutions &middot; Index Maintenance Command Center</div>',
        N'<h1>Maintenance report</h1>',
        N'<div class="meta">',
        N'<div><span>Instance</span><b>', vmc.fn_Html(@inst), N'</b></div>',
        N'<div><span>Database</span><b>', vmc.fn_Html(@DatabaseName), N'</b></div>',
        N'<div><span>Period</span><b>', @periodText, N'</b></div>',
        N'<div><span>Work run in the period</span><b>',
            CASE WHEN @runFrom IS NULL THEN CASE WHEN @nItems = 0 THEN N'none' ELSE N'none yet (items only queued)' END
                 ELSE CONCAT(FORMAT(@runFrom, 'yyyy-MM-dd HH:mm'), N' &rarr; ', FORMAT(ISNULL(@runTo, SYSDATETIME()), 'yyyy-MM-dd HH:mm')) END, N'</b></div>',
        N'<div><span>Generated</span><b>', FORMAT(SYSDATETIME(), 'yyyy-MM-dd HH:mm'), N'</b></div>',
        N'</div></div></header><div class="wrap">');

    /*-------------------------------------------------- nothing in the period: a short page, never empty tables */
    IF @nItems = 0
    BEGIN
        DECLARE @allFirst datetime2(0), @allLast datetime2(0);
        SELECT @allFirst = MIN(ISNULL(StartedAt, RequestedAt)), @allLast = MAX(ISNULL(EndedAt, ISNULL(StartedAt, RequestedAt)))
        FROM vmc.QueueItem WHERE DatabaseName = @DatabaseName;
        SET @Html = CONCAT(
            N'<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">',
            N'<title>VMC report: ', vmc.fn_Html(@DatabaseName), N' on ', vmc.fn_Html(@inst), N' (no data)</title>', @css, N'</head><body>',
            @head,
            N'<div class="nodata"><h2>No data for this period</h2><p>',
            CASE WHEN @allFirst IS NULL
                 THEN CONCAT(N'VMC has not recorded any maintenance for <b>', vmc.fn_Html(@DatabaseName), N'</b> on <b>', vmc.fn_Html(@inst),
                             N'</b> yet, so there is no report. Queue work from the index page; the report becomes available once items have run.')
                 ELSE CONCAT(N'VMC recorded no maintenance for <b>', vmc.fn_Html(@DatabaseName), N'</b> on <b>', vmc.fn_Html(@inst), N'</b> in the period ', @periodText,
                             N'. Please choose another period. Recorded work for this database runs from <b>', FORMAT(@allFirst, 'yyyy-MM-dd HH:mm'),
                             N'</b> to <b>', FORMAT(@allLast, 'yyyy-MM-dd HH:mm'), N'</b>.') END,
            N'</p><button class="btn primary" onclick="if (history.length > 1) history.back(); else window.close();">&larr; Back</button></div>',
            N'</div></body></html>');
        SELECT @Html AS Html;
        RETURN;
    END;

    DECLARE @tiles nvarchar(max) = CONCAT(
        N'<div class="tiles">',
        N'<div class="tile"><div class="k">Largest index moved</div><div class="v">',
            CASE WHEN @bigId IS NULL THEN N'&ndash;'
                 ELSE CONCAT(FORMAT(@bigBefore / 1024.0, 'N2'), N' &rarr; ', FORMAT(@bigAfter / 1024.0, 'N2'), @gb) END,
            N'</div><div class="d">',
            CASE WHEN @bigId IS NULL THEN N'no move in this run'
                 ELSE CONCAT(vmc.fn_Html(@bigFrom), N' &rarr; ', vmc.fn_Html(@bigTo), N' on ', vmc.fn_Html(@spareDrive), N' in ',
                             @bigSec / 60, N' min ', @bigSec % 60, N' s', CASE WHEN @bigRes = 1 THEN N', online, resumable' ELSE N', online' END) END,
            N'</div></div>',
        N'<div class="tile"><div class="k">Index space reclaimed</div><div class="v">',
            FORMAT(ISNULL(@sizeBefore - @sizeAfter, 0) / 1024.0, 'N2'), @gb, N'</div><div class="d">',
            FORMAT(ISNULL(@sizeBefore, 0) / 1024.0, 'N2'), N' &rarr; ', FORMAT(ISNULL(@sizeAfter, 0) / 1024.0, 'N2'), N' GB over ', ISNULL(@nIdx, 0), N' indexes</div></div>',
        N'<div class="tile"><div class="k">Free inside ', vmc.fn_Html(ISNULL(@bigFrom, N'the filegroup')), N'</div><div class="v">',
            CASE WHEN @fgFreeBefore IS NULL THEN N'&ndash;'
                 ELSE CONCAT(FORMAT(@fgFreeBefore / 1024.0, 'N2'), N' &rarr; ', FORMAT(@fgFreeAfter / 1024.0, 'N2'), @gb) END,
            N'</div><div class="d">space inside the database file, reusable by the next move. No file was shrunk, so free space on the drive is unchanged.</div></div>',
        N'<div class="tile"><div class="k">Queue items</div><div class="v">', ISNULL(@nDone, 0), N' done</div><div class="d">',
            ISNULL(@nSkip, 0), N' skipped with a reason &middot; ', ISNULL(@nFail, 0), N' failed &middot; ', ISNULL(@nOpen, 0), N' open &middot; ',
            ISNULL(@logBackups, 0), N' log backups taken</div></div>',
        N'</div>');

    /*-------------------------------------------------- plan: what and why */
    DECLARE @plan nvarchar(max) = CONCAT(
        N'<h2>What the planner decided, and why</h2>',
        N'<p class="lead">Each item was planned from a measured capture. Copy, sort and log sizes are predictions, labelled as such; the reason is stored with the item.</p>',
        N'<table><tr><th>#</th><th>Object</th><th>Ticket</th><th>Method</th><th>From &rarr; to</th><th class="n">Copy (pred.)</th><th class="n">Log (pred.)</th><th>Why</th></tr>',
        (SELECT STRING_AGG(CAST(CONCAT(
                    N'<tr><td class="n">', q.QueueItemId, N'</td><td>', vmc.fn_Html(CONCAT(q.TableName, N'.', ISNULL(q.IndexName, q.StatsName))),
                    CASE WHEN q.ItemType = 'Statistics' THEN N' <span class="note">(statistic)</span>' ELSE N'' END,
                    N'</td><td>', ISNULL(N'<span class="tk">' + vmc.fn_Html(vmc.fn_ItemTicket(q.QueueItemId)) + N'</span>', N'<span class="tk0">none</span>'),
                    N'</td><td>',
                    CASE WHEN q.Status = 'Skipped' THEN N'<span class="tag t-skip">Skipped</span>'
                         WHEN q.Method = 'SpareFilegroup' THEN N'<span class="tag t-move">Move to spare</span>'
                         WHEN q.Method = 'InPlace' THEN N'<span class="tag t-inplace">In place</span>'
                         WHEN q.Method = 'PartitionByPartition' THEN N'<span class="tag t-part">Per partition</span>'
                         WHEN q.Method = 'Reorganize' THEN N'<span class="tag t-reorg">Reorganize</span>'
                         ELSE N'<span class="tag t-stats">Update statistics</span>' END,
                    CASE WHEN q.UseResumable = 1 THEN N' <span class="note">resumable</span>'
                         WHEN q.SortInTempdb = 1 THEN N' <span class="note">sort in tempdb</span>' ELSE N'' END,
                    N'</td><td>', CASE WHEN q.OriginalFilegroup IS NULL THEN N'' ELSE CONCAT(vmc.fn_Html(q.OriginalFilegroup), N' &rarr; ', vmc.fn_Html(q.TargetFilegroup)) END,
                    N'</td><td class="n">', ISNULL(FORMAT(q.PredictedDataMB / 1024.0, 'N2') + @gb, N''),
                    N'</td><td class="n">', ISNULL(FORMAT(q.PredictedLogMB / 1024.0, 'N2') + @gb, N''),
                    N'</td><td class="why">', vmc.fn_Html(q.MethodReason), N'</td></tr>') AS nvarchar(max)), N'')
                WITHIN GROUP (ORDER BY q.QueueItemId)
         FROM vmc.QueueItem AS q JOIN @items AS i ON i.QueueItemId = q.QueueItemId),
        N'</table>');

    /*-------------------------------------------------- results: before and after */
    DECLARE @results nvarchar(max) = CONCAT(
        N'<h2>Results, measured before and after</h2>',
        N'<p class="lead">Size, page density and fragmentation from a capture taken just before and just after each item (SAMPLED leaf level).</p>',
        N'<table><tr><th>#</th><th>Index</th><th>Ticket</th><th>Method</th><th>Filegroup</th><th class="n">Size</th><th class="n">Page density</th><th class="n">Fragmentation</th><th class="n">Time</th><th class="n">Index statistic after</th><th>Verdict</th></tr>',
        (SELECT STRING_AGG(CAST(CONCAT(
                    N'<tr><td class="n">', q.QueueItemId, N'</td><td>', vmc.fn_Html(CONCAT(q.TableName, N'.', q.IndexName)),
                    N'</td><td>', ISNULL(N'<span class="tk">' + vmc.fn_Html(vmc.fn_ItemTicket(q.QueueItemId)) + N'</span>', N'<span class="tk0">none</span>'),
                    N'</td><td>', vmc.fn_Html(q.Method), N'</td><td>', vmc.fn_Html(o.BeforeFilegroup),
                    CASE WHEN o.AfterFilegroup <> o.BeforeFilegroup THEN CONCAT(N' &rarr; ', vmc.fn_Html(o.AfterFilegroup)) ELSE N'' END,
                    N'</td><td class="n">', FORMAT(o.BeforeSizeMB / 1024.0, 'N2'), N' &rarr; ', FORMAT(o.AfterSizeMB / 1024.0, 'N2'), @gb,
                    N'</td><td class="n">', FORMAT(o.BeforePageDensityPct, 'N1'), N'% &rarr; ', FORMAT(o.AfterPageDensityPct, 'N1'), N'%',
                    N'</td><td class="n">', FORMAT(o.BeforeFragmentationPct, 'N1'), N'% &rarr; ', FORMAT(o.AfterFragmentationPct, 'N1'), N'%',
                    N'</td><td class="n">', ISNULL(CONCAT(o.TotalDurationSec / 60, N' min ', o.TotalDurationSec % 60, N' s'), N''),
                    N'</td><td class="n">', ISNULL(sa.SampleText, N''),
                    N'</td><td>',
                    CASE WHEN o.AfterSizeMB IS NULL THEN N''
                         WHEN (o.BeforeSizeMB - o.AfterSizeMB) / NULLIF(o.BeforeSizeMB, 0) < 0.01
                              AND ISNULL(o.AfterPageDensityPct - o.BeforePageDensityPct, 0) < 1
                         THEN N'<span class="flat">No measurable gain</span>'
                         ELSE CONCAT(N'<span class="good">&minus;', FORMAT((o.BeforeSizeMB - o.AfterSizeMB) / 1024.0, 'N2'), N' GB</span>') END,
                    N'</td></tr>') AS nvarchar(max)), N'')
                WITHIN GROUP (ORDER BY o.BeforeSizeMB DESC)
         FROM vmc.QueueItem AS q JOIN @items AS i ON i.QueueItemId = q.QueueItemId
         JOIN vmc.ItemOutcome AS o ON o.QueueItemId = q.QueueItemId
         OUTER APPLY (SELECT TOP (1) CONCAT(FORMAT(ss.SamplePct, 'N1'), N'% sampled') AS SampleText
                      FROM vmc.StatsSnapshot AS ss
                      WHERE ss.CaptureRunId = o.AfterCaptureRunId AND ss.SchemaName = q.SchemaName
                        AND ss.TableName = q.TableName AND ss.StatsName = q.IndexName) AS sa
         WHERE q.ItemType = 'Index' AND q.Status = 'Done'),
        N'</table>',
        N'<p class="note">"No measurable gain" = less than 1% smaller and less than 1 point of page density. Such indexes are candidates to stop maintaining. ',
        N'"Index statistic after" is the sample the index statistic carried right after the item: a non-resumable rebuild scans every row, a resumable one samples.</p>');

    /*-------------------------------------------------- statistics */
    DECLARE @stats nvarchar(max) = CONCAT(
        N'<h2>Statistics</h2>',
        N'<table><tr><th>#</th><th>Statistic</th><th>Ticket</th><th>Status</th><th>Last updated before</th><th>Last updated after</th><th>Note</th></tr>',
        (SELECT STRING_AGG(CAST(CONCAT(
                    N'<tr><td class="n">', q.QueueItemId, N'</td><td>', vmc.fn_Html(CONCAT(q.TableName, N' (', q.StatsName, N')')),
                    N'</td><td>', ISNULL(N'<span class="tk">' + vmc.fn_Html(vmc.fn_ItemTicket(q.QueueItemId)) + N'</span>', N'<span class="tk0">none</span>'),
                    N'</td><td>',
                    CASE q.Status WHEN 'Done' THEN N'<span class="good">Done</span>' WHEN 'Skipped' THEN N'<span class="tag t-skip">Skipped</span>'
                                  ELSE vmc.fn_Html(q.Status) END,
                    N'</td><td>', ISNULL(FORMAT(o.BeforeStatsLastUpdated, 'yyyy-MM-dd HH:mm'),
                                         CASE WHEN q.Status = 'Done' THEN N'never built' ELSE N'' END),
                    N'</td><td>', ISNULL(FORMAT(o.AfterStatsLastUpdated, 'yyyy-MM-dd HH:mm'), N''),
                    N'</td><td class="why">', CASE WHEN q.Status = 'Skipped' THEN vmc.fn_Html(q.StatusReason) ELSE N'' END,
                    N'</td></tr>') AS nvarchar(max)), N'')
                WITHIN GROUP (ORDER BY q.QueueItemId)
         FROM vmc.QueueItem AS q JOIN @items AS i ON i.QueueItemId = q.QueueItemId
         LEFT JOIN vmc.ItemOutcome AS o ON o.QueueItemId = q.QueueItemId
         WHERE q.ItemType = 'Statistics'),
        N'</table>');

    /*-------------------------------------------------- log: predicted against measured, only where attributable */
    DECLARE @log nvarchar(max) = CONCAT(
        N'<h2>Transaction log: predicted against measured</h2>',
        N'<p class="lead">Measured as the change in log since the last log backup, plus any log backups taken during the item. ',
        N'It covers the whole database, so it is shown only for items that ran with no other VMC work in their window.</p>',
        N'<table><tr><th>#</th><th>Index</th><th>Method</th><th class="n">Rebuilt size</th><th class="n">Log predicted</th><th class="n">Log measured</th><th class="n">Log per GB rebuilt</th></tr>',
        (SELECT STRING_AGG(CAST(CONCAT(
                    N'<tr><td class="n">', x.QueueItemId, N'</td><td>', vmc.fn_Html(x.Obj), N'</td><td>', vmc.fn_Html(x.Method),
                    N'</td><td class="n">', FORMAT(x.AfterSizeMB / 1024.0, 'N2'), @gb,
                    N'</td><td class="n">', FORMAT(x.PredictedLogMB / 1024.0, 'N2'), @gb,
                    N'</td><td class="n">',
                    CASE WHEN x.Overlap = 1 THEN N'<span class="note">not attributable: other work ran in the same window</span>'
                         ELSE CONCAT(N'<b>', FORMAT(x.LogGeneratedMB / 1024.0, 'N2'), N' GB</b>') END,
                    N'</td><td class="n">',
                    CASE WHEN x.Overlap = 1 THEN N'' ELSE FORMAT(x.LogGeneratedMB / NULLIF(x.AfterSizeMB, 0), 'N2') END,
                    N'</td></tr>') AS nvarchar(max)), N'')
                WITHIN GROUP (ORDER BY x.QueueItemId)
         FROM (SELECT q.QueueItemId, CONCAT(q.TableName, N'.', q.IndexName) AS Obj, q.Method, o.AfterSizeMB, q.PredictedLogMB, o.LogGeneratedMB,
                      CASE WHEN EXISTS (SELECT 1 FROM vmc.QueuePhase AS p2
                                        WHERE p2.QueueItemId <> q.QueueItemId
                                          AND p2.StartedAt < q.EndedAt AND ISNULL(p2.EndedAt, p2.StartedAt) > q.StartedAt)
                           THEN 1 ELSE 0 END AS Overlap
               FROM vmc.QueueItem AS q JOIN @items AS i ON i.QueueItemId = q.QueueItemId
               JOIN vmc.ItemOutcome AS o ON o.QueueItemId = q.QueueItemId
               WHERE q.ItemType = 'Index' AND q.Status = 'Done' AND o.LogGeneratedMB IS NOT NULL) AS x),
        N'</table>',
        N'<p class="note">The predictions used Plan.LogFactor = ', vmc.fn_Html(vmc.fn_Config('Plan.LogFactor')),
        N' GB of log per GB rebuilt. The measured ratios above are what a learning model (version 2) would use instead.</p>');

    /*-------------------------------------------------- progress of the largest move */
    DECLARE @prog nvarchar(max) = N'';
    IF @bigId IS NOT NULL
        SET @prog = CONCAT(
            N'<h2>Progress of the largest move</h2>',
            N'<p class="lead">Sampled every ', vmc.fn_Html(vmc.fn_Config('Queue.ProgressSampleSeconds')),
            N' seconds by the VMC - Progress sampler job. "engine" = reported by SQL Server; "estimate" = rows processed against rows estimated.</p>',
            N'<table><tr><th>Time</th><th class="n">Percent</th><th></th><th>Source</th><th class="n">Pages</th></tr>',
            (SELECT STRING_AGG(CAST(CONCAT(
                        N'<tr><td>', FORMAT(s.SampledAt, 'HH:mm:ss'), N'</td><td class="n">', FORMAT(s.PercentComplete, 'N2'), N'%</td>',
                        N'<td><div class="bar"><span style="width:', CAST(s.PercentComplete AS decimal(6, 2)), N'%"></span></div></td>',
                        N'<td>', vmc.fn_Html(s.Source), N' (', CASE WHEN s.IsEstimate = 1 THEN N'estimate' ELSE N'engine' END, N')</td>',
                        N'<td class="n">', ISNULL(FORMAT(s.PageCount, 'N0'), N''), N'</td></tr>') AS nvarchar(max)), N'')
                    WITHIN GROUP (ORDER BY s.SampleId)
             FROM vmc.ProgressSample AS s JOIN vmc.QueuePhase AS p ON p.PhaseId = s.PhaseId
             WHERE p.QueueItemId = @bigId),
            N'</table>');

    /*-------------------------------------------------- phases */
    DECLARE @attempts int = (SELECT COUNT(*) FROM vmc.QueuePhase AS p JOIN @items AS i ON i.QueueItemId = p.QueueItemId
                             WHERE p.Status <> 'Done');

    DECLARE @phases nvarchar(max) = CONCAT(
        N'<h2>Phases</h2>',
        N'<p class="lead">The statements that completed the work, in the order they ran, with start, end and duration. ',
        N'Partition rebuilds are summarised per index.</p>',
        N'<table><tr><th>#</th><th>Object</th><th>Ticket</th><th>Phase</th><th>Started</th><th>Ended</th><th class="n">Seconds</th><th>Resumable</th></tr>',
        (SELECT STRING_AGG(CAST(CONCAT(
                    N'<tr><td class="n">', y.QueueItemId, N'</td><td>', vmc.fn_Html(y.Obj),
                    N'</td><td>', ISNULL(N'<span class="tk">' + vmc.fn_Html(vmc.fn_ItemTicket(y.QueueItemId)) + N'</span>', N'<span class="tk0">none</span>'),
                    N'</td><td>', vmc.fn_Html(y.Phase),
                    N'</td><td>', FORMAT(y.StartedAt, 'HH:mm:ss'), N'</td><td>', ISNULL(FORMAT(y.EndedAt, 'HH:mm:ss'), N''),
                    N'</td><td class="n">', ISNULL(CAST(y.Sec AS nvarchar(20)), N''),
                    N'</td><td>', CASE WHEN y.IsRes = 1 THEN N'yes' ELSE N'no' END, N'</td></tr>') AS nvarchar(max)), N'')
                WITHIN GROUP (ORDER BY y.StartedAt, y.QueueItemId)
         FROM (SELECT p.QueueItemId, ISNULL(q.IndexName, q.StatsName) AS Obj, p.PhaseName AS Phase,
                      p.StartedAt, p.EndedAt, p.DurationSec AS Sec, p.IsResumable AS IsRes
               FROM vmc.QueuePhase AS p JOIN @items AS i ON i.QueueItemId = p.QueueItemId
               JOIN vmc.QueueItem AS q ON q.QueueItemId = p.QueueItemId
               WHERE p.Status = 'Done' AND p.PartitionNumber IS NULL
               UNION ALL
               SELECT p.QueueItemId, q.IndexName, CONCAT(N'Rebuild, ', COUNT(*), N' partitions'),
                      MIN(p.StartedAt), MAX(p.EndedAt), SUM(p.DurationSec), MAX(CAST(p.IsResumable AS int))
               FROM vmc.QueuePhase AS p JOIN @items AS i ON i.QueueItemId = p.QueueItemId
               JOIN vmc.QueueItem AS q ON q.QueueItemId = p.QueueItemId
               WHERE p.PartitionNumber IS NOT NULL AND p.Status = 'Done'
               GROUP BY p.QueueItemId, q.IndexName) AS y),
        N'</table>',
        CASE WHEN @attempts = 0 THEN N''
             ELSE CONCAT(
                N'<details><summary>', @attempts, N' attempts that did not complete (paused, refused or failed), kept in the record</summary>',
                N'<table><tr><th>#</th><th>Object</th><th>Phase</th><th>Started</th><th class="n">Seconds</th><th>Status</th><th>Error</th></tr>',
                (SELECT STRING_AGG(CAST(CONCAT(
                            N'<tr><td class="n">', p.QueueItemId, N'</td><td>', vmc.fn_Html(ISNULL(q.IndexName, q.StatsName)), N'</td><td>',
                            vmc.fn_Html(CONCAT(p.PhaseName, CASE WHEN p.PartitionNumber IS NOT NULL THEN CONCAT(N' partition ', p.PartitionNumber) ELSE N'' END)),
                            N'</td><td>', FORMAT(p.StartedAt, 'HH:mm:ss'), N'</td><td class="n">', ISNULL(CAST(p.DurationSec AS nvarchar(20)), N''),
                            N'</td><td>', CASE p.Status WHEN 'Paused' THEN N'<span class="flat">Paused</span>'
                                                         WHEN 'Failed' THEN N'<span class="bad">Failed</span>' ELSE vmc.fn_Html(p.Status) END,
                            N'</td><td class="why">', vmc.fn_Html(CONCAT(p.ErrorNumber, N': ', LEFT(p.ErrorMessage, 180))), N'</td></tr>') AS nvarchar(max)), N'')
                        WITHIN GROUP (ORDER BY p.StartedAt, p.QueueItemId)
                 FROM vmc.QueuePhase AS p JOIN @items AS i ON i.QueueItemId = p.QueueItemId
                 JOIN vmc.QueueItem AS q ON q.QueueItemId = p.QueueItemId
                 WHERE p.Status <> 'Done'),
                N'</table></details>') END);

    /*-------------------------------------------------- events */
    DECLARE @ev TABLE (AuditId bigint PRIMARY KEY, EventAt datetime2(3), EventBy sysname, Action varchar(50), Detail nvarchar(max));
    INSERT @ev
    SELECT a.AuditId, a.EventAt, a.EventBy, a.Action, a.Detail
    FROM vmc.AuditLog AS a
    WHERE a.Action IN ('SpareFilegroupAdded', 'LogBackup', 'ItemWaiting', 'ItemPaused', 'Fallback', 'RetryAfterFix',
                       'PauseRequested', 'StopRequested', 'LogBackupFailed', 'Replanned', 'HeadroomPause', 'DefinitionCheckFailed')
      AND (a.ObjectName LIKE @DatabaseName + N'%' OR a.QueueItemId IN (SELECT QueueItemId FROM @items))
      AND (@runFrom IS NULL OR a.EventAt >= DATEADD(HOUR, -1, @runFrom))
      AND (@runTo IS NULL OR a.EventAt <= DATEADD(HOUR, 1, @runTo));

    DECLARE @events nvarchar(max) = CONCAT(
        N'<h2>Events</h2>',
        N'<p class="lead">What the runner had to deal with, from the audit log, one line per kind of event.</p>',
        N'<table><tr><th>Event</th><th class="n">Times</th><th>First</th><th>Last</th><th>Latest detail</th></tr>',
        ISNULL((SELECT STRING_AGG(CAST(CONCAT(
                    N'<tr><td>', vmc.fn_Html(g.Action), N'</td><td class="n">', g.Times, N'</td><td>', FORMAT(g.FirstAt, 'HH:mm:ss'),
                    N'</td><td>', FORMAT(g.LastAt, 'HH:mm:ss'), N'</td><td class="why">', vmc.fn_Html(LEFT(g.Detail, 240)), N'</td></tr>') AS nvarchar(max)), N'')
                    WITHIN GROUP (ORDER BY g.FirstAt)
                FROM (SELECT e.Action, COUNT(*) AS Times, MIN(e.EventAt) AS FirstAt, MAX(e.EventAt) AS LastAt,
                             (SELECT TOP (1) e2.Detail FROM @ev AS e2 WHERE e2.Action = e.Action ORDER BY e2.AuditId DESC) AS Detail
                      FROM @ev AS e GROUP BY e.Action) AS g),
               N'<tr><td colspan="5">No events.</td></tr>'),
        N'</table>',
        CASE WHEN NOT EXISTS (SELECT 1 FROM @ev) THEN N''
             ELSE CONCAT(
                N'<details><summary>All ', (SELECT COUNT(*) FROM @ev), N' events</summary>',
                N'<table><tr><th>Time</th><th>Event</th><th>By</th><th>Detail</th></tr>',
                (SELECT STRING_AGG(CAST(CONCAT(
                            N'<tr><td>', FORMAT(e.EventAt, 'HH:mm:ss'), N'</td><td>', vmc.fn_Html(e.Action), N'</td><td>', vmc.fn_Html(e.EventBy),
                            N'</td><td class="why">', vmc.fn_Html(LEFT(e.Detail, 300)), N'</td></tr>') AS nvarchar(max)), N'')
                        WITHIN GROUP (ORDER BY e.AuditId)
                 FROM @ev AS e),
                N'</table></details>') END);

    /*-------------------------------------------------- safety facts */
    DECLARE @cmds int, @drops int, @shrinks int, @bkKept int, @bkMissing int, @stops int;
    SELECT @cmds = COUNT(*),
           @drops = SUM(CASE WHEN p.Command LIKE N'%DROP INDEX%' THEN 1 ELSE 0 END),
           @shrinks = SUM(CASE WHEN p.Command LIKE N'%SHRINK%' THEN 1 ELSE 0 END)
    FROM vmc.QueuePhase AS p JOIN @items AS i ON i.QueueItemId = p.QueueItemId;

    SELECT @bkKept = SUM(CASE WHEN fe.file_exists = 1 THEN 1 ELSE 0 END),
           @bkMissing = SUM(CASE WHEN fe.file_exists = 0 THEN 1 ELSE 0 END)
    FROM msdb.dbo.backupset AS b
    JOIN msdb.dbo.backupmediafamily AS m ON m.media_set_id = b.media_set_id
    CROSS APPLY sys.dm_os_file_exists(m.physical_device_name) AS fe
    WHERE b.database_name = @DatabaseName AND m.device_type = 2 AND m.physical_device_name LIKE N'_:\%';

    SELECT @stops = COUNT(*) FROM vmc.AuditLog WHERE Action IN ('PauseRequested', 'StopRequested')
      AND QueueItemId IN (SELECT QueueItemId FROM @items);

    DECLARE @safety nvarchar(max) = CONCAT(
        N'<h2>Safety facts</h2><div class="facts">',
        N'<div><b>', ISNULL(@cmds, 0), N'</b> statements run, recorded with their exact text</div>',
        N'<div><b>', ISNULL(@drops, 0), N'</b> contained DROP INDEX (moves use CREATE INDEX &hellip; DROP_EXISTING = ON, ONLINE = ON)</div>',
        N'<div><b>', ISNULL(@shrinks, 0), N'</b> contained SHRINK (freed space stays in the file for the next move)</div>',
        N'<div><b>', ISNULL(@bkKept, 0), N'</b> backup files of ', vmc.fn_Html(@DatabaseName), N' on disk, <b>', ISNULL(@bkMissing, 0), N'</b> missing (VMC never deletes backups)</div>',
        N'<div><b>', ISNULL(@stops, 0), N'</b> pause or stop requests (each may only touch the session VMC recorded, verified by CONTEXT_INFO)</div>',
        N'<div><b>', ISNULL(@logBackups, 0), N'</b> log backups VMC took to keep the log below ', vmc.fn_Html(vmc.fn_Config('Log.BackupWhenUsedPct')), N'% (kept in the chain)</div>',
        N'</div>');

    /*-------------------------------------------------- footer: settings used */
    DECLARE @footer nvarchar(max) = CONCAT(
        N'<footer>Settings used (vmc.Config): ',
        (SELECT STRING_AGG(CAST(CONCAT(vmc.fn_Html(ConfigKey), N' = ', vmc.fn_Html(ConfigValue)) AS nvarchar(max)), N' &middot; ')
                WITHIN GROUP (ORDER BY ConfigKey)
         FROM vmc.Config
         WHERE ConfigKey IN ('Plan.DriveHeadroomPct', 'Plan.RebuildFragmentationPct', 'Plan.RebuildPageDensityPct', 'Plan.LogFactor',
                             'Rebuild.Online', 'Rebuild.Resumable', 'Rebuild.MaxDurationMinutes', 'Rebuild.MaxDop',
                             'Rebuild.AbortAfterWait', 'Rebuild.ReturnToOriginal', 'Rebuild.SpareFolder', 'Log.BackupWhenUsedPct')),
        N'<br>Every number in this report is read from VLDBMaint (vmc schema): captures, phases, progress samples, space samples and the audit log. ',
        N'Predictions are labelled. Engine ', vmc.fn_Html(vmc.fn_Config('Engine.Version')), N' &middot; SQL-IT-Tech Solutions.</footer>',
        N'<div class="endrep">&mdash; End of report &middot; ', vmc.fn_Html(@DatabaseName), N' on ', vmc.fn_Html(@inst), N' &middot; ', @nItems,
        N' queue item', CASE WHEN @nItems = 1 THEN N'' ELSE N's' END, N' &middot; period ', @periodText, N' &mdash;', @close, N'</div></div>');

    SET @Html = CONCAT(
        N'<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">',
        N'<title>VMC report: ', vmc.fn_Html(@DatabaseName), N' on ', vmc.fn_Html(@inst), N'</title>', @css, N'</head><body>',
        @head, @tiles, @plan, @results, @log, @prog, @stats, @phases, @events, @safety, @footer,
        N'</body></html>');

    SELECT @Html AS Html;
END;
GO

RAISERROR('Installed vmc.fn_Html, vmc.fn_ItemTicket, vmc.usp_ReportScope and vmc.usp_Report.', 0, 1) WITH NOWAIT;
GO

SELECT n AS [Check], Description, Result FROM (VALUES
 (1, 'vmc.fn_ItemTicket exists', CASE WHEN OBJECT_ID(N'vmc.fn_ItemTicket') IS NOT NULL THEN 'PASS' ELSE 'FAIL' END),
 (2, 'vmc.Config Page.TicketPrefix exists', CASE WHEN EXISTS (SELECT 1 FROM vmc.Config WHERE ConfigKey = 'Page.TicketPrefix') THEN 'PASS' ELSE 'FAIL' END),
 (3, 'usp_Report shows the ticket', CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'vmc.usp_Report')) LIKE N'%fn_ItemTicket%' THEN 'PASS' ELSE 'FAIL' END),
 (4, 'vmc.usp_ReportScope exists', CASE WHEN OBJECT_ID(N'vmc.usp_ReportScope') IS NOT NULL THEN 'PASS' ELSE 'FAIL' END),
 (5, 'usp_Report takes a period (@From, @To)', CASE WHEN EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'vmc.usp_Report') AND name = N'@To') THEN 'PASS' ELSE 'FAIL' END),
 (8, 'usp_Report has a Close report button', CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'vmc.usp_Report')) LIKE N'%Close report%' THEN 'PASS' ELSE 'FAIL' END),
 (7, 'usp_Report ends with an End of report line', CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'vmc.usp_Report')) LIKE N'%End of report%' THEN 'PASS' ELSE 'FAIL' END),
 (6, 'vmc.Config Report.DefaultLookbackDays and Report.LookbackPresetsDays exist',
     CASE WHEN (SELECT COUNT(*) FROM vmc.Config WHERE ConfigKey IN ('Report.DefaultLookbackDays', 'Report.LookbackPresetsDays')) = 2 THEN 'PASS' ELSE 'FAIL' END)
) AS c (n, Description, Result) ORDER BY n;
GO
