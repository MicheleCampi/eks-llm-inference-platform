# A 14-day soak under a real week of LLM traffic, with SLO burn-rate alerts, an on-call loop and scheduled chaos

Written 2026-12-09, before any code was run and before the host existed.
Results go to `docs/evidence/soak-<start date>.md`, with one interim report
per week. This file is not edited to fit them: any change after phase 0
starts is a dated amendment at the end, and the amendment says whether it
came before or after the soak started.

## Question

Every experiment so far ran for minutes: a load ladder, a 20-minute replay, a
game day, a live session of 1-2 hours. Production runs for weeks, and the
failures that cost the most are slow ones: memory growth, drift between
identical days, alerts that page for nothing or stay silent, a planned change
that breaks something only on day 9, a person who answers the page late. For
two weeks of continuous traffic shaped like a real LLM service, on the
platform's own components:

1. Does the service meet a written SLO, incidents and planned changes
   included?
2. Do multi-window, multi-burn-rate alerts page for the faults that matter,
   within their theoretical detection time, and never without a cause?
3. Do planned changes (rollout of the operator, model promotion through the
   bridge, node drain, control-plane restart) cost nothing measurable?
4. Is week 2 the same as week 1, when its traffic is identical by
   construction?
5. Is the cost of a million good tokens stable over time?
6. How long does the on-call loop take: page to acknowledgement, to
   mitigation, to postmortem?

## Set-up (fixed here)

**Host.** One VM used only for the soak, created for it and deleted after it
(Hetzner Cloud CX53: 16 vCPU, 32 GB, 320 GB disk, hourly billing, 0.0473
EUR/h net list price read from the Hetzner API 2026-12-09, location hel1; budget row and cap in platform-notes
`registro/BUDGET.md`). Not optim-dev: one vLLM pod reaches about 4.8 GB under
load (experiments/canary-rollback, amendment 5) and a rollout without
downtime keeps the old and the new pod up together; optim-dev has 7.5 GiB.
The machine is chosen in D-0213; if another one is chosen this section gets
an amendment before phase 0.

**Cluster.** kind (versions in `versions.env`), one control plane and three
workers: two model workers (label `pool=model`, zones `zone-a` and `zone-b`,
static CPU manager, the vLLM pods) and `system` (label `pool=system`,
everything else). Kubernetes 1.36 node image, as the other kind experiments.
Each kind node is a container pinned to its own cores with
`docker update --cpuset-cpus`, and each model worker's kubelet may hand out as
exclusive only its own five cores (`reservedSystemCPUs` = the rest): cores
2-5 and 10 for `zone-a`, 6-9 and 11 for `zone-b`, 0-1 for the control plane
and the model workers' shared pool, 12-15 for `system`; five, so that a
rollout's surge pod fits beside the replica (`versions.env`; checked in phase 0
from each vLLM container's `Cpus_allowed_list`). The kubelets' serving
certificates are signed by the cluster CA (`serverTLSBootstrap`), so the
telemetry reads cAdvisor with TLS verified, as on EKS.

**Serving path, the platform's own components at their current releases:**

- vllm-coldstart-operator **v0.24.0** from its OCI chart, cosign signature
  and chart SHA-256 verified before install (as bridge `hack/e2e/run.sh`);
- one `VllmService` with **2 replicas**, vLLM CPU v0.34.0, Qwen2.5-0.5B-Instruct,
  2 exclusive cores and Guaranteed QoS per pod (`cpuPolicy: Exclusive`),
  topology spread across `model-a` and `model-b`, PodDisruptionBudget
  `minAvailable: 1`, warm-up requests (ADR-0031), weights from an S3 bucket
  with an OpenSSF Model Signing signature verified in the pod before vLLM
  starts (ADR-0033);
- **llm-d-router v1.1.0** (Envoy with `upstreamIdleTimeout` 4 s, D-0201) in
  front of the two replicas, as on EKS. Not standard, said here: the chart
  has no `nodeSelector` value, so `run.sh up` patches the Deployment onto the
  system worker; a `helm upgrade` undoes the patch and `up` reapplies it;
- **model-promotion-bridge v0.3.0** with MLflow 3.15.1 in the cluster: the
  `VllmService` is owned by a `ModelPromotion`, so a model change is made the
  way a person makes it, by moving the MLflow alias `production`;
- Kyverno with the repository's `require-signed-model` policy;
- the S3 bucket is a SeaweedFS container next to kind, as in the bridge e2e.
  The bucket has the platform's name (`michele-eks-llm-models`), so
  `require-signed-model` applies unchanged. Weights of revisions A (`7ae5576`,
  the one the EKS bucket serves) and B (its parent on the Hub) are staged and
  signed keyless by workflow `models-stage` on `main`, the signer the policy
  and the pods expect, which with `oci_mirror: true` also publishes the signed
  set as a public OCI image on GHCR (a "modelcar"); the soak host has no AWS
  access, pulls the image into its S3 server, and the pod verifies the
  signature as on EKS.

**Telemetry.** Grafana Alloy (chart as `ci/versions.env`) in the cluster
scrapes the traffic driver, vLLM, the router, the operator, the bridge,
kube-state-metrics and the kubelet's cAdvisor, keeps only the series named in
`alloy.alloy` (Grafana Cloud free tier: 10,000 active series, 14 days of
retention) and writes to the shared Grafana Cloud stack with a token of its
own access policy `soak-metrics-write` (metrics:write, expiry after the
soak). Rules: `observability/soak-rules.yaml`, the same file for promtool in
CI and for `mimirtool rules sync`. Notifications: the stack's notification
policy as code (`observability/terraform`): a soak page goes to the phone
through Grafana IRM (`platform-oncall-irm`; escalation chain, integration and
contact point all in `observability/terraform`) and then to
`platform-oncall-email`; every other alert goes to `platform-email`. The
public status page is a Grafana shared dashboard, also as code
(`observability/soak-status-dashboard.json`).

**Processes on the host.** The traffic driver runs in the cluster (a
Deployment, restarted by Kubernetes). The chaos runner and the daily evidence
snapshot are **systemd** units with timers on the host, so they survive SSH
drops and reboots. Not standard, said here: in a real platform chaos runs
from a controller in the cluster (Chaos Mesh, Litmus) or from a managed
service (AWS FIS, as `modules/fis` does for Spot); here part of the chaos acts
on the kind node containers, which only the host can reach, and a chaos
controller would cost RAM the soak needs.

## Traffic (fixed here)

**Source:** Azure LLM inference trace 2024 (Azure/AzurePublicDataset,
`AzureLLMInferenceTrace_code_1week.csv` and `_conv_1week.csv`, CC-BY 4.0).
Attribution, as the dataset asks: Stojkovic et al., "DynamoLLM: Designing LLM
Inference Clusters for Performance and Energy Efficiency", HPCA 2025. The
CSVs are not committed; `trace_week.py` downloads them and checks the SHA-256
(read 2026-12-09), a mismatch stops it.

| File | SHA-256 | Rows | Span (UTC) | Busiest / quietest minute vs mean | Context p50/p90/p99 | Generated p50/p90/p99 |
|---|---|---|---|---|---|---|
| conv | `a0cc9b96…a1f213941` | 27,303,999 | Sun 2024-05-12 to Sat 05-18, 7 days | 1.89 / 0.37 | 937 / 3842 / 6654 | 40 / 343 / 693 |
| code | `71de5c55…ea1448f` | 16,803,695 | Fri 2024-05-10 to Thu 05-16, 7 days | 3.53 / 0.04 | 1925 / 6216 / 7685 | 8 / 44 / 268 |

Full digests: conv `a0cc9b969a9bbf0fd811802cbf4323edd3a209ace791e3799ad4f9207f213941`,
code `71de5c55cbc35f8f1ed0b6b7806b4cd1e9764b0058469725a6aac98023a1448f`.
Percentiles from a 0.2 % sample (seed 1). Weekdays carry 1.6-1.9 times the
requests of weekend days in conv and 3.1-3.4 times in code; by hour of day
code goes from 0.24 to 2.15 times its mean.

The two traces are two **workloads**, `chat` (conv) and `code` (code), sent
with the header `x-llm-d-inference-objective` set to the workload name and
reported apart. They are not given different priorities: the platform has
no premium tier on this path, and inventing one would be a design choice
outside this protocol.

**Scaling rules** (those of experiments/trace-replay, applied to a week):

- **Lengths:** context and generated tokens divided by 8, minimum 1; a
  request longer than the context window (2048 less 48) has its context
  clipped and the count is reported.
- **Rate:** phase 0 measures the capacity **C** of the serving path (router
  and 2 replicas), with trace-replay's ladder and pass rule (TTFT p95 <= T,
  TPOT p95 <= P, no failure, 60 s per step, refined at the midpoint). Arrivals
  of both traces together are thinned by uniform seeded sampling so that the
  mean offered rate over the week is **0.6 x C**. Thinning keeps the shape:
  the busiest minutes run above C, as they would in production at that mean
  utilisation.
- **Clock:** the soak clock maps to the trace week by weekday and UTC time of
  day: a Thursday 14:00 UTC of the soak replays Thursday 14:00 UTC of the
  trace. **Week 2 replays week 1 exactly**: same arrivals, same lengths, same
  prompts (seeded by request number). Any difference between the weeks in
  the same hour comes from the system, not from the input.
- **Open loop:** each request is sent at its time, whatever is still running.
  The driver records how late it sends; more than 1 % of requests sent over
  1 s late in an hour makes that hour **invalid** (driver-bound, not
  measured), reported and excluded from week comparisons, not from the SLO.

**Prompts:** generated from a fixed word list with the requested length,
each unique (request number first), so prefix caching plays no part, as in
trace-replay. The router runs its default plugins.

## SLIs and SLOs (fixed here)

The SLIs are measured by the client, the traffic driver, which sees what a
user sees (router, Envoy, both replicas, network):

- **Availability:** a request is *available* if it got HTTP 200 and a
  complete stream. No retries: the first attempt counts.
- **Latency:** a request is *good* if it is available, its TTFT is at most
  **T** and, with more than one output token, its mean time per output token
  is at most **P**. T and P come from phase 0 with trace-replay's rule (2 x
  TTFT p95 and 2 x TPOT p95 of a closed-loop run, one request at a time,
  rounded up to 0.1 s and 0.01 s).

| SLO | Objective | Window | Error budget |
|---|---|---|---|
| Availability | 99.5 % of requests | the 14 days of the soak | 0.5 % of requests |
| Latency | 95 % of requests good | the 14 days of the soak | 5 % of requests |

The objectives are chosen for the free CPU set-up and the load (busiest
minutes above C), not copied from a product: written before the run, judged
as written. A synthetic probe (one 4-token request every 30 s, from the
driver's pod on its own connection, through the router) is reported but is
not an SLI: it shows whether the path answers when the trace is quiet.

## Alerts (fixed here, `observability/soak-rules.yaml`)

Multi-window, multi-burn-rate alerts as in the Google SRE workbook, chapter
"Alerting on SLOs", for both SLOs. Burn rate = error ratio over a window /
error budget ratio.

| Alert | Long window | Short window | Burn rate | Budget of 14 days spent at that rate in the long window | Severity |
|---|---|---|---|---|---|
| `SoakSLOFastBurn` | 1 h | 5 min | 14.4 | 4.3 % | page |
| `SoakSLOSlowBurn` | 6 h | 30 min | 6 | 10.7 % | page |
| `SoakSLOBudgetTicket` | 3 d | 6 h | 1 | 21.4 % | ticket |

Both windows must be above the threshold (the short one makes the alert stop
soon after the fault does). The workbook's thresholds are for a 30-day
window; they are kept as they are, and the table says what they mean over 14
days.

Symptom and cause alerts, each with a runbook section in
`docs/runbooks/soak.md`:

| Alert | Fires when | Severity |
|---|---|---|
| `SoakTelemetryAbsent` | no sample of the driver's request counter for 10 min (the watchdog: monitoring is dead, or the cluster is) | page |
| `SoakNoAvailableReplica` | the router has no ready endpoint for 2 min | page |
| `SoakDriverLagging` | more than 1 % of the last 15 min's requests sent over 1 s late | ticket |
| `SoakPodRestarted` | a container in the soak namespaces restarted in the last 15 min | ticket |
| `SoakMemoryGrowth` | a vLLM container's working set, extrapolated 24 h ahead from the last 6 h, crosses its limit | ticket |
| `SoakPromotionNotServing` | the ModelPromotion reads Ready=False for 15 min | ticket |
| `SoakNodeNotReady` | a node is not Ready for 5 min | page |

Pages go to the phone of the person on call through Grafana IRM (free
tier, up to 3 users), with the email as a second channel. IRM records when
each page was sent and acknowledged.

## On-call and the incident loop (fixed here)

- **Pager:** Grafana IRM. A soak page creates an alert group that sends a
  push notification to the phone of the person on call, and repeats until
  it is acknowledged in the app. Acknowledging is the start of the response,
  not the fix.
- **On-call hours:** 08:00-23:00 CET, every day, by Michele (one person). A
  page outside those hours is answered at 08:00: that is how a one-person
  team works, and it is reported, not hidden. Those hours cover the working
  day of EMEA time zones from UTC (United Kingdom, Portugal) to UTC+2; in
  UTC+4 (the Gulf) only from 11:00 local time.
- **Every page** opens an incident: `docs/soak/incidents/INC-NNN.md` from the
  template, with the times of the page and of the acknowledgement (both
  from the IRM alert group), mitigation and resolution, the budget burned, and a blameless postmortem (what happened,
  how it was found, what helped, what did not, actions with an owner).
  Tickets are logged in the same file only if acted on.
- **MTTA** and **MTTR** are computed from those times, inside and outside
  on-call hours separately. MTTA comes from IRM, not from a script: it
  measures a person answering a phone.
- Incidents and postmortems are written in English, for a reader who was
  not there: the team in this simulation is remote and async.
- Chaos injections are not announced to the person on call (next section);
  the incident is opened as for any page, and the postmortem says afterwards
  whether it was an injection.

## Operating it as a service (fixed here)

What a platform team owes the teams that use it, kept for the 14 days:

- **Public status page:** the Grafana shared dashboard "Soak: public
  status" (SLO attainment, budget left, burn rate, traffic, TTFT), open to
  anyone with the link, no login. Its URL is written in the job summary of
  the Grafana apply and in amendment 2.
- **Weekly SLO report**, every Monday, in `docs/soak/reports/` from
  `TEMPLATE.md`: SLO attainment and budget spent, incidents with their
  postmortems, changes, cost per million good tokens, and what changes next
  week. Written for someone who reads it alone, without a meeting.
- **Change management:** every change to the soak environment made by a
  person (a fix, a configuration, a version, a mitigation that stays) is a
  pull request with a change note from `docs/soak/changes/TEMPLATE.md`
  (what, why, risk, how to roll back, when), merged before it is applied.
  A mitigation during an incident may be applied first and is recorded as an
  emergency change within 24 hours. The chaos runner's actions are not
  changes by a person: its log is the record, published with the calendar.
- **Upstream defects:** when an incident's root cause is in an upstream
  project (router, vLLM, Alloy, Prometheus, Argo CD, Kyverno, the operator's
  dependencies), the postmortem names it, the defect is reduced to a minimal
  reproduction outside the soak, and a fix with a test that fails before it
  and passes after is offered upstream as an issue and a pull request
  together (Michele reviews and publishes them). The running soak stack
  changes only through a change pull request, as any other change. The
  postmortem links the upstream issue.
- **Data residency:** the VM, and with it the request logs, is in Finland
  (Hetzner hel1: on 9 December there was no CX53 capacity in fsn1 or nbg1;
  `host/retry-apply.sh` created it in hel1 at 20:15 UTC). The Grafana Cloud stack (metrics, alerting, IRM) is in the
  United States (its IRM API is `oncall-prod-us-east-0`): the telemetry
  leaves the EU. It holds no personal data: the prompts are synthetic, only
  their lengths come from the trace, and the metrics carry no user labels.
  An EU-resident set-up would use a stack in an EU region; moving the stack,
  shared with vllm-coldstart-operator, is not part of this soak. The
  Prometheus URL is read in phase 0 and written in amendment 2 to confirm
  the region.

## Chaos calendar (fixed here, sealed)

`chaos.py plan` draws the calendar with a secret seed: the injections below,
each once, at random times between 08:00 and 21:00 CET, none in the first 24
hours (baseline), at least 18 hours apart, and the order random. It writes
`calendar.json` on the host and prints its SHA-256, which goes in an
amendment to this file **before** the soak starts. The calendar is published
at the end; its hash proves it was not changed. The chaos runner (systemd
timer, every minute) executes what is due and logs each action with its
start and end.

| # | Injection | Type | Expected (the hypotheses below) |
|---|---|---|---|
| C1 | delete one vLLM pod, grace period 0 | unplanned | the other replica serves; no page |
| C2 | drain the worker of one replica (`kubectl drain`, PDB honoured), uncordon after 30 min | planned | 0 failed requests. The replacement stays Pending until the uncordon: one model worker per zone and `zoneSpread: Required`, as on EKS until Karpenter adds a node. One replica serves for 30 min, so latency budget may be spent at a busy hour; H3 is judged as written |
| C3 | operator upgrade: `helm upgrade` to the operator's latest release if newer than v0.24.0, else a rolling restart of its Deployment | planned | 0 failed requests |
| C4 | model promotion to the other signed revision (A -> B, or B -> A if C5's rollback left B), alias moved in MLflow | planned | 0 failed requests; ModelPromotion Ready=True Serving on the new revision |
| C5 | promotion of a tampered copy (A's signature, one file changed) | planned, bad input | blocked in the pod, B keeps serving, 0 failed requests; `SoakPromotionNotServing` ticket; rolled back by moving the alias back |
| C6 | a slow version: the VllmService gets `--max-num-seqs 1` through the promotion's target spec, kept until mitigated | unplanned regression | latency `SoakSLOFastBurn` or `SlowBurn` page; mitigated by the runbook's rollback |
| C7 | traffic surge: the driver sends 2 x the trace for 30 min | load | observed, no prediction on paging |
| C8 | telemetry cut: Alloy scaled to 0 for 20 min | monitoring failure | `SoakTelemetryAbsent` page within 15 min |
| C9 | CoreDNS scaled to 0 for 10 min | dependency failure | observed: availability burn and a page or not, as it comes |
| C10 | restart of the kind control-plane container (API server down ~1-2 min) | control-plane failure | data path unaffected: 0 failed requests |
| C11 | noisy neighbour: a pod on `zone-a`'s worker, no CPU limit, a busy loop on every core it may use (the shared pool) for 30 min | contention | Exclusive cores hold: latency budget in the window at most 1.5 x the same hours of the other week |

C6 is the positive control of the latency alert, C8 of the watchdog. A fault
whose page is expected and does not come is a finding; so is a page that
comes without one.

## Hypotheses

| # | Hypothesis |
|---|---|
| H1 | Both SLOs are met over the 14 days, injections and incidents included: availability >= 99.5 %, latency good >= 95 % |
| H2 | Detection: C6 pages within 15 min of its start and C8 within 15 min; every page during the soak has a cause found in its postmortem (an injection or a real fault); no page fires for a window with less than 2 % of the budget spent |
| H3 | Planned changes are free: C2, C3, C4, C5 and C10 each have 0 failed requests and spend at most 0.5 % of the latency budget in their window (start to end, plus 10 min) |
| H4 | No drift: in matched hours with no injection within 2 h, valid in both weeks, week 2's TTFT p95 is within 10 % of week 1's, the vLLM containers' working set grows less than 5 % per week, and no container restarts without an injection |
| H5 | FinOps: EUR per million good generated tokens of week 2 is within 10 % of week 1 (VM list price x hours / good tokens) |
| H6 | On-call: every page in on-call hours is acknowledged in IRM within 30 min and has its postmortem merged within 72 h; every weekly report is merged by the Tuesday after its week |
| H7 | Isolation: in C11's window the latency budget spent is at most 1.5 x the same hours of the other week |

A refuted hypothesis is published as refuted. H6 measures the person, not
the software, and is reported as such.

## Stop rules (fixed here)

- The soak ends at **start + 14 days**, not earlier because the results look
  good, not later to get a better week. The VM is deleted the same day.
- A host failure (VM down, disk full) is an incident like any other: the
  hours down count against availability, and the soak is not restarted.
- If more than 24 hours in total are invalid (driver-bound or host down),
  week comparisons (H4, H5) are not judged, and the report says so.
- Spending stops at the cap in `registro/BUDGET.md`; the soak ends early only
  for that, and the report says so.

## Phase 0 (fixed here, before the soak starts)

On the soak host, in this order, each step with its output in the log:
up (cluster, components, verifications) -> closed-loop run for T and P ->
capacity ladder for C -> week schedule built (`trace_week.py`) -> 2 hours of
traffic at the schedule's rate, to check that RAM, CPU, disk and the active
series stay within limits (peaks read and written in amendment 2) ->
calendar sealed (amendment 3, hash only) -> start.

## Cost (fixed here)

- **Spend:** the VM, at its hourly list price, from creation to deletion;
  the bill is read and written in the BUDGET row. Grafana Cloud (metrics,
  IRM, shared dashboard) and GHCR on the free tier: 0.
- **EUR per million good tokens** (H5): VM hourly price x hours /
  generated tokens of good requests, per day and per week. It includes the
  whole VM (control plane, router, telemetry), not only the replicas: it is
  the cost of the platform, not of the model alone.

## What this does not show

- Real users: the traffic shape is real, the users and prompts are not.
- GPU numbers: CPU, a 0.5B model, lengths scaled by 8.
- A multi-host cluster: kind's nodes are containers on one VM; a node
  failure here is a container stopping, not a machine; the static CPU
  manager of each kind node sees all the host's cores, so the two model
  workers are given disjoint cores by configuration, not by hardware.
- Autoscaling: 2 replicas, fixed (measured in steps 6b and 6c).
- A managed control plane: EKS and GKE are covered by the live sessions;
  this is the long run they cannot afford.
- A team: one person on call, no rotation, no handover, no follow-the-sun.
- EU data residency: the telemetry is stored in the United States.

## Amendments

(none yet; the soak has not started. Before the start, on 9 December, the
pager, the status page, the weekly reports, change management and the data
residency note were added: eks pull request #138; the upstream defects rule
was added before the calendar seal. The start moved to 11 December evening
(host capacity, 9 December): the rules stay open until 26 December 18:30 UTC,
the end plus a day.

Pre-start finding (10 December): `SoakTelemetryAbsent` paged the phone six
times between the rules sync (9 December 18:54 UTC) and phase 0, because
`soak_window_open` bounds the rules at the end but not at the start, and the
driver was not running yet. The alert chain worked end to end (rule, IRM,
push); the missing start gate is a design gap. Mitigation before the start: a
Grafana silence on `alertname=~"Soak.*"` until 11 December 18:31 UTC (the
start), which also covers the 2-hour traffic trial of phase 0. A start gate
in the rules is not added: promtool tests evaluate near epoch 0 and cannot
express a future start time.

Phase 0 finding (10 December): the first calibration stopped by its own rule
(T = 93.7 s, P = 42.72 s; even 0.5 req/s broke T/P). The model nodes ran
the `none` CPU manager: kind applies a node's `KubeletConfiguration` patch on
the init node only, so `cpuManagerPolicy: static` never reached the workers.
Each Guaranteed 2-CPU pod saw all 6 cores of its node, ran one OpenMP thread
per core under a 2-core quota and stalled for seconds per token, with the host
96 % idle. Fix (eks pull request #144): phase `cpu-static` sets the policy in
each model node's kubelet and restarts it; phase `models` stops when a
replica sees other than 2 cores; `OMP_NUM_THREADS=2` as a guard. The
calibration runs again after the fixes; no hypothesis or SLO value changed.

Phase 0 finding (10 December, second): with the fix, phase `models` stopped
without a message, twice. Applying the new spec started a rollout; the wait
passed on the old pods, and reading the cores of the new pod failed. That
pod stayed Pending, Insufficient cpu: the rollout surges (`maxSurge` 1,
`maxUnavailable` 0), and with 4 own cores per model worker the replica (2)
and kindnet (0.1) left 1.9 for a 2-core pod. The planned promotions (C4-C6)
need that surge, so each model worker now has 5 own cores, one taken from
`system` (now 12-15), and the wait requires the rollout of the spec just
applied (eks pull request #145).

Phase 0 finding (11 December): the calibration failed a third time (T =
149.8 s, P = 47.28 s) with the cores now exclusive. Measured in the pod,
without router or client: 250 prompt tokens took 9-18 s, 1000 took 63 s,
15-28 tokens/s of prefill. The CX53's CPU is an AMD EPYC Rome with AVX2 and
no AVX-512 or bf16 instructions, so vLLM's `bfloat16` was emulated; the
earlier CPU steps ran on Xeons with AVX-512. The machine was chosen by
price, vCPU and RAM without checking the instruction set: a selection miss.
Fix: `--dtype float32`, native on AVX2, and phase `up` logs the host's
instruction set. A host with AVX-512 (CPX62) costs about 60 EUR for 14 days,
three times the cap, and was not taken. Capacity numbers of this soak are
therefore not comparable with steps 6-6d; the soak's claims are about
operating the service, at the capacity this host has. In float32 the
weights take 3.2 GiB and the 1 GiB KV cache no longer fit in 6 GiB (the new
pod failed at start, the old ones kept serving): each replica gets 8 GiB.
In float32, T fell from 149.8 s to 23.8 s, but 0.5 req/s, the ladder's
first rung, broke T (TTFT p95 30.2 s), so C looked below 0.5 req/s. The
ladder gets rungs 0.125 and 0.25 (same pass rule), and vLLM is told to give
both exclusive cores to its OpenMP threads (`VLLM_CPU_NUM_OF_RESERVED_CPU=0`;
by default it keeps one of the two for its frontend). The week's traffic is
scaled to the C measured; a low C is this host's, stated, not hidden.)

### Amendment 2 (11 December): phase 0 values

Measured on the soak host (tag v2.10.6) and written before the start:

- **T = 13.0 s, P = 46.11 s** (2 x p95 of TTFT and TPOT, one request at a
  time, 40 requests). P is loose: the TPOT p95 is set by a few requests
  with long pauses (TPOT p50 about 0.2 s), so in practice the latency SLO
  bites through T. The rule was fixed before phase 0 and is kept.
- **C = 0.5 req/s** with 2 replicas through the router (0.125, 0.25, 0.5
  pass; 1 fails; 0.75 fails).
- **Week schedule:** 182,011 requests per week (chat 112,763, code 69,248),
  mean 0.30 req/s, busiest minute 0.9 req/s (1.8 x C), 1,237 minutes above
  C; schedule sha256 9a817022...ba335a9.
- **Trial** (driver from 19:12:45 UTC, 2 hours): 2,987 requests, 0 errors, 45 slow (1.5 %
  not good, budget 5 %); host RAM peak 18 of 30 GiB, load (1 min) peak
  5.16 on 16 vCPU; model nodes 2.06 cores and 7.5-7.9 GiB each, system
  node 0.28 cores and 2.6 GiB, control plane 0.23 cores and 1.3 GiB; disk
  13 % (36 of 301 GB); **361 active series**
  (free tier: 10,000).
- **Prometheus:** prometheus-prod-56-prod-us-east-2.grafana.net, United
  States, as declared in "Data residency".
- **Public status page:** /public-dashboards/4a0c5116da7940b6b7a72f7e2eba4bf8
  on the Grafana stack.
- **Start:** 11 December 22:00 UTC (epoch 1797026400); end 25 December
  22:00 UTC. The driver started with the trial and is not restarted at the
  start: it plays the week on the wall clock, and data before the start is
  left out of every result. The Grafana silence on `alertname=~"Soak.*"`
  is expired at the start.

Pre-start finding (11 December): the telemetry never reached Grafana before
19:41 UTC. Alloy's remote write got `401 invalid token`: on 9 December a
token of another service was stored as the metrics token. A Grafana token
for the access policy `soak-metrics-write` replaced it (11 December 19:40
UTC), and the misplaced token was rotated at its provider (19:53 UTC). This was the
cause of the `SoakTelemetryAbsent` pages before phase 0, besides the missing
start gate. It also means the first 28 minutes of the trial have no
telemetry; host RAM, CPU and disk were read on the host for the whole trial.

### Amendment 3 (11 December): chaos calendar sealed

`run.sh seal 1797026400`, sha256 58a6fa0961b439d045ec4a22b66fc8903bcedff9fa562f5f2444e464f036edfe
(sealed 21:15:49 UTC). The calendar file stays on the
host, unopened until the end.
