# Live session A-030: 7L repeated, with F1 and F2 fixed, then EKS 1.36 -> 1.37

Written 2026-12-04, before the session (Saturday 2026-12-05, daytime). It
repeats [live-a028.md](live-a028.md), which stopped before G1 on two findings
([evidence](../evidence/live-a028-2026-12-04.md)):

- **F1**: the operator pod was admitted before Kyverno and its provenance
  policy, so it ran by tag, unverified. Fixed in #119: Argo CD health checks
  for Applications and ImageValidatingPolicies, so the sync waves wait for
  readiness, and the operator app in wave -1. Proven on kind
  (`bootstrap-order`, fix and control).
- **F2**: both replicas hung on the weight download from the Hugging Face
  Hub. Fixed in #119 and #120: the weights are in the account
  (`s3://michele-eks-llm-models/qwen--qwen2.5-0.5b-instruct/7ae5576...`,
  staged on 2026-12-04, run 47418178254), read with the Run:ai Model
  Streamer through EKS Pod Identity, with the Hub switched off. Proven on a
  runner (`weights-s3`).

Budget: BUDGET A-030 (platform-notes), at most **3 h 00 min from the apply
approval**. Steps that are not specific to this session are in
[live.md](live.md), referenced by number.

Two releases, both tagged before the session:

- **v2.7.0** (Kubernetes 1.36): everything of v2.6.0 except the version,
  plus F1, F2, the model reader role. The cluster is created from this tag.
- **v2.8.0** (Kubernetes 1.37): the values of v2.6.0, read in eu-west-1 on
  2026-12-04 (1.37 standard support, AL2023 1.37.1-20261119, pinned add-ons
  compatible). Applied in place on the running cluster: that is the upgrade.

## Design choices, written before the data

1. **`cpuPolicy` stays `Shared` on EKS** (as A-028): one replica fills one
   m7i-flex.large, so the surge always gets its own node.
2. **Saturday: the drift is not held.** NodePool `general` blocks `Drifted`
   disruptions only 08:00-18:00 UTC Monday to Friday, so the model nodes
   drift as soon as the control plane is on 1.37 (alias unchanged, same
   AL2023 release date). O2 of A-028 does not apply.
3. **The model is the same as A-028, only its source changes**: same image,
   same revision, `--served-model-name Qwen/Qwen2.5-0.5B-Instruct`, so the
   probe and the SLIs compare with A-027 and A-028.

## Hypotheses (pre-registered)

Windows and probe as in A-028: **S0** 10 minutes of steady state before
the update; **R1** from the update patch to rollout complete plus 2 minutes;
**U1** from the v2.8.0 apply approval to the apply job's end; **D1** from the
control plane on 1.37 to both model nodes on 1.37 plus 2 minutes. Probe: one
32-token completion every 2 s through the Service (tests/gameday/probe.yaml).

- **H1 (7L)**: the operator v0.19.0 rolling update under probe loses no
  request: 0 non-200 in R1, first try 100 %.
- **H2 (7L)**: the update costs no latency: p95 in R1 at most 1.25 times p95
  in S0.
- **H3 (8b, F1 fixed)**: the operator pod is created after the provenance
  policy is ready and runs the digest Kyverno verified, at its first
  creation (no restart), and again after the system nodes roll in U1.
- **H4 (step 15, control plane and system nodes)**: 0 non-200 in U1; probe
  gaps over 5 s reported separately, never counted as successes.
- **H5 (step 15, model nodes)**: Karpenter replaces both model nodes one at a
  time (PDB `minAvailable: 1`): 0 non-200 in D1, at least one Ready replica
  in every 15-second sample, both nodes end on kubelet v1.37.
- **H6 (gate)**: EKS upgrade insights for 1.37 show no `ERROR` before the
  v2.8.0 dispatch.
- **H7 (F2 fixed)**: every model pod of the session (2 at the start, 2
  surges in R1, 2 replacements in D1) loads its weights from `s3://` with the
  Hub off and is Ready within 10 minutes of its creation (image pull
  included; A-028: never).

Observations, no pass/fail: **O1** durations (control plane, add-ons, node
group roll, drift per node); **O3** weight load time per pod
(`Loading weights took` / `Model loading took` in the vLLM log).

## The clock

Printed once when the apply is approved:

    read -rp 'Apply approved at (UTC, HH:MM): ' T; T0=$(date -u -d "today $T" +%s); for s in "model applied by:40" "operator update by:60" "v2.8.0 dispatched by:95" "root app v2.8.0 by:130" "teardown start:150" "destroy dispatched:160" "LIMIT:180"; do printf '%-26s %s UTC\n' "${s%:*}" "$(date -u -d @$((T0 + ${s##*:} * 60)) +%H:%M)"; done

Rules, written before the session (as A-028):

- Before every new step, compare the clock with the table. A step that would
  start after its time is skipped and recorded as not done; the protocol is
  never shortened to fit (D-0175).
- **Operator update not patched by apply + 1 h 00 min**: H1/H2 not done, go
  to the v2.8.0 gate if its time allows.
- **v2.8.0 not dispatched by apply + 1 h 35 min**: G2 not done, teardown.
- **Root app not on v2.8.0 by apply + 2 h 10 min**: not synced, recorded.
- **Teardown starts at apply + 2 h 30 min whatever is running**, except a
  running Terraform apply, which is never cancelled; the teardown starts when
  it ends, and the overrun is recorded.
- **Any destroy or replace in the v2.8.0 plan summary means no approval**,
  G2 not done.
- The agent sets reminders in the thread at apply + 1 h 35 min,
  + 2 h 15 min, + 2 h 30 min and + 3 h 00 min.
- Every wait loop prints one line per iteration (an SSH session drops on a
  silent loop).

Expected timeline:

| From apply | Step |
|---|---|
| + 40 min | platform up on v2.7.0, model applied |
| + 45 | 2 replicas Ready on 2 nodes, probe and collector started |
| + 55 | S0 done, insights read, operator update patched |
| + 70 | rollout complete (2 surges: node, image pull, weights from S3) |
| + 85 | v2.8.0 dispatched and approved |
| + 120 | apply done: control plane 1.37, add-ons, system nodes rolled |
| + 125 | drift running since the control plane reached 1.37; root app on v2.8.0 |
| + 145 | both model nodes on 1.37 |
| + 150 | teardown; destroy dispatched by + 160 |

## 0. Before (nodes off)

- `git -C ~/eks fetch --tags && git -C ~/eks checkout main && git -C ~/eks pull`;
  `kubectl version --client` (1.36 or 1.37); `python3 -c 'import yaml'`.
- Prices read again (BUDGET rule 2); rest of [live.md](live.md) section 0.
- The weights are there (read-only, administrator credentials):

      aws s3 ls s3://michele-eks-llm-models/qwen--qwen2.5-0.5b-instruct/7ae557604adf67be50417f59c2c2f167def9a775/ --summarize | tail -2

  Expected: `Total Objects: 7`, `Total Size: ~1.0 GB`. Missing: run workflow
  `models-stage` first.
- A Grafana Cloud access policy for this session (`eks-a030`, scope
  `metrics:write`, expiry 1 day), made just before section 4.

## 0b. The morning of the session: v2.8.0 still valid (read-only)

The same command as A-028 section 0b. Expected: 1.37 `STANDARD_SUPPORT`, the
three pinned add-ons listed as compatible. A newer AL2023 release does not
change v2.8.0 (the pin stays; Renovate proposes it after the session).

    aws --region eu-west-1 eks describe-cluster-versions --cluster-versions 1.37 --query 'clusterVersions[].[clusterVersion,versionStatus,releaseDate]' --output text && aws --region eu-west-1 ssm get-parameter --name /aws/service/eks/optimized-ami/1.37/amazon-linux-2023/x86_64/standard/recommended/release_version --query Parameter.Value --output text && for p in vpc-cni:v1.22.4-eksbuild.14 metrics-server:v0.9.1-eksbuild.1 eks-pod-identity-agent:v1.4.1-eksbuild.3; do a=${p%%:*}; v=${p#*:}; echo "$a $v compatibile 1.37: [$(aws --region eu-west-1 eks describe-addon-versions --kubernetes-version 1.37 --addon-name $a --query "addons[0].addonVersions[?addonVersion=='$v'].addonVersion" --output text)]"; done

## 1-4. Apply v2.7.0, GitOps, Grafana secret (target: apply + 40 min)

[live.md](live.md) sections 1 to 4 with `--ref v2.7.0` and
`-f session=A-030`. Then the clock command above. Record, one command (H3,
first read: the order the fix promises, and the digest):

    kubectl -n argocd get applications && kubectl get ec2nodeclass -o custom-columns=NAME:.metadata.name,SESSION:.spec.tags.Session && echo "policy created $(kubectl get imagevalidatingpolicies.policies.kyverno.io verify-operator-provenance -o jsonpath='{.metadata.creationTimestamp} ready={.status.conditionStatus.ready}')" && kubectl -n vllm-operator-system get pods -o jsonpath='{range .items[*]}operator pod created {.metadata.creationTimestamp} restarts={.status.containerStatuses[0].restartCount} {.spec.containers[0].image}{"\n"}{end}' && aws --region eu-west-1 eks list-pod-identity-associations --cluster-name llm-inference --namespace inference-test --query 'associations[].[namespace,serviceAccount]' --output text

Expected: every application Synced/Healthy; `Session` A-030 on both
EC2NodeClasses; the operator pod created after the policy, `ready=true`, 0
restarts, image `...@sha256:...`; one association `inference-test default`.
An operator pod older than the policy, or by tag: H3 refuted, recorded; the
session goes on after `kubectl -n vllm-operator-system rollout restart
deploy` (as A-028), so G1 and G2 still run on a verified operator.

## 5. Model, probe and the collector (apply + 40 to + 55 min)

The model reads its weights from the bucket (tests/gameday/model.yaml).
Each line is one command:

    cd ~/eks && kubectl apply -f tests/gameday/model.yaml && until [ "$(kubectl -n inference-test get pods -l app=qwen-0-5b-cpu --no-headers 2>/dev/null | grep -c ' 1/1 ')" = 2 ]; do echo "$(date -u +%T) $(kubectl -n inference-test get pods -l app=qwen-0-5b-cpu --no-headers 2>/dev/null | awk '{print $2"/"$3}' | paste -sd' ')"; sleep 15; done && kubectl -n inference-test get pods -o wide && for p in $(kubectl -n inference-test get pods -l app=qwen-0-5b-cpu -o name); do echo "$p $(kubectl -n inference-test logs $p | grep -E 'Loading weights took|Model loading took' | tail -1)"; done && kubectl apply -f tests/gameday/probe.yaml

If a replica is not Ready after 5 minutes, one diagnostic command (does it
read S3, or try the Hub?):

    kubectl -n inference-test logs -l app=qwen-0-5b-cpu --tail=30 --prefix | grep -iE 'runai|s3|streamer|huggingface|error|denied|credential' | tail -20

The collector under nohup, as A-028:

    nohup sh -c 'while :; do kubectl -n inference-test logs -l app=probe --since=150s --tail=-1 >> ~/a030-probe-raw.jsonl 2>> ~/a030-probe.err; sleep 60; done' > /dev/null 2>&1 & echo "collector pid $! at $(date -u +%T)Z"

Then 10 minutes of S0. Meanwhile, the gate H6 (read-only):

    aws --region eu-west-1 eks list-insights --cluster-name llm-inference --filter kubernetesVersions=1.37 --query 'insights[].[name,insightStatus.status]' --output table

## 6. G1: the operator update under probe (by apply + 1 h 00 min)

A change of the pod template the operator owns: one env var more. A merge
patch replaces the whole `env` list, so it carries every variable of
tests/gameday/model.yaml (KV cache, Hub off, region) plus the new one.

    cd ~/eks && kubectl -n inference-test patch vllmservice qwen-0-5b-cpu --type merge -p '{"spec":{"env":[{"name":"VLLM_CPU_KVCACHE_SPACE","value":"1"},{"name":"HF_HUB_OFFLINE","value":"1"},{"name":"AWS_REGION","value":"eu-west-1"},{"name":"AWS_DEFAULT_REGION","value":"eu-west-1"},{"name":"A030_ROLLOUT","value":"1"}]}}' && echo "R1 from $(date -u +%FT%TZ)" && kubectl -n inference-test rollout status deploy/qwen-0-5b-cpu --timeout=30m && echo "rollout complete $(date -u +%FT%TZ)" && kubectl -n inference-test get pods -o wide

R1 ends 2 minutes after `rollout complete`. If the operator names the
Deployment differently, `kubectl -n inference-test get deploy` first.

## 7. G2: v2.8.0 in place (dispatch by apply + 1 h 35 min)

Only if H6 shows no `ERROR`. Dispatch, then read the plan summary before
approving: only `to change`, **0 to add is fine, 0 to destroy is required**.

    gh workflow run apply.yml --ref v2.8.0 -f session=A-030

U1 starts at the approval. Every 30 s, the control plane, the nodes, the
operator pod:

    for i in $(seq 1 80); do echo "$(date -u +%T) cp=$(aws --region eu-west-1 eks describe-cluster --name llm-inference --query 'cluster.[version,status]' --output text | tr '\t' ' ') nodes=$(kubectl get nodes --no-headers 2>/dev/null | awk '{print $5}' | sort | uniq -c | paste -sd' ') op=$(kubectl -n vllm-operator-system get pods --no-headers 2>/dev/null | awk '{print $3}' | paste -sd' ')"; sleep 30; done

At the first `cp=1.37 ACTIVE` line, Ctrl-C and go to section 8 (the apply
job goes on by itself). After the apply job ends, H3 second read:

    kubectl -n vllm-operator-system get pods -o wide && kubectl -n vllm-operator-system get pods -o jsonpath='{range .items[*]}{.metadata.creationTimestamp} {.spec.containers[0].image}{"\n"}{end}'

## 8. Drift of the model nodes (from the control plane on 1.37)

D1 starts at the first `cp=1.37 ACTIVE` line. On a Saturday the drift is not
held, so it starts right away:

    cd ~/eks && echo "D1 watch from $(date -u +%FT%TZ)" && for i in $(seq 1 120); do echo "$(date -u +%T) ready=$(kubectl -n inference-test get pods -l app=qwen-0-5b-cpu --no-headers | grep -c ' 1/1 ') $(kubectl get nodes --no-headers | awk '{print $1" "$2" "$5}' | paste -sd' ')"; sleep 15; done

Ctrl-C when both general nodes and both system nodes show v1.37 and 2
replicas are 1/1. Then H7 for the replacements and, if the clock allows (by
apply + 2 h 10 min), the apps on v2.8.0:

    cd ~/eks && for p in $(kubectl -n inference-test get pods -l app=qwen-0-5b-cpu -o name); do echo "$p $(kubectl -n inference-test get $p -o jsonpath='{.metadata.creationTimestamp}') $(kubectl -n inference-test logs $p | grep -E 'Loading weights took|Model loading took' | tail -1)"; done && git checkout -q v2.8.0 && kubectl apply -f gitops/root-app.yaml && kubectl -n argocd get applications

## 9. SLIs, then teardown (from apply + 2 h 30 min at the latest)

As A-028 section 9, with the A-030 files:

    read -rp 'S0 from: ' A; read -rp 'S0 to: ' B; read -rp 'R1 to: ' C; read -rp 'U1 from: ' D; read -rp 'U1 to: ' E; read -rp 'D1 from: ' F; read -rp 'D1 to: ' G; cd ~/eks && sort -u ~/a030-probe-raw.jsonl > probe-a030.jsonl && for w in "S0 $A $B" "R1 $B $C" "U1 $D $E" "D1 $F $G"; do set -- $w; echo "== $1"; python3 scripts/gameday-sli.py probe-a030.jsonl --from "$2" --to "$3"; done; python3 -c 'import json,sys,datetime as d;t=[d.datetime.strptime(json.loads(l)["t"],"%Y-%m-%dT%H:%M:%SZ") for l in open("probe-a030.jsonl") if l.startswith("{")];g=[(a,(b-a).seconds) for a,b in zip(t,t[1:]) if (b-a).seconds>5];print("probe gaps >5 s:",[(a.strftime("%H:%M:%S"),s) for a,s in g])'; tar czf ~/a030.tgz probe-a030.jsonl ~/a030-probe.err

Then:

    pkill -f a030-probe-raw && echo "collector stopped"

and the teardown of [live-a027.md](live-a027.md) section 6-7 (namespace,
sync off, NodePools, 0 NodeClaims), then [live.md](live.md) sections 9 and
10 with `--ref v2.8.0` if U1 ran, else `--ref v2.7.0`, and
`-f session=A-030`. The models bucket is not part of the cluster stack and
stays (BUDGET A-029). `verify-teardown.sh` must give TEARDOWN CLEAN; Grafana
access policy `eks-a030` deleted. Evidence in
`docs/evidence/live-a030-<date>.md` (H1-H7, O1, O3).

## Stop conditions

- **Apply + 2 h 30 min**: teardown starts, whatever is running, except a
  running Terraform apply.
- 2 replicas not Ready 20 minutes after the model apply: record (H7
  refuted, with the section 5 diagnostic), teardown.
- Rollout not complete 30 minutes after the patch: record, roll back with
  `kubectl -n inference-test rollout undo`, go on to G2 only if the clock
  allows.
- H6 `ERROR`, or any destroy/replace in the v2.8.0 plan: G2 not done.
- Any application not Healthy 30 minutes after the root app and the cause
  not found in 15 minutes: record the diff; the session goes on only if it
  is not `karpenter`, `kyverno` or `vllm-coldstart-operator`.
