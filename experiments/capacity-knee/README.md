# Capacity at the SLO: the throughput knee of a vLLM replica, on kind

Written 2026-11-28, before any code or run. Results go to
`docs/evidence/capacity-knee-<date>.md`. This file is not edited to fit
them, and any change after the first run is a dated amendment at the end.

## Question

Two earlier results had the same root, the capacity the platform declares:
- In step 8 (`docs/evidence/canary-rollback-2026-11-27.md`, D-0174), at
  60 % of capacity, requests were lost with no rollout at all, along with
  model container restarts (exit code 1).
- In step 9 (`docs/evidence/finops-guardrail-2026-11-27.md`, D-0176), the
  router's priority guardrail was configured at 1 request per replica,
  the one-at-a-time SLO point. Above capacity it cost 1.71 x per good
  token, because continuous batching serves more at the same SLO.

The question is how many requests one replica should be declared to take,
and how to read that number off a measurement rather than a guess.

## Standard first

No new component. This is the step 9 bench (`experiments/finops-guardrail`)
with one parameter, the upstream `concurrency-detector`'s `maxConcurrency`,
set to 1, 2, 3 or 4 per replica. The policy is otherwise unchanged:
- flow control on, `priority-holdback-policy` with ceilings 10 -> 1.0 and
  -10 -> 0.5;
- premium never shed, batch shed with 429 after 10 x T.

The comparison arm is the same router with no policy. The chosen number
is a value in a Helm values file in Git. That is how a platform team
declares capacity per model and per hardware.

## Set-up

The step 9 set-up, with amendments 1 and 2:
- kind on a 4-CPU runner, 2 vLLM CPU v0.34.0 replicas of 2 cores, and
  llm-d-router v1.0.0 with an InferencePool;
- the `conv` window of the Azure trace at **1.5 x C**;
- tenants premium 0.3 and batch 0.7, with the same seed.

The runner checks are unchanged: AVX-512, and AMX on Intel. CPU model and
versions are printed per job.

## Arms and sequence

| Arm | Router |
|---|---|
| `nopolicy` | chart defaults, flow control off |
| `m1` ... `m4` | the step 9 guardrail with `maxConcurrency` 1, 2, 3, 4 per replica |

Each job calibrates T, P and C, then runs:
- job 1: `nopolicy, m1, m2, m3, m4, nopolicy`;
- job 2: `nopolicy, m4, m3, m2, m1, nopolicy`.

That is one rep of each `m` per job, and two of `nopolicy`. Every
comparison stays inside one job, so n = 2 per arm across the two jobs.

## Measures

Per rep:
- good tokens per window (premium and batch, each against its own SLO, as
  in step 9);
- EUR per million good tokens;
- premium budget burned;
- batch 429s;
- model container restarts. When a container restarted, its previous log
  is saved: `kubectl logs --previous` and the last state's exit code and
  reason.

## Rule for the knee (fixed here)

In each job, **m\*** is the smallest `m` such that:
- good tokens at `m + 1` are less than 5 % above good tokens at `m`;
- or `m = 4`.

The declared capacity is m\*. If the two jobs give different m\*, the
smaller one is declared.

## Hypotheses

| # | Hypothesis |
|---|---|
| H1 | a knee exists: in each job, good tokens at m\* are at least 1.2 x good tokens at `m1`, and m\* < 4 |
| H2 | the right capacity removes the cost of the guardrail (D-0176 H2 again): in each job, EUR per million good tokens at m\* <= 1.1 x the `nopolicy` median |
| H3 | the right capacity protects premium (D-0176 H1, once, as the ROADMAP says): in each job, premium budget at m\* <= 0.5 x the `nopolicy` median |
| H4 | restarts have a cause on record (D-0174 H1): every model container restart in any rep has its exit code, reason and previous log saved. With 0 restarts, H4 is "not observed", not "holds" |

A refuted hypothesis is published as refuted.

## What this does not show

- A GPU, a different model, or long contexts. The knee is per model and
  per hardware, and this one is for Qwen2.5-0.5B on 2 CPU cores.
- Token-based capacity (`concurrencyMode: tokens`), which is the next
  candidate if the request count proves too coarse.
- Zero downtime during a rollout (ROADMAP step 7).

## Amendment 1 (2026-11-28, after run 1, before run 2)

Run 1 (workflow run 46153004325, jobs 3 and 4 of
`.github/workflows/finops-guardrail.yml`, which are jobs 1 and 2 above)
is published as it came out in `docs/evidence/capacity-knee-2026-11-28.md`.
Two things in it stop the rule from reading a knee:
- **The offered load was not the same in the two jobs.** Both ran on the
  same CPU (Intel Xeon 6975P-C). Calibration still gave C = 0.375 req/s in
  job 3 and C = 1.0 req/s in job 4, so job 3 replayed 0.56 req/s and job 4
  1.5 req/s. One rate step is 30 requests, and 2 misses at 0.5 req/s
  decided job 3's C. At 0.56 req/s every `m` served the same good tokens,
  so job 3's m\* = 1 says "no load", not "knee at 1".
- **The sweep stopped below the knee.** In job 4, good tokens rose by 19 %
  from `m3` to `m4`, and `m4` was still 8 % below `nopolicy`.

Changes, for run 2 only (jobs 5 and 6 of the workflow):
1. **The SLO and the load are fixed, not calibrated per job.** T = 0.9 s,
   P = 0.13 s and C = 1.0 req/s, job 4's values, so the replay is
   1.5 req/s in both jobs. An SLO is a contract and does not move with a
   runner. Calibration still runs, and its values are saved as
   `calib-conv.measured.json` for the record. The values hold for the CPU
   they were measured on, so jobs 5 and 6 run only on Intel Xeon 6975P-C;
   any other runner stops at the runner check, before any measurement.
   (Added 16:45Z: run 2's first job 5 got an AMD EPYC 9V74, where one
   request at a time already had a TTFT p95 of 2 s, and calibration
   stopped. No arm ran.)
2. **The sweep is `m` = 4, 6, 8, 12.** Job 5 runs
   `nopolicy, m4, m6, m8, m12, nopolicy`; job 6 runs
   `nopolicy, m12, m8, m6, m4, nopolicy`.
3. **The knee rule reads "the next value in the sweep"** in place of
   `m + 1`, and "or `m` = 12" in place of "or `m` = 4". H1 compares m\*
   with `m4` and needs m\* < 12. H2 to H4 are unchanged.

Every other rule above is unchanged.

## Amendment 2 (2026-11-28, after D-0183, before any run of jobs 7 and 8)

Step 6b (`docs/evidence/autoscaling-knee-2026-11-28.md`, D-0183) found
that on this 4-CPU runner a second vLLM replica made the SLO worse, not
better. The probable cause is CPU contention: replica 0 owns cores 0-1,
replica 1 owns cores 2-3, and Envoy, the EPP and the load generator compete
with both engines. Amendment 1 calibrated and swept with 2 replicas, so its
knee "per replica" may be a knee of two replicas on shared CPU. This
amendment measures one replica against two, at the same load and SLO.

Set-up: amendment 1's, T = 0.9 s, P = 0.13 s, C = 1.0 req/s, so the
replay is 1.5 req/s. Jobs run only on Intel Xeon 6975P-C. With one
replica, the model runs on cores 0-1 and cores 2-3 are left to the
router, the load generator and the kind control plane. Both
configurations are saturated at 1.5 req/s: amendment 1's `nopolicy`
burned 3107-3875 % of the premium budget on 2 replicas. Good tokens
therefore read capacity.

Arms (`rN/ARM` = ARM on N replicas), jobs 7 and 8 of the workflow:
- job 7: `r2/nopolicy, r1/nopolicy, r1/m4, r1/m8, r1/nopolicy, r2/nopolicy`;
- job 8: `r1/nopolicy, r2/nopolicy, r1/m8, r1/m4, r2/nopolicy, r1/nopolicy`.

Every comparison is inside one job, with medians of the two reps for
`nopolicy`. The price is per replica: 0.1067 USD per replica-hour.

Hypotheses, each to hold in both jobs:
- **H5 (contention):** good tokens on 1 replica are at least 0.6 x those
  on 2, so the second replica adds at most 67 %. If H5 holds, D-0181's
  capacity is re-declared from the 1-replica numbers. If it is refuted,
  the replicas scale nearly linearly and D-0183's explanation weakens.
- **H6 (the knee holds on 1 replica):** on 1 replica, `m4` serves at
  least 0.9 x the good tokens of `nopolicy`, and `m8` serves less than
  1.05 x `m4`. If H6 is refuted, the declared 4 per replica moves.
- **H4** (restarts) is unchanged.

Limits: one model, one CPU type, no GPU. This does not separate CPU
contention from a prefix-cache split between replicas; if H5 holds, the
next arm pins the router and the load generator away from the engines.

## Amendment 3 (2026-11-29, after D-0184, before any run of jobs 9 and 10)

Amendment 2 (`docs/evidence/replica-contention-2026-11-29.md`, D-0184)
showed that one replica was not saturated at 1.5 req/s. It served 1796-1801
of 1804 requests within the SLO, so its capacity is at least 1.5 req/s.
D-0181's capacity was read on two contended replicas. This amendment
measures one replica's capacity and knee with a load ladder (ROADMAP
step 6c).

**Set-up:** amendment 2's, on one replica only: T = 0.9 s, P = 0.13 s,
Intel Xeon 6975P-C. The engine is pinned to cores 0-1 by vLLM's own
binding, and cores 2-3 are left to Envoy, the EPP, the load generator
and kind.
- **Reserved cores (not the standard yet):** the Kubernetes standard
  for reserved cores is the kubelet's `static` CPU manager with a
  Guaranteed QoS pod. It is not on this bench yet, so that this ladder
  compares with amendments 1 and 2 on an unchanged bench. It goes into
  the manifests after this step (ROADMAP 6c).
- **Load:** each arm re-thins the same `conv` window with the same
  seed to its own mean rate. The window's mean is about 34 req/s, so
  time is not compressed and every rep is 1200 s long.

**Arms** (`r1/ARM@R` = ARM on 1 replica at R req/s), jobs 9 and 10 of the
workflow:
- job 9: `nopolicy` at 1.5, 2.0, 2.5, 3.0, then the guardrail at 3.0
  with m = 4, 8, 12;
- job 10: `nopolicy` at 3.0, 2.5, 2.0, 1.5, then the guardrail at 3.0
  with m = 12, 8, 4.

**Rules,** applied in each job on its own:
- **C1:** the highest rate of the ladder that is below the first rate
  where `nopolicy` misses either tenant's budget (premium 1 %, batch 5 %).
- **m\*:** at 3.0 req/s, the smallest m whose next value in the sweep adds
  less than 5 % good tokens. This is amendment 1's rule.

**Hypotheses,** each to hold in both jobs:
- **H7:** C1 >= 2.0 req/s. One replica holds at least twice D-0181's C
  for two replicas.
- **H8:** some rate of the ladder misses a budget, so the ladder brackets
  capacity. If H8 is refuted, capacity is above 3.0 req/s and the ladder
  needs another amendment before any number is declared.
- **H9:** m\* <= 8 at 3.0 req/s. If H9 is refuted, the declared 4 per
  replica moves up.
- **H4** (restarts) is unchanged.

**Declaration:** the smaller C1 and the larger m\* of the two jobs are
declared, each in its own decision. This replaces D-0181's reading per
replica.

## Amendment 4 (2026-11-29, after D-0185, before any run of jobs 11 and 12)

Amendment 3 (`docs/evidence/capacity-ladder-2026-11-29.md`, D-0185)
declared one replica at C1 = 1.5 req/s and the guardrail at m\* = 12. At
3.0 req/s, m12 also burned 2.4-7.3 x less premium budget than no policy,
with the same good tokens. That was not a written hypothesis. This
amendment tests it (ROADMAP step 6d).

**Set-up:** amendment 3's, on one replica. The cores are still not
reserved by the kubelet's `static` CPU manager, so this bench compares
with amendment 3.

**Arms** (`r1/ARM@R`), jobs 11 and 12 of the workflow:
- job 11: `nopolicy@2.0, m12@2.0, nopolicy@2.5, m12@2.5, nopolicy@3.0,
  m12@3.0, m16@3.0`;
- job 12: the reverse.

Each m12 rep sits next to the nopolicy rep at the same rate, in the same
job.

**Rules:** C1 per arm is amendment 3's rule, applied to that arm's reps
alone.

**Hypotheses,** each to hold in both jobs:
- **H10 (the gate extends capacity):** C1 with m12 >= 2.5 req/s,
  against 1.5 without policy (D-0185).
- **H11 (premium protection at no cost):** at every rate, m12's premium
  budget burned is at most half of no policy's, and its good tokens are
  at least 0.98 x.
- **H12 (12 is enough):** at 3.0 req/s, m16 serves less than 1.05 x the
  good tokens of m12.
- **H4** (restarts) is unchanged.

**Declaration:**
- If H10 and H11 hold, the guardrail at m12 becomes the declared
  configuration of a replica. Its capacity is the smaller C1 with m12 of
  the two jobs.
- If H12 is refuted, m16 replaces m12.
- If H11 is refuted, D-0185 stands as it is.
