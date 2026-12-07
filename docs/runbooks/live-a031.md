# Live session A-031: the rebuild timed on EKS, serving signed weights

Written 2026-12-06, before the session (a weekday; the "from 16:30 UTC"
first written here had no technical reason for this session, which has no
drift step, so it ran on Monday 2026-12-07 from 08:46 UTC). ADR 0004 left two things to a live session:

- **The EKS RTO is an objective, not a measurement** (45 min from the
  decision to rebuild to the first HTTP 200 of the model). The drill on kind
  measures the GitOps half only (298-310 s).
- **The next cut of the RTO is the bootstrap after apply.** Since this
  release it is one command, `scripts/bootstrap-gitops.sh`, and the monthly
  drill runs the same script on kind, so what is timed here is what the
  drill proves.

And D-0204 left one: the weights are signed and verified in the pod on kind;
on EKS the bucket's revision `7ae5576` carries `model.sig` since run
47680771794, never served live.

Budget: BUDGET A-031 (platform-notes), at most **2 h 00 min from the apply
approval**, cap 2.00 EUR. Steps that are not specific to this session are in
[live.md](live.md), referenced by number. The cluster is created from tag **v2.9.1**
(Kubernetes 1.37, operator 0.23.0, `require-signed-model`), the first tag
whose DR drill rebuilds from empty: v2.9.0's drill stopped at the policies
app (Kyverno lacked read access to VllmServices; fixed in v2.9.1). **Do not
start the session unless the v2.9.1 tag drill is green.**

## Clock

The RTO clock is the one ADR 0004 defines: **T0 = the `apply.yml` dispatch**
(the decision to rebuild), **T5 = the first HTTP 200 of the model through
its Service**. Phases, each from the previous mark:

| Mark | Event | Source |
|---|---|---|
| T0 | `apply.yml` dispatched with `-f session=A-031` | run `created_at` |
| T1 | apply approved (human wait T0-T1, recorded apart) | environment `live` approval time |
| T2 | apply job ended | job `completed_at` |
| T3 | bootstrap command started (human gap T2-T3, recorded apart) | the command's first line |
| T4 | platform Healthy (Argo CD, Kyverno, policies, operator) | `BOOT_TIMES` `platform=` |
| T5 | both model replicas Ready, then the first HTTP 200 | `BOOT_TIMES` `model=`, `first200=` |

## Hypotheses (pre-registered)

- **H1 (ADR 0004 objective):** T5 - T0 <= 45 min.
- **H2 (no human in the machine path):** T5 - T0 minus the two human waits
  (T0-T1, T2-T3) <= 35 min. Not pre-registered elsewhere; the number is the
  A-030 apply (11.6 min) plus the drill's worst GitOps half (310 s) plus the
  A-030 model Ready time, rounded up.
- **H3 (bootstrap in one command):** between T3 and T5 nobody types a
  command; the script exits 0 and prints `DONE: first HTTP 200`.
- **H4 (signed weights, D-0204):** both model pods ran `model-verify` with
  exit 0 against identity `.../models-stage.yml@refs/heads/main`, vLLM
  loaded `/model` with the Hub off, no restart.
- **H5 (admission refuses an unsigned or unpinned model on EKS):** two
  server-side dry runs, each refused by `require-signed-model`: (a) the game
  day model with `modelSignature.identity` set to another workflow, (b) the
  same model at the bucket prefix without its 40-hex revision.

Limits declared before the data: one sample, not a distribution; the human
waits are reported but outside H2; the region and the bucket survive (the
scenario of ADR 0004); the first HTTP 200 goes through `kubectl
port-forward` to the Service (one endpoint), as in the drill.

## 0. The day before (read-only, free)

    cd ~/eks && git fetch --tags && git checkout -q v2.9.1 && git log -1 --format='%h %s' && grep -c 'targetRevision: v2.9.1' gitops/root-app.yaml gitops/apps/*.yaml | grep -v ':0' | wc -l

Expected: `5` (files; `team-demo.yaml` holds two of the six pins). Then the bucket still has the signed revision:

    aws s3 ls s3://michele-eks-llm-models/qwen--qwen2.5-0.5b-instruct/7ae557604adf67be50417f59c2c2f167def9a775/ | grep -c 'model.sig'

Expected: `1`.

## 1. Apply (T0, T1, T2)

As [live.md](live.md) section 2, from tag v2.9.1, session A-031:

    cd ~/eks && date -u +'T0 %FT%TZ' && gh workflow run apply.yml --ref v2.9.1 -f session=A-031

Approve in environment `live` after reading the plan (only adds; any
destroy or replace means no approval). Print the stop times as soon as it
is approved:

    read -rp 'Apply approved at (UTC, HH:MM): ' T; T0=$(date -u -d "today $T" +%s); for s in "first 200 by:75" "negative cases by:90" "teardown start:100" "destroy dispatched:105" "LIMIT:120"; do printf '%-22s %s UTC\n' "${s%:*}" "$(date -u -d @$((T0 + ${s##*:} * 60)) +%H:%M)"; done

## 2. Bootstrap in one command (T3 to T5)

From optim-dev (its address is the only one in `PUBLIC_ACCESS_CIDRS`), as
soon as the apply job ends:

    cd ~/eks && date -u +'T3 %FT%TZ' && rm -f /tmp/a031-boot && BOOT_TIMES=/tmp/a031-boot scripts/bootstrap-gitops.sh --eks --model tests/gameday/model.yaml v2.9.1; cat /tmp/a031-boot

It installs Argo CD, the projects and the root app at v2.9.1, labels the
cluster with the session, waits for Kyverno, the policies and the operator,
applies the game day model (2 replicas, signed weights from the bucket),
waits for both Ready and prints `DONE: first HTTP 200`. Every wait prints a
line at least every 40 s. Then the Grafana secret ([live.md](live.md)
section 4) if the dashboards are wanted; it is not on the RTO path.

## 3. Signed weights (H4)

    kubectl -n inference-test get pods -l app=qwen-0-5b-cpu -o json | jq -r '.items[] | .metadata.name as $p | .status.initContainerStatuses[] | "\($p) \(.name) exit=\(.state.terminated.exitCode) restarts=\(.restartCount)"'; for p in $(kubectl -n inference-test get pods -l app=qwen-0-5b-cpu -o name); do echo "$p $(kubectl -n inference-test logs $p -c model-verify | tail -1) | $(kubectl -n inference-test logs $p | grep -cE 'huggingface\.co') hub lines"; done

Expected: `model-fetch` and `model-verify` exit 0 on both pods, 0 restarts,
the verify log's last line a success, 0 Hub lines.

## 4. Admission refuses what is not signed (H5), by T0 + 90 min

    cd ~/eks && yq 'select(.kind == "VllmService") | .spec.modelSignature.identity = "https://github.com/MicheleCampi/eks-llm-inference-platform/.github/workflows/dr-rebuild.yml@refs/heads/main"' tests/gameday/model.yaml | kubectl apply --dry-run=server -f - 2>&1 | tail -1; yq 'select(.kind == "VllmService") | .spec.model |= sub("/[0-9a-f]{40}$"; "")' tests/gameday/model.yaml | kubectl apply --dry-run=server -f - 2>&1 | tail -1

Expected: two lines naming `require-signed-model`, nothing created.

## 5. Teardown

As [live.md](live.md) sections 9 and 10: delete `inference-test`, the NodePools and
the EC2NodeClasses, wait for 0 Karpenter nodes, destroy with `--ref v2.9.1`,
`scripts/verify-teardown.sh` must print `TEARDOWN CLEAN`. The models bucket
stays (A-029).

## Stop rules

- **No first HTTP 200 by apply approval + 75 min**: H1 refuted, record the
  phase that held it, go to H5 only if its time allows.
- **H5 not run by apply approval + 90 min**: not done, recorded.
- **Teardown at apply approval + 1 h 40 min, whatever is running**, except a
  `terraform apply` in progress, which is never cancelled: the teardown
  starts at its end and the overrun is recorded.
- **Any destroy or replace in the apply plan means no approval.**
- The protocol is never shortened to fit the time (D-0175).
