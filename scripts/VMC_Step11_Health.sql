/*==============================================================================
  VLDB Maintenance Command Center (VMC) - Fast v1
  Step 11: health summary for the landing page

  Installs in VLDBMaint (CREATE OR ALTER, safe to re-run). Install it on EVERY instance that
  the landing page shows: each instance reports on itself from its own VLDBMaint.

    vmc.MonitoredInstance   the instances the landing page lists, each with its environment (Prod, QA, Dev, Lab),
                            used on the instance that runs the page
    vmc.usp_HealthSummary   one row per online user database of the instance (watched by VMC or not):
                            how many indexes and statistics are
                            healthy, were maintained inside the time range, or need work and were NOT
                            maintained inside the time range (the red slice)

  Definitions (all thresholds from vmc.Config, the same ones the planner and the page use):
    Rebuild pie, per index (partitions combined, weighted by pages), from the latest capture:
      needs a rebuild   = fragmentation >= Plan.RebuildFragmentationPct OR page density < Plan.RebuildPageDensityPct
      red               = needs a rebuild AND no VMC rebuild/move finished after that capture
                          (a rebuild earlier in the range does not count: the index re-fragmented since)
      red, untouched    = red AND not rebuilt within the range either (RebuildRedOld)
      done in range     = not red AND a VMC rebuild/move finished in the range
      healthy           = the rest
    Reorganize pie, per index:
      needs a reorganize = not a rebuild case AND fragmentation >= Plan.ReorganizeFragmentationPct
      red                = needs a reorganize AND no VMC reorganize or rebuild finished after that capture
    Statistics pie, per statistic, from the latest capture:
      needs an update = the planner's rule (Stats.MinModifications and Stats.ModificationPct or
                        Stats.MaxAgeDays, or never built while the table has rows)
      red             = needs an update (measured at the capture) AND VMC has not updated it since that capture
      red, untouched  = red AND last updated before the range (or never)
      done in range   = not red AND last updated inside the range (SQL Server's date, so it counts work by anyone)

  "Done in range" for indexes counts only work VMC recorded: SQL Server keeps no date of the last
  rebuild or reorganize. Work done outside VMC shows through the measured state of the next capture.
  The measured state is only as fresh as the latest capture; its time is returned with every row.
  A database with no capture yet is listed with zero counts and CapturedAt NULL. IsWatched = 1 when it is an
  enabled row of vmc.TargetDatabase (only those are planned and run; the others can be captured and looked at).
==============================================================================*/
SET NOCOUNT ON;
GO
USE VLDBMaint;
GO

IF OBJECT_ID(N'vmc.MonitoredInstance', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.MonitoredInstance
    (
        InstanceName  nvarchar(256)  NOT NULL CONSTRAINT PK_MonitoredInstance PRIMARY KEY,
        DisplayName   nvarchar(100)  NULL,
        AddedBy       sysname        NOT NULL CONSTRAINT DF_MonitoredInstance_AddedBy DEFAULT (SUSER_SNAME()),
        AddedAt       datetime2(3)   NOT NULL CONSTRAINT DF_MonitoredInstance_AddedAt DEFAULT (SYSDATETIME())
    );
    RAISERROR('Created vmc.MonitoredInstance.', 0, 1) WITH NOWAIT;
END;
GO

IF COL_LENGTH(N'vmc.MonitoredInstance', N'Environment') IS NULL
BEGIN
    ALTER TABLE vmc.MonitoredInstance ADD Environment varchar(10) NULL
        CONSTRAINT CK_MonitoredInstance_Environment CHECK (Environment IS NULL OR Environment IN ('Prod', 'QA', 'Dev', 'Lab'));
    RAISERROR('Added vmc.MonitoredInstance.Environment (Prod, QA, Dev, Lab).', 0, 1) WITH NOWAIT;
END;
GO

INSERT vmc.Config (ConfigKey, ConfigValue, DataType, Category, Description)
SELECT v.ConfigKey, v.ConfigValue, v.DataType, v.Category, v.Description
FROM (VALUES
    ('Page.DefaultRangeDays', N'30', 'int', 'Page',
     N'Default time range of the landing page pies: work not done within this many days counts as red when it is needed.'),
    ('Page.HomeListed', N'0', 'bit', 'Page',
     N'Set to 1 by VMC_Page.ps1 after it first puts the home instance on the instance list, so a home instance you remove stays removed.')
) AS v (ConfigKey, ConfigValue, DataType, Category, Description)
WHERE NOT EXISTS (SELECT 1 FROM vmc.Config AS c WHERE c.ConfigKey = v.ConfigKey);
GO

CREATE OR ALTER PROCEDURE vmc.usp_HealthSummary
    @Days         int     = NULL,    -- NULL = vmc.Config Page.DefaultRangeDays
    @DatabaseName sysname = NULL     -- NULL = every online user database
AS
BEGIN
    SET NOCOUNT ON;

    SET @Days = ISNULL(@Days, TRY_CONVERT(int, vmc.fn_Config('Page.DefaultRangeDays')));
    IF @Days IS NULL OR @Days < 1 SET @Days = 30;

    DECLARE @cut     datetime2(3)  = DATEADD(DAY, -@Days, SYSDATETIME()),
            @rf      decimal(9, 4) = TRY_CONVERT(decimal(9, 4), vmc.fn_Config('Plan.RebuildFragmentationPct')),
            @rd      decimal(9, 4) = TRY_CONVERT(decimal(9, 4), vmc.fn_Config('Plan.RebuildPageDensityPct')),
            @of      decimal(9, 4) = TRY_CONVERT(decimal(9, 4), vmc.fn_Config('Plan.ReorganizeFragmentationPct')),
            @minMods bigint        = TRY_CONVERT(bigint, vmc.fn_Config('Stats.MinModifications')),
            @modPct  decimal(9, 4) = TRY_CONVERT(decimal(9, 4), vmc.fn_Config('Stats.ModificationPct')),
            @maxAge  int           = TRY_CONVERT(int, vmc.fn_Config('Stats.MaxAgeDays'));

    /*-------------------------------------------------- indexes, one row per index */
    WITH ix AS
    (
        SELECT c.DatabaseName, c.SchemaName, c.TableName, c.IndexName,
               MAX(c.CapturedAt) AS CapturedAt,
               SUM(c.SizeMB) AS SizeMB,
               SUM(c.PageCount * c.AvgFragmentationPct) / NULLIF(SUM(c.PageCount), 0) AS Frag,
               SUM(c.PageCount * c.AvgPageDensityPct)
                   / NULLIF(SUM(CASE WHEN c.AvgPageDensityPct IS NOT NULL THEN c.PageCount END), 0) AS Dens
        FROM vmc.vw_IndexCandidate AS c
        WHERE @DatabaseName IS NULL OR c.DatabaseName = @DatabaseName
        GROUP BY c.DatabaseName, c.SchemaName, c.TableName, c.IndexName
    ),
    k AS
    (
        SELECT ix.*,
               CASE WHEN ix.Frag >= @rf OR ix.Dens < @rd THEN 1 ELSE 0 END AS NeedRebuild,
               CASE WHEN NOT (ix.Frag >= @rf OR ix.Dens < @rd) AND ix.Frag >= @of THEN 1 ELSE 0 END AS NeedReorg,
               w.LastRebuild, w.LastReorg
        FROM ix
        OUTER APPLY (SELECT MAX(CASE WHEN p.PhaseName IN ('Move', 'Return', 'Rebuild', 'Resume') THEN p.EndedAt END) AS LastRebuild,
                            MAX(CASE WHEN p.PhaseName = 'Reorganize' THEN p.EndedAt END)                         AS LastReorg
                     FROM vmc.QueuePhase AS p
                     JOIN vmc.QueueItem AS q ON q.QueueItemId = p.QueueItemId
                     WHERE q.DatabaseName = ix.DatabaseName AND q.ItemType = 'Index' AND q.SchemaName = ix.SchemaName
                       AND q.TableName = ix.TableName AND q.IndexName = ix.IndexName AND p.Status = 'Done') AS w
    ),
    c AS
    (
        -- red = the latest capture measured the need, and no VMC work on the index finished after that capture.
        -- (Work done before the capture did not fix what the capture measured: the index re-fragmented since.)
        SELECT k.*,
               CASE WHEN k.NeedRebuild = 1 AND ISNULL(k.LastRebuild, '19000101') < k.CapturedAt THEN 1 ELSE 0 END AS RebuildRed,
               CASE WHEN k.NeedReorg = 1
                         AND ISNULL(k.LastReorg, '19000101') < k.CapturedAt AND ISNULL(k.LastRebuild, '19000101') < k.CapturedAt THEN 1 ELSE 0 END AS ReorgRed
        FROM k
    ),
    ixs AS
    (
        SELECT DatabaseName,
               MAX(CapturedAt) AS IndexCapturedAt,
               COUNT(*) AS Indexes,
               SUM(RebuildRed) AS RebuildRed,
               SUM(CASE WHEN RebuildRed = 1 AND ISNULL(LastRebuild, '19000101') < @cut THEN 1 ELSE 0 END) AS RebuildRedOld,
               SUM(CASE WHEN RebuildRed = 0 AND LastRebuild >= @cut THEN 1 ELSE 0 END) AS RebuildDone,
               CAST(SUM(CASE WHEN RebuildRed = 1 THEN SizeMB ELSE 0 END) / 1024.0 AS decimal(18, 2)) AS RebuildRedGB,
               SUM(ReorgRed) AS ReorgRed,
               SUM(CASE WHEN ReorgRed = 1 AND ISNULL(LastReorg, '19000101') < @cut AND ISNULL(LastRebuild, '19000101') < @cut THEN 1 ELSE 0 END) AS ReorgRedOld,
               SUM(CASE WHEN ReorgRed = 0 AND (LastReorg >= @cut OR LastRebuild >= @cut) THEN 1 ELSE 0 END) AS ReorgDone,
               CAST(SUM(CASE WHEN ReorgRed = 1 THEN SizeMB ELSE 0 END) / 1024.0 AS decimal(18, 2)) AS ReorgRedGB,
               SUM(NeedRebuild) AS NeedRebuild,
               SUM(NeedReorg) AS NeedReorg
        FROM c
        GROUP BY DatabaseName
    ),
    /*-------------------------------------------------- statistics, one row per statistic */
    st AS
    (
        SELECT s.DatabaseName,
               MAX(s.CaptureRunId) AS StatsCaptureRunId,
               COUNT(*) AS StatsCount,
               SUM(x.Red) AS StatsRed,
               SUM(CASE WHEN x.Red = 1 AND (s.LastUpdated IS NULL OR s.LastUpdated < @cut) THEN 1 ELSE 0 END) AS StatsRedOld,
               SUM(CASE WHEN x.Red = 0 AND (s.LastUpdated >= @cut OR u.LastVmcUpdate >= @cut) THEN 1 ELSE 0 END) AS StatsDone,
               SUM(x.Need) AS NeedStats,
               SUM(CASE WHEN s.LastUpdated IS NULL THEN 1 ELSE 0 END) AS StatsNeverBuilt
        FROM vmc.vw_StatsCandidate AS s
        CROSS APPLY (SELECT CASE WHEN (ISNULL(s.ModificationCounter, 0) >= @minMods
                                       AND (ISNULL(s.ModificationPct, 0) >= @modPct OR s.[Rows] = 0 OR s.AgeDays >= @maxAge))
                                   OR (s.LastUpdated IS NULL AND ISNULL(s.TableRows, 0) >= @minMods)
                                 THEN 1 ELSE 0 END AS Need) AS n
        OUTER APPLY (SELECT r.EndedAt AS CapturedAt FROM vmc.CaptureRun AS r WHERE r.CaptureRunId = s.CaptureRunId) AS cap
        OUTER APPLY (SELECT MAX(p.EndedAt) AS LastVmcUpdate
                     FROM vmc.QueuePhase AS p
                     JOIN vmc.QueueItem AS q ON q.QueueItemId = p.QueueItemId
                     WHERE q.DatabaseName = s.DatabaseName AND q.ItemType = 'Statistics' AND q.SchemaName = s.SchemaName
                       AND q.TableName = s.TableName AND q.StatsName = s.StatsName AND p.Status = 'Done') AS u
        -- red = the capture measured the need and VMC has not updated it since that capture
        CROSS APPLY (SELECT CASE WHEN n.Need = 1 AND ISNULL(u.LastVmcUpdate, '19000101') < ISNULL(cap.CapturedAt, SYSDATETIME()) THEN 1 ELSE 0 END AS Red,
                            n.Need) AS x
        WHERE @DatabaseName IS NULL OR s.DatabaseName = @DatabaseName
        GROUP BY s.DatabaseName
    )
    SELECT d.name AS DatabaseName,
           CASE WHEN t.IsEnabled = 1 THEN 1 ELSE 0 END          AS IsWatched,
           @Days                                                AS RangeDays,
           @cut                                                 AS RangeStart,
           cr.CaptureRunId,
           cr.EndedAt                                           AS CapturedAt,
           DATEDIFF(MINUTE, cr.EndedAt, SYSDATETIME()) / 60.0   AS CaptureAgeHours,
           CASE WHEN EXISTS (SELECT 1 FROM vmc.QueueItem AS q
                             WHERE q.DatabaseName = d.name COLLATE DATABASE_DEFAULT AND q.ItemType = 'Index' AND q.Status = 'Done'
                               AND q.EndedAt > cr.EndedAt) THEN 1 ELSE 0 END AS CaptureStale,
           ISNULL(i.Indexes, 0)      AS Indexes,
           ISNULL(i.RebuildRed, 0)   AS RebuildRed,
           ISNULL(i.RebuildRedOld, 0) AS RebuildRedOld,
           ISNULL(i.RebuildDone, 0)  AS RebuildDone,
           ISNULL(i.Indexes, 0) - ISNULL(i.RebuildRed, 0) - ISNULL(i.RebuildDone, 0) AS RebuildHealthy,
           ISNULL(i.RebuildRedGB, 0) AS RebuildRedGB,
           ISNULL(i.ReorgRed, 0)     AS ReorgRed,
           ISNULL(i.ReorgRedOld, 0)  AS ReorgRedOld,
           ISNULL(i.ReorgDone, 0)    AS ReorgDone,
           ISNULL(i.Indexes, 0) - ISNULL(i.ReorgRed, 0) - ISNULL(i.ReorgDone, 0) AS ReorgHealthy,
           ISNULL(i.ReorgRedGB, 0)   AS ReorgRedGB,
           ISNULL(s.StatsCount, 0)   AS StatsCount,
           ISNULL(s.StatsRed, 0)     AS StatsRed,
           ISNULL(s.StatsRedOld, 0)  AS StatsRedOld,
           ISNULL(s.StatsDone, 0)    AS StatsDone,
           ISNULL(s.StatsCount, 0) - ISNULL(s.StatsRed, 0) - ISNULL(s.StatsDone, 0) AS StatsHealthy,
           ISNULL(s.StatsNeverBuilt, 0) AS StatsNeverBuilt,
           (SELECT COUNT(*) FROM vmc.QueueItem AS q
            WHERE q.DatabaseName = d.name COLLATE DATABASE_DEFAULT
              AND q.Status IN ('Queued', 'Planned', 'Running', 'Paused')) AS OpenQueueItems
    FROM sys.databases AS d
    LEFT JOIN vmc.TargetDatabase AS t ON t.DatabaseName = d.name COLLATE DATABASE_DEFAULT
    OUTER APPLY (SELECT TOP (1) r.CaptureRunId, r.EndedAt FROM vmc.CaptureRun AS r
                 WHERE r.DatabaseName = d.name COLLATE DATABASE_DEFAULT AND r.Status = 'Done' AND r.Purpose IN ('Plan', 'Adhoc')
                 ORDER BY r.CaptureRunId DESC) AS cr
    LEFT JOIN ixs AS i ON i.DatabaseName = d.name COLLATE DATABASE_DEFAULT
    LEFT JOIN st  AS s ON s.DatabaseName = d.name COLLATE DATABASE_DEFAULT
    WHERE d.database_id > 4                      -- not master, tempdb, model, msdb
      AND d.name <> N'VLDBMaint'
      AND d.state_desc = N'ONLINE'
      AND d.source_database_id IS NULL           -- not a database snapshot
      AND (@DatabaseName IS NULL OR d.name = @DatabaseName)
    ORDER BY CASE WHEN t.IsEnabled = 1 THEN 0 ELSE 1 END, d.name;
END;
GO

/*------------------------------------------------------------------ show it */
EXEC vmc.usp_HealthSummary;
GO

SELECT 1 AS [Check], 'vmc.usp_HealthSummary installed' AS Description,
       CASE WHEN OBJECT_ID(N'vmc.usp_HealthSummary', N'P') IS NOT NULL THEN 'PASS' ELSE 'FAIL' END AS Result
UNION ALL
SELECT 2, 'vmc.MonitoredInstance exists',
       CASE WHEN OBJECT_ID(N'vmc.MonitoredInstance', N'U') IS NOT NULL THEN 'PASS' ELSE 'FAIL' END
UNION ALL
SELECT 3, 'vmc.MonitoredInstance.Environment exists',
       CASE WHEN COL_LENGTH(N'vmc.MonitoredInstance', N'Environment') IS NOT NULL THEN 'PASS' ELSE 'FAIL' END
UNION ALL
SELECT 4, 'Page.DefaultRangeDays in vmc.Config',
       CASE WHEN vmc.fn_Config('Page.DefaultRangeDays') IS NOT NULL THEN 'PASS' ELSE 'FAIL' END;
GO
