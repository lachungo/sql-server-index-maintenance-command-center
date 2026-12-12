# Measured results (lab, 8 December 2026)

Every number here was read from the engine's own tables (`VLDBMaint`, schema `vmc`): captures, phases, progress samples,
space samples and the audit log. Predictions are labelled.

## Lab

| | |
|---|---|
| Instance | SQL Server 2025 Developer Edition (17.0), Windows 11, PowerShell 5.1 |
| Disks | three fixed VHDX files: data 40 GB (M:), log 20 GB (L:), spare 25 GB (S:), NTFS 64 KB clusters |
| Database | `VLDBLab`, FULL recovery, data filegroup capped at 28 GB, 25.59 GB used, **2.41 GB free** |
| Largest index | `IX_OrderLine_TrackingCode` (GUID key, wide INCLUDE): **11.85 GB, 60.89% page density, 99.15% fragmentation** — cannot be rebuilt in place |
| Tables | `OrderLine` 36.9 M rows (after deleting every 10th row), partitioned `OrderLineHistory` 8 M rows in 25 partitions |

## What the planner decided, and what happened

| # | Index | Method (planner's choice) | Size before → after | Page density | Time |
|---|---|---|---|---|---|
| 1 | IX_OrderLine_TrackingCode | **Move to spare filegroup** FG_Data → FG_Spare_A on S:, resumable | 11.85 → **7.55 GB** | 60.9% → 98.7% | 3 min 22 s |
| 2 | IX_OrderLine_Customer_Date | In place, sort in tempdb (copy fits, sort does not) | 2.04 → 1.29 GB | 60.0% → 99.6% | 3 min 4 s |
| 3 | IX_OrderLine_Product | In place, resumable | 1.03 → 0.97 GB | 82.1% → 99.4% | 1 min 49 s |
| 4 | PK_OrderLine | Reorganize (density fine, fragmentation low) | 9.02 → 9.01 GB | 88.7% → 88.8% | 13 min 29 s — **no measurable gain** |
| 5 | IX_OrderLineHistory_Customer | Partition by partition (23), resumable | 0.36 → 0.27 GB | 69.6% → 99.9% | 1 min 18 s |
| 6 | PK_OrderLineHistory | Partition by partition (23), resumable | 1.26 → 0.89 GB | 68.6% → 99.3% | 1 min 55 s |

Totals: index space **33.12 → 27.54 GB (−5.58 GB)**; free inside FG_Data **2.41 → 15.55 GB**.
Statements run: 80, all recorded with their text. `DROP INDEX`: **0**. `SHRINK`: **0**. Backups deleted: **0**.

## Finding 1 — a resumable rebuild samples the statistic

`STATS_DATE` / `sys.dm_db_stats_properties` right after each item:

| Index | Rebuild | Rows sampled |
|---|---|---|
| IX_OrderLine_Customer_Date | not resumable | **100%** (full scan) |
| IX_OrderLine_TrackingCode | resumable | **0.7%** |
| IX_OrderLine_Product | resumable | **0.7%** |
| PK_OrderLineHistory (per partition) | resumable | 2.1% |

A plain `UPDATE STATISTICS` with the default sample gave 0.6% on `PK_OrderLine`.
**Consequence in the planner:** a statistic is skipped as "covered" only when its index rebuild is not resumable,
or when the configured sample is the engine default anyway. Otherwise the statistics update is planned after the rebuild.
The report shows the sample each index statistic carried after its item.

## Finding 2 — the log, not the data drive, is the constraint

Measured as the change in `sys.dm_db_log_stats` plus log backups taken during the item, only where no other work overlapped:

| Index | Rebuilt size | Log predicted (1.10 × size) | Log measured | Log per GB rebuilt |
|---|---|---|---|---|
| IX_OrderLine_TrackingCode (move, resumable) | 7.55 GB | 7.93 GB | **11.77 GB** | 1.56 |
| IX_OrderLine_Customer_Date (in place, tempdb sort) | 1.29 GB | 1.35 GB | **4.78 GB** | 3.69 |

The first full run filled the 20 GB log drive (error 9002). The runner now backs up the log when the active log
passes `Log.BackupWhenUsedPct` (50%), retries or resumes after 9002, and waits — instead of failing — when SQL Server
refuses other index work on a table that has a paused resumable operation (error 10637). Four log backups were taken; all are kept.

## Finding 3 — small key changes fragment a just-rebuilt index fast

Ordinary `UPDATE`s after the run (Step 10):

| Index | Change | Size | Fragmentation | Page density |
|---|---|---|---|---|
| IX_OrderLine_Product | key changed on 5% of rows | 0.88 → **1.62 GB (+84%)** | 1.3% → **91.9%** | 99.4% → **53.8%** |
| IX_OrderLine_Customer_Date | key changed on 0.4% of rows | 1.29 → **1.85 GB (+43%)** | 0% → **63.8%** | 99.6% → **67.5%** |

This is why the landing page marks an index red when the **latest measurement** says it needs work and nothing has been done
**since that measurement** — a rebuild earlier in the month does not count.

## Progress sampling

The 11.85 GB move, sampled every 30 s from `sys.index_resumable_operations`:
8.4% → 27.7% → 46.4% → 66.8% → 76.1% → 89.7% → 100% (14:12:01 to 14:15:00).

## In-place rebuild and reorganize on RetailLab (CHIEF_LUI\SQL01, 9 to 11 Dec 2026)

From the RetailLab maintenance report: size, page density and fragmentation from a capture taken just before and just after each item.

| Item | Method | Size | Page density | Fragmentation | Time |
|---|---|---|---|---|---|
| RebuildDemo.PK_RebuildDemo (ticket CHG-11) | in place, online, resumable | 7.69 → **6.35 GB** | 79.0% → **98.1%** | 40.8% → **0.1%** | 1 min 10 s |
| RebuildDemo.PK_RebuildDemo (ticket CHG-11) | in place, online, resumable | 7.59 → **6.24 GB** | 78.4% → **98.1%** | 40.8% → **0.0%** | 2 min 6 s |
| ReorgDemo.PK_ReorgDemo | reorganize | 3.37 → **3.12 GB** | 88.5% → **95.5%** | 20.9% → **0.2%** | 3 min 9 s |
| Sale.IX_Sale_Basket | in place, resumable | 0.09 → **0.06 GB** | 62.0% → **99.9%** | 71.6% → **0.0%** | 7 s |

Both PK_RebuildDemo rebuilds were resumable and left the index statistic at a 0.9% sample, the same pattern as above.

## Not yet tested

Return pass (ping-pong back to the original filegroup), the mid-phase headroom pause, restart and failover recovery,
availability groups. See [ROADMAP.md](ROADMAP.md).
