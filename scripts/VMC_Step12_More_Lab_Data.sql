/*==============================================================================
  Index Maintenance Command Center (VMC) - Fast v1
  Step 12: more lab tables, indexes and a second database, so every activity has real work to show.

  LAB ONLY. Runs on the lab instance; refuses while a VMC queue item is Running.

  1. VLDBLab (existing, FULL recovery, on FG_Data): three new tables
       dbo.Invoice   1.5 M rows   IX_Invoice_Status_Amount   -> Rebuild      IX_Invoice_Customer_Date  -> Reorganize
       dbo.Shipment  1.2 M rows   IX_Shipment_TrackingNo     -> Rebuild      IX_Shipment_Carrier_Date  -> Reorganize
       dbo.Payment   1.0 M rows   IX_Payment_Invoice         -> Reorganize   statistic ST_Payment_Method -> Update statistics
  2. RetailLab (new, SIMPLE recovery, default data and log folders of the instance), watched with window Lab-Anytime
       dbo.Sale      2.0 M rows   IX_Sale_Basket             -> Rebuild      IX_Sale_Store_SoldAt      -> Reorganize
                                  IX_Sale_Product            -> OK           statistic ST_Sale_Qty      -> Update statistics
       dbo.Inventory 0.8 M rows   IX_Inventory_Store_Product -> Rebuild      IX_Inventory_UpdatedAt    -> Reorganize
  3. A capture of both databases, and the category each index lands in.

  How the fragmentation is made: ordinary UPDATEs of an index's key on random rows, in rounds. After each round the
  script measures the index (sys.dm_db_index_physical_stats, LIMITED) and stops as soon as it reaches its target:
  >= 45% for a rebuild target, >= 15% for a reorganize target (small rounds, so it stays below the 30% rebuild line).
  The categories are then MEASURED by a normal VMC capture, not assumed.

  Safety: no DROP of anything that exists, no SHRINK, nothing deleted. VLDBLab is FULL recovery: the log is backed up
  to Log.BackupFolder whenever the active log passes Log.BackupWhenUsedPct (backups are kept).
  Re-running: tables that already exist are left as they are (no reload); fragmentation and the capture run again.
==============================================================================*/
:setvar LabDb  "VLDBLab"
:setvar NewDb  "RetailLab"

SET NOCOUNT ON;
GO
USE VLDBMaint;
GO
IF N'$(LabDb)' <> N'VLDBLab' THROW 50400, N'Step 12 is for the lab only (LabDb must be VLDBLab).', 1;
IF DB_ID(N'$(LabDb)') IS NULL THROW 50401, N'VLDBLab does not exist.', 1;
IF EXISTS (SELECT 1 FROM vmc.QueueItem WHERE Status = 'Running')
    THROW 50402, N'A VMC queue item is Running. Wait for it to finish, then run Step 12 again.', 1;
RAISERROR('Guards passed: lab instance, nothing running.', 0, 1) WITH NOWAIT;
GO

/*------------------------------------------------------------------ helpers (lab only) */
CREATE OR ALTER PROCEDURE vmc.usp_LabLogBackupIfNeeded
    @DatabaseName sysname,
    @Force        bit = 0,
    @Why          nvarchar(200) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF (SELECT recovery_model_desc FROM sys.databases WHERE name = @DatabaseName) NOT IN (N'FULL', N'BULK_LOGGED') RETURN;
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
        SET @msg = CONCAT(N'Active log ', @used, N'% of ', @size, N' GB (', ISNULL(@Why, N'lab'), N'). Backed up to ', @file,
                          N'. The file stays in the log chain; VMC never deletes backups.');
        INSERT vmc.AuditLog (Action, Detail) VALUES ('LogBackup', @msg);
        RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
    END;
END;
GO

-- Runs @Update (an UPDATE of the index's key on random rows; parameters @n and @round) in rounds until the
-- index's leaf fragmentation reaches @TargetFrag. @StepPct = rows per round as a % of the index's pages.
CREATE OR ALTER PROCEDURE vmc.usp_LabFragment
    @Db         sysname,
    @Table      nvarchar(300),
    @Index      sysname,
    @Update     nvarchar(max),
    @StepPct    decimal(9, 2),
    @TargetFrag decimal(9, 2),
    @MaxRounds  int = 80
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @exec nvarchar(300) = QUOTENAME(@Db) + N'.sys.sp_executesql',
            @frag decimal(9, 2), @start decimal(9, 2), @pages bigint, @n int, @round int = 0, @msg nvarchar(600),
            @measure nvarchar(max) = N'
SELECT @frag = CAST(ps.avg_fragmentation_in_percent AS decimal(9, 2)), @pages = ps.page_count
FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(@t),
       (SELECT index_id FROM sys.indexes WHERE object_id = OBJECT_ID(@t) AND name = @i), NULL, ''LIMITED'') AS ps
WHERE ps.index_level = 0;';

    EXEC @exec @measure, N'@t nvarchar(300), @i sysname, @frag decimal(9, 2) OUTPUT, @pages bigint OUTPUT',
         @t = @Table, @i = @Index, @frag = @frag OUTPUT, @pages = @pages OUTPUT;
    SET @start = @frag;
    IF @pages IS NULL THROW 50410, N'Index not found for usp_LabFragment.', 1;

    WHILE @frag < @TargetFrag AND @round < @MaxRounds
    BEGIN
        SET @n = CASE WHEN CEILING(@pages * @StepPct / 100.0) < 50 THEN 50 ELSE CEILING(@pages * @StepPct / 100.0) END;
        EXEC @exec @Update, N'@n int, @round int', @n = @n, @round = @round;
        EXEC vmc.usp_LabLogBackupIfNeeded @DatabaseName = @Db, @Why = N'Step 12 lab churn';
        EXEC @exec @measure, N'@t nvarchar(300), @i sysname, @frag decimal(9, 2) OUTPUT, @pages bigint OUTPUT',
             @t = @Table, @i = @Index, @frag = @frag OUTPUT, @pages = @pages OUTPUT;
        SET @round += 1;
    END;
    SET @msg = CONCAT(N'  ', @Db, N'.', @Table, N'.', @Index, N': fragmentation ', @start, N'% -> ', @frag, N'% in ', @round,
                      N' round(s), ', FORMAT(@pages, 'N0'), N' pages (target ', @TargetFrag, N'%).');
    RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
END;
GO

/*==================================================================== 1. VLDBLab: new tables */
USE [$(LabDb)];
GO
IF OBJECT_ID(N'dbo.Invoice', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Invoice
    (
        InvoiceId   int IDENTITY(1, 1) NOT NULL CONSTRAINT PK_Invoice PRIMARY KEY CLUSTERED,
        CustomerId  int           NOT NULL,
        InvoiceDate date          NOT NULL,
        Amount      decimal(12,2) NOT NULL,
        Status      tinyint       NOT NULL,
        Notes       char(80)      NOT NULL
    ) ON FG_Data;

    DECLARE @b int = 0;
    WHILE @b < 6
    BEGIN
        INSERT dbo.Invoice WITH (TABLOCK) (CustomerId, InvoiceDate, Amount, Status, Notes)
        SELECT TOP (250000)
               1 + ABS(CHECKSUM(NEWID())) % 200000,
               DATEADD(DAY, -ABS(CHECKSUM(NEWID())) % 730, '20261201'),
               CAST(ABS(CHECKSUM(NEWID())) % 500000 / 100.0 AS decimal(12,2)),
               ABS(CHECKSUM(NEWID())) % 5,
               LEFT(REPLICATE(CONVERT(char(36), NEWID()), 3), 80)
        FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b;
        EXEC VLDBMaint.vmc.usp_LabLogBackupIfNeeded @DatabaseName = N'$(LabDb)', @Why = N'Step 12 load';
        SET @b += 1;
    END;
    CREATE INDEX IX_Invoice_Customer_Date ON dbo.Invoice (CustomerId, InvoiceDate) ON FG_Data;
    CREATE INDEX IX_Invoice_Status_Amount ON dbo.Invoice (Status, Amount) INCLUDE (Notes) ON FG_Data;
    RAISERROR('Created dbo.Invoice (1.5 M rows) and its indexes.', 0, 1) WITH NOWAIT;
END
ELSE RAISERROR('dbo.Invoice already exists: left as it is.', 0, 1) WITH NOWAIT;
GO
IF OBJECT_ID(N'dbo.Shipment', N'U') IS NULL
    CREATE TABLE dbo.Shipment
    (
        ShipmentId  bigint IDENTITY(1, 1) NOT NULL CONSTRAINT PK_Shipment PRIMARY KEY CLUSTERED,
        InvoiceId   int          NOT NULL,
        Carrier     varchar(12)  NOT NULL,
        ShippedAt   datetime2(0) NOT NULL,
        TrackingNo  char(20)     NOT NULL
    ) ON FG_Data;
-- load only if empty (a first run that stopped part-way left the table empty)
IF NOT EXISTS (SELECT 1 FROM dbo.Shipment)
BEGIN
    DECLARE @b int = 0;
    WHILE @b < 4
    BEGIN
        -- CHOOSE(NEWID-based, ...) re-evaluates NEWID() per branch and can return NULL: use a deterministic number per row
        INSERT dbo.Shipment WITH (TABLOCK) (InvoiceId, Carrier, ShippedAt, TrackingNo)
        SELECT TOP (300000)
               1 + ABS(CHECKSUM(NEWID())) % 1500000,
               CHOOSE(r.k + 1, 'UPS', 'FedEx', 'USPS', 'DHL', 'OnTrac'),
               DATEADD(MINUTE, -ABS(CHECKSUM(NEWID())) % 1000000, '20261201'),
               LEFT(REPLACE(CONVERT(char(36), NEWID()), '-', ''), 20)
        FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b
        CROSS APPLY (SELECT ABS(CHECKSUM(a.object_id, b.object_id)) % 5 AS k) AS r;
        EXEC VLDBMaint.vmc.usp_LabLogBackupIfNeeded @DatabaseName = N'$(LabDb)', @Why = N'Step 12 load';
        SET @b += 1;
    END;
    RAISERROR('Loaded dbo.Shipment (1.2 M rows).', 0, 1) WITH NOWAIT;
END
ELSE RAISERROR('dbo.Shipment already has rows: left as it is.', 0, 1) WITH NOWAIT;
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.Shipment') AND name = N'IX_Shipment_TrackingNo')
    CREATE INDEX IX_Shipment_TrackingNo ON dbo.Shipment (TrackingNo) ON FG_Data;
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.Shipment') AND name = N'IX_Shipment_Carrier_Date')
    CREATE INDEX IX_Shipment_Carrier_Date ON dbo.Shipment (Carrier, ShippedAt) ON FG_Data;
GO
IF OBJECT_ID(N'dbo.Payment', N'U') IS NULL
    CREATE TABLE dbo.Payment
    (
        PaymentId  int IDENTITY(1, 1) NOT NULL CONSTRAINT PK_Payment PRIMARY KEY CLUSTERED,
        InvoiceId  int           NOT NULL,
        PaidAt     datetime2(0)  NOT NULL,
        Method     varchar(10)   NOT NULL,
        Amount     decimal(12,2) NOT NULL
    ) ON FG_Data;
IF NOT EXISTS (SELECT 1 FROM dbo.Payment)
BEGIN
    DECLARE @b int = 0;
    WHILE @b < 4
    BEGIN
        INSERT dbo.Payment WITH (TABLOCK) (InvoiceId, PaidAt, Method, Amount)
        SELECT TOP (250000)
               1 + ABS(CHECKSUM(NEWID())) % 1500000,
               DATEADD(MINUTE, -ABS(CHECKSUM(NEWID())) % 1000000, '20261201'),
               CHOOSE(r.k + 1, 'Card', 'ACH', 'Wire', 'Check'),
               CAST(ABS(CHECKSUM(NEWID())) % 500000 / 100.0 AS decimal(12,2))
        FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b
        CROSS APPLY (SELECT ABS(CHECKSUM(a.object_id, b.object_id)) % 4 AS k) AS r;
        EXEC VLDBMaint.vmc.usp_LabLogBackupIfNeeded @DatabaseName = N'$(LabDb)', @Why = N'Step 12 load';
        SET @b += 1;
    END;
    RAISERROR('Loaded dbo.Payment (1.0 M rows).', 0, 1) WITH NOWAIT;
END
ELSE RAISERROR('dbo.Payment already has rows: left as it is.', 0, 1) WITH NOWAIT;
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.Payment') AND name = N'IX_Payment_Invoice')
    CREATE INDEX IX_Payment_Invoice ON dbo.Payment (InvoiceId) INCLUDE (Amount) ON FG_Data;
IF NOT EXISTS (SELECT 1 FROM sys.stats WHERE object_id = OBJECT_ID(N'dbo.Payment') AND name = N'ST_Payment_Method')
    CREATE STATISTICS ST_Payment_Method ON dbo.Payment (Method) WITH FULLSCAN;
GO

/*==================================================================== 2. RetailLab: a second database */
USE master;
GO
IF DB_ID(N'$(NewDb)') IS NULL
BEGIN
    DECLARE @sql nvarchar(max) = N'CREATE DATABASE ' + QUOTENAME(N'$(NewDb)') + N';';
    EXEC (@sql);
    SET @sql = N'ALTER DATABASE ' + QUOTENAME(N'$(NewDb)') + N' SET RECOVERY SIMPLE;';
    EXEC (@sql);
    SET @sql = N'ALTER DATABASE ' + QUOTENAME(N'$(NewDb)') + N' MODIFY FILE (NAME = N''$(NewDb)'', SIZE = 2048MB, FILEGROWTH = 512MB);';
    EXEC (@sql);
    RAISERROR('Created RetailLab (SIMPLE recovery, default folders of the instance).', 0, 1) WITH NOWAIT;
END
ELSE RAISERROR('RetailLab already exists: left as it is.', 0, 1) WITH NOWAIT;
GO
USE [$(NewDb)];
GO
IF OBJECT_ID(N'dbo.Sale', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Sale
    (
        SaleId      bigint IDENTITY(1, 1) NOT NULL CONSTRAINT PK_Sale PRIMARY KEY CLUSTERED,
        StoreId     smallint         NOT NULL,
        ProductCode char(12)         NOT NULL,
        SoldAt      datetime2(0)     NOT NULL,
        Qty         smallint         NOT NULL,
        Price       decimal(10,2)    NOT NULL,
        Basket      uniqueidentifier NOT NULL
    );
    DECLARE @b int = 0;
    WHILE @b < 8
    BEGIN
        INSERT dbo.Sale WITH (TABLOCK) (StoreId, ProductCode, SoldAt, Qty, Price, Basket)
        SELECT TOP (250000)
               1 + ABS(CHECKSUM(NEWID())) % 400,
               CONCAT('P', RIGHT(CONCAT('00000000000', ABS(CHECKSUM(NEWID())) % 50000), 11)),
               DATEADD(MINUTE, -ABS(CHECKSUM(NEWID())) % 1000000, '20261201'),
               1 + ABS(CHECKSUM(NEWID())) % 12,
               CAST(1 + ABS(CHECKSUM(NEWID())) % 20000 / 100.0 AS decimal(10,2)),
               NEWID()
        FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b;
        SET @b += 1;
    END;
    CREATE INDEX IX_Sale_Basket ON dbo.Sale (Basket);
    CREATE INDEX IX_Sale_Store_SoldAt ON dbo.Sale (StoreId, SoldAt);
    CREATE INDEX IX_Sale_Product ON dbo.Sale (ProductCode) INCLUDE (Qty, Price);
    CREATE STATISTICS ST_Sale_Qty ON dbo.Sale (Qty) WITH FULLSCAN;
    RAISERROR('Created RetailLab.dbo.Sale (2.0 M rows), its indexes and statistic.', 0, 1) WITH NOWAIT;
END
ELSE RAISERROR('RetailLab.dbo.Sale already exists: left as it is.', 0, 1) WITH NOWAIT;
GO
IF OBJECT_ID(N'dbo.Inventory', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Inventory
    (
        InventoryId int IDENTITY(1, 1) NOT NULL CONSTRAINT PK_Inventory PRIMARY KEY CLUSTERED,
        StoreId     smallint     NOT NULL,
        ProductCode char(12)     NOT NULL,
        OnHand      int          NOT NULL,
        UpdatedAt   datetime2(0) NOT NULL
    );
    INSERT dbo.Inventory WITH (TABLOCK) (StoreId, ProductCode, OnHand, UpdatedAt)
    SELECT TOP (800000)
           1 + ABS(CHECKSUM(NEWID())) % 400,
           CONCAT('P', RIGHT(CONCAT('00000000000', ABS(CHECKSUM(NEWID())) % 50000), 11)),
           ABS(CHECKSUM(NEWID())) % 500,
           DATEADD(MINUTE, -ABS(CHECKSUM(NEWID())) % 1000000, '20261201')
    FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b;
    CREATE INDEX IX_Inventory_Store_Product ON dbo.Inventory (StoreId, ProductCode) INCLUDE (OnHand);
    CREATE INDEX IX_Inventory_UpdatedAt ON dbo.Inventory (UpdatedAt);
    RAISERROR('Created RetailLab.dbo.Inventory (0.8 M rows) and its indexes.', 0, 1) WITH NOWAIT;
END
ELSE RAISERROR('RetailLab.dbo.Inventory already exists: left as it is.', 0, 1) WITH NOWAIT;
GO

/*==================================================================== 3. fragment to targets (measured each round) */
USE VLDBMaint;
GO
RAISERROR('Fragmenting to targets (rebuild >= 45%%, reorganize >= 15%%)...', 0, 1) WITH NOWAIT;
-- VLDBLab
EXEC vmc.usp_LabFragment N'$(LabDb)', N'dbo.Invoice', N'IX_Invoice_Status_Amount',
     N'UPDATE TOP (@n) dbo.Invoice SET Amount = CAST(ABS(CHECKSUM(NEWID())) % 500000 / 100.0 AS decimal(12,2)) WHERE InvoiceId % 41 = @round % 41;', 30, 45;
EXEC vmc.usp_LabFragment N'$(LabDb)', N'dbo.Invoice', N'IX_Invoice_Customer_Date',
     N'UPDATE TOP (@n) dbo.Invoice SET CustomerId = 1 + ABS(CHECKSUM(NEWID())) % 200000 WHERE InvoiceId % 43 = @round % 43;', 3, 15;
EXEC vmc.usp_LabFragment N'$(LabDb)', N'dbo.Shipment', N'IX_Shipment_TrackingNo',
     N'UPDATE TOP (@n) dbo.Shipment SET TrackingNo = LEFT(REPLACE(CONVERT(char(36), NEWID()), ''-'', ''''), 20) WHERE ShipmentId % 41 = @round % 41;', 30, 45;
EXEC vmc.usp_LabFragment N'$(LabDb)', N'dbo.Shipment', N'IX_Shipment_Carrier_Date',
     N'UPDATE TOP (@n) dbo.Shipment SET ShippedAt = DATEADD(MINUTE, -ABS(CHECKSUM(NEWID())) % 1000000, ''20261201'') WHERE ShipmentId % 43 = @round % 43;', 3, 15;
EXEC vmc.usp_LabFragment N'$(LabDb)', N'dbo.Payment', N'IX_Payment_Invoice',
     N'UPDATE TOP (@n) dbo.Payment SET InvoiceId = 1 + ABS(CHECKSUM(NEWID())) % 1500000 WHERE PaymentId % 43 = @round % 43;', 3, 15;
-- RetailLab
EXEC vmc.usp_LabFragment N'$(NewDb)', N'dbo.Sale', N'IX_Sale_Basket',
     N'UPDATE TOP (@n) dbo.Sale SET Basket = NEWID() WHERE SaleId % 41 = @round % 41;', 30, 45;
EXEC vmc.usp_LabFragment N'$(NewDb)', N'dbo.Sale', N'IX_Sale_Store_SoldAt',
     N'UPDATE TOP (@n) dbo.Sale SET SoldAt = DATEADD(MINUTE, -ABS(CHECKSUM(NEWID())) % 1000000, ''20261201'') WHERE SaleId % 43 = @round % 43;', 3, 15;
EXEC vmc.usp_LabFragment N'$(NewDb)', N'dbo.Inventory', N'IX_Inventory_Store_Product',
     N'UPDATE TOP (@n) dbo.Inventory SET ProductCode = CONCAT(''P'', RIGHT(CONCAT(''00000000000'', ABS(CHECKSUM(NEWID())) % 50000), 11)) WHERE InventoryId % 41 = @round % 41;', 30, 45;
EXEC vmc.usp_LabFragment N'$(NewDb)', N'dbo.Inventory', N'IX_Inventory_UpdatedAt',
     N'UPDATE TOP (@n) dbo.Inventory SET UpdatedAt = DATEADD(MINUTE, -ABS(CHECKSUM(NEWID())) % 1000000, ''20261201'') WHERE InventoryId % 43 = @round % 43;', 3, 15;
GO

/*==================================================================== 4. statistics that need an update */
USE [$(LabDb)];
GO
UPDATE TOP (200000) p SET Method = CHOOSE(r.k + 1, 'Card', 'ACH', 'Wire', 'Check')
FROM dbo.Payment AS p CROSS APPLY (SELECT ABS(CHECKSUM(p.PaymentId, SYSDATETIME())) % 4 AS k) AS r
WHERE p.PaymentId % 3 = 1;
RAISERROR('ST_Payment_Method: 200,000 rows changed (20%%) since its full scan.', 0, 1) WITH NOWAIT;
GO
EXEC VLDBMaint.vmc.usp_LabLogBackupIfNeeded @DatabaseName = N'$(LabDb)', @Force = 1, @Why = N'end of Step 12';
GO
USE [$(NewDb)];
GO
UPDATE TOP (300000) dbo.Sale SET Qty = 1 + ABS(CHECKSUM(NEWID())) % 12 WHERE SaleId % 5 = 2;
RAISERROR('ST_Sale_Qty: 300,000 rows changed (15%%) since its full scan.', 0, 1) WITH NOWAIT;
GO

/*==================================================================== 5. watch RetailLab, capture both */
USE VLDBMaint;
GO
IF EXISTS (SELECT 1 FROM vmc.TargetDatabase WHERE DatabaseName = N'$(NewDb)')
    UPDATE vmc.TargetDatabase SET IsEnabled = 1 WHERE DatabaseName = N'$(NewDb)';
ELSE
    INSERT vmc.TargetDatabase (DatabaseName, IsEnabled, WindowName, SpareFilegroupA, SpareFilegroupB, Notes)
    VALUES (N'$(NewDb)', 1, 'Lab-Anytime', N'FG_Spare_A', N'FG_Spare_B', N'Second lab database (Step 12).');
INSERT vmc.AuditLog (Action, ObjectName, Detail)
VALUES ('DatabaseWatched', N'$(NewDb)', N'Watched by Step 12 (lab); maintenance window Lab-Anytime.');
RAISERROR('RetailLab is watched (window Lab-Anytime).', 0, 1) WITH NOWAIT;
GO
DECLARE @c1 int, @c2 int;
EXEC vmc.usp_Capture @DatabaseName = N'$(LabDb)', @Purpose = 'Adhoc', @CaptureRunId = @c1 OUTPUT;
EXEC vmc.usp_Capture @DatabaseName = N'$(NewDb)', @Purpose = 'Adhoc', @CaptureRunId = @c2 OUTPUT;
DECLARE @m nvarchar(200) = CONCAT(N'Captured: VLDBLab capture ', @c1, N', RetailLab capture ', @c2, N'.');
RAISERROR(N'%s', 0, 1, @m) WITH NOWAIT;
GO

/*==================================================================== 6. what the page will show */
DECLARE @rf decimal(9, 2) = TRY_CONVERT(decimal(9, 2), vmc.fn_Config('Plan.RebuildFragmentationPct')),
        @rd decimal(9, 2) = TRY_CONVERT(decimal(9, 2), vmc.fn_Config('Plan.RebuildPageDensityPct')),
        @of decimal(9, 2) = TRY_CONVERT(decimal(9, 2), vmc.fn_Config('Plan.ReorganizeFragmentationPct'));

IF OBJECT_ID(N'tempdb..#cat') IS NOT NULL DROP TABLE #cat;
SELECT c.DatabaseName, c.TableName, c.IndexName,
       CAST(SUM(c.SizeMB) / 1024.0 AS decimal(10, 2)) AS SizeGB,
       CAST(SUM(c.PageCount * c.AvgFragmentationPct) / NULLIF(SUM(c.PageCount), 0) AS decimal(6, 1)) AS FragPct,
       CAST(SUM(c.PageCount * c.AvgPageDensityPct) / NULLIF(SUM(CASE WHEN c.AvgPageDensityPct IS NOT NULL THEN c.PageCount END), 0) AS decimal(6, 1)) AS DensityPct
INTO #cat
FROM vmc.vw_IndexCandidate AS c
WHERE c.DatabaseName IN (N'$(LabDb)', N'$(NewDb)')
GROUP BY c.DatabaseName, c.TableName, c.IndexName;

SELECT DatabaseName, TableName, IndexName, SizeGB, FragPct, DensityPct,
       CASE WHEN FragPct >= @rf OR DensityPct < @rd THEN 'Rebuild' WHEN FragPct >= @of THEN 'Reorganize' ELSE 'OK' END AS Category
FROM #cat
ORDER BY DatabaseName, CASE WHEN FragPct >= @rf OR DensityPct < @rd THEN 1 WHEN FragPct >= @of THEN 2 ELSE 3 END, TableName, IndexName;

SELECT 1 AS [Check], 'VLDBLab has at least 2 Rebuild and 2 Reorganize indexes' AS Description,
       CASE WHEN (SELECT COUNT(*) FROM #cat WHERE DatabaseName = N'$(LabDb)' AND (FragPct >= @rf OR DensityPct < @rd)) >= 2
             AND (SELECT COUNT(*) FROM #cat WHERE DatabaseName = N'$(LabDb)' AND NOT (FragPct >= @rf OR DensityPct < @rd) AND FragPct >= @of) >= 2
            THEN 'PASS' ELSE 'FAIL' END AS Result
UNION ALL
SELECT 2, 'RetailLab has at least 2 Rebuild and 2 Reorganize indexes',
       CASE WHEN (SELECT COUNT(*) FROM #cat WHERE DatabaseName = N'$(NewDb)' AND (FragPct >= @rf OR DensityPct < @rd)) >= 2
             AND (SELECT COUNT(*) FROM #cat WHERE DatabaseName = N'$(NewDb)' AND NOT (FragPct >= @rf OR DensityPct < @rd) AND FragPct >= @of) >= 2
            THEN 'PASS' ELSE 'FAIL' END
UNION ALL
SELECT 3, 'RetailLab is watched',
       CASE WHEN EXISTS (SELECT 1 FROM vmc.TargetDatabase WHERE DatabaseName = N'$(NewDb)' AND IsEnabled = 1) THEN 'PASS' ELSE 'FAIL' END
UNION ALL
SELECT 4, 'No VMC item started while Step 12 ran',
       CASE WHEN NOT EXISTS (SELECT 1 FROM vmc.QueueItem WHERE Status = 'Running') THEN 'PASS' ELSE 'FAIL' END;

RAISERROR('Step 12 done. On the page: Instances -> CHIEF_LUI\SQL01 -> Refresh; open VLDBLab or RetailLab and choose an activity.', 0, 1) WITH NOWAIT;
GO
