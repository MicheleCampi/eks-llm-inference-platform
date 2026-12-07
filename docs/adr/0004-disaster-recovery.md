# ADR 0004: Disaster recovery: rebuild from Git, RTO and RPO

- Status: accepted (2026-12-05, ROADMAP step DR, platform-notes D-0198);
  drill evidence: [dr-rebuild-2026-12-05.md](../evidence/dr-rebuild-2026-12-05.md),
  H1-H4 hold, 298-310 s from empty to first HTTP 200 on kind
- Related: [ADR 0001](0001-ecs-or-eks.md) (single region, cost first),
  [live A-030](../evidence/live-a030-2026-12-05.md) (rebuild timings),
  [compliance map](../compliance-map.md) (A1.2, A.5.30)

## Context

The interview question this answers is "the cluster is gone: how long until
you serve again, and what do you lose?". Every live session already
rebuilds the platform from nothing and destroys it, so the path is
exercised, but no objective was written and no time was measured as a
recovery time. This ADR writes both, before the drill's data.

## What holds state, and its recovery point

| State | Where | If lost | RPO |
|---|---|---|---|
| Infrastructure (VPC, EKS, node groups, IAM, add-ons) | Terraform in Git, protected `main`, signed tags | `apply.yml` at the release tag | 0: nothing lives only in the cluster |
| Platform and workloads (Argo CD, Kyverno, policies, operator, NodePools, tenants) | `gitops/` in Git, pinned by tag and digest | the root app re-syncs it | 0 |
| Terraform state | S3 `michele-tfstate-eks-llm`, versioned, lockfile | previous object version | last apply; a lost state is re-imported, never hand-edited |
| Model weights | S3 `michele-eks-llm-models`, versioned, one prefix per Hub commit sha (A-029) | previous object version; or stage the same sha again from the Hub (`models-stage`) | 0 for a pinned revision |
| Serving state (KV cache, in-flight requests) | pod memory | not recovered | requests in flight at the loss fail; clients retry (D-0192) |
| Metrics, alerts, dashboards | Grafana Cloud, outside AWS; rules and dashboards as code (`observability/terraform`) | re-apply | history kept outside the failed cluster |
| Secrets (Grafana write token, alert email) | GitHub environments; the in-cluster copy is created at bootstrap | re-created by the bootstrap step | 0, but a manual step today |

No cluster backup (Velero, etcd snapshot) is taken, on purpose: there is no
state in the cluster that Git or the buckets do not hold, and a restore of
old objects would compete with Argo CD. If a stateful workload arrives, this
ADR is revised first.

## Recovery time: what the lives already show

From the timelines of the evidence (not a drill: the clock was not the goal):

| Live | Apply approved to infrastructure ready | GitOps bootstrap to 12/12 Healthy | Model applied to Ready | Approval to serving |
|---|---|---|---|---|
| A-030 (v2.7.0, weights from S3) | 16:57:16-17:08:53, 11 min 37 s | 17:15-17:23:38, ~8 min 40 s (started by hand) | 17:25:28 to ~17:28, ~2 min 45 s | **~31 min**, ~8 min of it human gaps between steps |
| A-027 (v2.4.3, weights from the Hub) | from 10:46:08 | | | 2 replicas Ready 11:33:40, ~47 min |

## Decision

1. **Scope: the cluster is lost, the region and the account are not.**
   Recovery is a rebuild from Git at the last release tag plus the
   surviving buckets. Region loss and account compromise are **not
   covered** (multi-region excluded for cost, D-0179; the buckets live in
   the same account and region): declared, with the trigger to revisit it
   (a role or a customer that needs it).
2. **Objectives:** RTO **45 min** from the decision to rebuild to the first
   HTTP 200 of the model on EKS (A-030 did it in ~31 min with human gaps);
   RPO **0** for configuration and pinned weights; in-flight requests are
   lost and retried by clients.
3. **A drill that runs by itself:** `tests/dr-rebuild` rebuilds the GitOps
   and serving half on kind, from Git and an S3 bucket only, and times each
   phase to the first HTTP 200; monthly, on every release tag, and on
   demand (`.github/workflows/dr-rebuild.yml`). The infrastructure half is
   timed in every live session (`apply.yml` start and end).
4. **Manual steps are named, so they can be removed:** the apply approval
   (kept: it is the change control), the GitOps bootstrap commands
   (`live.md` section 3) and the Grafana secret. Automating the bootstrap
   after a successful apply is the next cut of the RTO.

## Drill protocol (written before the data, 2026-12-05)

Three cold runs per workflow run, each on its own GitHub-hosted runner
(`ubuntu-24.04`), root app at the commit under test, weights staged in a
local S3 server before the clock starts (the bucket survives).

| # | Hypothesis | Holds if |
|---|---|---|
| H1 | One script rebuilds from an empty cluster to a model answering HTTP 200, with no manual step and no backup of the old cluster | the run reaches the first 200 |
| H2 | The GitOps and serving half fits in 15 min on a runner | RTO kind (cluster create to first 200) <= 900 s in each run |
| H3 | The model reads its weights from the bucket with the Hub off | the vLLM log shows the streamer and no Hub host |
| H4 | The time is reproducible enough to plan on | max / min of the 3 RTOs <= 1.3 |

Recorded per run: the five phases (cluster, Argo CD, platform, model,
first 200) and the time to stage the bucket again from the Hub (the
bucket-lost scenario, outside the RTO). Limits declared before the data:
kind is not EKS (no EC2, no Karpenter launch, no image pull from ECR
Public over a NAT); one replica, not two; the first 200 goes through a
port-forward to the Service, not through kube-proxy. A refuted hypothesis
is recorded as refuted, and the objective is not moved to fit it.

## Consequences

- "How do you recover?" gets a number and a link, and a drill that fails
  loudly if a change breaks the rebuild.
- The EKS RTO stays an objective backed by live timings, not a drill: a
  timed rebuild on EKS costs a live session, and goes into the next one
  that has a BUDGET line anyway.

## Postscript 2026-12-06: the bootstrap is one command

The cut named in decision 4 is done: `scripts/bootstrap-gitops.sh` installs
Argo CD, the projects and the root app at a release tag, labels the session
(`--eks`), waits for the platform and, with `--model`, applies the model and
waits for its first HTTP 200, timing each phase. `tests/dr-rebuild/run.sh`
now calls it after `kind create`, so the monthly drill proves the path a live
session takes. Manual steps left: the apply approval (change control), the
one command, and the Grafana secret (off the RTO path). The EKS RTO is timed
in live session A-031 (`docs/runbooks/live-a031.md`).


## Postscript 2026-12-06 (evening): the drill caught a release that could not rebuild

The v2.9.0 tag drill (run 47693084396) stopped at the policies app on all
three runners: `require-signed-model` (D-0204) reports on VllmServices, the
Kyverno reports controller had no read access to them, the policy stayed
`ready=false`, Argo CD held the operator behind a Degraded app. #130's drill
had not seen it because its Applications were still pinned to v2.8.0, which
lacks the policy. Fixed in v2.9.1 with an aggregated read-only ClusterRole
(`gitops/policies/kyverno-reports-custom-resources.yaml`); `tests/provenance`
now checks that every policy is ready on a cluster without the operator's
CRDs, on every policy change. Its first run found the same gap on
`karpenter-config-from-git` (NodePools, EC2NodeClasses): the same role
covers it. On a release prep PR the drill skips (pins
not tagged yet) and runs in full on the tag push, as bootstrap-order does.

## Postscript 2026-12-07: the EKS RTO measured

Live session A-031 ([evidence](../evidence/live-a031-2026-12-07.md)) rebuilt
v2.9.1 on EKS from nothing to the first HTTP 200 in **21 min 28 s** (one
sample), against the 45 min objective; 19 min 49 s without the two human
waits. The apply is 53 % of it (11 min 22 s), the one-command bootstrap 39 %
(8 min 27 s), the human waits 8 %. The objective stays 45 min: one sample
does not set a new one, and the margin covers a slower region day. The next
cut is the apply, which only a warm standby (a cost decision) would remove.
