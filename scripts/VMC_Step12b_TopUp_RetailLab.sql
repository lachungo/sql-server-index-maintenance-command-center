/*==============================================================================
  Index Maintenance Command Center (VMC) - Fast v1
  Step 12b: top up RetailLab so it has 2 Rebuild and 2 Reorganize indexes, then capture it again.

  LAB ONLY. Step 12 measured IX_Inventory_Store_Product at 9.6% and IX_Sale_Store_SoldAt at 1.1% (targets 45% and 15%).
  This runs their rounds again and prints, for every round, the rows changed and the fragmentation measured,
  so the result is visible, not assumed. Uses vmc.usp_LabFragment from Step 12.
==============================================================================*/
SET NOCOUNT ON;
GO
USE VLDBMaint;
GO
IF DB_ID(N'RetailLab') IS NULL THROW 50420, N'RetailLab does not exist: run Step 12 first.', 1;
IF OBJECT_ID(N'vmc.usp_LabFragment', N'P') IS NULL THROW 50421, N'vmc.usp_LabFragment is missing: run Step 12 first.', 1;
IF EXISTS (SELECT 1 FROM vmc.QueueItem WHERE Status = 'Running')
    THROW 50422, N'A VMC queue item is Running. Wait for it to finish, then run Step 12b again.', 1;
GO

/*------------------------------------------------------------------ before: what SQL Server measures now */
USE RetailLab;
GO
SELECT OBJECT_NAME(ps.object_id) AS TableName, i.name AS IndexName, ps.page_count AS Pages,
       CAST(ps.avg_fragmentation_in_percent AS decimal(6, 1)) AS FragPct_Before
FROM sys.dm_db_index_physical_stats(DB_ID(), NULL, NULL, NULL, 'LIMITED') AS ps
JOIN sys.indexes AS i ON i.object_id = ps.object_id AND i.index_id = ps.index_id
WHERE ps.index_level = 0 AND i.name IN (N'IX_Inventory_Store_Product', N'IX_Sale_Store_SoldAt')
ORDER BY IndexName;
GO

/*------------------------------------------------------------------ rounds, printed one by one */
DECLARE @round int = 0, @n int, @frag decimal(9, 2), @pages bigint, @rows int, @msg nvarchar(400);

-- IX_Inventory_Store_Product -> Rebuild (target 45%)
SELECT @frag = ps.avg_fragmentation_in_percent, @pages = ps.page_count
FROM sys.dm_db_index_physical_stats(DB_ID(N'RetailLab'), OBJECT_ID(N'RetailLab.dbo.Inventory'),
       (SELECT index_id FROM RetailLab.sys.indexes WHERE object_id = OBJECT_ID(N'RetailLab.dbo.Inventory') AND name = N'IX_Inventory_Store_Product'), NULL, 'LIMITED') AS ps
WHERE ps.index_level = 0;
WHILE @frag < 45 AND @round < 60
BEGIN
    SET @n = CASE WHEN @pages * 0.3 < 200 THEN 200 ELSE CAST(@pages * 0.3 AS int) END;
    UPDATE TOP (@n) RetailLab.dbo.Inventory
    SET ProductCode = CONCAT('P', RIGHT(CONCAT('00000000000', ABS(CHECKSUM(NEWID())) % 50000), 11))
    WHERE InventoryId % 41 = @round % 41;
    SET @rows = @@ROWCOUNT;
    SELECT @frag = ps.avg_fragmentation_in_percent, @pages = ps.page_count
    FROM sys.dm_db_index_physical_stats(DB_ID(N'RetailLab'), OBJECT_ID(N'RetailLab.dbo.Inventory'),
           (SELECT index_id FROM RetailLab.sys.indexes WHERE object_id = OBJECT_ID(N'RetailLab.dbo.Inventory') AND name = N'IX_Inventory_Store_Product'), NULL, 'LIMITED') AS ps
    WHERE ps.index_level = 0;
    SET @round += 1;
    SET @msg = CONCAT(N'  IX_Inventory_Store_Product round ', @round, N': ', @rows, N' rows changed, fragmentation ', @frag, N'%, ', @pages, N' pages');
    RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
END;

-- IX_Sale_Store_SoldAt -> Reorganize (target 15%, small rounds)
SET @round = 0;
SELECT @frag = ps.avg_fragmentation_in_percent, @pages = ps.page_count
FROM sys.dm_db_index_physical_stats(DB_ID(N'RetailLab'), OBJECT_ID(N'RetailLab.dbo.Sale'),
       (SELECT index_id FROM RetailLab.sys.indexes WHERE object_id = OBJECT_ID(N'RetailLab.dbo.Sale') AND name = N'IX_Sale_Store_SoldAt'), NULL, 'LIMITED') AS ps
WHERE ps.index_level = 0;
WHILE @frag < 15 AND @round < 60
BEGIN
    SET @n = CASE WHEN @pages * 0.03 < 100 THEN 100 ELSE CAST(@pages * 0.03 AS int) END;
    UPDATE TOP (@n) RetailLab.dbo.Sale
    SET SoldAt = DATEADD(MINUTE, -ABS(CHECKSUM(NEWID())) % 1000000, '20261201')
    WHERE SaleId % 43 = @round % 43;
    SET @rows = @@ROWCOUNT;
    SELECT @frag = ps.avg_fragmentation_in_percent, @pages = ps.page_count
    FROM sys.dm_db_index_physical_stats(DB_ID(N'RetailLab'), OBJECT_ID(N'RetailLab.dbo.Sale'),
           (SELECT index_id FROM RetailLab.sys.indexes WHERE object_id = OBJECT_ID(N'RetailLab.dbo.Sale') AND name = N'IX_Sale_Store_SoldAt'), NULL, 'LIMITED') AS ps
    WHERE ps.index_level = 0;
    SET @round += 1;
    SET @msg = CONCAT(N'  IX_Sale_Store_SoldAt round ', @round, N': ', @rows, N' rows changed, fragmentation ', @frag, N'%, ', @pages, N' pages');
    RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
END;
GO

/*------------------------------------------------------------------ capture RetailLab and show it */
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
