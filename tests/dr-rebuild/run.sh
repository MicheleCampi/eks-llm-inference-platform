#!/usr/bin/env bash
# Disaster recovery drill (ADR 0004): the cluster is lost, Git and the models
# bucket are not. One script rebuilds the serving path from nothing on kind
# (cost 0) and times each phase, up to the first HTTP 200 from the model:
#   cluster    an empty cluster (on EKS: terraform apply through apply.yml)
#   argocd     Argo CD from gitops/argocd, the same install as live.md section 3
#   platform   projects and the root app at REV; Kyverno, the policies and the
#              operator Synced/Healthy, the operator pod Available
#   model      the service of tests/gameday/model.yaml (1 replica on kind),
#              weights from the bucket, Hub off; the pod Ready
#   first200   one completion through the model's Service answers HTTP 200
# RTO (kind) = start of "cluster" to first200. No backup of the old cluster
# is read: the inputs are Git at REV and the bucket, nothing else.
# The bucket is an S3-compatible server on the runner (SeaweedFS, as in
# experiments/weights-s3), staged BEFORE the clock starts: in this scenario
# the bucket survives. Its staging time is recorded apart, as the cost of the
# other scenario (bucket lost, revision staged again from the Hub).
# Since operator 0.23.0 (D-0204) the bucket holds model.sig too and the model
# pod verifies it before vLLM starts: the drill signs its staged copy as
# models-stage.yml does (OpenSSF Model Signing, Sigstore keyless, this
# workflow's OIDC identity, so it needs id-token: write) and the model names
# this workflow as signer. Same chain, another identity: the identity of the
# real bucket is held by gitops/policies/require-signed-model.yaml.
# Usage: run.sh all. Needs docker, kind, kubectl, jq; PY with pyyaml, SPY with
# scripts/stage-model.requirements.txt; OMS_IMAGE (as in models-stage.yml) and
# GitHub Actions OIDC (ACTIONS_ID_TOKEN_REQUEST_*, GITHUB_WORKFLOW_REF).
set -euo pipefail
cd "$(dirname "$0")/../.."
eval "$(grep -E '^KIND_NODE_IMAGE=' experiments/prefix-routing/versions.env)"
REV=${REV:-$(git rev-parse HEAD)}
REP=${REP:-1}
CLUSTER=dr-rebuild
OUT=${OUT:-tests/dr-rebuild/results}
RTO_OBJECTIVE_S=${RTO_OBJECTIVE_S:-900}   # H2, written before the data (ADR 0004)
MODEL=Qwen/Qwen2.5-0.5B-Instruct
REVISION=$(sed -n 's|^  model: s3://[^/]*/[^/]*/||p' tests/gameday/model.yaml)
: "${OMS_IMAGE:?OMS_IMAGE: the OpenSSF Model Signing image, by digest}" "${GITHUB_WORKFLOW_REF:?GitHub Actions OIDC needed to sign}"
SIGNER="https://github.com/$GITHUB_WORKFLOW_REF"
SEAWEEDFS_IMAGE=chrislusf/seaweedfs:4.56@sha256:01e431db4f26c46be5c9a038e52931e7a067066b4d1fa3cbf08f720481f8466d
PY=${PY:-python3}
SPY=${SPY:-python3}
mkdir -p "$OUT"
k() { kubectl --request-timeout=60s "$@"; }
now() { date -u +%s; }
say() { echo "$(date -u +%T) $*"; }
declare -A T

bucket() {
  # One signed identity with test keys, as experiments/weights-s3. On the
  # kind network, so the model pod reaches it by IP; port 8333 also on the
  # host for the staging script.
  docker network inspect kind >/dev/null 2>&1 || docker network create kind >/dev/null
  printf '{"identities":[{"name":"ci","credentials":[{"accessKey":"test","secretKey":"test"}],"actions":["Admin","Read","Write","List","Tagging"]}]}' > "$OUT/s3.json"
  docker run -d --name s3 --network kind -p 127.0.0.1:8333:8333 -v "$PWD/$OUT/s3.json:/etc/s3.json:ro" "$SEAWEEDFS_IMAGE" \
    server -ip=0.0.0.0 -dir=/data -s3 -s3.port=8333 -s3.config=/etc/s3.json > /dev/null
  for i in $(seq 1 60); do [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8333 || true)" != 000 ] && break; sleep 2; done
  sleep 5
  local t0; t0=$(now)
  AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-west-1 \
    "$SPY" -I scripts/stage-model.py "$MODEL" "$REVISION" models "$OUT" --endpoint http://127.0.0.1:8333 --create-bucket
  docker run --rm -v "$PWD/$OUT/model:/m" -e GITHUB_ACTIONS -e ACTIONS_ID_TOKEN_REQUEST_URL -e ACTIONS_ID_TOKEN_REQUEST_TOKEN \
    "$OMS_IMAGE" sign sigstore --use_ambient_credentials --signature /m/model.sig /m
  sudo chown -R "$(id -u):$(id -g)" "$OUT/model"
  docker run --rm -v "$PWD/$OUT/model:/m:ro" "$OMS_IMAGE" verify sigstore --signature /m/model.sig \
    --identity "$SIGNER" --identity_provider https://token.actions.githubusercontent.com /m
  AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-west-1 \
    "$SPY" -I scripts/check-staged.py "$OUT" --endpoint http://127.0.0.1:8333
  STAGE_S=$(( $(now) - t0 ))
  S3_IP=$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' s3)
  URI=$("$PY" -c "import json;print(json.load(open('$OUT/staged.json'))['uri'])")
  say "bucket staged and signed in ${STAGE_S} s: $URI (server $S3_IP, signer $SIGNER)"
}

# tests/gameday/model.yaml as kind can run it: 1 replica (no PDB, no zone
# spread: one node), the staged URI, the local S3 endpoint and its test keys
# in place of Pod Identity, this workflow as signer. Everything else (image digest, flags, Hub off,
# its own service account) is the file Git declares.
model_manifest() {
  "$PY" -I - "$URI" "$S3_IP" "$SIGNER" > "$OUT/model.yaml" <<'EOF'
import sys, yaml
uri, ip, signer = sys.argv[1], sys.argv[2], sys.argv[3]
docs = [d for d in yaml.safe_load_all(open("tests/gameday/model.yaml")) if d]
out = []
for d in docs:
    if d["kind"] == "PodDisruptionBudget":
        continue
    if d["kind"] == "VllmService":
        s = d["spec"]
        s["model"] = uri
        s["replicas"] = 1
        s.pop("zoneSpread", None)
        s["modelSignature"]["identity"] = signer
        s["env"] += [{"name": n, "value": v} for n, v in [
            ("AWS_ENDPOINT_URL", f"http://{ip}:8333"), ("AWS_ACCESS_KEY_ID", "test"),
            ("AWS_SECRET_ACCESS_KEY", "test"), ("RUNAI_STREAMER_S3_USE_VIRTUAL_ADDRESSING", "0"),
            ("AWS_EC2_METADATA_DISABLED", "true")]]
    out.append(d)
print(yaml.safe_dump_all(out, sort_keys=False))
EOF
}

app_ok() { [ "$(k -n argocd get application "$1" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)" = Synced/Healthy ]; }

rebuild() {
  T[start]=$(now); say "clock starts (rep $REP, root app at $REV)"
  kind create cluster --name "$CLUSTER" --image "$KIND_NODE_IMAGE" --wait 120s
  k label node --all platform.michelecampi.dev/pool=system --overwrite >/dev/null
  T[cluster]=$(now)

  k create ns argocd --dry-run=client -o yaml | k apply -f - >/dev/null
  k apply -k gitops/argocd --server-side >/dev/null
  for i in $(seq 1 60); do
    k wait --for=condition=Established crd/applications.argoproj.io crd/appprojects.argoproj.io --timeout=5s >/dev/null 2>&1 && break
    sleep 2
  done
  k -n argocd rollout status deploy/argocd-repo-server --timeout=600s
  k -n argocd rollout status statefulset/argocd-application-controller --timeout=600s
  T[argocd]=$(now)

  k apply -f gitops/apps/projects.yaml >/dev/null
  sed "s|^    targetRevision: .*|    targetRevision: $REV|" gitops/root-app.yaml | k apply -f - >/dev/null
  local i
  for i in $(seq 1 120); do
    app_ok kyverno && app_ok policies && app_ok vllm-coldstart-operator \
      && k -n vllm-operator-system wait --for=condition=Available deploy --all --timeout=5s >/dev/null 2>&1 && break
    [ $((i % 4)) = 0 ] && say "platform: $(k -n argocd get applications --no-headers 2>/dev/null | awk '{print $1"="$2"/"$3}' | paste -sd' ')"
    sleep 10
  done
  app_ok vllm-coldstart-operator || { say "FAIL: platform not Healthy in 20 min"; return 1; }
  T[platform]=$(now)

  model_manifest
  k apply -f "$OUT/model.yaml" >/dev/null
  for i in $(seq 1 120); do
    [ "$(k -n inference-test get pods -l app=qwen-0-5b-cpu --no-headers 2>/dev/null | grep -c ' 1/1 ')" -ge 1 ] && break
    [ $((i % 4)) = 0 ] && say "model: $(k -n inference-test get pods -l app=qwen-0-5b-cpu --no-headers 2>/dev/null | awk '{print $2"/"$3}' | paste -sd' ')"
    sleep 10
  done
  [ "$(k -n inference-test get pods -l app=qwen-0-5b-cpu --no-headers 2>/dev/null | grep -c ' 1/1 ')" -ge 1 ] || { say "FAIL: model not Ready in 20 min"; return 1; }
  T[model]=$(now)

  # Through the Service object (port-forward picks one of its endpoints; on
  # EKS the probe goes through kube-proxy instead: declared).
  k -n inference-test port-forward svc/qwen-0-5b-cpu 18000:8000 > "$OUT/port-forward.log" 2>&1 &
  local pf=$! code=000
  for i in $(seq 1 60); do
    code=$(curl -s -o "$OUT/completion.json" -m 60 -w '%{http_code}' http://127.0.0.1:18000/v1/completions \
      -H 'Content-Type: application/json' -d "{\"model\":\"$MODEL\",\"prompt\":\"Kubernetes is\",\"max_tokens\":16}" || true)
    [ "$code" = 200 ] && break
    sleep 2
  done
  kill $pf 2>/dev/null || true
  [ "$code" = 200 ] || { say "FAIL: no HTTP 200 from the Service (last $code)"; return 1; }
  T[first200]=$(now)
}

report() {
  local rto=$(( T[first200] - T[start] )) pod logs hub=0 streamer=0
  pod=$(k -n inference-test get pods -l app=qwen-0-5b-cpu -o name | head -1)
  k -n inference-test logs "$pod" > "$OUT/vllm.log" 2>&1 || true
  grep -qiE "runai|streamer" "$OUT/vllm.log" && streamer=1
  grep -qiE "huggingface\.co" "$OUT/vllm.log" && hub=1
  k -n argocd get applications > "$OUT/applications.txt" 2>&1 || true
  local h2=refuted; [ "$rto" -le "$RTO_OBJECTIVE_S" ] && h2=holds
  local h3=refuted; [ $streamer = 1 ] && [ $hub = 0 ] && h3=holds
  {
    echo "| rep $REP | seconds |"
    echo "|---|---|"
    echo "| cluster (kind create) | $(( T[cluster] - T[start] )) |"
    echo "| argocd (install, controllers ready) | $(( T[argocd] - T[cluster] )) |"
    echo "| platform (root app to Kyverno, policies, operator Healthy) | $(( T[platform] - T[argocd] )) |"
    echo "| model (apply to pod Ready, image pull included) | $(( T[model] - T[platform] )) |"
    echo "| first200 (Ready to first HTTP 200) | $(( T[first200] - T[model] )) |"
    echo "| **RTO kind (start to first 200)** | **$rto** |"
    echo "| bucket re-stage from the Hub (outside the RTO, bucket-lost scenario) | $STAGE_S |"
    echo "| H1 rebuilt from Git and bucket only, no manual step | holds |"
    echo "| H2 RTO <= $RTO_OBJECTIVE_S s | $h2 |"
    echo "| H3 weights by the streamer from s3://, no Hub host in the log | $h3 |"
    echo "| runner | $(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo | head -1), $(nproc) vCPU, $(free -g | awk '/^Mem:/{print $2}') GiB |"
    echo "| root app | \`$REV\` |"
  } | tee "$OUT/result.md"
  printf '{"rep":%s,"rto":%s,"cluster":%s,"argocd":%s,"platform":%s,"model":%s,"first200":%s,"stage":%s,"h2":"%s","h3":"%s"}\n' \
    "$REP" "$rto" $(( T[cluster] - T[start] )) $(( T[argocd] - T[cluster] )) $(( T[platform] - T[argocd] )) \
    $(( T[model] - T[platform] )) $(( T[first200] - T[model] )) "$STAGE_S" "$h2" "$h3" | tee "$OUT/result.json"
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] && cat "$OUT/result.md" >> "$GITHUB_STEP_SUMMARY"
  grep -iE "Loading weights took|Model loading took|runai" "$OUT/vllm.log" | tail -4 || true
  [ "$h3" = holds ] || { echo "FAIL: H3 (weights not from the bucket, or a Hub host in the log)"; return 1; }
  echo "DONE: rebuilt to first HTTP 200 in $rto s (H2 $h2)"
}

all() { bucket; rebuild; report; }

"$1"
