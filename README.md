# Index Command Center for SQL Server

**Index maintenance that measures first, lets you choose, asks for the change ticket, and proves the result.**

A queue-based index and statistics maintenance engine for very large SQL Server databases, with a local web console.
You pick what to maintain; a SQL Agent job plans each item against measured space and log, runs it online inside the
database's maintenance window, and records every phase with before-and-after measurements.

Built from scratch by **Louis Achungo** · [SQL-IT-Tech Solutions LLC](https://sql-it-techsolutions.com/).
It is the successor to my [VLDB Index Maintenance Orchestrator](https://github.com/lachungo/sql-server-vldb-index-maintenance-framework).

| | |
|---|---|
| **Live demo** | [sql-it-techsolutions.com/index-command-center/demo](https://sql-it-techsolutions.com/index-command-center/demo/): the real console, replaying a recording from my lab. Nothing connects to a server. |
| **Product page** | [sql-it-techsolutions.com/index-command-center](https://sql-it-techsolutions.com/index-command-center/) |
| **Video** | 3-minute walkthrough: see [media/](media/) |
| **Status** | v1, tested end to end on SQL Server 2025 (17.0) Developer Edition. Every number below was measured; see [docs/RESULTS.md](docs/RESULTS.md). |

> **Source available, not open source.** This repository shows the console, the schema, the reporting and the lab
> scripts so you can read genuine code. The capture-and-planner and the runner are kept in a private repository.
> All rights reserved: see [LICENSE](LICENSE). Code walkthroughs and commercial licensing: [contact](#contact).

---

## Why

Index maintenance on a VLDB fails for reasons a fixed script cannot see:

- the largest index does not fit back into its own filegroup, so `ALTER INDEX ... REBUILD` runs out of space;
- the rebuild fills the transaction log long before it fills the data drive;
- a reorganize runs for 13 minutes and changes nothing measurable;
- "rebuild everything over 30% every night" burns the window on indexes that did not need it.

This engine measures first, plans each index on its own numbers, and writes down why.

## What it does

| | |
|---|---|
| **Instances page** | Instances grouped by environment (Prod, QA, Dev, Lab). Three health pies per instance: Rebuild, Reorganize, Update statistics: healthy, done in your time range, or **needed and not done since it was measured** (red). Each database has its own maintenance window. An instance with nothing to maintain says exactly what it found and why. |
| **Choose an activity** | Rebuild, Reorganize, Update statistics or OK, each with counts, size now, predicted size after, and an expected time from runs measured on that database. Recently done work can be shown, with the values measured after it ran, and ticked again. |
| **Change ticket** | Add to queue asks for the ticket with a fixed prefix (`CHG-`, from `vmc.Config`). Required on production and enforced on the server. The ticket follows the item into the queue, the lists and the report. |
| **Queue, not execution** | The console writes queue items (who, when, ticket) and starts the *VMC - Run queue* Agent job; it does no maintenance itself. Rebuilds run only inside the maintenance window; reorganize and statistics updates start at once. Finished work leaves the to-do lists and the cards count down. |
| **Planner** | Per item: in place, **move to a spare filegroup** (`CREATE INDEX … WITH (DROP_EXISTING = ON, ONLINE = ON, RESUMABLE = ON)`), partition by partition, reorganize, or update statistics, chosen from measured free space, growth room and predicted log, with the full reason stored. |
| **Runner** | Online, resumable where the engine allows, `WAIT_AT_LOW_PRIORITY`, MAX_DURATION capped by the window. Takes log backups when the active log passes a threshold. Pauses its own resumable work if the target filegroup runs out of room. Verifies the index definition is identical after every item. |
| **Live progress** | Percent complete from `sys.index_resumable_operations` (or `sys.dm_exec_query_profiles`, labelled as an estimate), time left from the phase's own pace, live refresh with a countdown. |
| **Report** | Choose a period (last 24 hours, 7, 30, 90 days, everything, or a custom From/To); the console checks the period has data before opening it. The report names the instance, database and period, and shows plan and reasons, tickets, before/after size, page density and fragmentation, predicted vs measured log, phases, events and safety facts. |

## Rules the code keeps

- **Never `DROP INDEX`**: a move is `CREATE INDEX … DROP_EXISTING = ON`.
- **Never delete a backup or shrink a file.** Freed space stays in the file for the next move.
- **Pause or stop only its own session**, verified by `session_id` and `CONTEXT_INFO`.
- **Nothing hard-coded**: thresholds, windows, prefixes and limits live in `vmc.Config` and `vmc.MaintenanceWindow`.
- **Only measured numbers.** Predictions and estimates are labelled as such.

## Measured in the lab (highlights)

| | Before | After |
|---|---|---|
| Largest index, moved online to a spare filegroup on another drive | 11.85 GB, 60.9% page density | **7.55 GB, 98.7%**, in 3 min 22 s |
| 7.7 GB clustered index, rebuilt online and resumable in place | 40.8% fragmentation, 79.0% page density | **0.1%, 98.1%**, 7.69 → 6.35 GB in 1 min 10 s |
| Index space across 7 indexes | 33.12 GB | **27.54 GB** (−5.58 GB) |
| `DROP INDEX` / `SHRINK` statements run | | **0 / 0** |

Two findings worth knowing ([details](docs/RESULTS.md)):

1. **A resumable rebuild does not give you a full-scan statistic.** Non-resumable rebuild: 100% of rows sampled. Resumable: about 0.7%.
2. **The log is the real constraint.** Moving the 11.85 GB index generated **11.77 GB of log** (1.56 GB per GB rebuilt), against 7.93 GB predicted.

## What is in this repository

```
scripts/
  VMC_Page.ps1                     the console: a local PowerShell 5.1 web server (localhost only) and both pages
  VMC_Step4_Install_VLDBMaint.sql  the VLDBMaint database: schema vmc, tables, vmc.Config with every setting
  VMC_Step9_Report.sql             the HTML report and its period check (vmc.usp_Report, vmc.usp_ReportScope)
  VMC_Step11_Health.sql            the health summary behind the instance pies
  VMC_RunSql.ps1                   runs a .sql file with :setvar, GO, messages and PASS/FAIL checks
  VMC_Step1..3, 5, 6, 10, 12*      the lab: check, disks, instance, a 25 GB VLDB, refragmenting, slow reorganize/rebuild
docs/      DESIGN.md · RESULTS.md · LAB_TESTS.md · ROADMAP.md
media/     the walkthrough video
```

Kept private: the capture and planner (`usp_Capture`, `usp_BuildPlan`, request procedures), the runner
(`usp_RunQueue`, `usp_RunItem`, progress sampling, pause/resume, log backups) and the installers. Without them this
repository does not maintain anything: it is here to be read. A full walkthrough of the private code is available on request.

## Roadmap

Next: **AI agents** that read the capture and the measured history and propose the plan for a person to approve.
Then the availability-group brake, a log factor learned from measured runs, and Query Store before/after.
See [docs/ROADMAP.md](docs/ROADMAP.md).

## Contact

Louis Achungo · Senior SQL Server DBA & Architect · Atlanta, GA

- Email: [achungolm@gmail.com](mailto:achungolm@gmail.com)
- LinkedIn: [linkedin.com/in/louis-achungo](https://www.linkedin.com/in/louis-achungo)
- Website: [sql-it-techsolutions.com](https://sql-it-techsolutions.com/)

## License

Copyright © 2026 Louis Achungo, SQL-IT-Tech Solutions LLC. **All rights reserved.** You may read the code here;
you may not use, copy, modify or distribute it without written permission. See [LICENSE](LICENSE).
