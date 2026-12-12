/*==============================================================================
  VLDB Maintenance Command Center (VMC) - Fast v1
  Step 5: create the lab database VLDBLab (empty: tables and indexes only)

  Run with VMC_RunSql.ps1, or in SSMS with Query > SQLCMD Mode.

  Layout (sized so the largest index cannot be rebuilt in place):
    PRIMARY   M:\SQLData\VLDBLab_Primary.mdf   256 MB   system objects only
    FG_Data   M:\SQLData\VLDBLab_Data1.ndf     28 GB    all user tables (default filegroup)
    log       L:\SQLLog\VLDBLab_log.ldf         8 GB    grows 1 GB at a time, up to the 20 GB drive
    S:        nothing yet. The spare filegroups FG_Spare_A / FG_Spare_B are added
              by the engine itself when the plan needs them, after checking the path.

  Tables
    dbo.Customer, dbo.Product       small dimension tables (statistics candidates)
    dbo.OrderLine                   the large table. Its index IX_OrderLine_TrackingCode
                                    (random GUID key, wide INCLUDE) is the ~12 GB index
                                    Step 6 grows and fragments
    dbo.OrderLineHistory            partitioned by month (25 partitions), aligned
                                    nonclustered index, for partition-by-partition work

  Safe to re-run: the database and each object are created only if missing.
  Nothing is dropped.
==============================================================================*/
:setvar DatabaseName   "VLDBLab"
:setvar DataFolder     "M:\SQLData"
:setvar LogFolder      "L:\SQLLog"
:setvar DataFileSizeGB "28"
:setvar LogFileSizeGB  "8"

SET NOCOUNT ON;
GO

/*------------------------------------------------------------------ database */
IF DB_ID(N'$(DatabaseName)') IS NULL
BEGIN
    RAISERROR('Creating database $(DatabaseName): data $(DataFileSizeGB) GB on $(DataFolder), log $(LogFileSizeGB) GB on $(LogFolder)...', 0, 1) WITH NOWAIT;

    BEGIN TRY
        CREATE DATABASE $(DatabaseName)
        ON PRIMARY
            (NAME = $(DatabaseName)_Primary, FILENAME = '$(DataFolder)\$(DatabaseName)_Primary.mdf',
             SIZE = 256MB, FILEGROWTH = 64MB),
        FILEGROUP FG_Data
            (NAME = $(DatabaseName)_Data1, FILENAME = '$(DataFolder)\$(DatabaseName)_Data1.ndf',
             SIZE = $(DataFileSizeGB)GB, FILEGROWTH = 1GB)
        LOG ON
            (NAME = $(DatabaseName)_Log, FILENAME = '$(LogFolder)\$(DatabaseName)_log.ldf',
             SIZE = $(LogFileSizeGB)GB, FILEGROWTH = 1GB);
    END TRY
    BEGIN CATCH
        THROW;  -- stop here: the rest of the script needs the database
    END CATCH;

    IF DB_ID(N'$(DatabaseName)') IS NULL
        THROW 50001, 'CREATE DATABASE did not create the database. Stopping.', 1;

    RAISERROR('Database created.', 0, 1) WITH NOWAIT;
END
ELSE
    RAISERROR('Database $(DatabaseName) already exists, keeping it.', 0, 1) WITH NOWAIT;
GO

ALTER AUTHORIZATION ON DATABASE::$(DatabaseName) TO sa;
ALTER DATABASE $(DatabaseName) SET RECOVERY FULL;
ALTER DATABASE $(DatabaseName) SET AUTO_UPDATE_STATISTICS ON;
ALTER DATABASE $(DatabaseName) SET QUERY_STORE = ON;
ALTER DATABASE $(DatabaseName) SET QUERY_STORE
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL, MAX_STORAGE_SIZE_MB = 1024,
     INTERVAL_LENGTH_MINUTES = 15);
GO

IF NOT EXISTS (SELECT 1 FROM $(DatabaseName).sys.filegroups WHERE name = N'FG_Data' AND is_default = 1)
    ALTER DATABASE $(DatabaseName) MODIFY FILEGROUP FG_Data DEFAULT;
GO

USE $(DatabaseName);
GO

/*------------------------------------------------------------------ partitioning */
IF NOT EXISTS (SELECT 1 FROM sys.partition_functions WHERE name = N'pf_OrderMonth')
BEGIN
    CREATE PARTITION FUNCTION pf_OrderMonth (datetime2(0))
    AS RANGE RIGHT FOR VALUES
    ('2025-01-01', '2025-02-01', '2025-03-01', '2025-04-01', '2025-05-01', '2025-06-01',
     '2025-07-01', '2025-08-01', '2025-09-01', '2025-10-01', '2025-11-01', '2025-12-01',
     '2026-01-01', '2026-02-01', '2026-03-01', '2026-04-01', '2026-05-01', '2026-06-01',
     '2026-07-01', '2026-08-01', '2026-09-01', '2026-10-01', '2026-11-01', '2026-12-01');
    RAISERROR('Created partition function pf_OrderMonth (24 monthly boundaries, 25 partitions).', 0, 1) WITH NOWAIT;
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.partition_schemes WHERE name = N'ps_OrderMonth')
BEGIN
    CREATE PARTITION SCHEME ps_OrderMonth AS PARTITION pf_OrderMonth ALL TO (FG_Data);
    RAISERROR('Created partition scheme ps_OrderMonth (all partitions on FG_Data).', 0, 1) WITH NOWAIT;
END
GO

/*------------------------------------------------------------------ dbo.Customer */
IF OBJECT_ID(N'dbo.Customer', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Customer
    (
        CustomerId    int           NOT NULL CONSTRAINT PK_Customer PRIMARY KEY CLUSTERED,
        CustomerName  nvarchar(100) NOT NULL,
        Region        char(2)       NOT NULL,
        Segment       tinyint       NOT NULL,
        CreatedAt     datetime2(0)  NOT NULL
    );
    CREATE INDEX IX_Customer_Region ON dbo.Customer (Region, Segment);
    RAISERROR('Created dbo.Customer.', 0, 1) WITH NOWAIT;
END
GO

/*------------------------------------------------------------------ dbo.Product */
IF OBJECT_ID(N'dbo.Product', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Product
    (
        ProductId    int           NOT NULL CONSTRAINT PK_Product PRIMARY KEY CLUSTERED,
        ProductName  nvarchar(100) NOT NULL,
        Category     tinyint       NOT NULL,
        ListPrice    decimal(12,2) NOT NULL
    );
    CREATE INDEX IX_Product_Category ON dbo.Product (Category) INCLUDE (ListPrice);
    RAISERROR('Created dbo.Product.', 0, 1) WITH NOWAIT;
END
GO

/*------------------------------------------------------------------ dbo.OrderLine */
IF OBJECT_ID(N'dbo.OrderLine', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.OrderLine
    (
        OrderLineId   bigint IDENTITY(1, 1) NOT NULL CONSTRAINT PK_OrderLine PRIMARY KEY CLUSTERED,
        OrderId       bigint           NOT NULL,
        CustomerId    int              NOT NULL,
        ProductId     int              NOT NULL,
        StoreId       smallint         NOT NULL,
        OrderDate     datetime2(0)     NOT NULL,
        Quantity      smallint         NOT NULL,
        UnitPrice     decimal(12,2)    NOT NULL,
        DiscountPct   decimal(5,2)     NOT NULL,
        LineStatus    tinyint          NOT NULL,
        TrackingCode  uniqueidentifier NOT NULL,   -- random key: page splits and low page density
        ShippingNote  varchar(300)     NOT NULL
    );

    -- The target of the lab: random key + wide INCLUDE = the ~12 GB index after Step 6.
    CREATE INDEX IX_OrderLine_TrackingCode
        ON dbo.OrderLine (TrackingCode)
        INCLUDE (CustomerId, OrderDate, Quantity, UnitPrice, LineStatus, ShippingNote);

    CREATE INDEX IX_OrderLine_Customer_Date
        ON dbo.OrderLine (CustomerId, OrderDate)
        INCLUDE (Quantity, UnitPrice);

    CREATE INDEX IX_OrderLine_Product
        ON dbo.OrderLine (ProductId)
        INCLUDE (OrderDate);

    RAISERROR('Created dbo.OrderLine with 3 nonclustered indexes.', 0, 1) WITH NOWAIT;
END
GO

/*------------------------------------------------------------------ dbo.OrderLineHistory (partitioned) */
IF OBJECT_ID(N'dbo.OrderLineHistory', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.OrderLineHistory
    (
        HistoryId    bigint        NOT NULL,
        OrderDate    datetime2(0)  NOT NULL,
        CustomerId   int           NOT NULL,
        ProductId    int           NOT NULL,
        Amount       decimal(14,2) NOT NULL,
        Payload      varchar(100)  NOT NULL,
        CONSTRAINT PK_OrderLineHistory PRIMARY KEY CLUSTERED (OrderDate, HistoryId)
            ON ps_OrderMonth (OrderDate)
    ) ON ps_OrderMonth (OrderDate);

    CREATE INDEX IX_OrderLineHistory_Customer
        ON dbo.OrderLineHistory (CustomerId, OrderDate)
        INCLUDE (Amount)
        ON ps_OrderMonth (OrderDate);

    RAISERROR('Created dbo.OrderLineHistory, partitioned on ps_OrderMonth, with an aligned index.', 0, 1) WITH NOWAIT;
END
GO

/*==============================================================================
  VERIFY
==============================================================================*/
SELECT f.name                                                   AS logical_name,
       ISNULL(fg.name, 'LOG')                                   AS filegroup,
       f.physical_name,
       CAST(f.size * 8 / 1024.0 / 1024.0 AS decimal(10, 2))     AS size_gb,
       CASE WHEN f.is_percent_growth = 1 THEN CONCAT(f.growth, ' %')
            ELSE CONCAT(f.growth * 8 / 1024, ' MB') END         AS growth,
       CAST(vs.total_bytes     / 1073741824.0 AS decimal(10, 1)) AS volume_gb,
       CAST(vs.available_bytes / 1073741824.0 AS decimal(10, 1)) AS volume_free_gb
FROM sys.database_files AS f
LEFT JOIN sys.filegroups AS fg ON fg.data_space_id = f.data_space_id
CROSS APPLY sys.dm_os_volume_stats(DB_ID(), f.file_id) AS vs
ORDER BY f.type, f.file_id;
GO

SELECT OBJECT_SCHEMA_NAME(i.object_id) + '.' + OBJECT_NAME(i.object_id) AS table_name,
       i.name                                                         AS index_name,
       i.type_desc,
       ds.name                                                        AS data_space,
       ds.type_desc                                                   AS data_space_type,
       (SELECT COUNT(*) FROM sys.partitions AS p
         WHERE p.object_id = i.object_id AND p.index_id = i.index_id) AS partitions
FROM sys.indexes AS i
JOIN sys.data_spaces AS ds ON ds.data_space_id = i.data_space_id
WHERE OBJECTPROPERTY(i.object_id, 'IsUserTable') = 1
ORDER BY table_name, i.index_id;
GO

-- Catalog views return text in the server/system collation, which can differ from the
-- database collation. Every value is converted to the database collation before UNION ALL.
WITH c AS
(
    SELECT 1 AS n, CAST('Recovery model' AS varchar(60)) AS [Check], CAST('FULL' AS varchar(60)) AS Expected,
           CAST(CAST(DATABASEPROPERTYEX(DB_NAME(), 'Recovery') AS nvarchar(60)) AS varchar(60)) COLLATE DATABASE_DEFAULT AS Actual
    UNION ALL
    SELECT 2, 'Default filegroup', 'FG_Data',
           (SELECT CAST(name AS varchar(60)) COLLATE DATABASE_DEFAULT FROM sys.filegroups WHERE is_default = 1)
    UNION ALL
    SELECT 3, 'FG_Data file drive', 'M:',
           (SELECT CAST(LEFT(physical_name, 2) AS varchar(60)) COLLATE DATABASE_DEFAULT FROM sys.database_files WHERE name = N'$(DatabaseName)_Data1')
    UNION ALL
    SELECT 4, 'FG_Data file size (GB)', '$(DataFileSizeGB)',
           (SELECT CAST(size * 8 / 1024 / 1024 AS varchar(60)) COLLATE DATABASE_DEFAULT FROM sys.database_files WHERE name = N'$(DatabaseName)_Data1')
    UNION ALL
    SELECT 5, 'Log file drive', 'L:',
           (SELECT CAST(LEFT(physical_name, 2) AS varchar(60)) COLLATE DATABASE_DEFAULT FROM sys.database_files WHERE type = 1)
    UNION ALL
    SELECT 6, 'Files on spare drive S: (engine adds them)', '0',
           (SELECT CAST(COUNT(*) AS varchar(60)) COLLATE DATABASE_DEFAULT FROM sys.database_files WHERE LEFT(physical_name, 2) = 'S:')
    UNION ALL
    SELECT 7, 'Query Store state', 'READ_WRITE',
           (SELECT CAST(actual_state_desc AS varchar(60)) COLLATE DATABASE_DEFAULT FROM sys.database_query_store_options)
    UNION ALL
    SELECT 8, 'User tables', '4',
           (SELECT CAST(COUNT(*) AS varchar(60)) COLLATE DATABASE_DEFAULT FROM sys.tables WHERE is_ms_shipped = 0)
    UNION ALL
    SELECT 9, 'Indexes on user tables', '10',
           (SELECT CAST(COUNT(*) AS varchar(60)) COLLATE DATABASE_DEFAULT FROM sys.indexes AS i
             WHERE OBJECTPROPERTY(i.object_id, 'IsUserTable') = 1 AND i.index_id > 0)
    UNION ALL
    SELECT 10, 'Partitions in pf_OrderMonth', '25',
           (SELECT CAST(fanout AS varchar(60)) COLLATE DATABASE_DEFAULT FROM sys.partition_functions WHERE name = N'pf_OrderMonth')
    UNION ALL
    SELECT 11, 'Instant file initialization', 'Y',
           (SELECT CAST(instant_file_initialization_enabled AS varchar(60)) COLLATE DATABASE_DEFAULT FROM sys.dm_server_services
             WHERE servicename LIKE N'SQL Server (%')
)
SELECT [Check], Expected, Actual,
       CASE WHEN Actual = Expected COLLATE DATABASE_DEFAULT THEN 'PASS' ELSE 'FAIL' END AS Result
FROM c
ORDER BY n;
GO
