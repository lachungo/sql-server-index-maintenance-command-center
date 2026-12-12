/*==============================================================================
  VLDB Maintenance Command Center (VMC) - Fast v1
  Step 10: put fragmentation back into the LAB database, so the page shows
           Rebuild / Reorganize categories and expected times on real data.

  LAB ONLY. Refuses to run on any database other than VLDBLab.

  What it changes (ordinary UPDATEs, the kind of churn production does every day):
    1. dbo.OrderLine.ProductId  on 1 row in 20 (5% of ids)   -> moves rows inside IX_OrderLine_Product: page splits
    2. dbo.OrderLine.CustomerId on 1 row in 250 (0.4%) -> fewer moves inside IX_OrderLine_Customer_Date
    3. dbo.OrderLineHistory.Payload widened to 100 characters on 1 row in 25 (4%)
                                                      -> rows grow in PK_OrderLineHistory: page splits
  Not touched: IX_OrderLine_TrackingCode (7.5 GB on FG_Spare_A), PK_OrderLine.

  Safety:
    - refuses while a VMC queue item is Running
    - works in batches of 1,000,000 OrderLineId values (short transactions)
    - FULL recovery: takes a log backup whenever the active log passes Log.BackupWhenUsedPct
      and once at the end (to Log.BackupFolder; nothing is deleted, the log chain stays intact)
    - no DROP, no SHRINK, no index DDL

  Row choice: Step 6 deleted every OrderLine row with OrderLineId % 10 = 3, so the ProductId rows use
  OrderLineId % 20 = $(ProductRemainder) (7 by default; a remainder of 3 or 13 would match no rows).
  DoProduct / DoCustomer / DoHistory = 0 skip a part, e.g. -Vars "DoCustomer=0;DoHistory=0".

  Measures before and after (sys.dm_db_index_physical_stats, SAMPLED) and prints them.
  How fragmented each index ends up is measured, not promised: the page then categorises it.
==============================================================================*/
:setvar DatabaseName  "VLDBLab"
:setvar ProductEvery  "20"
:setvar CustomerEvery "250"
:setvar HistoryEvery  "25"
:setvar ProductRemainder "7"
:setvar DoProduct     "1"
:setvar DoCustomer    "1"
:setvar DoHistory     "1"

SET NOCOUNT ON;
GO
USE VLDBMaint;
GO

/*------------------------------------------------------------------ guards */
IF N'$(DatabaseName)' <> N'VLDBLab'
    THROW 50300, N'Step 10 is for the lab database VLDBLab only.', 1;
IF DB_ID(N'$(DatabaseName)') IS NULL
    THROW 50301, N'VLDBLab does not exist.', 1;
IF '$(ProductRemainder)' IN ('3', '13')
    THROW 50303, N'ProductRemainder 3 or 13 matches only rows Step 6 already deleted (OrderLineId % 10 = 3). Use 7.', 1;
IF EXISTS (SELECT 1 FROM vmc.QueueItem WHERE Status = 'Running')
    THROW 50302, N'A VMC queue item is Running. Wait for it to finish, then run Step 10 again.', 1;
RAISERROR('Guards passed: lab database, nothing running.', 0, 1) WITH NOWAIT;
GO

/*------------------------------------------------------------------ helper: log backup when needed */
CREATE OR ALTER PROCEDURE vmc.usp_LabLogBackupIfNeeded
    @DatabaseName sysname,
    @Force        bit = 0,
    @Why          nvarchar(200) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @used decimal(9, 2), @size decimal(18, 2), @limit decimal(9, 2) = TRY_CONVERT(decimal(9, 2), vmc.fn_Config('Log.BackupWhenUsedPct')),
            @folder nvarchar(260) = vmc.fn_Config('Log.BackupFolder'), @file nvarchar(400), @msg nvarchar(1000);

    SELECT @used = CAST(100.0 * active_log_size_mb / NULLIF(total_log_size_mb, 0) AS decimal(9, 2)),
           @size = CAST(total_log_size_mb / 1024.0 AS decimal(18, 2))
    FROM sys.dm_db_log_stats(DB_ID(@DatabaseName));

    IF @Force = 1 OR @used >= ISNULL(@limit, 50)
    BEGIN
        SET @file = CONCAT(@folder, CASE WHEN RIGHT(@folder, 1) = N'\' THEN N'' ELSE N'\' END,
                           @DatabaseName, N'_LOG_', FORMAT(SYSDATETIME(), 'yyyyMMdd_HHmmss_fff'), N'.trn');
        BACKUP LOG @DatabaseName TO DISK = @file WITH COMPRESSION, CHECKSUM;
        SET @msg = CONCAT(N'Active log ', @used, N'% of ', @size, N' GB (', ISNULL(@Why, N'Step 10 lab churn'), N'). Backed up to ', @file,
                          N'. The file stays in the log chain; VMC never deletes backups.');
        INSERT vmc.AuditLog (Action, Detail) VALUES ('LogBackup', @msg);
        RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
    END;
END;
GO

/*------------------------------------------------------------------ measure (before) */
IF OBJECT_ID(N'tempdb..##VmcFrag') IS NOT NULL DROP TABLE ##VmcFrag;
CREATE TABLE ##VmcFrag (Stage varchar(10), IndexName sysname, SizeGB decimal(10, 2), FragPct decimal(6, 2), DensityPct decimal(6, 2), Pages bigint);
GO
USE [$(DatabaseName)];
GO
INSERT ##VmcFrag
SELECT 'Before', i.name,
       CAST(SUM(ps.page_count) * 8 / 1048576.0 AS decimal(10, 2)),
       CAST(SUM(ps.page_count * ps.avg_fragmentation_in_percent) / NULLIF(SUM(ps.page_count), 0) AS decimal(6, 2)),
       CAST(SUM(ps.page_count * ps.avg_page_space_used_in_percent) / NULLIF(SUM(ps.page_count), 0) AS decimal(6, 2)),
       SUM(ps.page_count)
FROM sys.indexes AS i
CROSS APPLY sys.dm_db_index_physical_stats(DB_ID(), i.object_id, i.index_id, NULL, 'SAMPLED') AS ps
WHERE i.name IN (N'IX_OrderLine_Product', N'IX_OrderLine_Customer_Date', N'PK_OrderLineHistory', N'IX_OrderLineHistory_Customer')
  AND ps.index_level = 0 AND ps.alloc_unit_type_desc = 'IN_ROW_DATA'
GROUP BY i.name;
RAISERROR('Measured before.', 0, 1) WITH NOWAIT;
GO

/*------------------------------------------------------------------ 1 + 2: OrderLine churn */
DECLARE @lo bigint, @maxId bigint, @step bigint = 1000000, @n bigint, @total1 bigint = 0, @total2 bigint = 0, @msg nvarchar(400), @t0 datetime2 = SYSDATETIME();
SELECT @lo = MIN(OrderLineId), @maxId = MAX(OrderLineId) FROM dbo.OrderLine;

WHILE @lo <= @maxId AND ('$(DoProduct)' = '1' OR '$(DoCustomer)' = '1')
BEGIN
    IF '$(DoProduct)' = '1'
    BEGIN
        UPDATE dbo.OrderLine
        SET ProductId = (ProductId * 7 + 13) % 10000 + 1
        WHERE OrderLineId >= @lo AND OrderLineId < @lo + @step AND OrderLineId % $(ProductEvery) = $(ProductRemainder);
        SET @n = @@ROWCOUNT; SET @total1 += @n;
    END;

    IF '$(DoCustomer)' = '1'
    BEGIN
        UPDATE dbo.OrderLine
        SET CustomerId = (CustomerId * 3 + 7) % 200000 + 1
        WHERE OrderLineId >= @lo AND OrderLineId < @lo + @step AND OrderLineId % $(CustomerEvery) = 11;
        SET @total2 += @@ROWCOUNT;
    END;

    EXEC VLDBMaint.vmc.usp_LabLogBackupIfNeeded @DatabaseName = N'$(DatabaseName)', @Why = N'Step 10 OrderLine churn';

    SET @lo += @step;
    IF (@lo / @step) % 5 = 0
    BEGIN
        SET @msg = CONCAT(N'  OrderLine: up to id ', FORMAT(@lo, 'N0'), N' of ', FORMAT(@maxId, 'N0'), N', ',
                          FORMAT(@total1, 'N0'), N' ProductId and ', FORMAT(@total2, 'N0'), N' CustomerId changes, ',
                          DATEDIFF(SECOND, @t0, SYSDATETIME()), N' s');
        RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
    END;
END;
SET @msg = CONCAT(N'OrderLine done: ', FORMAT(@total1, 'N0'), N' ProductId and ', FORMAT(@total2, 'N0'), N' CustomerId changes in ',
                  DATEDIFF(SECOND, @t0, SYSDATETIME()), N' s.');
RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
GO

/*------------------------------------------------------------------ 3: OrderLineHistory rows grow */
DECLARE @lo bigint, @maxId bigint, @step bigint = 1000000, @total bigint = 0, @msg nvarchar(400), @t0 datetime2 = SYSDATETIME();
SELECT @lo = MIN(HistoryId), @maxId = MAX(HistoryId) FROM dbo.OrderLineHistory;

WHILE @lo <= @maxId AND '$(DoHistory)' = '1'
BEGIN
    UPDATE dbo.OrderLineHistory
    SET Payload = LEFT(REPLICATE(CONVERT(varchar(36), NEWID()), 3), 100)
    WHERE HistoryId >= @lo AND HistoryId < @lo + @step AND HistoryId % $(HistoryEvery) = 1 AND LEN(Payload) < 100;
    SET @total += @@ROWCOUNT;
    EXEC VLDBMaint.vmc.usp_LabLogBackupIfNeeded @DatabaseName = N'$(DatabaseName)', @Why = N'Step 10 history churn';
    SET @lo += @step;
END;
SET @msg = CONCAT(N'OrderLineHistory done: ', FORMAT(@total, 'N0'), N' rows widened in ', DATEDIFF(SECOND, @t0, SYSDATETIME()), N' s.');
RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
GO

EXEC VLDBMaint.vmc.usp_LabLogBackupIfNeeded @DatabaseName = N'$(DatabaseName)', @Force = 1, @Why = N'end of Step 10';
GO

/*------------------------------------------------------------------ measure (after) */
INSERT ##VmcFrag
SELECT 'After', i.name,
       CAST(SUM(ps.page_count) * 8 / 1048576.0 AS decimal(10, 2)),
       CAST(SUM(ps.page_count * ps.avg_fragmentation_in_percent) / NULLIF(SUM(ps.page_count), 0) AS decimal(6, 2)),
       CAST(SUM(ps.page_count * ps.avg_page_space_used_in_percent) / NULLIF(SUM(ps.page_count), 0) AS decimal(6, 2)),
       SUM(ps.page_count)
FROM sys.indexes AS i
CROSS APPLY sys.dm_db_index_physical_stats(DB_ID(), i.object_id, i.index_id, NULL, 'SAMPLED') AS ps
WHERE i.name IN (N'IX_OrderLine_Product', N'IX_OrderLine_Customer_Date', N'PK_OrderLineHistory', N'IX_OrderLineHistory_Customer')
  AND ps.index_level = 0 AND ps.alloc_unit_type_desc = 'IN_ROW_DATA'
GROUP BY i.name;
GO

USE VLDBMaint;
GO
DECLARE @rf decimal(9, 2) = TRY_CONVERT(decimal(9, 2), vmc.fn_Config('Plan.RebuildFragmentationPct')),
        @rd decimal(9, 2) = TRY_CONVERT(decimal(9, 2), vmc.fn_Config('Plan.RebuildPageDensityPct')),
        @of decimal(9, 2) = TRY_CONVERT(decimal(9, 2), vmc.fn_Config('Plan.ReorganizeFragmentationPct'));

SELECT a.IndexName,
       b.SizeGB AS SizeGB_Before, a.SizeGB AS SizeGB_After,
       b.FragPct AS FragPct_Before, a.FragPct AS FragPct_After,
       b.DensityPct AS DensityPct_Before, a.DensityPct AS DensityPct_After,
       CASE WHEN a.FragPct >= @rf OR a.DensityPct < @rd THEN 'Rebuild'
            WHEN a.FragPct >= @of THEN 'Reorganize' ELSE 'OK' END AS PageCategory
FROM ##VmcFrag AS a
JOIN ##VmcFrag AS b ON b.IndexName = a.IndexName AND b.Stage = 'Before'
WHERE a.Stage = 'After'
ORDER BY a.IndexName;

SELECT 1 AS [Check], 'Something now needs maintenance (Rebuild or Reorganize)' AS Description,
       CASE WHEN EXISTS (SELECT 1 FROM ##VmcFrag WHERE Stage = 'After' AND (FragPct >= @of OR DensityPct < @rd)) THEN 'PASS' ELSE 'FAIL' END AS Result
UNION ALL
SELECT 2, 'No VMC item started while Step 10 ran',
       CASE WHEN NOT EXISTS (SELECT 1 FROM vmc.QueueItem WHERE Status = 'Running') THEN 'PASS' ELSE 'FAIL' END
UNION ALL
SELECT 3, 'Backups of VLDBLab still on disk (none deleted)',
       CASE WHEN NOT EXISTS (SELECT 1 FROM msdb.dbo.backupset AS b JOIN msdb.dbo.backupmediafamily AS m ON m.media_set_id = b.media_set_id
                             CROSS APPLY sys.dm_os_file_exists(m.physical_device_name) AS fe
                             WHERE b.database_name = N'$(DatabaseName)' AND m.device_type = 2
                               AND m.physical_device_name LIKE N'_:\%' AND fe.file_exists = 0)
            THEN 'PASS' ELSE 'FAIL' END;

DROP TABLE ##VmcFrag;
RAISERROR('Step 10 done. On the page: press Refresh capture, then look at the Rebuild / Reorganize buttons and the Statistics list.', 0, 1) WITH NOWAIT;
GO
