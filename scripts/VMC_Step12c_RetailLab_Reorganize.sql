/*==============================================================================
  Index Maintenance Command Center (VMC) - Fast v1
  Step 12c: give RetailLab its second Reorganize index (IX_Sale_Store_SoldAt), then capture it again.

  LAB ONLY. What Step 12b measured: 60 rounds of UPDATEs on SoldAt left IX_Sale_Store_SoldAt at 1.15% and 5,469 pages.
  Why: the index was built at 99.6% page density, which still leaves room for about one more ~25-byte row per page,
  and an UPDATE of a key is a delete plus an insert, so every round freed as much space as it used. No page had to split.
  This step INSERTS new sales instead (no deletes), so the pages fill and then split. It runs in rounds and stops as soon
  as the index reaches 15% fragmentation, printing each round.
==============================================================================*/
SET NOCOUNT ON;
GO
USE VLDBMaint;
GO
IF DB_ID(N'RetailLab') IS NULL THROW 50430, N'RetailLab does not exist: run Step 12 first.', 1;
IF EXISTS (SELECT 1 FROM vmc.QueueItem WHERE Status = 'Running')
    THROW 50431, N'A VMC queue item is Running. Wait for it to finish, then run Step 12c again.', 1;
GO
USE RetailLab;
GO
DECLARE @round int = 0, @n int, @frag decimal(9, 2), @pages bigint, @rows int, @msg nvarchar(400),
        @ix int = (SELECT index_id FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.Sale') AND name = N'IX_Sale_Store_SoldAt');

SELECT @frag = ps.avg_fragmentation_in_percent, @pages = ps.page_count
FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'dbo.Sale'), @ix, NULL, 'LIMITED') AS ps WHERE ps.index_level = 0;
SET @msg = CONCAT(N'  IX_Sale_Store_SoldAt before: fragmentation ', @frag, N'%, ', @pages, N' pages');
RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;

WHILE @frag < 15 AND @round < 40
BEGIN
    SET @n = CAST(@pages * 0.25 AS int);                 -- a quarter of the pages' worth of new rows per round
    INSERT dbo.Sale (StoreId, ProductCode, SoldAt, Qty, Price, Basket)
    SELECT TOP (@n)
           1 + ABS(CHECKSUM(NEWID())) % 400,
           CONCAT('P', RIGHT(CONCAT('00000000000', ABS(CHECKSUM(NEWID())) % 50000), 11)),
           DATEADD(MINUTE, -ABS(CHECKSUM(NEWID())) % 1000000, '20261201'),
           1 + ABS(CHECKSUM(a.object_id, b.object_id)) % 12,
           CAST(1 + ABS(CHECKSUM(NEWID())) % 20000 / 100.0 AS decimal(10,2)),
           NEWID()
    FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b;
    SET @rows = @@ROWCOUNT;
    SELECT @frag = ps.avg_fragmentation_in_percent, @pages = ps.page_count
    FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'dbo.Sale'), @ix, NULL, 'LIMITED') AS ps WHERE ps.index_level = 0;
    SET @round += 1;
    SET @msg = CONCAT(N'  IX_Sale_Store_SoldAt round ', @round, N': ', @rows, N' new rows, fragmentation ', @frag, N'%, ', @pages, N' pages');
    RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
END;
GO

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
       CAST(SUM(c.PageCount * c.AvgFragmentationPct) / NULLIF(SUM(c.PageCount), 0) AS decimal(6, 1)) AS FragPct,
       CAST(SUM(c.PageCount * c.AvgPageDensityPct) / NULLIF(SUM(CASE WHEN c.AvgPageDensityPct IS NOT NULL THEN c.PageCount END), 0) AS decimal(6, 1)) AS DensityPct
INTO #cat
FROM vmc.vw_IndexCandidate AS c
WHERE c.DatabaseName = N'RetailLab'
GROUP BY c.TableName, c.IndexName;

SELECT TableName, IndexName, FragPct, DensityPct,
       CASE WHEN FragPct >= @rf OR DensityPct < @rd THEN 'Rebuild' WHEN FragPct >= @of THEN 'Reorganize' ELSE 'OK' END AS Category
FROM #cat ORDER BY Category, TableName, IndexName;

SELECT 1 AS [Check], 'RetailLab has at least 2 Rebuild and 2 Reorganize indexes' AS Description,
       CASE WHEN (SELECT COUNT(*) FROM #cat WHERE FragPct >= @rf OR DensityPct < @rd) >= 2
             AND (SELECT COUNT(*) FROM #cat WHERE NOT (FragPct >= @rf OR DensityPct < @rd) AND FragPct >= @of) >= 2
            THEN 'PASS' ELSE 'FAIL' END AS Result;
GO
