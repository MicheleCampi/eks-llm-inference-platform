# Soak week 2: 18-25 December 2026 (report of 26 December 2026)

Week 2 runs from 18 December 22:00 UTC to 25 December 22:00 UTC, the end of
the soak. Numbers from `experiments/soak/report/analyze.py` over the whole
14 days, on the copy of the driver's per-request log, the chaos log, the
schedule and the Prometheus export taken on 26 December before the VM was
deleted; pages from Grafana IRM. The calendar was revealed after the end; its
sha256 matches the seal. Budgets are of the 14 days, as the SLO window is.
The full results are in the evidence file,
[`docs/evidence/soak-2026-12-11.md`](../../evidence/soak-2026-12-11.md).

## SLOs

| SLO | Objective | Week 2 | 14 days | Budget of 14 days spent |
|---|---|---|---|---|
| Availability | 99.5 % | 99.929 % | 99.798 % | 40.4 % |
| Latency (TTFT <= 13.0 s and TPOT <= 46.11 s) | 95 % | 98.504 % | 97.948 % | 41.0 % |

182,700 requests due in week 2, all sent; 130 errors, 2,603 slow, 179,967
good. Two hours invalid (driver-bound), none down. Both SLOs held over the
14 days with about 60 % of each budget left.

## Incidents

| ID | Alert | Cause | Paged (UTC) | Acknowledged after | Mitigated after | Budget spent | Postmortem |
|---|---|---|---|---|---|---|---|
| INC-006 | SoakTelemetryAbsent (#8) | C8 | 19/12 18:59 | not acknowledged | no human action; C8 ended 19:08 | none (users saw nothing) | [INC-006](../incidents/INC-006.md) |
| INC-007 | **none paged** | C4, memory | — | — | by itself, about 07:42 on 24/12 | availability 6.6 %, latency 1.4 % | [INC-007](../incidents/INC-007.md) |

One page in week 2, in on-call hours, not acknowledged. It came on 19
December, two days before the person on call was told that every page needs
an acknowledgement. No page fired after that, so the corrected on-call loop
was never exercised. The one outage of the week, INC-007, did not page at
all: it was found in the data on 26 December.

## Injections that ran (from the chaos log)

| # | Started (UTC) | Ended (UTC) | Requests in window | Failed | Not good | Latency budget spent | Availability budget spent |
|---|---|---|---|---|---|---|---|
| C8 Alloy at 0 | 19/12 18:48 | 19/12 19:08 | 359 | 0 | 0 | 0.00 % | 0.00 % |
| C3 operator upgrade 0.23.0 -> 0.28.0 | 20/12 19:02 | 20/12 19:02 | 143 | 0 | 0 | 0.00 % | 0.00 % |
| C11 noisy neighbour | 21/12 16:24 | 21/12 16:54 | 1,190 | 4 | 161 | 0.88 % | 0.22 % |
| C7 traffic surge 2x | 22/12 12:32 | 22/12 13:02 | 1,634 | 0 | 28 | 0.15 % | 0.00 % |
| C10 control-plane restart | 23/12 09:46 | 23/12 09:46 | 181 | 5 | 5 | 0.03 % | 0.27 % |
| C4 promotion to the other version | 24/12 07:19 | 24/12 07:19 | 87 | 7 | 7 | 0.04 % | 0.38 % |

Window = start to end plus 10 minutes. C4's outage outlived its window: 121
failed requests in all (INC-007), 7 of them inside it.

## Changes

| ID | Type | What | Outcome |
|---|---|---|---|
| — | — | none by a person: the host stayed on tag v2.10.6 to the end | — |

## Traffic and cost

- 182,700 requests sent, 179,967 good, 2,603 slow, 130 errors; two
  driver-bound hours.
- 1,647,371 good generated tokens: 168 h x 0.0473 EUR = 7.95 EUR, **4.82 EUR
  per million good generated tokens** (week 1: 4.88).

## What we learned, what changes next

1. **The VM ran out of memory, twice, both times in a rollout.** INC-004 (C6,
   16 December) and INC-007 (C4, 24 December): the kernel killed the router,
   DNS and telemetry and spared the models. The CPU hypothesis of the INC-004
   postmortem is refuted by the CPU export and corrected there. Owner:
   Claude, fixes measured on kind before the second soak.
2. **The worst fault of week 2 did not page.** The fast-burn alert's
   5-minute window probably missed a burst that arrived while Alloy was
   being killed. Owner: Claude, rule change tested by replaying that minute.
3. **The on-call loop after the onboarding fix was never tested:** no page
   from 21 December to the end. The second soak (15-24 January, approved)
   starts with an on-call guide and a test page. Owner: Michele, with Claude.
4. **Planned changes are not free (H3 refuted):** C4 and C10 failed requests,
   C2 and C5 cost latency. Owner: Claude, in the second soak's fixes.
5. **vLLM's working set grew 7.42 % per week**, over H4's 5 %, so H4 is
   refuted as written. The chart shows steps at the version changes (7.0 to
   7.6 GiB at C4), not a slow climb, and 7.6 GiB is close to the 8 GiB limit.
   Owner: Claude, memory per replica and version in the second soak.
