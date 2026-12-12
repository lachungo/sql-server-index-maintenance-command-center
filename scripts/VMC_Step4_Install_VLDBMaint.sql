/*==============================================================================
  VLDB Maintenance Command Center (VMC) - Fast v1
  Step 4: engine database VLDBMaint, schema vmc, tables, config, helpers

  Written from scratch for SQL IT Tech Solutions. No client code or names.

  Safe to re-run:
    - the database, schema and tables are created only if missing
    - nothing is ever dropped or truncated
    - config rows are inserted only if the key is missing, so values you
      changed are kept

  Rules this schema supports:
    - nothing hard-coded: every threshold, path and switch is a row in vmc.Config
    - only measured numbers: predictions live in Predicted* columns, measured
      results in vmc.ItemOutcome / vmc.QueuePhase / vmc.ProgressSample, and
      every progress sample says whether it is an estimate
    - the tool stops only its own work: every running phase stores its session_id
==============================================================================*/
SET NOCOUNT ON;
GO

/*------------------------------------------------------------------ database */
IF DB_ID(N'VLDBMaint') IS NULL
BEGIN
    PRINT 'Creating database VLDBMaint at the instance default data and log paths.';
    CREATE DATABASE VLDBMaint;
    ALTER DATABASE VLDBMaint SET RECOVERY SIMPLE;
    ALTER AUTHORIZATION ON DATABASE::VLDBMaint TO sa;
END
ELSE
    PRINT 'Database VLDBMaint already exists, keeping it.';
GO

USE VLDBMaint;
GO

IF SCHEMA_ID(N'vmc') IS NULL
BEGIN
    EXEC (N'CREATE SCHEMA vmc AUTHORIZATION dbo;');
    PRINT 'Created schema vmc.';
END
GO

/*==============================================================================
  CONFIGURATION
==============================================================================*/

/*------------------------------------------------------------------ vmc.Config */
IF OBJECT_ID(N'vmc.Config', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.Config
    (
        ConfigKey    varchar(100)   NOT NULL CONSTRAINT PK_Config PRIMARY KEY,
        ConfigValue  nvarchar(4000) NULL,
        DataType     varchar(10)    NOT NULL
            CONSTRAINT CK_Config_DataType CHECK (DataType IN ('int', 'decimal', 'bit', 'string')),
        Category     varchar(30)    NOT NULL,
        Description  nvarchar(500)  NOT NULL,
        ModifiedBy   sysname        NOT NULL CONSTRAINT DF_Config_ModifiedBy DEFAULT (SUSER_SNAME()),
        ModifiedAt   datetime2(3)   NOT NULL CONSTRAINT DF_Config_ModifiedAt DEFAULT (SYSDATETIME())
    );
    PRINT 'Created vmc.Config.';
END
GO

INSERT vmc.Config (ConfigKey, ConfigValue, DataType, Category, Description)
SELECT v.ConfigKey, v.ConfigValue, v.DataType, v.Category, v.Description
FROM (VALUES
    ('Engine.Version',                 N'1.0.0-fast',         'string',  'Engine',  N'Installed engine version.'),

    ('Capture.MinPageCount',           N'1000',               'int',     'Capture', N'Index partitions with fewer pages than this are not captured.'),
    ('Capture.LimitedModeAbovePages',  N'5000000',            'int',     'Capture', N'Partitions above this page count are read in LIMITED mode (fast, no page density). Below it, SAMPLED mode is used so page density is measured.'),

    ('Plan.ReorganizeFragmentationPct', N'10',                'decimal', 'Plan',    N'Fragmentation at or above this, and below the rebuild threshold, suggests REORGANIZE.'),
    ('Plan.RebuildFragmentationPct',    N'30',                'decimal', 'Plan',    N'Fragmentation at or above this suggests a rebuild.'),
    ('Plan.RebuildPageDensityPct',      N'70',                'decimal', 'Plan',    N'Average page density below this suggests a rebuild, whatever the fragmentation.'),
    ('Plan.DriveHeadroomPct',           N'10',                'decimal', 'Plan',    N'Free space that must remain on a volume after the predicted growth. A method that would break this is not chosen.'),
    ('Plan.LogFactor',                  N'1.10',              'decimal', 'Plan',    N'Prediction only: log needed = index size x this factor. Labelled as a prediction; the measured log is recorded in vmc.ItemOutcome.'),
    ('Plan.SortFactor',                 N'1.00',              'decimal', 'Plan',    N'Prediction only: sort space in the target filegroup = index size x this factor (SORT_IN_TEMPDB is not used with RESUMABLE).'),

    ('Rebuild.Online',                  N'1',                 'bit',     'Rebuild', N'1 = ONLINE = ON for rebuilds and moves.'),
    ('Rebuild.Resumable',               N'1',                 'bit',     'Rebuild', N'1 = RESUMABLE = ON where the statement and version allow it.'),
    ('Rebuild.MaxDurationMinutes',      N'120',               'int',     'Rebuild', N'MAX_DURATION for resumable operations: the operation pauses itself after this many minutes.'),
    ('Rebuild.MaxDop',                  N'4',                 'int',     'Rebuild', N'MAXDOP for rebuilds and moves. 0 = server setting.'),
    ('Rebuild.WaitAtLowPriorityMinutes', N'5',                'int',     'Rebuild', N'WAIT_AT_LOW_PRIORITY MAX_DURATION in minutes.'),
    ('Rebuild.AbortAfterWait',          N'SELF',              'string',  'Rebuild', N'WAIT_AT_LOW_PRIORITY ABORT_AFTER_WAIT: SELF (maintenance gives way) or NONE. BLOCKERS is never used.'),
    ('Rebuild.ReturnToOriginal',        N'0',                 'bit',     'Rebuild', N'1 = after a move to the spare filegroup, a second pass moves the index back. 0 = leave it on the spare until the next cycle (ping-pong).'),
    ('Rebuild.SpareFolder',             N'S:\SQLSpare',       'string',  'Rebuild', N'Folder on the spare drive where spare filegroup files are created.'),
    ('Rebuild.SpareFileInitialMB',      N'1024',              'int',     'Rebuild', N'Initial size of a spare filegroup file.'),
    ('Rebuild.SpareFileGrowthMB',       N'1024',              'int',     'Rebuild', N'Growth increment of a spare filegroup file.'),

    ('Stats.MinModifications',          N'1000',              'int',     'Stats',   N'A statistic is a candidate only after at least this many modifications.'),
    ('Stats.ModificationPct',           N'10',                'decimal', 'Stats',   N'A statistic is a candidate when modifications reach this percent of its rows.'),
    ('Stats.MaxAgeDays',                N'7',                 'int',     'Stats',   N'A statistic with modifications that is older than this many days is a candidate.'),
    ('Stats.SamplePercent',             N'0',                 'int',     'Stats',   N'0 = engine default sample (or the persisted sample). 1-100 = SAMPLE n PERCENT; 100 = FULLSCAN.'),
    ('Stats.PersistSamplePercent',      N'1',                 'bit',     'Stats',   N'1 = PERSIST_SAMPLE_PERCENT = ON when a sample percent is given.'),

    ('Queue.MaxAttempts',               N'3',                 'int',     'Queue',   N'A failed item is retried up to this many times before it stays Failed.'),
    ('Queue.ProgressSampleSeconds',     N'30',                'int',     'Queue',   N'How often progress of the running phase is sampled.'),

    ('Space.SampleMinutes',             N'15',                'int',     'Space',   N'How often volume and file free space is sampled.'),

    ('Report.OutputFolder',             N'C:\VMC_Lab\Reports', 'string', 'Report',  N'Folder where the HTML report is written.'),
    ('Report.MailProfile',              N'',                  'string',  'Report',  N'Database Mail profile for the report. Empty = no email, file only.'),
    ('Report.Recipients',               N'',                  'string',  'Report',  N'Semicolon-separated report recipients. Empty = no email.')
) AS v (ConfigKey, ConfigValue, DataType, Category, Description)
WHERE NOT EXISTS (SELECT 1 FROM vmc.Config AS c WHERE c.ConfigKey = v.ConfigKey);

PRINT CONCAT('vmc.Config: ', @@ROWCOUNT, ' new keys added.');
GO

/*------------------------------------------------------------------ vmc.MaintenanceWindow */
IF OBJECT_ID(N'vmc.MaintenanceWindow', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.MaintenanceWindow
    (
        WindowName       varchar(50)  NOT NULL CONSTRAINT PK_MaintenanceWindow PRIMARY KEY,
        -- bit 0 = Monday ... bit 6 = Sunday; 127 = every day.
        -- Independent of @@DATEFIRST and language: day = DATEDIFF(DAY, '19000101', date) % 7 (1900-01-01 was a Monday)
        DaysMask         tinyint      NOT NULL CONSTRAINT CK_MaintenanceWindow_DaysMask CHECK (DaysMask BETWEEN 1 AND 127),
        StartTime        time(0)      NOT NULL,
        EndTime          time(0)      NOT NULL,  -- EndTime < StartTime = window crosses midnight
        AllowRebuild     bit          NOT NULL CONSTRAINT DF_MaintenanceWindow_AllowRebuild DEFAULT (1),
        AllowReorganize  bit          NOT NULL CONSTRAINT DF_MaintenanceWindow_AllowReorganize DEFAULT (1),
        AllowStatistics  bit          NOT NULL CONSTRAINT DF_MaintenanceWindow_AllowStatistics DEFAULT (1),
        IsEnabled        bit          NOT NULL CONSTRAINT DF_MaintenanceWindow_IsEnabled DEFAULT (1),
        Notes            nvarchar(500) NULL,
        ModifiedBy       sysname      NOT NULL CONSTRAINT DF_MaintenanceWindow_ModifiedBy DEFAULT (SUSER_SNAME()),
        ModifiedAt       datetime2(3) NOT NULL CONSTRAINT DF_MaintenanceWindow_ModifiedAt DEFAULT (SYSDATETIME())
    );
    PRINT 'Created vmc.MaintenanceWindow.';
END
GO

INSERT vmc.MaintenanceWindow (WindowName, DaysMask, StartTime, EndTime, Notes)
SELECT 'Lab-Anytime', 127, '00:00:00', '23:59:59', N'Lab window: every day, all day.'
WHERE NOT EXISTS (SELECT 1 FROM vmc.MaintenanceWindow WHERE WindowName = 'Lab-Anytime');
GO

/*------------------------------------------------------------------ vmc.TargetDatabase */
IF OBJECT_ID(N'vmc.TargetDatabase', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.TargetDatabase
    (
        DatabaseName      sysname      NOT NULL CONSTRAINT PK_TargetDatabase PRIMARY KEY,
        IsEnabled         bit          NOT NULL CONSTRAINT DF_TargetDatabase_IsEnabled DEFAULT (0),
        WindowName        varchar(50)  NOT NULL
            CONSTRAINT FK_TargetDatabase_Window REFERENCES vmc.MaintenanceWindow (WindowName),
        SpareFilegroupA   sysname      NULL,
        SpareFilegroupB   sysname      NULL,
        Notes             nvarchar(500) NULL,
        ModifiedBy        sysname      NOT NULL CONSTRAINT DF_TargetDatabase_ModifiedBy DEFAULT (SUSER_SNAME()),
        ModifiedAt        datetime2(3) NOT NULL CONSTRAINT DF_TargetDatabase_ModifiedAt DEFAULT (SYSDATETIME())
    );
    PRINT 'Created vmc.TargetDatabase.';
END
GO

-- The lab database is registered but disabled until it exists (Step 5 enables it).
INSERT vmc.TargetDatabase (DatabaseName, IsEnabled, WindowName, SpareFilegroupA, SpareFilegroupB, Notes)
SELECT N'VLDBLab', 0, 'Lab-Anytime', N'FG_Spare_A', N'FG_Spare_B', N'Fast v1 lab database on M: (data) and L: (log); spare filegroups on S:.'
WHERE NOT EXISTS (SELECT 1 FROM vmc.TargetDatabase WHERE DatabaseName = N'VLDBLab');
GO

/*------------------------------------------------------------------ vmc.ObjectRule */
IF OBJECT_ID(N'vmc.ObjectRule', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.ObjectRule
    (
        RuleId          int IDENTITY(1, 1) NOT NULL CONSTRAINT PK_ObjectRule PRIMARY KEY,
        DatabaseName    sysname      NOT NULL,
        SchemaName      sysname      NOT NULL,
        ObjectName      sysname      NOT NULL,
        IndexName       sysname      NULL,  -- NULL with StatsName NULL = whole table
        StatsName       sysname      NULL,
        RuleType        varchar(20)  NOT NULL
            CONSTRAINT CK_ObjectRule_RuleType CHECK (RuleType IN ('Include', 'Exclude', 'MethodOverride')),
        MethodOverride  varchar(30)  NULL
            CONSTRAINT CK_ObjectRule_Method CHECK (MethodOverride IS NULL OR MethodOverride IN
                ('InPlace', 'SpareFilegroup', 'PartitionByPartition', 'Reorganize')),
        Ticket          nvarchar(50) NULL,
        Approver        sysname      NULL,
        IsActive        bit          NOT NULL CONSTRAINT DF_ObjectRule_IsActive DEFAULT (1),
        CreatedBy       sysname      NOT NULL CONSTRAINT DF_ObjectRule_CreatedBy DEFAULT (SUSER_SNAME()),
        CreatedAt       datetime2(3) NOT NULL CONSTRAINT DF_ObjectRule_CreatedAt DEFAULT (SYSDATETIME()),
        CONSTRAINT CK_ObjectRule_Override CHECK (RuleType <> 'MethodOverride' OR MethodOverride IS NOT NULL)
    );
    PRINT 'Created vmc.ObjectRule.';
END
GO

/*==============================================================================
  CAPTURE
==============================================================================*/

/*------------------------------------------------------------------ vmc.CaptureRun */
IF OBJECT_ID(N'vmc.CaptureRun', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.CaptureRun
    (
        CaptureRunId   int IDENTITY(1, 1) NOT NULL CONSTRAINT PK_CaptureRun PRIMARY KEY,
        DatabaseName   sysname        NOT NULL,
        Purpose        varchar(20)    NOT NULL CONSTRAINT DF_CaptureRun_Purpose DEFAULT ('Plan')
            CONSTRAINT CK_CaptureRun_Purpose CHECK (Purpose IN ('Plan', 'Before', 'After', 'Adhoc')),
        StartedAt      datetime2(3)   NOT NULL CONSTRAINT DF_CaptureRun_StartedAt DEFAULT (SYSDATETIME()),
        EndedAt        datetime2(3)   NULL,
        IndexRows      int            NULL,
        StatsRows      int            NULL,
        Status         varchar(20)    NOT NULL CONSTRAINT DF_CaptureRun_Status DEFAULT ('Running')
            CONSTRAINT CK_CaptureRun_Status CHECK (Status IN ('Running', 'Done', 'Failed')),
        ErrorMessage   nvarchar(4000) NULL,
        StartedBy      sysname        NOT NULL CONSTRAINT DF_CaptureRun_StartedBy DEFAULT (SUSER_SNAME())
    );
    PRINT 'Created vmc.CaptureRun.';
END
GO

/*------------------------------------------------------------------ vmc.IndexSnapshot */
IF OBJECT_ID(N'vmc.IndexSnapshot', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.IndexSnapshot
    (
        CaptureRunId           int            NOT NULL
            CONSTRAINT FK_IndexSnapshot_CaptureRun REFERENCES vmc.CaptureRun (CaptureRunId),
        ObjectId               int            NOT NULL,
        IndexId                int            NOT NULL,
        PartitionNumber        int            NOT NULL,
        SchemaName             sysname        NOT NULL,
        TableName              sysname        NOT NULL,
        IndexName              sysname        NULL,      -- NULL for a heap
        IndexType              nvarchar(60)   NOT NULL,
        IsUnique               bit            NOT NULL,
        IsPrimaryKey           bit            NOT NULL,
        IsUniqueConstraint     bit            NOT NULL,
        PartitionCount         int            NOT NULL,
        DataSpaceName          sysname        NOT NULL,  -- filegroup, or partition scheme for partitioned indexes
        DataSpaceType          nvarchar(60)   NOT NULL,  -- ROWS_FILEGROUP or PARTITION_SCHEME
        PartitionFilegroup     sysname        NULL,      -- filegroup that holds this partition
        HasLobColumns          bit            NOT NULL,
        DataCompression        nvarchar(60)   NOT NULL,
        [RowCount]             bigint         NOT NULL,
        UsedPages              bigint         NOT NULL,  -- from sys.dm_db_partition_stats
        ReservedPages          bigint         NOT NULL,
        SizeMB                 AS (CAST(ReservedPages * 8 / 1024.0 AS decimal(18, 2))) PERSISTED,
        ScanMode               varchar(10)    NOT NULL,  -- LIMITED or SAMPLED
        PageCount              bigint         NULL,      -- leaf level, from sys.dm_db_index_physical_stats
        AvgFragmentationPct    decimal(5, 2)  NULL,
        AvgPageDensityPct      decimal(5, 2)  NULL,      -- NULL in LIMITED mode
        FragmentCount          bigint         NULL,
        CapturedAt             datetime2(3)   NOT NULL CONSTRAINT DF_IndexSnapshot_CapturedAt DEFAULT (SYSDATETIME()),
        CONSTRAINT PK_IndexSnapshot PRIMARY KEY CLUSTERED (CaptureRunId, ObjectId, IndexId, PartitionNumber)
    );
    PRINT 'Created vmc.IndexSnapshot.';
END
GO

/*------------------------------------------------------------------ vmc.StatsSnapshot */
IF OBJECT_ID(N'vmc.StatsSnapshot', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.StatsSnapshot
    (
        CaptureRunId            int            NOT NULL
            CONSTRAINT FK_StatsSnapshot_CaptureRun REFERENCES vmc.CaptureRun (CaptureRunId),
        ObjectId                int            NOT NULL,
        StatsId                 int            NOT NULL,
        SchemaName              sysname        NOT NULL,
        TableName               sysname        NOT NULL,
        StatsName               sysname        NOT NULL,
        IsAutoCreated           bit            NOT NULL,
        IsUserCreated           bit            NOT NULL,
        IsIndexStatistic        bit            NOT NULL,
        IsIncremental           bit            NOT NULL,
        HasPersistedSample      bit            NOT NULL,
        PersistedSamplePercent  decimal(9, 4)  NULL,
        LastUpdated             datetime2(3)   NULL,
        [Rows]                  bigint         NULL,
        RowsSampled             bigint         NULL,
        SamplePct               AS (CAST(CASE WHEN [Rows] > 0 THEN 100.0 * RowsSampled / [Rows] END AS decimal(9, 4))),
        ModificationCounter     bigint         NULL,
        ModificationPct         AS (CAST(CASE WHEN [Rows] > 0 THEN 100.0 * ModificationCounter / [Rows] END AS decimal(9, 4))),
        CapturedAt              datetime2(3)   NOT NULL CONSTRAINT DF_StatsSnapshot_CapturedAt DEFAULT (SYSDATETIME()),
        CONSTRAINT PK_StatsSnapshot PRIMARY KEY CLUSTERED (CaptureRunId, ObjectId, StatsId)
    );
    PRINT 'Created vmc.StatsSnapshot.';
END
GO

/*==============================================================================
  QUEUE AND EXECUTION
==============================================================================*/

/*------------------------------------------------------------------ vmc.QueueItem */
IF OBJECT_ID(N'vmc.QueueItem', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.QueueItem
    (
        QueueItemId          int IDENTITY(1, 1) NOT NULL CONSTRAINT PK_QueueItem PRIMARY KEY,
        DatabaseName         sysname        NOT NULL,
        ItemType             varchar(20)    NOT NULL
            CONSTRAINT CK_QueueItem_ItemType CHECK (ItemType IN ('Index', 'Statistics')),
        SchemaName           sysname        NOT NULL,
        TableName            sysname        NOT NULL,
        IndexName            sysname        NULL,
        StatsName            sysname        NULL,
        PartitionNumber      int            NULL,      -- NULL = all partitions
        SourceCaptureRunId   int            NULL
            CONSTRAINT FK_QueueItem_CaptureRun REFERENCES vmc.CaptureRun (CaptureRunId),

        -- the plan
        Method               varchar(30)    NULL
            CONSTRAINT CK_QueueItem_Method CHECK (Method IS NULL OR Method IN
                ('InPlace', 'SpareFilegroup', 'PartitionByPartition', 'Reorganize', 'UpdateStatistics')),
        MethodReason         nvarchar(1000) NULL,
        OriginalFilegroup    sysname        NULL,
        TargetFilegroup      sysname        NULL,
        ReturnToOriginal     bit            NOT NULL CONSTRAINT DF_QueueItem_Return DEFAULT (0),
        PredictedDataMB      decimal(18, 2) NULL,      -- prediction, not a measurement
        PredictedSortMB      decimal(18, 2) NULL,      -- prediction, not a measurement
        PredictedLogMB       decimal(18, 2) NULL,      -- prediction, not a measurement
        Priority             int            NOT NULL CONSTRAINT DF_QueueItem_Priority DEFAULT (100),

        -- state
        Status               varchar(20)    NOT NULL CONSTRAINT DF_QueueItem_Status DEFAULT ('Queued')
            CONSTRAINT CK_QueueItem_Status CHECK (Status IN
                ('Queued', 'Planned', 'Running', 'Paused', 'Done', 'Failed', 'Skipped', 'Cancelled')),
        StatusReason         nvarchar(1000) NULL,
        Attempts             int            NOT NULL CONSTRAINT DF_QueueItem_Attempts DEFAULT (0),
        SessionId            int            NULL,      -- session of the running phase; pause/stop target this only
        LastError            nvarchar(4000) NULL,

        -- who and when
        RequestedBy          sysname        NOT NULL CONSTRAINT DF_QueueItem_RequestedBy DEFAULT (SUSER_SNAME()),
        RequestedAt          datetime2(3)   NOT NULL CONSTRAINT DF_QueueItem_RequestedAt DEFAULT (SYSDATETIME()),
        RequestSource        varchar(20)    NOT NULL CONSTRAINT DF_QueueItem_RequestSource DEFAULT ('Manual')
            CONSTRAINT CK_QueueItem_RequestSource CHECK (RequestSource IN ('Page', 'Plan', 'Manual')),
        StartedAt            datetime2(3)   NULL,
        EndedAt              datetime2(3)   NULL,

        CONSTRAINT CK_QueueItem_Target CHECK
            ((ItemType = 'Index' AND IndexName IS NOT NULL AND StatsName IS NULL)
          OR (ItemType = 'Statistics' AND StatsName IS NOT NULL))
    );
    CREATE INDEX IX_QueueItem_Status ON vmc.QueueItem (Status, Priority, QueueItemId);
    PRINT 'Created vmc.QueueItem.';
END
GO

/*------------------------------------------------------------------ vmc.QueuePhase */
IF OBJECT_ID(N'vmc.QueuePhase', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.QueuePhase
    (
        PhaseId         int IDENTITY(1, 1) NOT NULL CONSTRAINT PK_QueuePhase PRIMARY KEY,
        QueueItemId     int            NOT NULL
            CONSTRAINT FK_QueuePhase_QueueItem REFERENCES vmc.QueueItem (QueueItemId),
        PhaseNumber     int            NOT NULL,
        PhaseName       varchar(30)    NOT NULL
            CONSTRAINT CK_QueuePhase_Name CHECK (PhaseName IN
                ('Move', 'Return', 'Rebuild', 'Reorganize', 'UpdateStatistics', 'Resume')),
        FromFilegroup   sysname        NULL,
        ToFilegroup     sysname        NULL,
        Command         nvarchar(max)  NULL,       -- the exact statement run
        SessionId       int            NULL,
        IsResumable     bit            NOT NULL CONSTRAINT DF_QueuePhase_IsResumable DEFAULT (0),
        StartedAt       datetime2(3)   NULL,
        EndedAt         datetime2(3)   NULL,
        DurationSec     AS (DATEDIFF(SECOND, StartedAt, EndedAt)),
        Status          varchar(20)    NOT NULL CONSTRAINT DF_QueuePhase_Status DEFAULT ('Pending')
            CONSTRAINT CK_QueuePhase_Status CHECK (Status IN ('Pending', 'Running', 'Paused', 'Done', 'Failed', 'Skipped')),
        ErrorNumber     int            NULL,
        ErrorMessage    nvarchar(4000) NULL,
        CONSTRAINT UQ_QueuePhase UNIQUE (QueueItemId, PhaseNumber)
    );
    PRINT 'Created vmc.QueuePhase.';
END
GO

/*------------------------------------------------------------------ vmc.ProgressSample */
IF OBJECT_ID(N'vmc.ProgressSample', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.ProgressSample
    (
        SampleId         bigint IDENTITY(1, 1) NOT NULL CONSTRAINT PK_ProgressSample PRIMARY KEY,
        PhaseId          int            NOT NULL
            CONSTRAINT FK_ProgressSample_Phase REFERENCES vmc.QueuePhase (PhaseId),
        SampledAt        datetime2(3)   NOT NULL CONSTRAINT DF_ProgressSample_SampledAt DEFAULT (SYSDATETIME()),
        PercentComplete  decimal(6, 2)  NULL,
        Source           varchar(30)    NOT NULL
            CONSTRAINT CK_ProgressSample_Source CHECK (Source IN
                ('index_resumable_operations', 'dm_exec_requests', 'dm_exec_query_profiles')),
        IsEstimate       bit            NOT NULL,  -- 1 for dm_exec_query_profiles (rows processed vs estimated)
        RowsProcessed    bigint         NULL,
        RowsEstimated    bigint         NULL,
        PageCount        bigint         NULL       -- from index_resumable_operations
    );
    CREATE INDEX IX_ProgressSample_Phase ON vmc.ProgressSample (PhaseId, SampledAt);
    PRINT 'Created vmc.ProgressSample.';
END
GO

/*------------------------------------------------------------------ vmc.ItemOutcome */
IF OBJECT_ID(N'vmc.ItemOutcome', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.ItemOutcome
    (
        QueueItemId              int            NOT NULL CONSTRAINT PK_ItemOutcome PRIMARY KEY
            CONSTRAINT FK_ItemOutcome_QueueItem REFERENCES vmc.QueueItem (QueueItemId),
        BeforeCaptureRunId       int            NULL CONSTRAINT FK_ItemOutcome_Before REFERENCES vmc.CaptureRun (CaptureRunId),
        AfterCaptureRunId        int            NULL CONSTRAINT FK_ItemOutcome_After  REFERENCES vmc.CaptureRun (CaptureRunId),
        BeforeFilegroup          sysname        NULL,
        AfterFilegroup           sysname        NULL,
        BeforePageCount          bigint         NULL,
        AfterPageCount           bigint         NULL,
        BeforeSizeMB             decimal(18, 2) NULL,
        AfterSizeMB              decimal(18, 2) NULL,
        BeforePageDensityPct     decimal(5, 2)  NULL,
        AfterPageDensityPct      decimal(5, 2)  NULL,
        BeforeFragmentationPct   decimal(5, 2)  NULL,
        AfterFragmentationPct    decimal(5, 2)  NULL,
        BeforeStatsModifications bigint         NULL,
        AfterStatsModifications  bigint         NULL,
        BeforeStatsLastUpdated   datetime2(3)   NULL,
        AfterStatsLastUpdated    datetime2(3)   NULL,
        LogGeneratedMB           decimal(18, 2) NULL,
        LogMeasureMethod         varchar(50)    NULL,  -- how the log figure was measured
        TotalDurationSec         int            NULL,
        MeasuredAt               datetime2(3)   NOT NULL CONSTRAINT DF_ItemOutcome_MeasuredAt DEFAULT (SYSDATETIME()),
        Notes                    nvarchar(1000) NULL
    );
    PRINT 'Created vmc.ItemOutcome.';
END
GO

/*==============================================================================
  SPACE AND AUDIT
==============================================================================*/

/*------------------------------------------------------------------ vmc.SpaceSample */
IF OBJECT_ID(N'vmc.SpaceSample', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.SpaceSample
    (
        SampleId         bigint IDENTITY(1, 1) NOT NULL CONSTRAINT PK_SpaceSample PRIMARY KEY,
        SampledAt        datetime2(3)   NOT NULL CONSTRAINT DF_SpaceSample_SampledAt DEFAULT (SYSDATETIME()),
        SampleKind       varchar(10)    NOT NULL CONSTRAINT CK_SpaceSample_Kind CHECK (SampleKind IN ('Volume', 'File')),
        QueueItemId      int            NULL,      -- set when the sample was taken around a queue item
        VolumeMountPoint nvarchar(256)  NULL,
        DatabaseName     sysname        NULL,
        LogicalFileName  sysname        NULL,
        FilegroupName    sysname        NULL,
        FileType         nvarchar(60)   NULL,
        PhysicalName     nvarchar(260)  NULL,
        TotalMB          decimal(18, 2) NOT NULL,
        UsedMB           decimal(18, 2) NULL,
        FreeMB           decimal(18, 2) NOT NULL
    );
    CREATE INDEX IX_SpaceSample_SampledAt ON vmc.SpaceSample (SampledAt, SampleKind);
    PRINT 'Created vmc.SpaceSample.';
END
GO

/*------------------------------------------------------------------ vmc.AuditLog */
IF OBJECT_ID(N'vmc.AuditLog', N'U') IS NULL
BEGIN
    CREATE TABLE vmc.AuditLog
    (
        AuditId      bigint IDENTITY(1, 1) NOT NULL CONSTRAINT PK_AuditLog PRIMARY KEY,
        EventAt      datetime2(3)   NOT NULL CONSTRAINT DF_AuditLog_EventAt DEFAULT (SYSDATETIME()),
        EventBy      sysname        NOT NULL CONSTRAINT DF_AuditLog_EventBy DEFAULT (SUSER_SNAME()),
        Action       varchar(50)    NOT NULL,
        QueueItemId  int            NULL,
        ObjectName   nvarchar(400)  NULL,
        Ticket       nvarchar(50)   NULL,
        Detail       nvarchar(max)  NULL
    );
    CREATE INDEX IX_AuditLog_EventAt ON vmc.AuditLog (EventAt);
    PRINT 'Created vmc.AuditLog.';
END
GO

/*==============================================================================
  HELPERS
==============================================================================*/

/*------------------------------------------------------------------ vmc.fn_Config */
CREATE OR ALTER FUNCTION vmc.fn_Config (@ConfigKey varchar(100))
RETURNS nvarchar(4000)
AS
BEGIN
    RETURN (SELECT ConfigValue FROM vmc.Config WHERE ConfigKey = @ConfigKey);
END;
GO

/*------------------------------------------------------------------ vmc.usp_SetConfig */
CREATE OR ALTER PROCEDURE vmc.usp_SetConfig
    @ConfigKey   varchar(100),
    @ConfigValue nvarchar(4000),
    @Ticket      nvarchar(50) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @DataType varchar(10), @OldValue nvarchar(4000);

    SELECT @DataType = DataType, @OldValue = ConfigValue
    FROM vmc.Config
    WHERE ConfigKey = @ConfigKey;

    IF @DataType IS NULL
    BEGIN
        RAISERROR('Config key %s does not exist. Keys are added only by the install script.', 16, 1, @ConfigKey);
        RETURN;
    END;

    IF (@DataType = 'int'     AND TRY_CONVERT(int, @ConfigValue) IS NULL)
    OR (@DataType = 'decimal' AND TRY_CONVERT(decimal(18, 4), @ConfigValue) IS NULL)
    OR (@DataType = 'bit'     AND @ConfigValue NOT IN (N'0', N'1'))
    BEGIN
        RAISERROR('Value for %s must be of type %s.', 16, 1, @ConfigKey, @DataType);
        RETURN;
    END;

    BEGIN TRANSACTION;

        UPDATE vmc.Config
        SET ConfigValue = @ConfigValue,
            ModifiedBy  = SUSER_SNAME(),
            ModifiedAt  = SYSDATETIME()
        WHERE ConfigKey = @ConfigKey;

        INSERT vmc.AuditLog (Action, ObjectName, Ticket, Detail)
        VALUES ('ConfigChange', @ConfigKey, @Ticket,
                CONCAT(N'Old: ', ISNULL(@OldValue, N'(null)'), N' | New: ', ISNULL(@ConfigValue, N'(null)')));

    COMMIT;
END;
GO

/*------------------------------------------------------------------ install audit row */
INSERT vmc.AuditLog (Action, ObjectName, Detail)
VALUES ('Install', N'VLDBMaint', CONCAT(N'Step 4 install script run. Engine version ', vmc.fn_Config('Engine.Version'), N'.'));
GO

PRINT 'Step 4 install script finished.';
GO
