# Disaster recovery drill: rebuild from Git on kind (2026-12-05)

ROADMAP step DR (platform-notes D-0198), protocol and hypotheses in
[ADR 0004](../adr/0004-disaster-recovery.md), written and committed
(c65f3ef) before the run. Script `tests/dr-rebuild/run.sh`, workflow
`dr-rebuild.yml`, run [47565559926](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/47565559926),
jobs 145816407358, 145816407039, 145816407328, three cold GitHub-hosted
runners (4 vCPU, 15 GiB), cost 0 EUR.

Scenario: the cluster is lost, Git and the models bucket survive. Inputs:
Git at c65f3ef (root app; apps pinned at v2.8.0, operator v0.20.0) and an
S3 bucket (SeaweedFS on the runner) holding Qwen2.5-0.5B-Instruct at Hub
commit 7ae5576. No backup of any cluster is read.

## Result

| Phase (s) | rep 1 (AMD EPYC 9V74) | rep 2 (Xeon 8573C) | rep 3 (Xeon 8370C) |
|---|---|---|---|
| cluster (kind create) | 45 | 44 | 38 |
| Argo CD (install, controllers ready) | 36 | 26 | 24 |
| platform (root app to Kyverno, policies, operator Healthy) | 104 | 113 | 124 |
| model (apply to pod Ready, image pull included) | 121 | 112 | 111 |
| first 200 (Ready to first HTTP 200 through the Service) | 4 | 3 | 4 |
| **RTO kind (empty to first 200)** | **310** | **298** | **301** |
| bucket staged again from the Hub (bucket-lost scenario, outside the RTO) | 11 | 12 | 9 |

| # | Hypothesis (ADR 0004) | Verdict |
|---|---|---|
| H1 | one script, no manual step, no backup, to the first HTTP 200 | **holds**, 3 of 3 |
| H2 | RTO kind <= 900 s | **holds**: 298-310 s, about a third of the objective |
| H3 | weights from the bucket with the Hub off | **holds**, 3 of 3: "Loading safetensors using Runai Model Streamer ... 290/290", model loading 4.36 s (rep 1), no Hub host in the log |
| H4 | max / min of the 3 RTOs <= 1.3 | **holds**: 310 / 298 = 1.04 |

## Reading

- The GitOps and serving half of a rebuild takes about **5 minutes** on a
  runner, split evenly between the platform (Argo CD waves: Kyverno, its
  policies, then the operator) and the model (image pull and start); the
  weights themselves load in ~4 s.
- On EKS the same half took ~8 min 40 s plus ~2 min 45 s in A-030, and the
  infrastructure apply 11 min 37 s: the remaining distance to a fast EKS
  rebuild is the apply and the manual steps between phases (~8 min in
  A-030), not the GitOps path. The objective stays 45 min on EKS; the next
  cut is a bootstrap that starts by itself after the apply (ADR 0004,
  decision 4).

## Limits (declared before the data)

- kind is not EKS: no EC2 launch, no Karpenter, no node drift, no ECR or
  Docker Hub pull through a NAT; EKS numbers come from live timelines, not
  from this drill.
- One replica, not two; the first 200 goes through a port-forward to the
  Service, not kube-proxy.
- Apps that cannot be healthy on kind (Karpenter's controller needs AWS,
  monitoring CRDs) were not waited on; the serving path (Kyverno, policies,
  operator, model) was.
- The bucket's re-stage time is from the Hub to a local server on the
  runner, not to S3 in eu-west-1.
