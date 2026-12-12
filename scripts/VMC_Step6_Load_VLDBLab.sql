/*==============================================================================
  VLDB Maintenance Command Center (VMC) - Fast v1
  Step 6: load and fragment the lab database VLDBLab, then take its first full backup

  Run with VMC_RunSql.ps1 (no timeout), or in SSMS with Query > SQLCMD Mode.

  What it does, in order (each phase is skipped if already done, so a re-run continues):
    1. dbo.Customer and dbo.Product: small dimension tables
    2. dbo.OrderLineHistory: ~$(HistoryRows) rows spread over the monthly partitions
    3. dbo.OrderLine: batches of $(BatchRows) rows with a random GUID TrackingCode, until
       IX_OrderLine_TrackingCode reaches $(TargetIndexGB) GB reserved, or FG_Data reaches
       $(MaxDataUsedGB) GB used, whichever comes first. Random GUID inserts split pages,
       so the index ends up with low page density, as real ones do.
    4. Churn: deletes every $(DeleteEveryNth)th OrderLine row, which lowers page density in
       every index of the table and leaves the statistics with many modifications.
    5. Caps the data file at MAXSIZE $(DataFileMaxSizeGB) GB, so the filegroup cannot grow
       into the rest of M:. This is what makes the big index impossible to rebuild in place.
    6. First full backup to $(BackupFolder) (COMPRESSION, CHECKSUM). Until this backup the
       database has no log chain, so the load does not fill the log. Backups are never deleted.
    7. Enables VLDBLab in VLDBMaint.vmc.TargetDatabase.
    8. Measures and reports: sizes, page density, fragmentation, free space, checks.

  Every number reported is measured from the database, not predicted.
==============================================================================*/
:setvar DatabaseName      "VLDBLab"
:setvar Customers         "200000"
:setvar Products          "10000"
:setvar HistoryRows       "8000000"
:setvar BatchRows         "1000000"
:setvar TargetIndexGB     "12"
:setvar MaxDataUsedGB     "25.5"
:setvar DeleteEveryNth    "10"
:setvar DataFileMaxSizeGB "28"
:setvar BackupFolder      "C:\VMC_Lab\Backups"

SET NOCOUNT ON;
GO

USE $(DatabaseName);
GO

/*------------------------------------------------------------------ 0. guard */
IF OBJECT_ID(N'dbo.OrderLine', N'U') IS NULL OR OBJECT_ID(N'dbo.OrderLineHistory', N'U') IS NULL
    THROW 50010, 'VLDBLab tables are missing. Run Step 5 first.', 1;

IF EXISTS (SELECT 1 FROM msdb.dbo.backupset WHERE database_name = N'$(DatabaseName)' AND type = 'D')
   AND NOT EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = N'VMC_LabLoadDone')
    THROW 50011, 'A full backup of VLDBLab exists but the load is not finished. The log would now fill during loading. Stop and ask before continuing.', 1;

RAISERROR('Step 6 started. Progress is printed after every batch.', 0, 1) WITH NOWAIT;
GO

/*------------------------------------------------------------------ 1. dimensions */
IF NOT EXISTS (SELECT 1 FROM dbo.Customer)
BEGIN
    INSERT dbo.Customer (CustomerId, CustomerName, Region, Segment, CreatedAt)
    SELECT CAST(g.value AS int),
           CONCAT(N'Customer ', g.value),
           CHAR(65 + g.value % 26) + CHAR(65 + (g.value / 26) % 26),
           CAST(g.value % 5 AS tinyint),
           DATEADD(DAY, -CAST(g.value % 2000 AS int), CAST('2026-01-01' AS datetime2(0)))
    FROM GENERATE_SERIES(CAST(1 AS bigint), CAST($(Customers) AS bigint)) AS g;
    RAISERROR('1. Loaded dbo.Customer.', 0, 1) WITH NOWAIT;
END
ELSE RAISERROR('1. dbo.Customer already loaded.', 0, 1) WITH NOWAIT;

IF NOT EXISTS (SELECT 1 FROM dbo.Product)
BEGIN
    INSERT dbo.Product (ProductId, ProductName, Category, ListPrice)
    SELECT CAST(g.value AS int),
           CONCAT(N'Product ', g.value),
           CAST(g.value % 40 AS tinyint),
           CAST(1 + g.value % 50000 AS decimal(12, 2)) / 100
    FROM GENERATE_SERIES(CAST(1 AS bigint), CAST($(Products) AS bigint)) AS g;
    RAISERROR('1. Loaded dbo.Product.', 0, 1) WITH NOWAIT;
END
ELSE RAISERROR('1. dbo.Product already loaded.', 0, 1) WITH NOWAIT;
GO

/*------------------------------------------------------------------ 2. partitioned history */
DECLARE @have bigint, @base bigint, @n bigint, @msg nvarchar(400), @t0 datetime2(3) = SYSDATETIME();

SELECT @have = SUM(row_count) FROM sys.dm_db_partition_stats
WHERE object_id = OBJECT_ID(N'dbo.OrderLineHistory') AND index_id = 1;

WHILE @have < $(HistoryRows)
BEGIN
    SET @n = CASE WHEN $(HistoryRows) - @have < $(BatchRows) THEN $(HistoryRows) - @have ELSE $(BatchRows) END;
    SELECT @base = ISNULL(MAX(HistoryId), 0) FROM dbo.OrderLineHistory;

    INSERT dbo.OrderLineHistory (HistoryId, OrderDate, CustomerId, ProductId, Amount, Payload)
    SELECT @base + g.value,
           DATEADD(SECOND, ABS(CHECKSUM(NEWID()) % 60000000), CAST('2025-01-01' AS datetime2(0))),
           1 + ABS(CHECKSUM(NEWID()) % $(Customers)),
           1 + ABS(CHECKSUM(NEWID()) % $(Products)),
           CAST(ABS(CHECKSUM(NEWID()) % 10000000) AS decimal(14, 2)) / 100,
           LEFT(REPLICATE(CONVERT(varchar(36), NEWID()), 3), 40 + ABS(CHECKSUM(NEWID()) % 61))
    FROM GENERATE_SERIES(CAST(1 AS bigint), @n) AS g;

    CHECKPOINT;
    SELECT @have = SUM(row_count) FROM sys.dm_db_partition_stats
    WHERE object_id = OBJECT_ID(N'dbo.OrderLineHistory') AND index_id = 1;

    SET @msg = CONCAT('2. OrderLineHistory: ', FORMAT(@have, 'N0'), ' rows  (',
                      DATEDIFF(SECOND, @t0, SYSDATETIME()), ' s)');
    RAISERROR(@msg, 0, 1) WITH NOWAIT;
END;

IF @have >= $(HistoryRows) RAISERROR('2. dbo.OrderLineHistory loaded.', 0, 1) WITH NOWAIT;
GO

/*------------------------------------------------------------------ 3. OrderLine until the target */
DECLARE @ix int, @nciGB decimal(10, 2), @usedGB decimal(10, 2), @rows bigint,
        @orderBase bigint, @batch int = 0, @msg nvarchar(400), @t0 datetime2(3) = SYSDATETIME(),
        @why varchar(100);

SELECT @ix = index_id FROM sys.indexes
WHERE object_id = OBJECT_ID(N'dbo.OrderLine') AND name = N'IX_OrderLine_TrackingCode';

IF EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = N'VMC_LabChurnDone')
    RAISERROR('3. Load already finished (churn done), skipping.', 0, 1) WITH NOWAIT;
ELSE
BEGIN
    WHILE 1 = 1
    BEGIN
        SELECT @nciGB = CAST(SUM(reserved_page_count) * 8 / 1024.0 / 1024.0 AS decimal(10, 2))
        FROM sys.dm_db_partition_stats
        WHERE object_id = OBJECT_ID(N'dbo.OrderLine') AND index_id = @ix;

        SELECT @usedGB = CAST(SUM(CAST(FILEPROPERTY(name, 'SpaceUsed') AS bigint)) * 8 / 1024.0 / 1024.0 AS decimal(10, 2))
        FROM sys.database_files
        WHERE data_space_id = FILEGROUP_ID(N'FG_Data');

        SELECT @rows = SUM(row_count) FROM sys.dm_db_partition_stats
        WHERE object_id = OBJECT_ID(N'dbo.OrderLine') AND index_id = 1;

        IF @batch > 0 OR @rows > 0
        BEGIN
            SET @msg = CONCAT('3. OrderLine: ', FORMAT(@rows, 'N0'), ' rows | IX_OrderLine_TrackingCode ',
                              @nciGB, ' GB | FG_Data used ', @usedGB, ' GB  (',
                              DATEDIFF(SECOND, @t0, SYSDATETIME()), ' s)');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END;

        SET @why = CASE WHEN @nciGB  >= $(TargetIndexGB) THEN 'index reached $(TargetIndexGB) GB'
                        WHEN @usedGB >= $(MaxDataUsedGB) THEN 'FG_Data reached $(MaxDataUsedGB) GB used'
                   END;
        IF @why IS NOT NULL
        BEGIN
            SET @msg = CONCAT('3. OrderLine load stopped: ', @why, '.');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
            BREAK;
        END;

        SELECT @orderBase = ISNULL(MAX(OrderId), 0) FROM dbo.OrderLine;

        INSERT dbo.OrderLine
            (OrderId, CustomerId, ProductId, StoreId, OrderDate, Quantity, UnitPrice,
             DiscountPct, LineStatus, TrackingCode, ShippingNote)
        SELECT @orderBase + 1 + g.value / 4,
               1 + ABS(CHECKSUM(NEWID()) % $(Customers)),
               1 + ABS(CHECKSUM(NEWID()) % $(Products)),
               CAST(1 + ABS(CHECKSUM(NEWID()) % 500) AS smallint),
               DATEADD(SECOND, ABS(CHECKSUM(NEWID()) % 60000000), CAST('2025-01-01' AS datetime2(0))),
               CAST(1 + ABS(CHECKSUM(NEWID()) % 20) AS smallint),
               CAST(CAST(1 + ABS(CHECKSUM(NEWID()) % 50000) AS decimal(12, 2)) / 100 AS decimal(12, 2)),
               CAST(CAST(ABS(CHECKSUM(NEWID()) % 3000) AS decimal(7, 2)) / 100 AS decimal(5, 2)),
               CAST(ABS(CHECKSUM(NEWID()) % 6) AS tinyint),
               NEWID(),
               LEFT(REPLICATE(CONVERT(varchar(36), NEWID()), 7), 80 + ABS(CHECKSUM(NEWID()) % 141))
        FROM GENERATE_SERIES(CAST(1 AS bigint), CAST($(BatchRows) AS bigint)) AS g;

        SET @batch += 1;
        CHECKPOINT;   -- no full backup yet, so the log truncates at each checkpoint
    END;
END;
GO

/*------------------------------------------------------------------ 4. churn */
IF NOT EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = N'VMC_LabChurnDone')
BEGIN
    DECLARE @lo bigint = 1, @max bigint, @chunk bigint = 2000000, @deleted bigint = 0,
            @i int = 0, @msg nvarchar(400), @t0 datetime2(3) = SYSDATETIME(), @note nvarchar(400);

    SELECT @max = MAX(OrderLineId) FROM dbo.OrderLine;
    RAISERROR('4. Churn: deleting every $(DeleteEveryNth)th OrderLine row in 2,000,000-id chunks...', 0, 1) WITH NOWAIT;

    WHILE @lo <= @max
    BEGIN
        DELETE FROM dbo.OrderLine
        WHERE OrderLineId >= @lo AND OrderLineId < @lo + @chunk
          AND OrderLineId % $(DeleteEveryNth) = 3;

        SET @deleted += @@ROWCOUNT;
        SET @lo += @chunk;
        SET @i += 1;
        CHECKPOINT;

        IF @i % 5 = 0 OR @lo > @max
        BEGIN
            SET @msg = CONCAT('4. Churn: ', FORMAT(@deleted, 'N0'), ' rows deleted, up to id ',
                              FORMAT(CASE WHEN @lo > @max THEN @max ELSE @lo END, 'N0'), ' of ', FORMAT(@max, 'N0'),
                              '  (', DATEDIFF(SECOND, @t0, SYSDATETIME()), ' s)');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END;
    END;

    SET @note = CONCAT(N'Deleted ', @deleted, N' rows (every $(DeleteEveryNth)th) on ', CONVERT(nvarchar(30), SYSDATETIME(), 120));
    EXEC sys.sp_addextendedproperty @name = N'VMC_LabChurnDone', @value = @note;
    RAISERROR('4. Churn done.', 0, 1) WITH NOWAIT;
END
ELSE RAISERROR('4. Churn already done.', 0, 1) WITH NOWAIT;
GO

/*------------------------------------------------------------------ 5. cap the data file */
DECLARE @maxPages bigint, @sql nvarchar(400), @msg nvarchar(400);
SELECT @maxPages = max_size FROM sys.database_files WHERE name = N'$(DatabaseName)_Data1';

IF @maxPages = -1 OR @maxPages <> CAST($(DataFileMaxSizeGB) AS bigint) * 1024 * 128
BEGIN
    SET @sql = N'ALTER DATABASE $(DatabaseName) MODIFY FILE (NAME = N''$(DatabaseName)_Data1'', MAXSIZE = $(DataFileMaxSizeGB)GB);';
    EXEC (@sql);
    RAISERROR('5. Data file capped: MAXSIZE = $(DataFileMaxSizeGB) GB.', 0, 1) WITH NOWAIT;
END
ELSE RAISERROR('5. Data file already capped at $(DataFileMaxSizeGB) GB.', 0, 1) WITH NOWAIT;

IF NOT EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = N'VMC_LabLoadDone')
BEGIN
    DECLARE @done nvarchar(100) = CONVERT(nvarchar(30), SYSDATETIME(), 120);
    EXEC sys.sp_addextendedproperty @name = N'VMC_LabLoadDone', @value = @done;
END;
GO

/*------------------------------------------------------------------ 6. first full backup */
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.backupset WHERE database_name = N'$(DatabaseName)' AND type = 'D')
BEGIN
    DECLARE @file nvarchar(400) = N'$(BackupFolder)\$(DatabaseName)_FULL_' + FORMAT(SYSDATETIME(), 'yyyyMMdd_HHmmss') + N'.bak',
            @msg nvarchar(600);
    EXEC master.sys.xp_create_subdir N'$(BackupFolder)';
    SET @msg = CONCAT('6. Full backup to ', @file, ' (starts the log chain)...');
    RAISERROR(@msg, 0, 1) WITH NOWAIT;
    BACKUP DATABASE $(DatabaseName) TO DISK = @file WITH COMPRESSION, CHECKSUM, STATS = 10;
    RAISERROR('6. Full backup done.', 0, 1) WITH NOWAIT;
END
ELSE RAISERROR('6. A full backup already exists, not taking another.', 0, 1) WITH NOWAIT;
GO

/*------------------------------------------------------------------ 7. enable the target */
UPDATE VLDBMaint.vmc.TargetDatabase
SET IsEnabled = 1, ModifiedBy = SUSER_SNAME(), ModifiedAt = SYSDATETIME()
WHERE DatabaseName = N'$(DatabaseName)' AND IsEnabled = 0;

IF @@ROWCOUNT > 0
BEGIN
    INSERT VLDBMaint.vmc.AuditLog (Action, ObjectName, Detail)
    VALUES ('TargetEnabled', N'$(DatabaseName)', N'Enabled by Step 6 after the lab data load and the first full backup.');
    RAISERROR('7. VLDBLab enabled in VLDBMaint.vmc.TargetDatabase.', 0, 1) WITH NOWAIT;
END
ELSE RAISERROR('7. VLDBLab already enabled.', 0, 1) WITH NOWAIT;
GO

/*==============================================================================
  8. MEASURED RESULTS
==============================================================================*/
RAISERROR('8. Measuring (page density uses SAMPLED mode; takes a minute)...', 0, 1) WITH NOWAIT;
GO

-- Sizes of every index (all partitions)
SELECT OBJECT_SCHEMA_NAME(ps.object_id) + '.' + OBJECT_NAME(ps.object_id)            AS table_name,
       i.name                                                                     AS index_name,
       COUNT(*)                                                                   AS partitions,
       FORMAT(SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.row_count ELSE 0 END), 'N0') AS table_rows,
       CAST(SUM(ps.reserved_page_count) * 8 / 1024.0 / 1024.0 AS decimal(10, 2))   AS reserved_gb,
       CAST(SUM(ps.used_page_count)     * 8 / 1024.0 / 1024.0 AS decimal(10, 2))   AS used_gb
FROM sys.dm_db_partition_stats AS ps
JOIN sys.indexes AS i ON i.object_id = ps.object_id AND i.index_id = ps.index_id
WHERE OBJECTPROPERTY(ps.object_id, 'IsUserTable') = 1
GROUP BY ps.object_id, i.name, ps.index_id
ORDER BY reserved_gb DESC;
GO

-- Page density and fragmentation of the OrderLine indexes (leaf level, SAMPLED)
SELECT i.name                                                         AS index_name,
       ips.page_count,
       CAST(ips.page_count * 8 / 1024.0 / 1024.0 AS decimal(10, 2))   AS leaf_gb,
       CAST(ips.avg_page_space_used_in_percent AS decimal(5, 2))      AS page_density_pct,
       CAST(ips.avg_fragmentation_in_percent  AS decimal(5, 2))       AS fragmentation_pct,
       CAST(ips.page_count * ips.avg_page_space_used_in_percent / 100.0 * 8 / 1024.0 / 1024.0 AS decimal(10, 2))
                                                                      AS leaf_gb_if_compacted
FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'dbo.OrderLine'), NULL, NULL, 'SAMPLED') AS ips
JOIN sys.indexes AS i ON i.object_id = ips.object_id AND i.index_id = ips.index_id
WHERE ips.index_level = 0
ORDER BY ips.page_count DESC;
GO

-- Space: files, free inside the file, cap, and the drive
SELECT f.name                                                                  AS logical_name,
       ISNULL(fg.name, 'LOG')                                                  AS filegroup,
       CAST(CAST(f.size AS bigint) * 8 / 1024.0 / 1024.0 AS decimal(12, 2))    AS file_gb,
       CAST(CAST(FILEPROPERTY(f.name, 'SpaceUsed') AS bigint) * 8 / 1024.0 / 1024.0 AS decimal(12, 2)) AS used_gb,
       CAST((CAST(f.size AS bigint) - CAST(FILEPROPERTY(f.name, 'SpaceUsed') AS bigint)) * 8 / 1024.0 / 1024.0 AS decimal(12, 2)) AS free_in_file_gb,
       CASE WHEN f.max_size = -1 THEN 'unlimited'
            ELSE CONCAT(CAST(CAST(f.max_size AS bigint) * 8 / 1024.0 / 1024.0 AS decimal(12, 2)), ' GB') END AS max_size,
       LEFT(f.physical_name, 2)                                                AS drive,
       CAST(vs.available_bytes / 1073741824.0 AS decimal(10, 2))               AS drive_free_gb
FROM sys.database_files AS f
LEFT JOIN sys.filegroups AS fg ON fg.data_space_id = f.data_space_id
CROSS APPLY sys.dm_os_volume_stats(DB_ID(), f.file_id) AS vs
ORDER BY f.type, f.file_id;
GO

-- Free space on the lab drives and C: (backups), as SQL Server sees it
SELECT fixed_drive_path                                          AS drive,
       CAST(free_space_in_bytes / 1073741824.0 AS decimal(10, 2)) AS free_gb
FROM sys.dm_os_enumerate_fixed_drives
WHERE fixed_drive_path IN (N'C:\', N'M:\', N'L:\', N'S:\')
ORDER BY fixed_drive_path;
GO

-- Checks
DECLARE @ix int = (SELECT index_id FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.OrderLine') AND name = N'IX_OrderLine_TrackingCode');
DECLARE @nciGB decimal(10, 2) = (SELECT CAST(SUM(reserved_page_count) * 8 / 1024.0 / 1024.0 AS decimal(10, 2))
                                 FROM sys.dm_db_partition_stats WHERE object_id = OBJECT_ID(N'dbo.OrderLine') AND index_id = @ix);
DECLARE @usedGB decimal(10, 2) = (SELECT CAST(SUM(CAST(FILEPROPERTY(name, 'SpaceUsed') AS bigint)) * 8 / 1024.0 / 1024.0 AS decimal(10, 2))
                                  FROM sys.database_files WHERE data_space_id = FILEGROUP_ID(N'FG_Data'));
DECLARE @maxGB decimal(10, 2) = (SELECT CAST(CAST(max_size AS bigint) * 8 / 1024.0 / 1024.0 AS decimal(10, 2))
                                 FROM sys.database_files WHERE name = N'$(DatabaseName)_Data1');
DECLARE @freeFG decimal(10, 2) = (SELECT CAST(SUM(CAST(max_size AS bigint) - CAST(FILEPROPERTY(name, 'SpaceUsed') AS bigint)) * 8 / 1024.0 / 1024.0 AS decimal(10, 2))
                                  FROM sys.database_files WHERE data_space_id = FILEGROUP_ID(N'FG_Data') AND max_size <> -1);

SELECT [Check], Expected, Actual, Result
FROM (VALUES
    (1, CAST('IX_OrderLine_TrackingCode reserved (GB)' AS varchar(60)), CAST('>= 10' AS varchar(30)), CAST(@nciGB AS varchar(30)),
        CASE WHEN @nciGB >= 10 THEN 'PASS' ELSE 'FAIL' END),
    (2, 'FG_Data used (GB)', CAST('<= $(DataFileMaxSizeGB)' AS varchar(30)), CAST(@usedGB AS varchar(30)),
        CASE WHEN @usedGB <= $(DataFileMaxSizeGB) THEN 'PASS' ELSE 'FAIL' END),
    (3, 'Data file MAXSIZE (GB)', CAST('$(DataFileMaxSizeGB).00' AS varchar(30)), CAST(@maxGB AS varchar(30)),
        CASE WHEN @maxGB = $(DataFileMaxSizeGB) THEN 'PASS' ELSE 'FAIL' END),
    (4, 'FG_Data room left under the cap (GB)', CAST('< index size' AS varchar(30)), CAST(@freeFG AS varchar(30)),
        CASE WHEN @freeFG < @nciGB THEN 'PASS' ELSE 'FAIL' END),
    (5, 'Churn done', 'yes',
        CASE WHEN EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = N'VMC_LabChurnDone') THEN 'yes' ELSE 'no' END,
        CASE WHEN EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = N'VMC_LabChurnDone') THEN 'PASS' ELSE 'FAIL' END),
    (6, 'Full backup exists (msdb)', 'yes',
        CASE WHEN EXISTS (SELECT 1 FROM msdb.dbo.backupset WHERE database_name = N'$(DatabaseName)' AND type = 'D') THEN 'yes' ELSE 'no' END,
        CASE WHEN EXISTS (SELECT 1 FROM msdb.dbo.backupset WHERE database_name = N'$(DatabaseName)' AND type = 'D') THEN 'PASS' ELSE 'FAIL' END),
    (7, 'Target enabled in VLDBMaint', '1',
        CAST((SELECT IsEnabled FROM VLDBMaint.vmc.TargetDatabase WHERE DatabaseName = N'$(DatabaseName)') AS varchar(30)),
        CASE WHEN (SELECT IsEnabled FROM VLDBMaint.vmc.TargetDatabase WHERE DatabaseName = N'$(DatabaseName)') = 1 THEN 'PASS' ELSE 'FAIL' END)
) AS c (n, [Check], Expected, Actual, Result)
ORDER BY n;
GO

-- The last full backup
SELECT TOP (1) bs.backup_finish_date,
       bmf.physical_device_name,
       CAST(bs.backup_size / 1073741824.0 AS decimal(10, 2))            AS backup_size_gb,
       CAST(bs.compressed_backup_size / 1073741824.0 AS decimal(10, 2)) AS compressed_gb,
       DATEDIFF(SECOND, bs.backup_start_date, bs.backup_finish_date)    AS seconds
FROM msdb.dbo.backupset AS bs
JOIN msdb.dbo.backupmediafamily AS bmf ON bmf.media_set_id = bs.media_set_id
WHERE bs.database_name = N'$(DatabaseName)' AND bs.type = 'D'
ORDER BY bs.backup_finish_date DESC;
GO
