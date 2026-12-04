# Live session A-028: operator rollout under probe, then EKS 1.36 -> 1.37

Written 2026-12-03, before the session (ROADMAP 7L and the EKS 1.37 upgrade
of step 15). Budget: BUDGET A-028 (platform-notes), at most **3 h 00 min
from the apply approval**. Steps that are not specific to this session are
in [live.md](live.md), referenced by number.

Two releases, both tagged before the session:

- **v2.5.0** (Kubernetes 1.36): operator v0.19.0 (ADR-0029 of the operator:
  `--shutdown-timeout 5` derived from the grace period, optional
  `cpuPolicy: Exclusive`), the provenance policy of ROADMAP 8b (first time on
  a real cluster), probe latency percentiles in `scripts/gameday-sli.py`.
  The cluster is created from this tag.
- **v2.6.0** (Kubernetes 1.37): control plane 1.37, system node group on the
  1.37 AL2023 release, managed add-ons on their 1.37 defaults, Karpenter
  EC2NodeClass alias unchanged (same AL2023 release date), every app on v2.6.0. Its
  values are read from AWS on the morning of the session (section 0b), never
  guessed. Applied in place on the running cluster: that is the upgrade.
  The model nodes drift as soon as the control plane is on 1.37 (section 0b).

Already checked, 2026-12-03 (no AWS call): EKS supports 1.37 since
2026-10-01 (AWS docs, release calendar; end of standard support
2027-12-01); Karpenter 1.15.x supports 1.37 (karpenter.sh compatibility
matrix), the platform runs 1.15.3. Section 0b confirms 1.37 in eu-west-1.

## Two design choices, written before the data

1. **`cpuPolicy` stays `Shared` on EKS.** On kind, 2 replicas and the surge
   shared 4 vCPU, so `Exclusive` (Guaranteed, own cores) was the fix
   (D-0195). On EKS one replica fills one m7i-flex.large (6Gi of 8GiB), so
   the surge always gets its own node; `Exclusive` there would only cap the
   replica at 1 of its 2 vCPU (CFS quota). The question of 7L is whether the
   operator's update loses nothing and costs no latency on real nodes.
2. **Drift waits for the maintenance window.** NodePool `general` blocks
   `Drifted` disruptions 08:00-18:00 UTC Monday to Friday. The node upgrade
   of v2.6.0 is a drift, so it runs after 18:00 UTC on a weekday (or any
   time on a weekend). The window is not edited for the session: the apply
   time is chosen so the drift step lands after 18:00 UTC (apply at
   16:30 UTC or later on a weekday). If the drift step comes earlier, the
   first observation is that the budget holds the drift (O2).

## Hypotheses (pre-registered)

Windows: **S0** steady state, 10 minutes before the operator update; **R1**
from the update patch to the rollout complete plus 2 minutes; **U1** from
the v2.6.0 apply approval to the apply job's end; **D1** from the control
plane on 1.37 to both model nodes on 1.37 plus 2 minutes (D1 overlaps U1). Probe: one 32-token
completion every 2 s through the Service (tests/gameday/probe.yaml).

- **H1 (7L)**: the operator v0.19.0 rolling update under probe loses no
  request: 0 non-200 in R1, first try 100 %.
- **H2 (7L)**: the update costs no latency: p95 of the probe in R1 at most
  1.25 times p95 in S0 (kind with `Exclusive`: 0.75-1.0 times the baseline
  budget, D-0195).
- **H3 (8b on EKS)**: the operator pod runs the digest Kyverno verified
  (`verify-operator-provenance`, mutateDigest) and is admitted again after
  the system node group is replaced in U1.
- **H4 (step 15, control plane and system nodes)**: 0 non-200 in U1. The
  data path does not use the API server; CoreDNS and the probe itself move
  when the system nodes roll. Probe gaps (no line for more than 5 s) are
  reported separately and never counted as successes.
- **H5 (step 15, model nodes)**: Karpenter replaces both model nodes after
  the control plane upgrade (same alias, new 1.37 image) one at a time (PDB `minAvailable: 1`): 0 non-200 in D1, at
  least one Ready replica in every 15-second sample, both nodes end on
  kubelet v1.37.
- **H6 (gate)**: EKS upgrade insights for 1.37 show no `ERROR` before the
  v2.6.0 dispatch. An `ERROR` is the enterprise stop: G2 not done, recorded.

Observations, no pass/fail: **O1** durations (control plane update, add-ons,
node group roll, drift per node); **O2** a drift held by the maintenance
window, if the clock gets there before 18:00 UTC on a weekday.

## The clock

Printed once when the apply is approved:

    read -rp 'Apply approved at (UTC, HH:MM): ' T; T0=$(date -u -d "today $T" +%s); for s in "model applied by:40" "operator update by:60" "v2.6.0 dispatched by:95" "root app v2.6.0 by:130" "teardown start:150" "destroy dispatched:160" "LIMIT:180"; do printf '%-26s %s UTC\n' "${s%:*}" "$(date -u -d @$((T0 + ${s##*:} * 60)) +%H:%M)"; done

Rules, written before the session:

- Before every new step, compare the clock with the table. A step that
  would start after its time is skipped and recorded as not done; the
  protocol is never shortened to fit (D-0175).
- **Operator update not patched by apply + 1 h 00 min**: H1/H2 not done, go
  to the v2.6.0 gate if its time allows.
- **v2.6.0 not dispatched by apply + 1 h 35 min**: G2 not done, teardown.
- **Root app not on v2.6.0 by apply + 2 h 10 min**: drift not done (H5).
- **Teardown starts at apply + 2 h 30 min whatever is running**, with one
  exception: a running Terraform apply is never cancelled (state lock and a
  half-upgraded control plane cost more than the minutes); the teardown
  starts when it ends, and the overrun is recorded.
- The plan of v2.6.0 must show only in-place updates: **any destroy or
  replace in its plan summary means no approval**, G2 not done.
- The agent sets reminders in the thread at apply + 1 h 35 min,
  + 2 h 15 min, + 2 h 30 min and + 3 h 00 min.

Expected timeline:

| From apply | Step |
|---|---|
| + 40 min | platform up on v2.5.0, model applied (sections 1-4 and 5) |
| + 45 | 2 replicas Ready on 2 nodes, probe and probe collector started |
| + 55 | S0 done (10 min), insights read, operator update patched |
| + 75 | rollout complete (2 surges: node, image pull, model load) |
| + 85 | v2.6.0 dispatched and approved |
| + 120 | apply done: control plane 1.37 (~10-15 min), add-ons, system nodes rolled |
| + 125 | root app on v2.6.0, drift starts (after 18:00 UTC on a weekday) |
| + 145 | both model nodes on 1.37 |
| + 150 | teardown; destroy dispatched by + 160 |

## 0. Before (nodes off)

- `git -C ~/eks fetch --tags && git -C ~/eks checkout main && git -C ~/eks pull`; `kubectl version --client` (1.36 or 1.37: within one minor of both control planes); `python3 -c 'import yaml'`.
- Prices read again (BUDGET rule 2); rest of [live.md](live.md) section 0.
- A Grafana Cloud access policy for this session (`eks-a028`, scope
  `metrics:write`, expiry 1 day), made just before section 4.

## 0b. The morning of the session: values of v2.6.0 (read-only)

One read-only command; its output goes in the v2.6.0 pull request. It checks
that the add-on versions pinned now are compatible with 1.37, so they stay:
a new version would need its configuration schema in `ci/schemas/` first.

    aws --region eu-west-1 eks describe-cluster-versions --cluster-versions 1.37 --query 'clusterVersions[].[clusterVersion,versionStatus,releaseDate]' --output text && aws --region eu-west-1 ssm get-parameter --name /aws/service/eks/optimized-ami/1.37/amazon-linux-2023/x86_64/standard/recommended/release_version --query Parameter.Value --output text && for p in vpc-cni:v1.22.4-eksbuild.14 metrics-server:v0.9.1-eksbuild.1 eks-pod-identity-agent:v1.4.1-eksbuild.3; do a=${p%%:*}; v=${p#*:}; echo "$a $v compatibile 1.37: [$(aws --region eu-west-1 eks describe-addon-versions --kubernetes-version 1.37 --addon-name $a --query "addons[0].addonVersions[?addonVersion=='$v'].addonVersion" --output text)]"; done

Read 2026-12-04 17:59Z: `1.37 STANDARD_SUPPORT 2026-10-01`, release
`1.37.1-20261119`, the three pinned add-ons compatible with 1.37. v2.6.0
changes `main.tf` (`kubernetes_version`), the node group (`version` from the
cluster, `release_version` 1.37.1-20261119) and every `targetRevision`. The
AL2023 release date is the one already pinned (alias `al2023@v20261119`), so
the EC2NodeClass does not change: Karpenter resolves the same alias to the
1.37 image as soon as the control plane is on 1.37, and the model nodes
drift from that moment, inside U1, not at the root app (section 8).
Release order: merge v2.5.0, tag; merge v2.6.0, tag; both before the apply.

## 1-4. Apply v2.5.0, GitOps, Grafana secret (target: apply + 40 min)

[live.md](live.md) sections 1 to 4 with `--ref v2.5.0` and
`-f session=A-028`. Then the clock command above. Record, one command:

    kubectl -n argocd get applications && kubectl get ec2nodeclass -o custom-columns=NAME:.metadata.name,SESSION:.spec.tags.Session && kubectl -n vllm-operator-system get pods -o jsonpath='{range .items[*]}{.metadata.name} {.spec.containers[0].image}{"\n"}{end}'

Expected: every application Synced/Healthy, `Session` A-028 on both
EC2NodeClasses, the operator image written as `...@sha256:...` (H3, first
read).

## 5. Model, probe and the collector (apply + 40 to + 55 min)

Each line is one command; the operator writes the UTC time of each.

    cd ~/eks && kubectl apply -f tests/gameday/model.yaml && until [ "$(kubectl -n inference-test get pods -l app=qwen-0-5b-cpu --no-headers 2>/dev/null | grep -c ' 1/1 ')" = 2 ]; do echo "$(date -u +%T) $(kubectl -n inference-test get pods -l app=qwen-0-5b-cpu --no-headers 2>/dev/null | awk '{print $2}' | paste -sd' ')"; sleep 15; done && kubectl -n inference-test get pods -o wide && kubectl apply -f tests/gameday/probe.yaml

The probe pod moves when the system nodes roll (U1), and `kubectl logs`
keeps only the current pod. A collector under nohup appends the last
150 s of every probe pod each minute; duplicates are removed at the end
(`sort -u`), so an SSH drop or a moved pod loses nothing:

    nohup sh -c 'while :; do kubectl -n inference-test logs -l app=probe --since=150s --tail=-1 >> ~/a028-probe-raw.jsonl 2>> ~/a028-probe.err; sleep 60; done' > /dev/null 2>&1 & echo "collector pid $! at $(date -u +%T)Z"

Then 10 minutes of S0. Meanwhile, the gate H6 (read-only):

    aws --region eu-west-1 eks list-insights --cluster-name llm-inference --filter kubernetesVersions=1.37 --query 'insights[].[name,insightStatus.status]' --output table

## 6. G1: the operator update under probe (by apply + 1 h 00 min)

A change of the pod template the operator owns (one env var more, the KV
cache variable kept): the Deployment rolls with maxSurge 1,
maxUnavailable 0, preStop 110 s, then `--shutdown-timeout 5`.

    cd ~/eks && kubectl -n inference-test patch vllmservice qwen-0-5b-cpu --type merge -p '{"spec":{"env":[{"name":"VLLM_CPU_KVCACHE_SPACE","value":"1"},{"name":"A028_ROLLOUT","value":"1"}]}}' && echo "R1 from $(date -u +%FT%TZ)" && kubectl -n inference-test rollout status deploy/qwen-0-5b-cpu --timeout=30m && echo "rollout complete $(date -u +%FT%TZ)" && kubectl -n inference-test get pods -o wide

R1 ends 2 minutes after `rollout complete`. If the operator names the
Deployment differently, `kubectl -n inference-test get deploy` first.

## 7. G2: v2.6.0 in place (dispatch by apply + 1 h 35 min)

Only if H6 shows no `ERROR`. Dispatch, then read the plan summary before
approving: only `to change`, **0 to add is fine, 0 to destroy is required**.

    gh workflow run apply.yml --ref v2.6.0 -f session=A-028

U1 starts at the approval. During it, every 30 s, the control plane
version, the nodes and the operator pod:

    for i in $(seq 1 80); do echo "$(date -u +%T) cp=$(aws --region eu-west-1 eks describe-cluster --name llm-inference --query 'cluster.[version,status]' --output text | tr '\t' ' ') nodes=$(kubectl get nodes --no-headers 2>/dev/null | awk '{print $5}' | sort | uniq -c | paste -sd' ') op=$(kubectl -n vllm-operator-system get pods --no-headers 2>/dev/null | awk '{print $3}' | paste -sd' ')"; sleep 30; done

Ctrl-C when the apply job ends. Then H3, second read (the replacement
operator pod, on a new node, still on the verified digest):

    kubectl -n vllm-operator-system get pods -o wide && kubectl -n vllm-operator-system get pods -o jsonpath='{range .items[*]}{.spec.containers[0].image}{"\n"}{end}'

## 8. Drift of the model nodes (from the control plane on 1.37)

The alias does not change, so the drift starts when Karpenter sees the
control plane on 1.37 (during U1), not at the root app. D1 starts at the
first `cp=1.37 ACTIVE` line of section 7. Start this watch in a second step
right after that line (Ctrl-C the section 7 loop first; the apply job goes
on by itself), then put the apps on v2.6.0 (the root app sync is a no-op for
the nodes):

    cd ~/eks && echo "D1 watch from $(date -u +%FT%TZ)" && for i in $(seq 1 120); do echo "$(date -u +%T) ready=$(kubectl -n inference-test get pods -l app=qwen-0-5b-cpu --no-headers | grep -c ' 1/1 ') $(kubectl get nodes --no-headers | awk '{print $1" "$2" "$5}' | paste -sd' ')"; sleep 15; done

Ctrl-C when both general nodes and both system nodes show v1.37 and 2
replicas are 1/1; then, if the clock allows (by apply + 2 h 10 min):

    cd ~/eks && git checkout -q v2.6.0 && kubectl apply -f gitops/root-app.yaml && kubectl -n argocd get applications

Before 18:00 UTC on a weekday the drift is held by the NodePool budget (O2):
record it and wait only if the clock allows.

## 9. SLIs, then teardown (from apply + 2 h 30 min at the latest)

Windows typed, not edited into the command:

    read -rp 'S0 from: ' A; read -rp 'S0 to: ' B; read -rp 'R1 to: ' C; read -rp 'U1 from: ' D; read -rp 'U1 to: ' E; read -rp 'D1 from: ' F; read -rp 'D1 to: ' G; cd ~/eks && sort -u ~/a028-probe-raw.jsonl > probe-a028.jsonl && for w in "S0 $A $B" "R1 $B $C" "U1 $D $E" "D1 $F $G"; do set -- $w; echo "== $1"; python3 scripts/gameday-sli.py probe-a028.jsonl --from "$2" --to "$3"; done; python3 -c 'import json,sys,datetime as d;t=[d.datetime.strptime(json.loads(l)["t"],"%Y-%m-%dT%H:%M:%SZ") for l in open("probe-a028.jsonl") if l.startswith("{")];g=[(a,(b-a).seconds) for a,b in zip(t,t[1:]) if (b-a).seconds>5];print("probe gaps >5 s:",[(a.strftime("%H:%M:%S"),s) for a,s in g])'; tar czf ~/a028.tgz probe-a028.jsonl ~/a028-probe.err

Then stop the collector, and the teardown of [live-a027.md](live-a027.md)
section 6-7 (namespace, sync off, NodePools, 0 NodeClaims), then
[live.md](live.md) sections 9 and 10 with `--ref v2.6.0` if U1 ran, else
`--ref v2.5.0`, and `-f session=A-028`:

    pkill -f a028-probe-raw && echo "collector stopped"

`verify-teardown.sh` must give TEARDOWN CLEAN; Grafana access policy
`eks-a028` deleted. Evidence in `docs/evidence/live-a028-<date>.md`
(H1-H6, O1, O2), raw files in `docs/evidence/data/`.

## Stop conditions

- **Apply + 2 h 30 min**: teardown starts, whatever is running, except a
  running Terraform apply (see the clock rules).
- 2 replicas not Ready 20 minutes after the model apply: record, teardown.
- Rollout not complete 30 minutes after the patch: record (H1/H2 refuted on
  time), roll back with `kubectl -n inference-test rollout undo`, go on to
  G2 only if the clock allows.
- H6 `ERROR`, or any destroy/replace in the v2.6.0 plan: G2 not done.
- Any application not Healthy 30 minutes after the root app and the cause
  not found in 15 minutes: record the diff; the session goes on only if it
  is not `karpenter`, `kyverno` or `vllm-coldstart-operator`.
