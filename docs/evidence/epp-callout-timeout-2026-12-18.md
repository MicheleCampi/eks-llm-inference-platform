# F1 explained: EPP queue wait vs agentgateway's 10 s policy-call timeout (2026-12-18)

Protocol and hypotheses: [experiments/epp-callout-timeout/README.md](../../experiments/epp-callout-timeout/README.md),
written before any run (platform-notes D-0226). Finding it explains: F1 of
[failure-scenarios-2026-12-17.md](failure-scenarios-2026-12-17.md) ([ADR 0007](../adr/0007-declared-failure-behaviour.md)).
Zero cloud cost: GitHub-hosted runners and a local build.

## Result

**F1 is configuration, not a defect of the EPP or of agentgateway v1.8.1.**
agentgateway gives every policy call without a timeout of its own a 10 s
fallback until the callee's first gRPC response headers; the EPP sends none
while a request waits in its queue. Any queue wait over 10 s ends at 10.00 s
as 500 "external processing failed", whatever the TTL; the EPP then sees a
cancelled stream and logs nothing. R3's TTL was 10 s, which hid the cause. An
`AgentgatewayPolicy` with `backend.http.requestTimeout` on the EPP Service
(attachable since agentgateway #4157, v1.8.0, issue #4146) restores the
EPP's own answers and keeps FailOpen.

## Runs

| Run | Head | Runner CPU |
|---|---|---|
| [50374095415](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/50374095415) | 921c35f | Intel Xeon Platinum 8573C, 4 CPUs |
| [50376106392](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/50376106392) | f0a6498 | AMD EPYC 9V45, 4 CPUs |

Same protocol in both (the second head only drops a key agentgateway had
written into `local/agentgateway.yaml`; nothing on the kind path changed).
agentgateway `v1.8.1@sha256:d6298255...`, EPP `v1.1.0@sha256:66cac0fb...`,
policy Accepted 6 s after apply in both.

## Verdicts

| # | Hypothesis | Run 1 | Run 2 | Verdict |
|---|---|---|---|---|
| H1 | TTL 30 s, no policy: every request waiting > 10 s is 500 at 10.0 +- 0.5 s, 0 x 429, EPP logs 0 refusals | 2 x 200 (7.3, 14.5 s), **6 x 500 at 10.00 s**, EPP 0 | same: 2 x 200, 6 x 500 at 10.00 s, EPP 0 | **holds** |
| H2 | TTL 30 s + policy: 0 x 500, >= 4 x 200, the rest 429 at 30 +- 1 s | 5 x 200 (up to 36.2 s), 3 x 429 at 30.11-30.21 s | 5 x 200 (up to 36.1 s), 3 x 429 at 30.72-30.82 s | **holds** |
| H3 | TTL 5 s, no policy: requests waiting past 5 s are 429 at 5 +- 0.5 s, 0 x 500 | 1 x 200, 7 x 429 at **5.05-6.00 s**, 0 x 500 | 1 x 200, 7 x 429 at **5.41-5.71 s**, 0 x 500 | **refuted** (timing only) |
| H4 | policy on, EPP at 0 replicas: 4/4 x 200 | 4/4 in 0.07 s | 4/4 in 0.06 s | **holds** |

H3 is refuted on its timing margin, not on the mechanism: every refusal was
the EPP's 429 ("request timed out in queue: request evicted ..."), none a
500. The 429s leave late by up to 1.0 s, and in each run the whole burst left
together (times fall by 50 ms per position = the client's spacing): the EPP
expires queued requests in sweeps, not at each request's own deadline. The
same lateness shows in H2 (+0.1 to +0.8 s). Not a defect for this platform
(the TTL is a budget, not a deadline promised to a client); a TTL must be set
with about 1 s of slack.

Log counts: the EPP's "Failed to process request" matches the 429s it sent
(7, 3) and is 0 for the 500s; agentgateway logged `failed to initialize
extproc client: ... upstream call timeout` once per 500 (the per-arm counts
in the job log are cumulative over 10 min, so the policy arms repeat the 6 of
the arm before).

## Without Kubernetes

`experiments/epp-callout-timeout/local/repro.sh`: agentgateway v1.8.1 built
from source, a fake endpoint picker that reads the request and answers
ImmediateResponse(429) after DELAY. 3 s and 9 s: 429 at 3.0 and 9.0 s; 10 s
and 12 s: 500 at 10.0 s, the fake EPP seeing its stream cancelled at 10.0 s.
The same binary with the EPP as a named backend carrying
`policies.http.requestTimeout: 60s` answered 429 at 12.0 s.

## Consequences

- ADR 0007 decision 2 stands: R3's reason for not adopting flow control was
  also that interactive missed the SLO at 3x capacity with it (43 %). What
  changes is the condition attached to it: flow control behind agentgateway
  needs the policy on the EPP Service, with `requestTimeout` above the longest
  TTL (`experiments/epp-callout-timeout/manifests/epp-request-timeout.yaml`).
- Upstream: the llm-d-router-gateway chart renders provider resources for
  GKE (whose `backendTimeoutSec` has the same purpose) and Istio, nothing for
  agentgateway, and llm-d guides combine `provider.name=agentgateway` with
  flow-control TTLs up to 9000 s. A chart change and an issue are prepared
  (platform-notes D-0226), not published.
