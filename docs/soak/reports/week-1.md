# Soak week 1: 11-18 December 2026 (report of 21 December 2026)

Week 1 runs from 11 December 22:00 UTC (the start, README amendment 2) to 18
December 22:00 UTC. Numbers from `experiments/soak/report/analyze.py
--until 1797631200` on a copy of the driver's per-request log, the chaos log
and the schedule, read on 21 December; pages and acknowledgements from
Grafana IRM. The chaos calendar stays sealed: what ran is read from the
runner's log, not from the calendar. Budgets are of the 14 days (the
schedule's 364,022 requests), as the SLO window is.

## SLOs

| SLO | Objective | Week 1 | Budget of 14 days spent in week 1 |
|---|---|---|---|
| Availability | 99.5 % | FILL: | FILL: |
| Latency (TTFT <= 13.0 s and TPOT <= 46.11 s) | 95 % | FILL: | FILL: |

FILL: one sentence on the requests (due, sent, never sent, errors, slow,
good) and the invalid hours, from `tables.md`.

## Incidents

| ID | Paged (UTC) | Acknowledged after | Mitigated after | Budget spent | Postmortem |
|---|---|---|---|---|---|
| FILL: one row per page in IRM, or "none in week 1" | | | | | |

MTTA and MTTR this week, inside and outside on-call hours: FILL:

## Injections that ran (from the chaos log)

FILL: the rows of `tables.md` "Injections" for week 1. The verdicts on
H2, H3 and H7 wait for the end of the soak; this table reports, it does not
judge.

## Changes

| ID | Type | What | Outcome |
|---|---|---|---|
| — | — | none by a person: the host stayed on tag v2.10.6 | — |

Not a change to the soak: eks pull request #160 (report scripts) runs off
the host and touches nothing on it.

## Traffic and cost

- FILL: requests sent, good, slow, errors; peak minute; minutes the driver
  fell behind (`SoakDriverLagging` tickets).
- EUR per million good generated tokens: FILL: (168 h x 0.0473 EUR / good
  generated tokens of the week).

## What we learned, what changes next week

FILL: at most five points, each with an owner. Already known on 21
December: Grafana Cloud's free tier keeps 14 days, so the series that exist
only in Prometheus (vLLM memory, restarts, alerts) are exported this week
with a read-only token (`export_prom.py`), before the soak's first hours
expire on 25 December 22:00 UTC. Owner: Michele.
