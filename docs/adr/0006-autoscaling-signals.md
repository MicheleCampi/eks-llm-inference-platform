# ADR 0006: What scales the model pool, and what it does when blind

- Status: **accepted** (2026-12-17, Michele, platform-notes D-0224, with
  the operating point of run 3, 2.0 requests in flight per replica),
  proposed 2026-12-16 (ROADMAP R2, D-0220); measured by
  [experiments/slo-autoscaling](../../experiments/slo-autoscaling/README.md)
- Evidence: [slo-autoscaling-2026-12-16](../evidence/slo-autoscaling-2026-12-16.md),
  two runs. Run 1 (target 3 = 0.75 x batch): SLO missed (H2 refuted),
  0.57-0.58x cost. Run 2 (amendment 1, target = in flight at C1): SLO kept
  in both jobs, cost 0.82x and 1.00x (H3 refuted), 2 flaps in one job (H4
  refuted). Run 3 (amendment 2, fixed targets 1.0/1.5/2.0): operating point
  2.0, SLO kept (45 % and 61 % of the budget), 0.57x and 0.54x cost, 1 flap
  in one job (H4 refuted). Fallback (H6) and GPU signal path (H7) held in
  all four jobs where they ran; pool following (H5) in all six
- Relates to: [ADR 0005](0005-gateway-api-inference-pool.md) (the pool is an
  InferencePool behind a Gateway: a Ready replica joins it with no change),
  step 6b (platform-notes D-0183: requests in flight at the measured
  capacity, not Little's law), live A-033 (gke: DCGM on a real L4, 101 s from
  apply to Ready)

## Context

The reference architecture (D-0220) puts the model pool in a loop: an
autoscaler that adds GPU replicas when the SLO is at risk and removes them
when it is not. Candidate signals, all available on the platform today:

1. **The model servers' own load**: vLLM's `num_requests_running` and
   `num_requests_waiting` per pod (the signal of step 6b and of the
   operator's KEDA example).
2. **The EPP's pool view**: `llm_d_epp_average_queue_size`,
   `_running_requests`, `_kv_cache_utilization` (averages of the same pod
   gauges, one scrape target per pool).
3. **The SLO itself**: TTFT percentiles from vLLM's histogram.
4. **The GPU**: DCGM's `DCGM_FI_DEV_GPU_UTIL` and memory fields from
   dcgm-exporter (A-033).

and one question every loop must answer: what to do when the signal cannot
be read.

## Decision

- **Scale on requests in flight per replica** (1), KEDA `prometheus`
  trigger, `AverageValue` target **from the replica's measured capacity, not
  from the engine's batch**: run 1 showed that 0.75 x `--max-num-seqs` sits
  above what a replica holds inside the SLO (649 % and 538 % of the error
  budget). The requests in flight at C1 kept the SLO in every job but saved
  0-18 %. Run 3 placed the **operating point at 2.0 requests in flight per
  replica** (about twice the in-flight at C1): it keeps the SLO at 45-61 %
  of the budget and saves 43-46 %; 3.0 burns 538-649 %. On a real GPU the
  number is measured again (R4), the method stays: a ladder for C1, then
  fixed targets against the fixed pool, the largest that keeps the budget
  in two jobs;
  1-minute average; HPA scale-up at once, scale-down
  after 300 s; a **replica cap** (`maxReplicaCount`) equal to the pool sized
  for the peak, so the loop never spends more than the static pool would.
- **When blind, hold the cap**: KEDA `fallback` after 3 failed reads
  holds `maxReplicaCount` replicas. Missing the SLO costs more than a few
  minutes of extra GPUs; the burn-rate alerts of the soak still fire.
- **Not on latency** (3): a latency trigger reacts after the SLO is already
  being missed, and on the simulator used on kind it cannot even see
  queueing (its TTFT histogram starts after the queue). Latency stays the
  SLO and the alert, not the control signal.
- **DCGM as a path, not yet a trigger** (4): the GPU signal reaches the loop
  with the pod mapping (H7), so it can be added as a second trigger, but
  whether GPU utilisation says anything about capacity for vLLM, which
  keeps the GPU busy at any batch and reserves 90 % of its memory at start,
  is measured on a real L4 (R4) before it is used.
- **EPP signals (2) recorded, not used**: the same information, averaged;
  worth switching to when the number of model pods makes per-pod scraping
  costly.

## Consequences

- One `ScaledObject` per pool next to its InferencePool; the pool needs no
  change when a replica is added (selector) or removed (EPP drops it when it
  is no longer Ready).
- The loop still flaps (0-4 times per 45 minutes at every target): 300 s
  of scale-down stabilisation is shorter than this trace's swings. A
  longer window trades replica-seconds for stability and is not measured
  here.
- The margin is thin: the operating point used 61 % of the budget in one
  job, and the next step up misses it 5-6 times over. A pool that cannot
  afford that margin runs at the in-flight at C1 (0 misses, 17-19 % saving).
- A replica takes its cold start (90 s simulated, 101 s on an L4) before it
  helps: the target must leave headroom for that time, and run 1 shows what
  happens when it does not.
- With fallback, an outage of Prometheus costs up to the static pool for its
  length, never an SLO miss caused by a frozen count.
- On EKS the same ScaledObject targets the operator's `FleetService` scale
  subresource (step 6b), with Karpenter adding node time to the cold start:
  that number is not in this ADR.

## Alternatives considered

- **Fixed pool sized for the peak**: simplest, no blind spot; the `fixed`
  arm is its cost (H3).
- **HPA on CPU or memory**: meaningless for a GPU server whose CPU is idle
  and whose memory is reserved at start.
- **Knative/KPA concurrency autoscaling**: needs Knative Serving's activator
  in the data path; the EPP already owns the data path (ADR 0005).
- **Scale to zero**: a 90-101 s cold start makes the first request after
  idle miss any interactive SLO; out of scope, minimum 1.
