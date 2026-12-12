/*==============================================================================
  Index Maintenance Command Center (VMC) - Fast v1
  Lab helper: move a watched database to a test maintenance window, so you can see a queued rebuild WAIT
  and then START when the window opens. Then put it back.

  LAB ONLY. Nothing hard-coded in VMC: this only edits vmc.MaintenanceWindow and vmc.TargetDatabase, the same
  tables the page's watch dialog writes.

    Mode = Test     creates or updates window "Lab-TestWindow": every day, opening StartInMinutes from now
                    (on the minute) and staying open LengthMinutes; assigns Database to it.
    Mode = Restore  assigns Database back to RestoreWindow (default Lab-Anytime). Lab-TestWindow is kept.

  While the window is closed the page shows the queued rebuild as "waits for the maintenance window: opens ...".
  When it opens, the next check of the SQL Agent job "VMC - Run queue" (every Queue.RunEveryMinutes) starts it.
  Reorganize and statistics updates are not affected: they do not wait for a window.
==============================================================================*/
:setvar Mode           "Test"
:setvar Database       "RetailLab"
:setvar StartInMinutes "5"
:setvar LengthMinutes  "60"
:setvar RestoreWindow  "Lab-Anytime"
SET NOCOUNT ON;
GO
USE VLDBMaint;
GO
DECLARE @db sysname = N'$(Database)', @mode varchar(10) = '$(Mode)', @msg nvarchar(600),
        @old varchar(50) = (SELECT WindowName FROM vmc.TargetDatabase WHERE DatabaseName = N'$(Database)');
IF @old IS NULL THROW 50460, N'That database is not watched by VMC (not in vmc.TargetDatabase).', 1;
IF @mode NOT IN ('Test', 'Restore') THROW 50461, N'Mode must be Test or Restore.', 1;

IF @mode = 'Test'
BEGIN
    DECLARE @now datetime2(0) = SYSDATETIME();
    DECLARE @start datetime2(0) = DATEADD(MINUTE, DATEDIFF(MINUTE, '20000101', @now) + $(StartInMinutes), '20000101');
    DECLARE @end   datetime2(0) = DATEADD(MINUTE, $(LengthMinutes), @start);
    IF $(LengthMinutes) < 5 OR $(LengthMinutes) > 1380 THROW 50462, N'LengthMinutes must be between 5 and 1380.', 1;

    MERGE vmc.MaintenanceWindow AS t
    USING (SELECT 'Lab-TestWindow' AS WindowName) AS s ON t.WindowName = s.WindowName
    WHEN MATCHED THEN UPDATE SET DaysMask = 127, StartTime = CAST(@start AS time(0)), EndTime = CAST(@end AS time(0)),
         AllowRebuild = 1, AllowReorganize = 1, AllowStatistics = 1, IsEnabled = 1,
         Notes = N'Lab test window (VMC_Lab_TestWindow.sql)', ModifiedBy = SUSER_SNAME(), ModifiedAt = SYSDATETIME()
    WHEN NOT MATCHED THEN INSERT (WindowName, DaysMask, StartTime, EndTime, Notes)
         VALUES ('Lab-TestWindow', 127, CAST(@start AS time(0)), CAST(@end AS time(0)), N'Lab test window (VMC_Lab_TestWindow.sql)');

    UPDATE vmc.TargetDatabase SET WindowName = 'Lab-TestWindow', ModifiedBy = SUSER_SNAME(), ModifiedAt = SYSDATETIME()
    WHERE DatabaseName = @db;

    SET @msg = CONCAT(N'  ', @db, N' moved from window ', @old, N' to Lab-TestWindow. Server time now ',
                      CONVERT(char(8), CAST(@now AS time(0))), N'; window opens ', CONVERT(char(5), CAST(@start AS time(0))),
                      N' and closes ', CONVERT(char(5), CAST(@end AS time(0))), N' (every day).');
    RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
    RAISERROR(N'  Queue the rebuild now: it stays Queued until the window opens, then starts at the next Run queue check.', 0, 1) WITH NOWAIT;
END
ELSE
BEGIN
    IF NOT EXISTS (SELECT 1 FROM vmc.MaintenanceWindow WHERE WindowName = '$(RestoreWindow)')
        THROW 50463, N'RestoreWindow does not exist in vmc.MaintenanceWindow.', 1;
    UPDATE vmc.TargetDatabase SET WindowName = '$(RestoreWindow)', ModifiedBy = SUSER_SNAME(), ModifiedAt = SYSDATETIME()
    WHERE DatabaseName = @db;
    SET @msg = CONCAT(N'  ', @db, N' moved from window ', @old, N' back to $(RestoreWindow).');
    RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
END;

SELECT t.DatabaseName, t.WindowName, w.StartTime, w.EndTime, w.IsEnabled,
       vmc.fn_WindowMinutesLeft(w.WindowName, SYSDATETIME()) AS MinutesLeftNow,
       TRY_CONVERT(int, vmc.fn_Config('Queue.RunEveryMinutes')) AS RunQueueEveryMinutes
FROM vmc.TargetDatabase AS t JOIN vmc.MaintenanceWindow AS w ON w.WindowName = t.WindowName
WHERE t.DatabaseName = @db;

SELECT 1 AS [Check], 'Database is assigned to the expected window' AS Description,
       CASE WHEN (SELECT WindowName FROM vmc.TargetDatabase WHERE DatabaseName = @db)
                 = CASE @mode WHEN 'Test' THEN 'Lab-TestWindow' ELSE '$(RestoreWindow)' END THEN 'PASS' ELSE 'FAIL' END AS Result;
GO
