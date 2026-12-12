# Lab tests: watching the queue work

How to see a reorganize run at once and a rebuild wait for its maintenance window, then run, on the lab
instance `CHIEF_LUI\SQL01`. All commands run from the downloads folder in PowerShell:

```powershell
cd "$env:USERPROFILE\OneDrive\Documents\file downloads"
```

## Test 1: a reorganize starts at once (Step 12d)

Builds `RetailLab.dbo.ReorgDemo`: clustered index `PK_ReorgDemo`, about 3 GB, fragmented to about 20%
(the Reorganize band).

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VMC_RunSql.ps1 -SqlFile .\VMC_Step12d_Slow_Reorganize_Lab.sql -SqlInstance 'CHIEF_LUI\SQL01' -TimeoutSeconds 0
```

Expect 4 PASS. Then on the page: Home → RetailLab → **Reorganize** → tick `PK_ReorgDemo` → **Add to queue**.
It starts within seconds: **In progress**, a progress bar from `sys.dm_exec_requests`, Duration counting.

Measured on 11 Dec 2026: started 1 s after queuing; 31.7% after 2 min 8 s (about 6 1/2 minutes in all for 3.37 GB).

To test again, run the same command: it only re-fragments the index (seconds). `-Vars 'TargetGB=N;Recreate=1'`
reloads it at another size (time roughly follows size).

## Test 2: a rebuild waits for the window, then starts (Step 12e + test window)

**1. Build the rebuild index.** `RetailLab.dbo.RebuildDemo`: `PK_RebuildDemo`, about 6 GB, fragmented to about 40%
(the Rebuild band). Expect 4 PASS.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VMC_RunSql.ps1 -SqlFile .\VMC_Step12e_Slow_Rebuild_Lab.sql -SqlInstance 'CHIEF_LUI\SQL01' -TimeoutSeconds 0
```

**2. Close RetailLab's window, opening in 10 minutes.** It prints the server time and when the window opens.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VMC_RunSql.ps1 -SqlFile .\VMC_Lab_TestWindow.sql -SqlInstance 'CHIEF_LUI\SQL01' -Vars 'Mode=Test;StartInMinutes=10;LengthMinutes=60'
```

**3. Queue the rebuild.** Refresh the page → RetailLab → **Rebuild**. The "When it runs" box says the window is
closed and when it opens. Tick `PK_RebuildDemo` → **Add to queue**.

- Until the window opens: **Queued**, *waits for the maintenance window: opens HH:MM*. Nothing runs.
- When it opens: the next check of the SQL Agent job *VMC - Run queue* (every `Queue.RunEveryMinutes`, 5 in the lab)
  starts it: **In progress**, progress bar, Duration counting.

**4. Put the window back.**

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VMC_RunSql.ps1 -SqlFile .\VMC_Lab_TestWindow.sql -SqlInstance 'CHIEF_LUI\SQL01' -Vars 'Mode=Restore'
```

## Rules these tests keep

- Lab tables only (`ReorgDemo`, `RebuildDemo`); nothing is deleted outside them, no backup is deleted, no file is shrunk.
- The window change edits only `vmc.MaintenanceWindow` and `vmc.TargetDatabase`, the same tables the page's watch dialog writes.
- Reorganize and statistics updates do not wait for a window (`Queue.ReorganizeNeedsWindow = 0`,
  `Queue.StatisticsNeedWindow = 0`); rebuilds always do.
