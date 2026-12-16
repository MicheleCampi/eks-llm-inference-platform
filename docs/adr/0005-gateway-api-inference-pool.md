# ADR 0005: From the standalone router to Gateway API + InferencePool

- Status: **accepted** (2026-12-16, Michele, platform-notes D-0223), proposed
  the same day (ROADMAP R1, D-0220/D-0222)
- Evidence: [inference-gateway-2026-12-16](../evidence/inference-gateway-2026-12-16.md),
  three runs. Run 1: H1, H3-H7 hold, H2 refuted on its 2x-Service leg (1.96x;
  parity with standalone held, 0.042). Runs 2 and 3 (amendment 1): all hold,
  H2 0.003 / 2.09x and 0.013 / 2.04x, 0 of 4800 requests bypassed the EPP.
  The pre-registered rule asked for H1, H2, H3, H5 holding; with H2 refuted
  once and replicated twice, acceptance was Michele's decision (README,
  amendment 1), recorded as such
- Relates to: [ADR 0002](0002-own-operator-or-kserve.md) (own operator, llm-d
  as the router), [ADR 0003](0003-canary-rollout-tool.md) (canary split
  "needs the Gateway API plugin of Argo Rollouts or the llm-d router")

## Context

The platform routes inference with llm-d-router's **standalone** chart: the
endpoint picker (EPP) and an Envoy sidecar in one pod, model servers chosen by
a label selector. It was the right first step: no CRDs, one Helm release, and
it carried the prefix-routing, keep-alive and scorer-parity evidence
(2026-11-23 to 2026-12-04) and two upstream fixes.

Three things it does not give:

1. **The standard API.** In llm-d's well-lit paths, GKE Inference Gateway and
   the Gateway API Inference Extension (GAIE), a client reaches the model
   through a `Gateway` and an `HTTPRoute` whose backend is an
   **`InferencePool`** (`inference.networking.k8s.io/v1`, GA since GAIE
   v1.0); the pool's `endpointPickerRef` names the EPP. That is what job
   descriptions and reviewers mean by "inference gateway".
2. **Many models behind one entry point.** One standalone release is one
   proxy for one pool. N models mean N entry points and N certificates,
   policies and load balancers.
3. **A data path that survives the EPP.** In the sidecar layout the proxy
   dies with the EPP pod. GAIE defines `failureMode` (FailOpen/FailClose) on
   the pool, applied by a Gateway that runs apart from the EPP.

## Options

### Shape

| Option | Standard API | Many pools, one entry | EPP outage | Cost to adopt |
|---|---|---|---|---|
| **Standalone, Envoy sidecar** (today) | no (label selector) | no | traffic stops with the EPP pod | none |
| Standalone, proxy as a separate Service (`router.proxy.mode=service`, llm-d-router v1.1.0) | no | no | proxy fails open | a values change |
| **Gateway API + InferencePool** (`llm-d-router-gateway` chart) | yes (Gateway API v1.7, GAIE v1.6) | yes, one HTTPRoute per pool | per pool: FailOpen or FailClose | Gateway API and GAIE CRDs, a Gateway implementation |

### Gateway implementation (for EKS and kind; GKE has its own, below)

Read 2026-12-16 from GAIE's own list of conformant implementations
(`site-src/implementations/gateways.md`, conformance reports on `main`) and
the projects' releases.

| Implementation | GAIE Gateway-profile conformance | Footprint | Notes |
|---|---|---|---|
| **agentgateway** v1.8.1 | **v1.6** (report for v1.6.0, 14/14 core tests) | one controller, one proxy Deployment per Gateway; Rust data plane | go.mod pins exactly Gateway API v1.7.0 and GAIE v1.6.2 (the current releases); images cosign-signed by its release workflow; GAIE lists it for llm-d infrastructure (llm-d-infra); also an AI gateway (LLM, MCP, A2A), a later option for the platform's tenants |
| NGINX Gateway Fabric | v1.6 | controller + NGINX data plane | conformant; the team knows Envoy, not NGINX, from the standalone router |
| Istio 1.32 | v1.5 (last report, on Istio 1.30.1) | istiod; a mesh if used as such | conformant one minor behind; worth it only if the platform adopts a mesh (it has none) |
| kgateway v2.5 | last listed for GAIE v1.0.2 | Envoy | llm-d-router's DEVELOPMENT.md still uses it for dev; its inference data plane moved to agentgateway |
| Envoy Gateway v1.10 | not in GAIE's list | Envoy | no current conformance claim for InferencePool |
| AWS Load Balancer Controller | no InferencePool support | ALB/NLB | the L4 in front of the Gateway on EKS, not the Gateway |

GKE has **GKE Inference Gateway** (managed; llm-d-router's GKE example uses
the `gke-l7-regional-external-managed` class): the same `InferencePool` and `HTTPRoute`, the chart's
`provider.name: gke` (it adds the health check and backend policy). Nothing
to run there.

## Decision

1. **Gateway API + InferencePool** for every served model: the
   `llm-d-router-gateway` chart (same EPP image and plugin configuration as
   today) creates the pool and its HTTPRoute; one `Gateway` per environment
   serves all pools. The standalone chart stays for single-model kind
   experiments that compare with past evidence.
2. **agentgateway** as the Gateway implementation on EKS and kind: the only
   implementation conformant to the current GAIE minor that is also built
   against the current Gateway API release, light (no mesh), signed images.
   **GKE Inference Gateway** on GKE. The resources the teams write
   (`InferencePool`, `HTTPRoute`) are the same on both clouds; only the
   `gatewayClassName` and the chart's `provider` differ.
3. **failureMode per pool, FailOpen by default.** FailClose where routing to
   an arbitrary replica is wrong, not just slower: LoRA adapters loaded on
   some replicas only, prefill/decode disaggregation; and **only with the
   EPP in high availability**. Measured (H5, H6): in FailOpen a 72 s EPP
   outage served every request; in FailClose it refused every request for
   the whole 72 s, because the EPP stops answering as soon as it begins its
   ~36 s graceful shutdown, and the chart's EPP uses `Recreate`: with one
   replica, every EPP rollout would be an outage of the pool.
4. **Standard channel only** of Gateway API: no experimental CRDs in the
   clusters.

## Consequences

- **CRDs to own**: Gateway API v1.7.0 standard, GAIE v1.6.2, agentgateway's
  own (`agentgateway.dev`, v1alpha1). Upgrades of all three move together
  with agentgateway's go.mod; GAIE's deprecation policy drops implementations
  that skip two minors of conformance reports, so "still listed" is a check
  at each upgrade.
- **Non-standard, declared:** the kind Gateway uses an
  `AgentgatewayParameters` (v1alpha1, implementation-specific) only to pin
  the proxy image by digest, size it and make its Service ClusterIP. On EKS
  the Gateway's Service is a LoadBalancer reconciled by the AWS Load Balancer
  Controller (NLB), not a ClusterIP.
- **Alerting**: in FailClose agentgateway answers `500 external processing
  failed`, not 503; pool alerts count every 5xx.
- **EPP channel**: the Gateway calls the EPP over TLS without verifying its
  certificate, as GAIE specifies for `endpointPickerRef` (agentgateway
  hard-codes it). The control is a NetworkPolicy allowing only the Gateway's
  pods to reach the EPP's ext-proc port: to add with the EKS change.
- **The operator does not change.** The InferencePool selects the
  operator's pods by label; the EPP only routes to Ready pods, so the
  operator's "Ready means warm" keeps holding behind the Gateway. Whether the
  operator should own an InferencePool per `VllmService` is a later
  question, after the EKS change.
- **Canary (ADR 0003):** weighted `backendRefs` to two InferencePools in one
  HTTPRoute (GAIE conformance `GatewayWeightedAcrossTwoInferencePools`) give
  finer canary steps than the ratio of pods; Argo Rollouts' Gateway API
  plugin can drive the weights. Not adopted here.
- **Not in this step:** the EKS GitOps change (Gateway, pools, NLB,
  NetworkPolicy), the Body-Based Router (sets the model header from the
  request body), EPP high availability. They come with the first live that
  uses the Gateway (R4), once this ADR is accepted.
- **The soak** (Hetzner host, until 2026-12-25) keeps the standalone router
  it started with: no change to a running soak.
