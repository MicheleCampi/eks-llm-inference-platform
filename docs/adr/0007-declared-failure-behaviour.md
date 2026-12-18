# ADR 0007: What the platform does when something breaks, declared

- Status: **accepted** (2026-12-18, ROADMAP R3, platform-notes D-0225);
  measured by [experiments/failure-scenarios](../../experiments/failure-scenarios/README.md)
- Evidence: [failure-scenarios-2026-12-17](../evidence/failure-scenarios-2026-12-17.md),
  two runs of two jobs plus the bridge e2e twice: 17 of 20 pre-registered
  hypotheses hold; H2a, H2b and H4c refuted
- Relates to: [ADR 0005](0005-gateway-api-inference-pool.md) (Gateway +
  InferencePool + EPP), [ADR 0006](0006-autoscaling-signals.md) (the loop,
  its fallback), live A-033 on gke (Xid to eviction on a real L4, D-0221),
  model-promotion-bridge v0.4.0 (rollback), experiments/finops-guardrail
  (flow control behind the standalone router)

## Context

The reference architecture (D-0220) names six failures the platform must
answer: a burst, more load than the pool can serve, a GPU lost, its own
monitoring down, a bad model promoted, a paid session left running. R4 and R5
put them on one or two L4s for money. This ADR fixes, before those lives,
what the platform does in each, from a dry run on kind that kept every
threshold written in advance.

## Decision

1. **Burst: the loop of ADR 0006, as accepted.** A 3 x C1 step costs the
   cold start (about half the requests of the first 240 s out of SLO) and
   nothing after; overload shows as latency, never as errors.
2. **Capacity exhausted: the declared answer through this Gateway is the
   immediate 429 of the EPP's default admission** (priority < 0 refused when
   the pool is saturated, with `x-llm-d-request-dropped-reason`). Traffic
   that may be refused is marked with a negative-priority InferenceObjective.
   **Flow control (queueing in the EPP with a TTL) is not adopted on the
   agentgateway path** until finding F1 is explained: its queued refusals
   reach the client as 500 "external processing failed", not 429. Neither
   configuration keeps interactive traffic inside the SLO at 3x capacity
   (4 % and 43 % good): above capacity the answer is more replicas (the
   loop's cap) or refusing earlier, not a queue.
3. **GPU lost: an SLO-bearing pool runs N+1.** With a warm spare an evicted
   replica cost no request; without one the pool has no endpoint for one cold
   start (93 s on kind, ~101 s on an L4) and refuses in milliseconds with 503
   (fail fast, a code the client can retry on). The page is
   `GPUXidError` (any Xid, no `for`), which fired 4-7 s after the injection.
   The eviction itself is the gke remediator's NoExecute rule (A-033).
4. **Telemetry is off the request path, and its pipeline gets a collector.**
   With Prometheus and the trace backend down for 180 s nothing changed for
   clients. Traces of the outage are lost, and the EPP's exporter took up to
   over a minute to reconnect after the backend returned. From R4 the gateway
   and the EPP export to an OpenTelemetry Collector in the cluster (always
   reachable, its own queue), which forwards out; the backend's outages stop
   reaching the exporters. KEDA's fallback when Prometheus is gone stays as
   ADR 0006 decided.
5. **Bad model: the bridge.** A tampered revision never serves; a rollback is
   moving the alias back, 0 failed requests, 218-493 s on CPU.
6. **Every paid session has a watchdog for its deadline**, started at T0 on a
   host that outlives the session (optim-dev), never in the cluster it
   deletes: `experiments/failure-scenarios/deadline.sh` with the runbook's
   targeted destroy and the gcloud inventory. It started 0.2-0.4 s after the
   deadline and is idempotent. The human stop rules of the runbooks stay; the
   watchdog is the last one.

## Consequences

- R4 runbook: S1, S3 (with and without N+1, where quota allows), S4 and S6
  are re-run on the L4 with these thresholds; S2 only with the default
  admission.
- Open: the EPP exporter's reconnect (moot behind a collector, measured
  again in R4).
- F1 explained 2026-12-18 (D-0226,
  [evidence](../evidence/epp-callout-timeout-2026-12-18.md)): agentgateway's
  10 s fallback timeout on policy calls, not the EPP. The decision above does
  not change; flow control behind agentgateway, if adopted later, needs an
  `AgentgatewayPolicy` with `backend.http.requestTimeout` on the EPP Service
  above the longest TTL.
- N+1 costs one replica per pool all the time: on an L4 about 0.64 EUR/h. That
  is the price of "a lost GPU costs no request"; a pool without it declares
  "one cold start of 503s" instead.

## Alternatives considered

- **Flow control as the overload answer** (finops-guardrail's design): on the
  standalone router its 429s held (D-0170 line); behind agentgateway they
  became 500s (F1), and interactive still missed the SLO. Kept for later, not
  adopted.
- **Retries in the gateway for the no-spare outage**: would turn 3 ms 503s
  into requests that wait for a 93 s cold start; a client with a deadline
  prefers the fast refusal.
- **Trace export straight to an external backend** (as on kind): every backend
  outage would reach the EPP's exporter, whose reconnect lag this run showed.
