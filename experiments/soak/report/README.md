# Soak report: how the numbers are produced

Written 2026-12-19, during the soak and before any of its data was read. The
scripts turn the protocol (`../README.md`) into code so that the report is a
run, not a set of choices made after seeing the numbers. Nothing here runs on
the soak host or changes the soak: the host stays on tag v2.10.6 and these
files are not part of what it runs. The evidence file the run fills,
`docs/evidence/soak-2026-12-11.md`, is added after the end by the pull request
that fills it (its skeleton is in commit a421e1c of eks pull request #160);
the weekly reports in `docs/soak/reports/` come from the same script with
`--until`.

| File | What it does |
|---|---|
| `analyze.py` | every number of the report from the driver's per-request log, the chaos log, the schedule, the revealed calendar, the incident times and the Prometheus export: SLOs, budget, invalid hours, injections, H1-H7, cost; writes `results.json`, `tables.md` and the charts |
| `export_prom.py` | copies out of Grafana Cloud, read-only, the series that exist only there (vLLM memory and CPU, restarts, alerts, burn rates, readiness) |
| `svg.py` | the charts, as static SVG (standard library: no plotting package, renders on GitHub) |
| `test_report.py` | both scripts on synthetic data, offline; run by `ci/validate.sh` |

## Sources, and which one wins

| Number | Source | Why this one |
|---|---|---|
| Availability, latency good, budget spent | driver log `requests-*.jsonl` (one line per request) | the SLIs are the client's (protocol "SLIs and SLOs"); the Prometheus counters are the same events summed, kept for the alerts |
| Requests never sent | `schedule.csv.gz` against the log | the protocol's stop rules count host or driver down against availability; the driver does not send what was due while it was down |
| Injection windows | `chaos-log.jsonl` | the runner's own record (start of `start` to end of `end`, + 10 min) |
| Calendar | `calendar.json`, revealed at the end | its SHA-256 must equal amendment 3's seal; the script checks it |
| Pages, acknowledgements | Grafana IRM alert groups, typed into `incidents.csv` | H6 measures a person answering a phone: IRM's times, not a script's |
| Memory, restarts, alert timeline | `export_prom.py` | only in Prometheus |

## Retention: two exports, the first before 25 December 22:00 UTC

Grafana Cloud's free tier keeps 14 days. The soak started 11 December 22:00
UTC, so its first hours start to disappear on 25 December 22:00 UTC, the hour
it ends. The SLIs do not depend on it (the driver log is on the host), but
H4's memory and restarts do. Hence:

1. **Week 2, any day from 21 to 24 December:** export from the start to now.
2. **After the end, 25-27 December:** export again from 18 December 22:00
   UTC to the end; the script merges into the files of the first run.

Both need a token with **metrics:read** only, from a new access policy
(`soak-metrics-read`, expiry 31 December): the soak host's token is
write-only, and stays untouched.

```bash
export GC_PROM_URL=https://prometheus-prod-56-prod-us-east-2.grafana.net/api/prom
read -r -p "Prometheus user id (stack details): " GC_PROM_USER; export GC_PROM_USER
read -rs -p "metrics:read token: " GC_PROM_READ_TOKEN; export GC_PROM_READ_TOKEN; echo
python3 -I experiments/soak/report/export_prom.py --from 2026-12-11T22:00:00Z --to 2026-12-25T22:00:00Z --out ~/soak-report/prom
```

`cpu_by_container` and `scrape_up` were added on 23 December, after the first
run, for INC-003 and INC-004 (was the host's CPU saturated during C6?). The
run after the end copies them from the start too, with `--only`; the data of
16 December evening leaves Grafana Cloud on 30 December:

```bash
python3 -I experiments/soak/report/export_prom.py --only cpu_by_container,scrape_up --from 2026-12-11T22:00:00Z --to 2026-12-25T22:00:00Z --out ~/soak-report/prom
```

## After the end (25 December 22:00 UTC)

Copy the files off the host (read-only: `scp` reads, nothing on the host
changes), reveal the calendar, then run. The runbook's "End of the soak"
lists the same copies; `schedule.csv.gz` is added here, for the requests
never sent. The VM is deleted only after the
copy is checked (sizes printed by the last step).

```bash
read -r -p "soak host IPv4: " HOST
mkdir -p ~/soak-report && cd ~/soak-report
scp -i ~/.ssh/soak_ed25519 -r "root@$HOST:/srv/soak/data" "root@$HOST:/srv/soak/evidence" .
scp -i ~/.ssh/soak_ed25519 "root@$HOST:/srv/soak/state/chaos-log.jsonl" "root@$HOST:/srv/soak/state/calendar.json" "root@$HOST:/srv/soak/schedule.csv.gz" .
sha256sum calendar.json   # must be 58a6fa0961b439d045ec4a22b66fc8903bcedff9fa562f5f2444e464f036edfe
du -sh data evidence; ls data | wc -l   # 15 day files: 11/12 to 25/12
```

`incidents.csv`, one row per page, times in UTC from the IRM alert group
(`cause` is the injection, `C<n>`, or `real: <what>`; empty means unknown and
fails H2):

```csv
id,alert,slo,paged_utc,acked_utc,mitigated_utc,resolved_utc,cause,postmortem_merged_utc
INC-001,SoakSLOFastBurn,latency,2026-12-14T09:31:00Z,2026-12-14T09:40:00Z,2026-12-14T10:05:00Z,2026-12-14T10:20:00Z,C6,2026-12-15T18:00:00Z
```

```bash
python3 -I ~/eks-llm-inference-platform/experiments/soak/report/analyze.py \
  --data data --chaos-log chaos-log.jsonl --schedule schedule.csv.gz --calendar calendar.json \
  --incidents incidents.csv --prom prom --out out
```

Add `--reports 1=2026-12-22T09:00:00Z,2=...` with the merge times of the
two weekly reports (from their pull requests) for H6; without it H6 reads
them as not merged.

`out/tables.md` holds the tables of the evidence file, `out/*.svg` the
charts (copied to `docs/evidence/soak-2026-12-11/`). The weekly report of
week 1 is the same run with `--until 1797631200` (18 December 22:00 UTC).

## Rules the protocol left open, fixed here before the data

- **Week boundaries:** week 1 = start to start + 7 days, week 2 = the rest;
  "matched hours" are hour *k* of week 1 and *k* + 168. The driver replays
  the trace by weekday and UTC time, so both hours carry the same requests.
- **Invalid hour:** more than 1 % of its requests sent over 1 s late, or no
  request sent while some were due (down). Over 24 invalid hours, H4 and H5
  are not judged (protocol stop rules).
- **H4 TTFT:** p95 (nearest rank) of all available requests of the matched
  hours, pooled per week; surge copies (C7) are left out. **Memory:**
  least-squares slope of each vLLM pod's working set over its own life
  (pods with at least 24 h), as % of its mean per week; every pod under 5 %.
  **Restarts:** an hour with a restart and no injection within 2 h fails.
- **H3, H7 budget:** a window's not-good requests over 5 % of all requests
  due in the 14 days. H7 compares C11's window with the same minutes of the
  other week.
- **H2's 2 % rule:** for an SLO page, the budget spent in the alert's long
  window (1 h fast, 6 h slow) before the page.
- **H6:** on-call hours 08:00-23:00 CET = 07:00-22:00 UTC; weekly report due
  the Tuesday after its week ends, 23:59 UTC.
- **Cost (H5):** VM net list price 0.0473 EUR/h x hours / good generated
  tokens; the VM's whole life (from 9 December 20:15 UTC to deletion) is the
  BUDGET row, read from the bill, not this number.
