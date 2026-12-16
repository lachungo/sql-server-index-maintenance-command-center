
![SQL Server](https://img.shields.io/badge/SQL%20Server-2025%20tested-blue)
![VLDB](https://img.shields.io/badge/VLDB-Index%20%26%20Statistics-green)
![Console](https://img.shields.io/badge/Console-PowerShell%205.1-5391FE)
![Change Control](https://img.shields.io/badge/Change%20Control-CHG%20Ticket-orange)
![Status](https://img.shields.io/badge/Status-v1-success)
![License](https://img.shields.io/badge/License-Source%20Available-lightgrey)

# VLDB Index Command Center for SQL Server

## Index Maintenance That Measures First, Lets You Choose, and Proves the Result

> Traditional index maintenance runs on a timer and decides for you. VLDB Index Command Center measures every index, shows you
> what needs work, asks for the change ticket, runs only what you queued inside the maintenance window, and proves the
> result with numbers measured before and after.

**▶ [Open the live demo](https://sql-it-techsolutions.com/index-command-center/demo/) · [Watch the walkthrough](https://sql-it-techsolutions.com/index-command-center/video/) · [Read the LinkedIn article](https://www.linkedin.com/pulse/your-nightly-index-job-decides-you-one-asks-first-louis-achungo-kceqe/) · [Product page](https://sql-it-techsolutions.com/index-command-center/)**

One of three SQL Server command centers by SQL-IT-Tech Solutions: **VLDB Index Command Center** (this one) · [RCA Toolkit Command Center](https://github.com/lachungo/sql-server-rca-command-center) · [Always On Monitor Command Center](https://github.com/lachungo/sql-server-always-on-command-center) · [Compare all three](https://sql-it-techsolutions.com/command-centers/)

<sub>Earlier name: Index Command Center. The console in some screenshots and in the walkthrough recording still shows it.</sub>

## Architecture Overview

![VLDB Index Command Center for SQL Server: architecture](media/architecture.png)

> [!NOTE]
> **Source available, not open source.** This repository publishes the console, the schema, the report, the health
> summary, the lab scripts and the documentation so the engineering can be reviewed. The capture-and-planner and the
> runner are kept in a private repository. All rights reserved: see [LICENSE](LICENSE). Code walkthroughs and
> commercial licensing are available on request.

> [!WARNING]
> **Executable SQL Server automation:** the engine performs index and statistics maintenance and changes operational
> state. Review it, validate compatibility, and test in a non-production environment before any deployment.

### Why This Exists

The first version of this work, the [VLDB Index Maintenance Orchestrator](https://github.com/lachungo/sql-server-vldb-index-maintenance-framework),
brought queue-based, window-aware, resumable maintenance to multi-terabyte databases. Running it in production showed
what was still missing:

- The largest index does not fit back into its own filegroup, so `ALTER INDEX ... REBUILD` runs out of space
- The rebuild fills the transaction log long before it fills the data drive
- A reorganize runs for 13 minutes and changes nothing measurable
- "Rebuild everything over 30% every night" burns the window on indexes that did not need it
- Nobody can see, in the moment, what is running, how far it is, or who asked for it
- Change control wants a ticket on every production change, and an auditor wants proof afterwards

VLDB Index Command Center is a complete rebuild, written from scratch, around one idea: **measure first, let a person decide,
record everything, and prove the result.**

---
## Proven Outcomes

Measured in the lab on SQL Server 2025 (17.0) Developer Edition. Every number below comes from the engine's own records.

| | Before | After |
|---|---|---|
| Largest index, moved online to a spare filegroup on another drive | 11.85 GB, 60.9% page density | **7.55 GB, 98.7%**, in 3 min 22 s |
| 7.7 GB clustered index, rebuilt online and resumable in place | 40.8% fragmentation, 79.0% page density | **0.1%, 98.1%**, 7.69 → 6.35 GB in 1 min 10 s |
| Index space across 7 indexes | 33.12 GB | **27.54 GB** (−5.58 GB) |
| Free space inside the data filegroup | 2.41 GB | **15.55 GB** |
| `DROP INDEX` / `SHRINK` statements run | | **0 / 0** |

Two findings worth knowing ([details](docs/RESULTS.md)):

1. **A resumable rebuild does not give you a full-scan statistic.** Non-resumable rebuild: 100% of rows sampled. Resumable: about 0.7%.
2. **The log is the real constraint.** Moving the 11.85 GB index generated **11.77 GB of log** (1.56 GB per GB rebuilt), against 7.93 GB predicted.

## Business Impact

- Maintenance windows are spent only on indexes measured as needing work
- Every production change carries a change ticket, from queue to report
- Large indexes are rebuilt online even when their own filegroup has no room
- Transaction log growth is predicted, watched and backed up during the run
- Audit-ready before-and-after reports replace "the job ran successfully"
- No dependency on third-party maintenance tools

## What Makes This Different

### Measure, Then Choose

Each database is captured (fragmentation, page density, pages, partitions, statistics) and shown as three health pies per
instance: healthy, done in your time range, or **needed and not done since it was measured**. You choose Rebuild,
Reorganize, Update statistics or OK, and tick exactly what to run.

**Benefits**

- No work on indexes that do not need it
- Recently done work can be confirmed with the values measured after it ran
- A clear "nothing to maintain" answer when an instance has nothing to do, with the reason

### Change Ticket Built In

Add to queue asks for the ticket with a fixed prefix (`CHG-`, from `vmc.Config`). It is required on production and
enforced on the server, and it travels with the item into the queue, the lists and the report.

**Benefits**

- Uniform tickets across the team
- Every change traceable to an approval
- Audit evidence without extra paperwork

### Planner With Reasons

Each queued item is planned from measured free space, growth room and predicted log: in place, **move to a spare
filegroup** (`CREATE INDEX … WITH (DROP_EXISTING = ON, ONLINE = ON, RESUMABLE = ON)`), partition by partition,
reorganize, or update statistics. The reason is stored with the item and printed in the report.

**Benefits**

- Rebuilds that fit, even for indexes larger than their own free space
- Predictions labelled as predictions
- A written reason for every decision

### Maintenance Windows and Live Progress

Each database has its own maintenance window. Rebuilds run only inside it; reorganize and statistics updates start at
once. Progress comes from `sys.index_resumable_operations` (or `sys.dm_exec_query_profiles`, labelled as an estimate),
with time left from the phase's own pace and a live refresh.

**Benefits**

- Predictable impact on production
- Resumable work that pauses and continues across windows
- Everyone sees what is running, how far it is, and who asked for it

### Reports for a Chosen Period

Open report asks how far back to go (24 hours, 7, 30, 90 days, everything, or a custom range) and checks the period has
data before it opens. The report names the instance, database and period, and shows plan and reasons, tickets, measured
before and after, predicted against measured log, phases, events and safety facts.

**Benefits**

- Stakeholder-ready evidence of what changed
- No empty reports
- Measured results, not "job succeeded"

---

## Why Not Use Ola Hallengren IndexOptimize?

Ola Hallengren's maintenance solution is one of the most respected SQL Server maintenance frameworks available and remains
an excellent choice for many environments.

VLDB Index Command Center was built as an independent product because VLDB environments under change control also need:

- A person choosing what runs, from measured numbers
- A change ticket on every production change
- Rebuilds that move a large index to a spare filegroup when it does not fit in place
- Log prediction and log backups during the run
- Live, per-item progress and a before-and-after report

The objective is not to replace Ola Hallengren's work, but to address what large, change-controlled environments ask of index maintenance.

---

## Key Features

- Instances grouped by environment (Prod, QA, Dev, Lab) with three health pies each
- Capture of fragmentation, page density, partitions and statistics
- Choose Rebuild / Reorganize / Update statistics / OK and tick what runs
- Change ticket with a fixed prefix, enforced on production
- Maintenance window per database
- Queue-driven execution through SQL Server Agent
- Online, resumable rebuilds with `WAIT_AT_LOW_PRIORITY` and MAX_DURATION
- Move to a spare filegroup, partition by partition, in place, reorganize
- Log backups when the active log passes a threshold
- Headroom pause of its own resumable work
- Index definition verified after every item
- Live progress with time left
- HTML report for a chosen period
- Everything configurable in `vmc.Config`

## Rules the Code Keeps

- **Never `DROP INDEX`**: a move is `CREATE INDEX … DROP_EXISTING = ON`
- **Never delete a backup or shrink a file**: freed space stays in the file for the next move
- **Pause or stop only its own session**, verified by `session_id` and `CONTEXT_INFO`
- **Nothing hard-coded**: thresholds, windows, prefixes and limits live in `vmc.Config` and `vmc.MaintenanceWindow`
- **Only measured numbers**: predictions and estimates are labelled

---

## Repository Structure

```text
scripts/   console (VMC_Page.ps1), schema (Step 4), report (Step 9), health summary (Step 11),
           SQL runner (VMC_RunSql.ps1), and the lab (Steps 1–3, 5, 6, 10, 12)
docs/      DESIGN.md · RESULTS.md · LAB_TESTS.md · ROADMAP.md
media/     architecture diagram and the walkthrough video
```

Kept private: the capture and planner (Step 7), the runner and its Agent jobs (Step 8), the installers and the update
scripts. Without them this repository does not maintain anything; it is published to be read.

---

## Documentation

| Document | Description |
|-----------|-------------|
| [DESIGN.md](docs/DESIGN.md) | The flow from console to Agent jobs, how the method is chosen, safety rules, the health pies |
| [RESULTS.md](docs/RESULTS.md) | Every measured number from the lab, with method |
| [LAB_TESTS.md](docs/LAB_TESTS.md) | Watched tests: a reorganize starts at once; a rebuild waits for its window, then starts |
| [ROADMAP.md](docs/ROADMAP.md) | What is done, what is next |

---

## Roadmap

- **Next: AI agents** that read the capture, the measured run history and the maintenance window, and propose the plan
  for a person to approve. Nothing runs without the change ticket and a click.
- Availability-group brake: watch redo and send queues, pause resumable work above a limit
- A log factor learned from measured runs
- Query Store before/after for the queries that use a maintained index
- Notifications for paused, failed and finished items

---
## Responsible Use and Support

This repository is provided for technical review and portfolio demonstration. It is not licensed for use or deployment.
Validate SQL Server compatibility, permissions, Availability Group topology, maintenance windows, disk and transaction-log
capacity, backup coordination, workload impact and recovery procedures before any deployment of the full product.

For a code walkthrough, an evaluation or commercial licensing, contact
[Louis Achungo on LinkedIn](https://www.linkedin.com/in/louis-achungo/) or [achungolm@gmail.com](mailto:achungolm@gmail.com).

---

## License

Copyright © 2026 Louis Achungo, SQL-IT-Tech Solutions LLC. **All rights reserved.** Source available for reading and
evaluation only; no right to use, copy, modify or distribute is granted without written permission. See [LICENSE](LICENSE).

## 🔗 Connect

- 🌐 Portfolio: https://sql-it-techsolutions.com/
- ▶ Live demo: https://sql-it-techsolutions.com/index-command-center/demo/
- 💼 LinkedIn: https://linkedin.com/in/louis-achungo

---

⭐ If this is useful, consider starring the repo.

---

**Louis Achungo**

SQL Server DBA | SQL Server Architect | Performance Engineering | HA/DR | Azure SQL & AWS

*Building reliable, observable, and scalable database platforms through architecture, automation, and operational excellence.*

---
