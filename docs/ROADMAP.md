# Roadmap

## v1 (this release): done and measured
Capture · plan with reasons · queue from the console · move to a spare filegroup online and resumable · partition by partition ·
in place with tempdb sort · reorganize · statistics with the measured sampling rule · log backups during runs · 9002 and 10637 handling ·
definition check · progress and time left · live refresh with countdown · instances page with environments, watch/unwatch and three
health pies · maintenance window per database · reorganize and statistics at once, rebuilds inside the window · change ticket with a
fixed prefix, enforced on production and carried into the queue, lists and report · confirm recently done work with the values
measured after it ran · custom look-back range · HTML report for a chosen period, checked for data before it opens, with instance,
database and period in the header · clear empty-instance view · SQL Server Agent warning.

## Implemented, not yet tested end to end
- Return pass (ping-pong back to the original filegroup, `Rebuild.ReturnToOriginal`).
- Headroom pause of a running resumable operation when the target filegroup runs out of room.
- Recovery after an instance restart or failover mid-item.

## Next: AI agents
- An agent that reads the capture, the measured run history and the maintenance window, and **proposes** the plan, with reasons,
  for a person to approve. Nothing runs without the change ticket and a click, as in v1.
- An agent that explains a finished run in plain language from the report's measured numbers.

## Later
- **Availability-group brake**: watch secondary redo queue and log send queue; pause resumable work above a limit, resume below.
- **Learned log factor**: replace `Plan.LogFactor` with the measured log-per-GB of each method on each database.
- **Query Store before/after** for the queries that use a maintained index.
- **Dynamic MAXDOP** by time of day and measured load.
- **Notifications** (Database Mail / Teams) for paused, failed and finished items.
- Read-only role for viewers.
- Optional "skip if no measurable gain last time" rule for indexes like `PK_OrderLine` (13.5 min reorganize, 0.01 GB).
