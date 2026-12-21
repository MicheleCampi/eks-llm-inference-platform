# Soak week 1: 11-18 December 2026 (report of 21 December 2026)

Week 1 runs from 11 December 22:00 UTC (the start, README amendment 2) to 18
December 22:00 UTC. Numbers from `experiments/soak/report/analyze.py
--until 1797631200` on a copy of the driver's per-request log, the chaos log
and the schedule, read on 21 December 18:23 UTC; pages from the Grafana IRM
alert groups. The chaos calendar stays sealed: what ran is read from the
runner's log, not from the calendar. Budgets are of the 14 days (the
schedule's 364,022 requests), as the SLO window is.

## SLOs

| SLO | Objective | Week 1 | Budget of 14 days spent in week 1 |
|---|---|---|---|
| Availability | 99.5 % | 99.667 % | 33.3 % |
| Latency (TTFT <= 13.0 s and TPOT <= 46.11 s) | 95 % | 97.390 % | 26.1 % |

182,011 requests due, all sent; 607 errors, 4,143 slow, 177,261 good. One
hour invalid (driver-bound: more than 1 % of its requests sent over 1 s
late), none down. Both SLOs are inside their objective after one week, but a
third of the availability budget is gone, mostly in two injections (below).

## Incidents

Five pages, all in on-call hours, **none acknowledged**. IRM's timeline shows
the push notifications delivered to the phone (for #6: sent 19:41:11 UTC,
repeated 19:46:21 UTC); every alert group resolved by itself when its burn
stopped. No incident file was opened during the week.

| ID | Alert (IRM group) | Cause | Paged (UTC) | Acknowledged after | Mitigated after | Budget in the alert's long window | Postmortem |
|---|---|---|---|---|---|---|---|
| INC-001 | SoakSLOFastBurn (#3) | C9 | 14/12 12:52 | not acknowledged | no human action; C9 ended 12:55 | 8.8 % | owed |
| INC-002 | SoakSLOSlowBurn (#4) | C9 | 14/12 12:57 | not acknowledged | as INC-001 | 12.5 % | owed |
| INC-003 | SoakTelemetryAbsent (#5) | **unknown** (during C6) | 16/12 19:36 | not acknowledged | resolved by itself 19:41 | — | owed |
| INC-004 | SoakSLOFastBurn (#6) | C6 | 16/12 19:41 | not acknowledged | no human action; C6 rolled back automatically 17/12 01:20 | 19.4 % | owed |
| INC-005 | SoakSLOSlowBurn (#7) | C6 | 16/12 19:48 | not acknowledged | as INC-004 | 20.9 % | owed |

MTTA and MTTR in on-call hours: not measurable, no page was acknowledged and
no mitigation was made by a person (5 pages in hours, 0 outside). Every SLO
page fired with well over 2 % of the budget spent in its long window
(8.8-20.9 %), so none paged "for nothing".

## Injections that ran (from the chaos log)

| # | Started (UTC) | Ended (UTC) | Requests in window | Failed | Not good | Latency budget spent | Availability budget spent |
|---|---|---|---|---|---|---|---|
| C9 CoreDNS at 0 | 14/12 12:45 | 14/12 12:55 | 443 | 227 | 227 | 1.25 % | 12.47 % |
| C2 drain of one model worker | 15/12 19:27 | 15/12 19:57 | 1,303 | 0 | 1,209 | 6.64 % | 0.00 % |
| C6 slow version | 16/12 19:20 | 17/12 01:20 | 8,410 | 380 | 1,313 | 7.21 % | 20.88 % |
| C5 tampered promotion | 17/12 15:00 | 17/12 19:00 | 7,841 | 0 | 138 | 0.76 % | 0.00 % |
| C1 vLLM pod deleted | 18/12 10:20 | 18/12 10:20 | 140 | 0 | 26 | 0.14 % | 0.00 % |

Window = start to end plus 10 minutes. The hypotheses are judged at the end
of the soak; what is already fixed by the rules: C2 (6.64 %) and C5 (0.76 %)
are above H3's 0.5 % of the latency budget, so H3 cannot hold. C6's first
SLO page came 21 minutes after its start, over H2's 15 minutes (the
TelemetryAbsent page at 16 minutes is not a latency page).

## Changes

| ID | Type | What | Outcome |
|---|---|---|---|
| — | — | none by a person: the host stayed on tag v2.10.6 | — |

Not a change to the soak: eks pull request #160 (report scripts) runs off
the host and touches nothing on it.

## Traffic and cost

- 182,011 requests sent, 177,261 good, 4,143 slow, 607 errors; one
  driver-bound hour.
- 1,628,001 good generated tokens: 168 h x 0.0473 EUR = 7.95 EUR, **4.88 EUR
  per million good generated tokens** (whole VM, list price).

## What we learned, what changes next week

1. **The pager worked; the instruction never reached the person on call.**
   Five pages reached the phone in on-call hours and none was acknowledged.
   The first line of `docs/runbooks/soak.md` says to acknowledge every page
   in the IRM app, and the protocol makes that the MTTA, but the person on
   call was never briefed on it before the start and did not know it was
   expected (his account, 21 December): the instruction was written, not
   handed over. A gap of the on-call onboarding, not a slow answer
   (corrected 21 December). From now on every page is acknowledged in the
   IRM app and opens `docs/soak/incidents/INC-NNN.md`. H6 is still judged as
   written: week 1's pages count as not acknowledged. Owner: Michele.
2. **Postmortems owed** for INC-001 to INC-005 (two events, C9 and C6). They
   are already past H6's 72 hours; they are written anyway, before the end.
   Owner: Michele, drafts by Claude.
3. **INC-003 has no cause yet:** the driver's counter went missing for 10
   minutes 16 minutes into C6. Not expected from a slow model; to be found
   from the Prometheus export (driver scrape, in-flight requests). Owner:
   Claude.
4. **C6 cost errors, not only latency:** 380 failed requests in its window
   (20.9 % of the availability budget), where a slower version should cost
   latency. To be explained in the C6 postmortem. Owner: Claude.
5. **Retention:** Grafana Cloud's free tier keeps 14 days, so the series that
   exist only in Prometheus (vLLM memory, restarts, alerts) are exported
   this week with a read-only token (`export_prom.py`), before the soak's
   first hours expire on 25 December 22:00 UTC. Owner: Michele.
