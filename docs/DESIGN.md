# Design

## Flow

```
 Console (VMC_Page.ps1)                 VLDBMaint.vmc                          SQL Agent
 ─────────────────────                 ─────────────                          ─────────
 Refresh capture ───────────────▶  usp_Capture → IndexSnapshot, StatsSnapshot
 tick + Add to queue ───────────▶  usp_RequestIndex / usp_RequestStatistics
                                     → QueueItem (who, when, ticket, action)
                                                                    ◀───────  VMC - Run queue (every 5 min)
                                   usp_RunQueue: applock (one runner), window check
                                   usp_BuildPlan: method + reason + predictions
                                   usp_RunItem: phases, log backups, definition check
                                     → QueuePhase, ItemOutcome, AuditLog
                                                                    ◀───────  VMC - Progress sampler (30 s)
                                   usp_SampleProgress → ProgressSample, headroom guard
 Open report ───────────────────▶  usp_Report → HTML
 Landing pies ──────────────────▶  usp_HealthSummary (per instance, its own VLDBMaint)
```

## Choosing the method

For each index the planner reads the latest capture (pages, page density, fragmentation, partitions) and measured space:
free space in the filegroup's files, growth room up to MAXSIZE and the drive (less `Plan.DriveHeadroomPct`), tempdb, and the log.

| Situation | Method |
|---|---|
| Density fine, fragmentation between the reorganize and rebuild thresholds | **Reorganize** |
| New copy and sort fit in the filegroup | **In place**, online, resumable |
| New copy fits, sort does not, tempdb has room | **In place**, `SORT_IN_TEMPDB`, not resumable |
| Copy does not fit | **Move to spare filegroup**: `CREATE INDEX … WITH (DROP_EXISTING = ON, ONLINE = ON, RESUMABLE = ON)` on `Rebuild.SpareFolder`; optional return pass |
| Partitioned on a scheme | **Partition by partition**, resumable, sized by the largest partition |
| Predicted log does not fit the log's room | a method that fits the log (e.g. reorganize), or skipped — with the reason |

The reason is stored with the item (`MethodReason`) and shown on the page and in the report.
A person may ask for **Rebuild** or **Reorganize** instead of Auto; a requested rebuild that does not fit is **skipped with
the reason**, never turned into a reorganize.

## Safety

- Session ownership: every statement runs with `CONTEXT_INFO` = `VMC:<item>`; pause and stop check `session_id` and that value.
- Single runner: `sp_getapplock`.
- Index definition: keys, includes, filter, fill factor, padding, lock options, ignore-dup-key, compression per partition,
  `STATISTICS_NORECOMPUTE`, `OPTIMIZE_FOR_SEQUENTIAL_KEY` are fingerprinted before and after; a difference fails the item
  (`DefinitionCheckFailed`). Only the filegroup may change.
- Window: `MAX_DURATION` is capped at the minutes left in the window; a resumable operation pauses at the end and resumes in the next window.
- Log: backups at `Log.BackupWhenUsedPct`, to `Log.BackupFolder`, kept in the chain; 9002 → backup, then retry or resume.
- Headroom: the sampler pauses a running resumable move or rebuild if its target filegroup has no room left.
- Never: `DROP INDEX`, `SHRINK`, deleting backups, touching any session but its own.

## Health (landing page)

Per index, from the latest capture: **red** = the measurement says it needs a rebuild (or reorganize) **and** VMC has not done
that work since the measurement. A rebuild earlier in the range does not count — the index changed after it.
Statistics use the planner's thresholds and SQL Server's own last-updated date. Healthy indexes stay green regardless of age.
