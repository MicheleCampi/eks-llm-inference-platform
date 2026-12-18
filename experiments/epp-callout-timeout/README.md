# F1 isolated: EPP queue wait vs agentgateway's policy-call timeout

R3 (experiments/failure-scenarios, ADR 0007) found that with the EPP's flow
control on, every batch request refused after the queue TTL (10 s) reached the
client as **HTTP 500 "external processing failed"** through agentgateway
v1.8.1, never as the EPP's 429, while the EPP's *immediate* 429 and 503 passed
unchanged; the EPP logged its own refusal for 0-1 of 1336 (finding F1, cause
not isolated). This experiment isolates the cause and tests a remedy. Zero
cloud cost (kind on a GitHub-hosted runner; `local/` without Kubernetes).

## Cause, read in the code before the run (D-0226)

- agentgateway sets a **10 s fallback timeout on every policy call** that has
  none of its own, the endpoint-picker ext_proc stream included
  (`crates/agentgateway/src/proxy/httpproxy.rs`, `internal_call_with_policies`:
  `get_or_insert(BackendRequestTimeout(10 s))`). It runs until the callee's
  first gRPC response headers.
- The EPP sends nothing on the stream until it has decided: a request waiting
  in the flow-control queue keeps the stream silent. At 10.0 s agentgateway
  cancels the call (`failed to initialize extproc client: ... upstream call
  timeout`) and answers 500 `ProxyError::ExtProc`.
- The EPP then sees a cancelled stream context: `sendRequestError` returns
  without logging "Failed to process request" (llm-d-router v1.1.0
  `pkg/epp/handlers/server.go`). That is why R3's EPP logged 0-1 refusals.
- R3's TTL was 10 s too: the two coincided. A TTL under 10 s gives the EPP's
  429; any queue wait over 10 s gives the gateway's 500, whatever the TTL.
- Reported upstream as agentgateway issue #4146 (Oct 2026); PR #4157 (v1.8.0)
  makes the EPP Service a policy target through the InferencePool's
  `endpointPickerRef`, so an `AgentgatewayPolicy` with
  `backend.http.requestTimeout` on the EPP Service overrides the 10 s. Our
  bench never set it.

`local/repro.sh` (agentgateway built from source + a fake EPP that answers
429 after DELAY): 3 s, 9 s -> 429; 10 s, 12 s -> 500 at 10.0 s (run
2026-12-18). The same binary with the EPP as a named backend carrying
`policies.http.requestTimeout: 60s` answers 429 at 12.0 s.

## Bench

R1's bench (`../inference-gateway`: kind, Gateway API v1.7.0 + InferencePool,
agentgateway v1.8.1 by digest, llm-d-router-gateway chart and EPP v1.1.0 by
digest, llm-d-inference-sim v1.2.0) with pool A at **one** replica. EPP config
`values/flowcontrol.yaml`: the chart's default scorers, flow control on,
`concurrency-detector` with 1 in-flight request per replica, one band, TTL per
arm. Burst: N = 8 requests 50 ms apart, each `max_tokens` 1400 with
`ignore_eos` (about 7 s of service at 5 ms per token), so the k-th waits in
the EPP about 7 x k s. One repetition: the mechanism is deterministic, the
margins below are wide.

| arm | TTL | policy on the EPP Service | EPP |
|---|---|---|---|
| ttl5 | 5 s | none | 1 |
| ttl30 | 30 s | none | 1 |
| ttl30-policy | 30 s | `backend.http.requestTimeout: 300s` | 1 |
| failopen-policy | 30 s | same | **0** (FailOpen, the pool's default) |

300 s is the HTTPRoute request timeout of the llm-d-router-gateway chart: the
wait in the EPP is part of the request and never outlives it.

## Hypotheses (pre-registered)

- **H1** (ttl30): every request that waits more than 10 s answers 500
  "external processing failed" at 10.0 +- 0.5 s (at least 3 of 8), none
  answers 429, and the EPP logs 0 "Failed to process request".
- **H2** (ttl30-policy): 0 x 500; at least 4 x 200; every other request is 429
  at 30 +- 1 s.
- **H3** (ttl5): 0 x 500; every request that waits past 5 s is 429 at
  5 +- 0.5 s (at least 3).
- **H4** (failopen-policy): with the policy in place and the EPP at 0
  replicas, 4/4 short requests answer 200 (the policy does not cost FailOpen;
  an early-ack proxy in front of the EPP would, per #4146).

If H1-H3 hold, F1 is configuration (a missing policy), not a bug in the EPP or
in agentgateway v1.8.1, and the platform's backpressure through this Gateway
can be the flow-control queue again (ADR 0007 consequence revisited).

```
bash run.sh up
for a in ttl5 ttl30 ttl30-policy failopen-policy; do bash run.sh arm $a; done
bash run.sh report
```
