/*==============================================================================
  Index Maintenance Command Center (VMC) - Fast v1
  Step 12d: a big Reorganize index in RetailLab, so the queue shows a reorganize In progress for minutes.

  LAB ONLY. Creates RetailLab.dbo.ReorgDemo, a table whose clustered index PK_ReorgDemo is keyed on a random
  uniqueidentifier with a 300-byte filler column (about 24 rows per page), so it is big and every random insert
  into a full page splits it.

    1. Creates the table if missing (or when Recreate=1) as a heap, loads TargetGB of rows (minimally logged in SIMPLE
       recovery), then builds the clustered primary key at FILLFACTOR 100: pages full, fragmentation about 0%.
       If the table is already loaded but not compact (fragmentation above TargetFrag + 5, or density below the rebuild
       threshold), it is first rebuilt at FILLFACTOR 100 (lab preparation, not VMC work).
       First run (11 Dec) measured why: NEWID() in a derived table is evaluated again after the ORDER BY sort, so an
       "ordered" load still went in random order (99.2% fragmentation). Building the key after the load avoids that.
    2. Inserts random keys in rounds (3% of the pages per round), measuring after every round (LIMITED scan),
       and stops at TargetFrag %, below the rebuild threshold, so the index lands in the Reorganize band.
    3. Captures RetailLab and prints its categories, then 4 checks.

  Run it again after each test: a reorganize compacts the index back to about 0%, and this step simply
  re-fragments it (no reload) unless Recreate=1.

  Size and time: REORGANIZE is single-threaded and logs every page it moves, so its time grows with the size and
  the fragmentation. 3 GB at 20% is the starting point for about 3 minutes on a lab PC. If the reorganize ends much
  faster or slower, run this again with Recreate=1 and a different TargetGB (time roughly follows size).
  Space needed in RetailLab's folder: about TargetGB for data, plus the load sort in tempdb.
  Never deletes backups, never shrinks a file.
==============================================================================*/
:setvar TargetGB   "3"
:setvar TargetFrag "20"
:setvar Recreate   "0"
SET NOCOUNT ON;
GO
USE VLDBMaint;
GO
IF DB_ID(N'RetailLab') IS NULL THROW 50440, N'RetailLab does not exist: run Step 12 first.', 1;
IF EXISTS (SELECT 1 FROM vmc.QueueItem WHERE Status = 'Running')
    THROW 50441, N'A VMC queue item is Running. Wait for it to finish, then run Step 12d again.', 1;
IF NOT EXISTS (SELECT 1 FROM vmc.TargetDatabase WHERE DatabaseName = N'RetailLab' AND IsEnabled = 1)
    THROW 50442, N'RetailLab is not watched by VMC: run Step 12 first (it watches RetailLab).', 1;
DECLARE @rf decimal(9, 2) = TRY_CONVERT(decimal(9, 2), vmc.fn_Config('Plan.RebuildFragmentationPct')),
        @of decimal(9, 2) = TRY_CONVERT(decimal(9, 2), vmc.fn_Config('Plan.ReorganizeFragmentationPct'));
IF NOT ($(TargetFrag) >= @of AND $(TargetFrag) + 4 < @rf)
BEGIN
    DECLARE @e nvarchar(300) = CONCAT(N'TargetFrag must be at least ', @of, N' and at least 4 below ', @rf,
                                      N' (vmc.Config reorganize and rebuild thresholds).');
    THROW 50443, @e, 1;
END;
GO

USE RetailLab;
GO
/*------------------------------------------------------------------ 1. table and load */
IF $(Recreate) = 1 AND OBJECT_ID(N'dbo.ReorgDemo') IS NOT NULL
BEGIN
    DROP TABLE dbo.ReorgDemo;
    RAISERROR(N'  Recreate=1: dbo.ReorgDemo dropped (lab table made by this step).', 0, 1) WITH NOWAIT;
END;

IF OBJECT_ID(N'dbo.ReorgDemo') IS NULL
    CREATE TABLE dbo.ReorgDemo           -- a heap first; the primary key is built after the load
    (
        Code     uniqueidentifier NOT NULL,
        Filler   char(300)        NOT NULL,
        AddedAt  datetime2(0)     NOT NULL CONSTRAINT DF_ReorgDemo_AddedAt DEFAULT (SYSDATETIME())
    );
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ReorgDemo)
BEGIN
    DECLARE @rows bigint = CAST($(TargetGB) AS bigint) * 131072 * 24,   -- GB -> 8 KB pages -> about 24 rows per page
            @t0 datetime2 = SYSDATETIME(), @msg nvarchar(400);
    SET @msg = CONCAT(N'  Loading ', FORMAT(@rows, 'N0'), N' rows in key order (about ', $(TargetGB), N' GB). This takes a few minutes.');
    RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;

    INSERT dbo.ReorgDemo WITH (TABLOCK) (Code, Filler)
    SELECT TOP (@rows) NEWID(), REPLICATE('r', 300)
    FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b CROSS JOIN sys.all_objects AS c;
    DECLARE @loaded bigint = ROWCOUNT_BIG();

    SET @msg = CONCAT(N'  Loaded ', FORMAT(@loaded, 'N0'), N' rows in ', DATEDIFF(SECOND, @t0, SYSDATETIME()), N' s.');
    RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
    CHECKPOINT;   -- SIMPLE recovery: lets the log space be reused
END
ELSE
    RAISERROR(N'  dbo.ReorgDemo already loaded (Recreate=1 reloads it).', 0, 1) WITH NOWAIT;
GO

/*------------------------------------------------------------------ 1b. make it compact: key built, or rebuilt at FILLFACTOR 100 */
DECLARE @t0 datetime2 = SYSDATETIME(), @msg nvarchar(400), @frag decimal(9, 2), @dens decimal(9, 2), @pages bigint,
        @rd decimal(9, 2) = (SELECT TRY_CONVERT(decimal(9, 2), ConfigValue) FROM VLDBMaint.vmc.Config WHERE ConfigKey = 'Plan.RebuildPageDensityPct');
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.ReorgDemo') AND name = N'PK_ReorgDemo')
BEGIN
    RAISERROR(N'  Building PK_ReorgDemo (clustered, FILLFACTOR 100, sort in tempdb). This takes a few minutes.', 0, 1) WITH NOWAIT;
    ALTER TABLE dbo.ReorgDemo ADD CONSTRAINT PK_ReorgDemo PRIMARY KEY CLUSTERED (Code)
        WITH (FILLFACTOR = 100, SORT_IN_TEMPDB = ON);
    SET @msg = CONCAT(N'  PK_ReorgDemo built in ', DATEDIFF(SECOND, @t0, SYSDATETIME()), N' s.');
    RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
END
ELSE
BEGIN
    SELECT @frag = ps.avg_fragmentation_in_percent, @dens = ps.avg_page_space_used_in_percent, @pages = ps.page_count
    FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'dbo.ReorgDemo'), 1, NULL, 'SAMPLED') AS ps WHERE ps.index_level = 0;
    IF @frag > $(TargetFrag) + 5 OR @dens < @rd
    BEGIN
        SET @msg = CONCAT(N'  PK_ReorgDemo is not compact (fragmentation ', @frag, N'%, density ', @dens,
                          N'%): rebuilding it at FILLFACTOR 100 first (lab preparation). This takes a few minutes.');
        RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
        ALTER INDEX PK_ReorgDemo ON dbo.ReorgDemo REBUILD WITH (FILLFACTOR = 100, SORT_IN_TEMPDB = ON);
        SET @msg = CONCAT(N'  Rebuilt in ', DATEDIFF(SECOND, @t0, SYSDATETIME()), N' s.');
        RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
    END;
END;
CHECKPOINT;
GO

/*------------------------------------------------------------------ 2. fragment into the Reorganize band */
DECLARE @round int = 0, @n int, @frag decimal(9, 2), @pages bigint, @added int, @msg nvarchar(400);

SELECT @frag = ps.avg_fragmentation_in_percent, @pages = ps.page_count
FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'dbo.ReorgDemo'), 1, NULL, 'LIMITED') AS ps WHERE ps.index_level = 0;
SET @msg = CONCAT(N'  PK_ReorgDemo before: fragmentation ', @frag, N'%, ', FORMAT(@pages, 'N0'), N' pages (',
                  CAST(@pages * 8 / 1048576.0 AS decimal(9, 2)), N' GB)');
RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;

WHILE @frag < $(TargetFrag) AND @round < 20
BEGIN
    SET @n = CAST(@pages * 0.03 AS int);    -- 3% of the pages' worth of random keys: almost every one splits a full page
    INSERT dbo.ReorgDemo (Code, Filler)
    SELECT TOP (@n) NEWID(), REPLICATE('f', 300)
    FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b;
    SET @added = @@ROWCOUNT;
    SELECT @frag = ps.avg_fragmentation_in_percent, @pages = ps.page_count
    FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'dbo.ReorgDemo'), 1, NULL, 'LIMITED') AS ps WHERE ps.index_level = 0;
    SET @round += 1;
    SET @msg = CONCAT(N'  round ', @round, N': ', FORMAT(@added, 'N0'), N' random rows, fragmentation ', @frag, N'%, ',
                      FORMAT(@pages, 'N0'), N' pages');
    RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
    CHECKPOINT;
END;
GO

/*------------------------------------------------------------------ 3. capture and checks */
USE VLDBMaint;
GO
DECLARE @c int;
EXEC vmc.usp_Capture @DatabaseName = N'RetailLab', @Purpose = 'Adhoc', @CaptureRunId = @c OUTPUT;
DECLARE @m nvarchar(100) = CONCAT(N'Captured RetailLab: capture ', @c, N'.');
RAISERROR(N'%s', 0, 1, @m) WITH NOWAIT;

DECLARE @rf decimal(9, 2) = TRY_CONVERT(decimal(9, 2), vmc.fn_Config('Plan.RebuildFragmentationPct')),
        @rd decimal(9, 2) = TRY_CONVERT(decimal(9, 2), vmc.fn_Config('Plan.RebuildPageDensityPct')),
        @of decimal(9, 2) = TRY_CONVERT(decimal(9, 2), vmc.fn_Config('Plan.ReorganizeFragmentationPct'));
IF OBJECT_ID(N'tempdb..#cat') IS NOT NULL DROP TABLE #cat;
SELECT c.TableName, c.IndexName,
       CAST(SUM(c.PageCount) * 8 / 1048576.0 AS decimal(9, 2)) AS SizeGB,
       CAST(SUM(c.PageCount * c.AvgFragmentationPct) / NULLIF(SUM(c.PageCount), 0) AS decimal(6, 1)) AS FragPct,
       CAST(SUM(c.PageCount * c.AvgPageDensityPct) / NULLIF(SUM(CASE WHEN c.AvgPageDensityPct IS NOT NULL THEN c.PageCount END), 0) AS decimal(6, 1)) AS DensityPct
INTO #cat
FROM vmc.vw_IndexCandidate AS c
WHERE c.DatabaseName = N'RetailLab'
GROUP BY c.TableName, c.IndexName;

SELECT TableName, IndexName, SizeGB, FragPct, DensityPct,
       CASE WHEN FragPct >= @rf OR DensityPct < @rd THEN 'Rebuild' WHEN FragPct >= @of THEN 'Reorganize' ELSE 'OK' END AS Category
FROM #cat ORDER BY Category, TableName, IndexName;

SELECT n AS [Check], Description, Result FROM (VALUES
 (1, 'RetailLab.dbo.ReorgDemo exists and is loaded',
     CASE WHEN EXISTS (SELECT 1 FROM #cat WHERE TableName = N'ReorgDemo' AND IndexName = N'PK_ReorgDemo') THEN 'PASS' ELSE 'FAIL' END),
 (2, 'PK_ReorgDemo is at least 90% of TargetGB',
     CASE WHEN (SELECT SizeGB FROM #cat WHERE IndexName = N'PK_ReorgDemo') >= 0.9 * $(TargetGB) THEN 'PASS' ELSE 'FAIL' END),
 (3, 'PK_ReorgDemo is in the Reorganize band (fragmentation between the two thresholds)',
     CASE WHEN EXISTS (SELECT 1 FROM #cat WHERE IndexName = N'PK_ReorgDemo' AND FragPct >= @of AND FragPct < @rf) THEN 'PASS' ELSE 'FAIL' END),
 (4, 'PK_ReorgDemo page density is above the rebuild density threshold',
     CASE WHEN EXISTS (SELECT 1 FROM #cat WHERE IndexName = N'PK_ReorgDemo' AND DensityPct >= @rd) THEN 'PASS' ELSE 'FAIL' END)
) AS c (n, Description, Result) ORDER BY n;
GO
