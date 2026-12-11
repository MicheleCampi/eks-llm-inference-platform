#!/usr/bin/env bash
# The soak (README.md): set-up, phase 0, start, status and teardown, on the
# soak host, from a checkout of this repository at the tag that runs it.
# One phase per command; every wait prints one line every 15 s.
#
#   run.sh tools                 kind, kubectl, cosign by SHA-256; helm, kustomize (inference-platform-ci)
#   run.sh up                    kind (4 nodes, CPU layout), S3, operator, Kyverno, MLflow, bridge, router,
#                                kube-state-metrics, Alloy (needs GC_PROM_URL, GC_PROM_USER, GC_PROM_TOKEN)
#   run.sh models                signed revisions A and B from GHCR into S3, a tampered copy, MLflow
#                                versions, ModelPromotion on A; waits for 2 replicas serving
#   run.sh calibrate             T and P (closed loop), then C (ladder), through the router
#   run.sh schedule              the week (trace_week.py build) at 0.6 x C; ConfigMaps of the driver
#   run.sh start                 the driver; the soak clock starts at its first request
#   run.sh seal START_EPOCH      the chaos calendar: prints only its SHA-256 (README amendment)
#   run.sh systemd               installs and enables the chaos and snapshot timers
#   run.sh status                one line: replicas, promotion, requests, budget so far
#   run.sh snapshot              daily evidence: copies of state, events, chaos log, sizes
#   run.sh promote REVISION      moves the MLflow alias production (A, B, tampered or a version number)
#   run.sh slow on|off           the slow version of chaos C6 (and its rollback)
#   run.sh operator-upgrade      chaos C3
#   run.sh down                  deletes the cluster and the S3 container (data under SOAK_DIR is kept)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
. "$HERE/versions.env"
. "$REPO/ci/versions.env"
export PATH="$REPO/.ci-bin:$PATH"
STATE=$SOAK_DIR/state
mkdir -p "$SOAK_DIR"/{data,control,state,models,logs}
LOG=$SOAK_DIR/logs/run.log
ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
say() { echo "$(ts) $*" | tee -a "$LOG"; }
k() { kubectl --context "kind-$CLUSTER" --request-timeout=60s "$@"; }
ks() { k -n "$NS" "$@"; }
now() { date -u +%s; }
# wait_for DESC SECONDS CMD...: one line every 15 s, never silent.
wait_for() {
  local what=$1 limit=$2 t0 last=0; shift 2; t0=$(now)
  until "$@" >/dev/null 2>&1; do
    if (( $(now) - t0 >= limit )); then say "TIMEOUT after ${limit}s: $what"; return 1; fi
    if (( $(now) - last >= 15 )); then echo "$(date -u +%T) waiting ($(( $(now) - t0 ))s): $what"; last=$(now); fi
    sleep 3
  done
  say "ok after $(( $(now) - t0 ))s: $what"
}
HELM_ANON=$(mktemp -d); trap 'rm -rf "${HELM_ANON:?}"' EXIT
echo '{}' > "$HELM_ANON/config.json"
helm() { DOCKER_CONFIG="$HELM_ANON" HELM_REGISTRY_CONFIG="$HELM_ANON/config.json" command helm --kube-context "kind-$CLUSTER" "$@"; }
reg() { k -n mlflow exec -i deploy/mlflow -- python - "$@" < "$HERE/registry.py"; }
model_path() { echo "$(echo "$MODEL" | tr '[:upper:]' '[:lower:]' | sed 's|/|--|')"; }
uri_of() { echo "s3://$BUCKET/$(model_path)/$1"; }
uri_tampered() { echo "s3://$BUCKET/tampered/$(model_path)/$REV_A"; }
SIGNER=https://github.com/MicheleCampi/eks-llm-inference-platform/.github/workflows/models-stage.yml@refs/heads/main

phase=${1:?phase: see the header}
case "$phase" in
tools)
  fetch() { curl -fsSL --retry 4 -o "$1" "$2"; echo "$3  $1" | sha256sum -c -; install -m 0755 "$1" "/usr/local/bin/$4"; }
  fetch /tmp/kind "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION/kind-linux-amd64" "$KIND_SHA256" kind
  fetch /tmp/kubectl "https://dl.k8s.io/release/$KUBECTL_VERSION/bin/linux/amd64/kubectl" "$KUBECTL_SHA256" kubectl
  fetch /tmp/cosign "https://github.com/sigstore/cosign/releases/download/$COSIGN_VERSION/cosign-linux-amd64" "$COSIGN_SHA256" cosign
  bash "$REPO/ci/install-tools.sh"
  python3 -m venv "$SOAK_DIR/venv" && "$SOAK_DIR/venv/bin/pip" install -q -r "$REPO/scripts/stage-model.requirements.txt"
  say "tools: kind $KIND_VERSION, kubectl $KUBECTL_VERSION, cosign $COSIGN_VERSION, $(helm version --short)"
  ;;

up)
  : "${GC_PROM_URL:?}" "${GC_PROM_USER:?}" "${GC_PROM_TOKEN:?}"
  say "host: $(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo | head -1), $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), disk free $(df -h --output=avail "$SOAK_DIR" | tail -1)"
  [ "$(nproc)" -ge 16 ] || { say "the CPU layout of versions.env needs 16 cpus"; exit 1; }
  say "host ISA: $(grep -o -wE 'avx2|avx512f|avx512_bf16|amx_bf16' /proc/cpuinfo | sort -u | paste -sd' ') (README phase 0 finding, 11/12)"
  # The kubelets' serving certificates signed by the cluster CA
  # (serverTLSBootstrap), so Alloy verifies TLS when it reads cAdvisor.
  model_worker() { cat <<EOF
  - role: worker
    labels: {pool: model, topology.kubernetes.io/zone: $1}
    extraMounts: [{hostPath: $SOAK_DIR, containerPath: /soak}]
    kubeadmConfigPatches:
      - |
        kind: KubeletConfiguration
        serverTLSBootstrap: true
EOF
}
  # The static CPU manager is set by phase cpu-static, not here: kind applies
  # a node's KubeletConfiguration patch on the init node only, so on the
  # workers these keys were ignored (phase 0 finding, 10/12, README).
  cat > "$STATE/kind.yaml" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    kubeadmConfigPatches:
      - |
        kind: KubeletConfiguration
        serverTLSBootstrap: true
  - role: worker
    labels: {pool: system}
    extraMounts: [{hostPath: $SOAK_DIR, containerPath: /soak}]
    kubeadmConfigPatches:
      - |
        kind: KubeletConfiguration
        serverTLSBootstrap: true
$(model_worker zone-a)
$(model_worker zone-b)
EOF
  kind get clusters | grep -qx "$CLUSTER" || kind create cluster --name "$CLUSTER" --image "$KIND_NODE_IMAGE" --config "$STATE/kind.yaml" --wait 180s | tee -a "$LOG"
  bash "$0" cpu-static
  wait_for "kubelet serving CSRs" 120 sh -c "[ \$(kubectl --context kind-$CLUSTER get csr --no-headers 2>/dev/null | grep -c kubelet-serving) -ge 4 ]"
  for c in $(k get csr --no-headers | awk '/kubelet-serving/ && /Pending/ {print $1}'); do k certificate approve "$c" >/dev/null; done
  say "kubernetes $(k version -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)["serverVersion"]["gitVersion"])'); nodes: $(k get nodes -L pool,topology.kubernetes.io/zone --no-headers | awk '{print $1"="$6"/"$7}' | paste -sd' ')"

  # S3: SeaweedFS next to kind, as the bridge e2e; bucket named as the platform's.
  docker network inspect kind >/dev/null
  printf '{"identities":[{"name":"soak","credentials":[{"accessKey":"soak","secretKey":"soak"}],"actions":["Admin","Read","Write","List","Tagging"]}]}' > "$STATE/s3.json"
  docker inspect s3 >/dev/null 2>&1 || docker run -d --name s3 --restart unless-stopped --network kind -p 127.0.0.1:8333:8333 \
    -v "$STATE/s3.json:/etc/s3.json:ro" -v "$SOAK_DIR/s3:/data" "$SEAWEEDFS_IMAGE" \
    server -ip=0.0.0.0 -dir=/data -s3 -s3.port=8333 -s3.config=/etc/s3.json >/dev/null
  wait_for "S3 answers" 120 curl -s -o /dev/null http://127.0.0.1:8333

  # Operator: the chart its release signed, verified before install.
  id="^https://github\.com/MicheleCampi/vllm-coldstart-operator/\.github/workflows/release-image\.yml@refs/tags/v${VCSO_CHART_VERSION//./\\.}\$"
  cosign verify --certificate-identity-regexp "$id" --certificate-oidc-issuer https://token.actions.githubusercontent.com \
    "ghcr.io/michelecampi/charts/vllm-coldstart-operator@$VCSO_CHART_DIGEST" >/dev/null
  helm pull oci://ghcr.io/michelecampi/charts/vllm-coldstart-operator --version "$VCSO_CHART_VERSION" -d "$STATE"
  echo "$VCSO_CHART_SHA256  $STATE/vllm-coldstart-operator-$VCSO_CHART_VERSION.tgz" | sha256sum -c -
  helm upgrade -i vcso "$STATE/vllm-coldstart-operator-$VCSO_CHART_VERSION.tgz" -n vllm-operator-system --create-namespace \
    --set example.enabled=false --set networkPolicy.metricsNamespace=monitoring --wait --timeout 5m >/dev/null
  say "operator $VCSO_CHART_VERSION: cosign signature verified, .tgz SHA-256 pinned"

  # Kyverno and the platform's require-signed-model policy.
  helm pull kyverno --repo https://kyverno.github.io/kyverno/ --version "$KYVERNO_CHART_VERSION" -d "$STATE"
  echo "$KYVERNO_CHART_SHA256  $STATE/kyverno-$KYVERNO_CHART_VERSION.tgz" | sha256sum -c -
  helm upgrade -i kyverno "$STATE/kyverno-$KYVERNO_CHART_VERSION.tgz" -n kyverno --create-namespace --wait --timeout 10m \
    --set admissionController.nodeSelector.pool=system --set backgroundController.nodeSelector.pool=system \
    --set cleanupController.nodeSelector.pool=system --set reportsController.nodeSelector.pool=system >/dev/null
  k apply -f "$REPO/gitops/policies/kyverno-reports-custom-resources.yaml" -f "$REPO/gitops/policies/require-signed-model.yaml" >/dev/null
  wait_for "require-signed-model ready" 300 sh -c "[ \"\$(kubectl --context kind-$CLUSTER get validatingpolicy require-signed-model -o jsonpath='{.status.conditionStatus.ready}')\" = true ]"

  # MLflow and the bridge (kustomize at the tag, image by the digest cosign verified).
  sed "s|ghcr.io/mlflow/mlflow:.*|$MLFLOW_IMAGE|" "$HERE/manifests/mlflow.yaml" | k apply -f - >/dev/null
  wait_for "MLflow ready" 300 k -n mlflow rollout status deploy/mlflow --timeout=10s
  bid="^https://github\.com/MicheleCampi/model-promotion-bridge/\.github/workflows/release\.yml@refs/tags/${BRIDGE_VERSION//./\\.}\$"
  bdig=$(cosign verify --certificate-identity-regexp "$bid" --certificate-oidc-issuer https://token.actions.githubusercontent.com \
    "$BRIDGE_IMAGE:$BRIDGE_VERSION" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["critical"]["image"]["docker-manifest-digest"])')
  [[ "$bdig" =~ ^sha256:[0-9a-f]{64}$ ]] || { say "bridge image signature not verified"; exit 1; }
  kubectl kustomize "https://github.com/MicheleCampi/model-promotion-bridge//config/default?ref=$BRIDGE_VERSION" \
    | sed "s|image: $BRIDGE_IMAGE:.*|image: $BRIDGE_IMAGE@$bdig|" | k apply --server-side -f - >/dev/null
  k -n model-promotion-bridge-system patch deploy model-promotion-bridge-controller-manager --type merge \
    -p '{"spec":{"template":{"spec":{"nodeSelector":{"pool":"system"}}}}}' >/dev/null
  wait_for "bridge ready" 300 k -n model-promotion-bridge-system rollout status deploy/model-promotion-bridge-controller-manager --timeout=10s
  say "bridge $BRIDGE_VERSION: image $bdig, cosign signature verified"

  # Serving namespace, router.
  k apply -f "$HERE/manifests/serving.yaml" >/dev/null
  helm upgrade -i router "$ROUTER_CHART" --version "$ROUTER_VERSION" -n "$NS" --wait --timeout 300s \
    -f "$HERE/manifests/router-values.yaml" --set router.epp.image.tag="$EPP_IMAGE_TAG" --set router.proxy.image="$ENVOY_IMAGE" \
    --set "router.proxy.upstreamIdleTimeout=${ENVOY_UPSTREAM_IDLE_S}s" >/dev/null
  # Not standard, said in the README: the chart has no nodeSelector value; the
  # patch is undone by a helm upgrade and reapplied here.
  ks patch deploy router-epp --type merge -p '{"spec":{"template":{"spec":{"nodeSelector":{"pool":"system"}}}}}' >/dev/null
  wait_for "router ready" 300 ks rollout status deploy/router-epp --timeout=10s

  # Telemetry.
  k create namespace monitoring --dry-run=client -o yaml | k apply -f - >/dev/null
  k -n monitoring create secret generic grafana-cloud-credentials --from-literal=url="$GC_PROM_URL" \
    --from-literal=user="$GC_PROM_USER" --from-literal=token="$GC_PROM_TOKEN" --dry-run=client -o yaml | k apply -f - >/dev/null
  helm pull kube-state-metrics --repo https://prometheus-community.github.io/helm-charts --version "$KSM_CHART_VERSION" -d "$STATE"
  echo "$KSM_CHART_SHA256  $STATE/kube-state-metrics-$KSM_CHART_VERSION.tgz" | sha256sum -c -
  helm upgrade -i ksm "$STATE/kube-state-metrics-$KSM_CHART_VERSION.tgz" -n monitoring -f "$HERE/manifests/ksm-values.yaml" --wait >/dev/null
  k apply -f "$REPO/gitops/monitoring/alloy-rbac.yaml" >/dev/null
  helm pull alloy --repo https://grafana.github.io/helm-charts --version "$ALLOY_CHART_VERSION" -d "$STATE"
  echo "$ALLOY_CHART_SHA256  $STATE/alloy-$ALLOY_CHART_VERSION.tgz" | sha256sum -c -
  helm upgrade -i alloy "$STATE/alloy-$ALLOY_CHART_VERSION.tgz" -n monitoring -f "$HERE/manifests/alloy-values.yaml" --wait >/dev/null
  say "up: operator, Kyverno, MLflow, bridge, router, kube-state-metrics, Alloy; RAM used $(free -g | awk '/^Mem:/{print $3"/"$2}') GiB"
  ;;

models)
  # The signed sets, pulled by tag and copied out of the image (a model as an
  # OCI image): the pods verify the signature, not the registry.
  for rev in "$REV_A" "$REV_B"; do
    d=$SOAK_DIR/models/$rev
    if [ ! -s "$d/model/model.sig" ]; then
      docker pull -q "$MODEL_OCI:$rev" >/dev/null
      say "model image $MODEL_OCI:$rev = $(docker image inspect --format '{{index .RepoDigests 0}}' "$MODEL_OCI:$rev")"
      cid=$(docker create "$MODEL_OCI:$rev" /x); mkdir -p "$d"
      docker cp "$cid:/model" "$d/"; docker rm "$cid" >/dev/null
    fi
    AWS_ACCESS_KEY_ID=soak AWS_SECRET_ACCESS_KEY=soak AWS_DEFAULT_REGION=eu-west-1 "$SOAK_DIR/venv/bin/python" -I - "$d/model" "$(uri_of "$rev")" <<'EOF'
import os, sys, boto3
d, uri = sys.argv[1], sys.argv[2]
bucket, prefix = uri[len("s3://"):].split("/", 1)
s3 = boto3.client("s3", endpoint_url="http://127.0.0.1:8333")
try:
    s3.create_bucket(Bucket=bucket)
except s3.exceptions.BucketAlreadyOwnedByYou:
    pass
for f in sorted(os.listdir(d)):
    s3.upload_file(os.path.join(d, f), bucket, f"{prefix}/{f}")
print(f"{uri}: {len(os.listdir(d))} files")
EOF
  done
  # Tampered (chaos C5): A's signed files and signature, config.json changed after signing.
  t=$SOAK_DIR/models/tampered; rm -rf "$t"; mkdir -p "$t"; cp -r "$SOAK_DIR/models/$REV_A/model" "$t/"
  printf '\n' >> "$t/model/config.json"
  AWS_ACCESS_KEY_ID=soak AWS_SECRET_ACCESS_KEY=soak AWS_DEFAULT_REGION=eu-west-1 "$SOAK_DIR/venv/bin/python" -I - "$t/model" "$(uri_tampered)" <<'EOF'
import os, sys, boto3
d, uri = sys.argv[1], sys.argv[2]
bucket, prefix = uri[len("s3://"):].split("/", 1)
s3 = boto3.client("s3", endpoint_url="http://127.0.0.1:8333")
for f in sorted(os.listdir(d)):
    s3.upload_file(os.path.join(d, f), bucket, f"{prefix}/{f}")
print(f"tampered copy at {uri}")
EOF
  # Registry: v1 = A, v2 = B, v3 = tampered (A's revision tag); alias production -> A.
  if ! reg show "$REGISTERED" production >/dev/null 2>&1; then
    reg register "$REGISTERED" "$(uri_of "$REV_A")" "$REV_A" "revision A, signed" | tee "$STATE/version-A"
    reg register "$REGISTERED" "$(uri_of "$REV_B")" "$REV_B" "revision B, signed" | tee "$STATE/version-B"
    reg register "$REGISTERED" "$(uri_tampered)" "$REV_A" "revision A, tampered after signing" | tee "$STATE/version-tampered"
    reg alias "$REGISTERED" production "$(cat "$STATE/version-A")"
  fi
  S3_IP=$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' s3)
  python3 "$HERE/promotion.py" "$VLLM_IMAGE" "$MODEL" "$SIGNER" "$S3_IP" | ks apply -f - >/dev/null
  # Time for the operator to carry a changed spec into the Deployment, so the
  # wait below sees its rollout (3 pods) and not the old pods (phase 0, 11/12).
  sleep 30
  # The VllmService status of operator v0.24.0 has phase and message only (no
  # replica counts): the counts come from its Deployment.
  # The rollout must be the one of the spec just applied: its Deployment
  # carries this spec's OMP_NUM_THREADS and only 2 pods, all updated and
  # ready (phase 0 finding, 10/12: the wait passed on the old pods).
  wait_for "2 replicas Ready and Serving" 1800 sh -c "[ \"\$(kubectl --context kind-$CLUSTER -n $NS get mp qwen -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].reason}')\" = Serving ] && [ \"\$(kubectl --context kind-$CLUSTER -n $NS get vllmservice qwen -o jsonpath='{.status.phase}')\" = Ready ] && [ \"\$(kubectl --context kind-$CLUSTER -n $NS get deploy qwen -o jsonpath='{.spec.template.spec.containers[?(@.name==\"inference\")].env[?(@.name==\"OMP_NUM_THREADS\")].value}')\" = 2 ] && [ \"\$(kubectl --context kind-$CLUSTER -n $NS get deploy qwen -o jsonpath='{.metadata.generation}/{.status.observedGeneration} {.status.replicas}/{.status.updatedReplicas}/{.status.readyReplicas}')\" = \"\$(kubectl --context kind-$CLUSTER -n $NS get deploy qwen -o jsonpath='{.metadata.generation}/{.metadata.generation}') 2/2/2\" ] && [ \"\$(kubectl --context kind-$CLUSTER -n $NS get pods -l app=qwen --no-headers | wc -l)\" = 2 ]"
  # Each replica on 2 exclusive cores (Guaranteed, static CPU manager): a pod
  # that sees more cores than its quota runs one OpenMP thread per core and
  # stalls (phase 0 finding, 10/12): stop here rather than calibrate that.
  for p in $(ks get pods -l app=qwen -o name); do
    cpus=$(ks exec "$p" -c inference -- grep Cpus_allowed_list /proc/1/status | awk '{print $2}') || { say "$p: cannot read its cpus (kubectl exec failed)"; exit 1; }
    say "$p on $(ks get "$p" -o jsonpath='{.spec.nodeName}'), qos $(ks get "$p" -o jsonpath='{.status.qosClass}'), Cpus_allowed_list $cpus"
    n=$(python3 -c 'import sys; print(sum(int(b)-int(a)+1 for a,_,b in (r.partition("-") if "-" in r else (r,"",r) for r in sys.argv[1].split(","))))' "$cpus")
    [ "$n" = 2 ] || { say "$p sees $n cpus, not 2: static CPU manager not in effect (run.sh cpu-static)"; exit 1; }
  done
  ;;

cpu-static)
  # Static CPU manager on the model nodes (README "Set-up"), idempotent. kind
  # ignores a worker's KubeletConfiguration patch, so the kubelet config is
  # edited in the node and the kubelet restarted; the old state file must go
  # when the policy or the reserved cores change, or the kubelet refuses to
  # start; running pods keep their cores. Each model node has 5 cores of its
  # own, so a rollout's surge pod (2 more) fits beside the replica (phase 0
  # finding, 10/12: with 4, it stayed Pending).
  # CPU layout: each node container on its own cores (README "Set-up").
  docker update --cpuset-cpus "$CPUS_CONTROL_PLANE" "$CLUSTER-control-plane" >/dev/null
  docker update --cpuset-cpus "$CPUS_MODEL_A" "$CLUSTER-worker2" >/dev/null
  docker update --cpuset-cpus "$CPUS_MODEL_B" "$CLUSTER-worker3" >/dev/null
  docker update --cpuset-cpus "$CPUS_SYSTEM" "$CLUSTER-worker" >/dev/null
  for n in control-plane worker worker2 worker3; do say "node $CLUSTER-$n cpuset $(docker inspect -f '{{.HostConfig.CpusetCpus}}' "$CLUSTER-$n")"; done
  for nr in "$CLUSTER-worker2:$RESERVED_MODEL_A" "$CLUSTER-worker3:$RESERVED_MODEL_B"; do
    node=${nr%%:*}; reserved=${nr#*:}
    if ! { docker exec "$node" grep -qx 'cpuManagerPolicy: static' /var/lib/kubelet/config.yaml && docker exec "$node" grep -qx "reservedSystemCPUs: \"$reserved\"" /var/lib/kubelet/config.yaml; }; then
      docker exec "$node" sed -i '/^cpuManagerPolicy:/d;/^reservedSystemCPUs:/d' /var/lib/kubelet/config.yaml
      printf 'cpuManagerPolicy: static\nreservedSystemCPUs: "%s"\n' "$reserved" | docker exec -i "$node" tee -a /var/lib/kubelet/config.yaml >/dev/null
      docker exec "$node" rm -f /var/lib/kubelet/cpu_manager_state
      docker exec "$node" systemctl restart kubelet
    fi
    wait_for "$node static CPU manager" 180 sh -c "docker exec $node cat /var/lib/kubelet/cpu_manager_state | grep -q '\"policyName\":\"static\"'"
    wait_for "$node Ready" 180 sh -c "[ \"\$(kubectl --context kind-$CLUSTER get node $node -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"
    say "$node cpu_manager_state $(docker exec "$node" cat /var/lib/kubelet/cpu_manager_state)"
  done
  ;;

calibrate)
  # T and P (closed loop) and C (ladder), trace-replay's rules and code, on the
  # router with both replicas (README "Traffic", "SLIs and SLOs").
  TR=$REPO/experiments/trace-replay
  [ -s "$SOAK_DIR/trace/conv.csv" ] || python3 -I "$HERE/trace_week.py" download "$SOAK_DIR/trace"
  mkdir -p "$STATE/pod-input"
  python3 -I "$HERE/trace_week.py" lengths "$SOAK_DIR/trace" "$STATE/pod-input/lengths.json"
  ks create configmap calib-in --from-file="$STATE/pod-input/lengths.json" --from-file="$TR/replay.py" --dry-run=client -o yaml | ks apply -f - >/dev/null
  calib() { # calib NAME ARGS...: one replay.py pod; its summary line
    local name=$1; shift
    ks delete pod "$name" --ignore-not-found --wait >/dev/null
    local args; args=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' /in/replay.py "$@")
    ks apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $name}
spec:
  restartPolicy: Never
  nodeSelector: {pool: system}
  containers:
    - name: replay
      image: $LOADGEN_IMAGE
      command: ["python3"]
      args: $args
      resources: {requests: {cpu: "1", memory: 256Mi}}
      volumeMounts: [{name: in, mountPath: /in}]
  volumes: [{name: in, configMap: {name: calib-in}}]
EOF
    wait_for "$name finished" 3600 sh -c "kubectl --context kind-$CLUSTER -n $NS get pod $name -o jsonpath='{.status.phase}' | grep -qE 'Succeeded|Failed'"
    ks logs "$name" > "$STATE/$name.jsonl"
    grep '"summary"' "$STATE/$name.jsonl" | tee -a "$LOG"
  }
  URL=http://router-epp:8081
  calib calib-low --arm calib-low --url "$URL" --model "$MODEL" --lengths /in/lengths.json --closed 40 >/dev/null
  read -r T P < <(python3 - "$STATE/calib-low.jsonl" <<'PY'
import json, math, sys
s = next(json.loads(l)["summary"] for l in open(sys.argv[1]) if '"summary"' in l)
print(math.ceil(2 * s["ttft_p95"] * 10) / 10, math.ceil(2 * s["tpot_p95"] * 100) / 100)
PY
)
  say "calibrate: T = $T s, P = $P s (2 x p95, one request at a time)"
  pass=0; fail=
  # Rungs below trace-replay's 0.5: the AVX2 host serves less (phase 0, 11/12).
  for r in 0.125 0.25 0.5 1 2 4 8 16; do
    calib "calib-$(echo "$r" | tr . p)" --arm calib-rate --url "$URL" --model "$MODEL" --lengths /in/lengths.json \
      --poisson "$r" --duration 60 --ttft-slo "$T" --tpot-slo "$P" --seed 20261210 >/dev/null
    if python3 - "$STATE/calib-$(echo "$r" | tr . p).jsonl" "$T" "$P" <<'PY'
import json, sys
s = next(json.loads(l)["summary"] for l in open(sys.argv[1]) if '"summary"' in l)
ok = s["failed"] == 0 and s["ttft_p95"] <= float(sys.argv[2]) and (s["tpot_p95"] is None or s["tpot_p95"] <= float(sys.argv[3]))
sys.exit(0 if ok else 1)
PY
    then pass=$r; else fail=$r; break; fi
  done
  [ "$pass" != 0 ] || { say "calibrate: even 0.125 req/s breaks T/P; stop"; exit 1; }
  if [ -n "$fail" ]; then
    mid=$(python3 -c "print(round(($pass + $fail) / 2, 3))")
    calib calib-mid --arm calib-rate --url "$URL" --model "$MODEL" --lengths /in/lengths.json \
      --poisson "$mid" --duration 60 --ttft-slo "$T" --tpot-slo "$P" --seed 20261210 >/dev/null
    python3 - "$STATE/calib-mid.jsonl" "$T" "$P" <<'PY' && pass=$mid
import json, sys
s = next(json.loads(l)["summary"] for l in open(sys.argv[1]) if '"summary"' in l)
ok = s["failed"] == 0 and s["ttft_p95"] <= float(sys.argv[2]) and (s["tpot_p95"] is None or s["tpot_p95"] <= float(sys.argv[3]))
sys.exit(0 if ok else 1)
PY
  fi
  printf '{"T": %s, "P": %s, "C": %s}\n' "$T" "$P" "$pass" | tee "$STATE/calibration.json"
  say "calibrate: C = $pass req/s (2 replicas through the router)"
  ;;

schedule)
  C=$(python3 -c "import json; print(json.load(open('$STATE/calibration.json'))['C'])")
  python3 -I "$HERE/trace_week.py" build "$SOAK_DIR/trace" "$C" "$SOAK_DIR/schedule.csv.gz" | tee -a "$LOG"
  chown -R 1000:1000 "$SOAK_DIR/data" "$SOAK_DIR/control"
  ;;

start)
  read -r T P < <(python3 -c "import json; d=json.load(open('$STATE/calibration.json')); print(d['T'], d['P'])")
  ks create configmap soak-slo --from-literal=SLO_TTFT_S="$T" --from-literal=SLO_TPOT_S="$P" --from-literal=MODEL="$MODEL" \
    --dry-run=client -o yaml | ks apply -f - >/dev/null
  ks create configmap soak-driver --from-file="$HERE/driver.py" --dry-run=client -o yaml | ks apply -f - >/dev/null
  sed "s|__LOADGEN_IMAGE__|$LOADGEN_IMAGE|" "$HERE/manifests/driver.yaml" | ks apply -f - >/dev/null
  wait_for "driver running" 300 ks rollout status deploy/soak-driver --timeout=10s
  say "start: driver running, T = $T s, P = $P s; first request at $(ks logs deploy/soak-driver | head -1)"
  ;;

seal)
  start=${2:?START_EPOCH}
  [ ! -e "$STATE/calendar.json" ] || { say "calendar already sealed: $(sha256sum "$STATE/calendar.json")"; exit 1; }
  h=$(python3 -I "$HERE/chaos.py" plan "$start" "$STATE/calendar.json")
  say "chaos calendar sealed: sha256 $h (goes in README amendment 3; the file is not to be opened before the end)"
  ;;

systemd)
  for u in soak-chaos.service soak-chaos.timer soak-snapshot.service soak-snapshot.timer; do
    sed -e "s|__HERE__|$HERE|g" -e "s|__SOAK_DIR__|$SOAK_DIR|g" "$HERE/systemd/$u" > "/etc/systemd/system/$u"
  done
  systemctl daemon-reload
  systemctl enable --now soak-chaos.timer soak-snapshot.timer
  systemctl list-timers 'soak-*' --no-pager | tee -a "$LOG"
  ;;

status)
  rdy="$(ks get vllmservice qwen -o jsonpath='{.status.phase}' 2>/dev/null || echo "?") $(ks get deploy qwen -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null || echo "?")"
  mp=$(ks get mp qwen -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null || echo "?")
  m=$(ks exec deploy/soak-driver -- python3 -c 'import urllib.request as u; print(u.urlopen("http://127.0.0.1:9100/metrics").read().decode())' 2>/dev/null \
    | python3 -c '
import re, sys
c = {}
for l in sys.stdin:
    m = re.match(r"soak_requests_total\{workload=\"(\w+)\",outcome=\"(\w+)\"\} (\d+)", l)
    if m: c[m[2]] = c.get(m[2], 0) + int(m[3])
n = sum(c.values()) or 1
e, bad = c.get("error", 0) / n, (n - c.get("good", 0)) / n
print(f"requests {n} (since driver start), errors {e:.3%} of 0.5 %, not good {bad:.2%} of 5 %")' || echo "driver ?")
  echo "$(ts) vllm $rdy, promotion $mp, $m, RAM $(free -g | awk '/^Mem:/{print $3"/"$2}') GiB, disk $(df -h --output=pcent "$SOAK_DIR" | tail -1 | tr -d ' ')"
  ;;

snapshot)
  d=$SOAK_DIR/evidence/$(date -u +%F); mkdir -p "$d"
  { k get nodes -o wide; k get pods -A -o wide; ks get mp,vllmservice -o yaml; } > "$d/state.txt" 2>&1 || true
  k get events -A --sort-by=.lastTimestamp > "$d/events.txt" 2>&1 || true
  cp "$STATE/chaos-log.jsonl" "$d/" 2>/dev/null || true
  du -sh "$SOAK_DIR"/data > "$d/sizes.txt"; free -m >> "$d/sizes.txt"; df -h "$SOAK_DIR" >> "$d/sizes.txt"
  bash "$0" status >> "$d/status.txt" 2>&1 || true
  ;;

promote)
  v=${2:?A | B | tampered | a version number}
  case "$v" in A|B|tampered) v=$(cat "$STATE/version-$v") ;; esac
  reg alias "$REGISTERED" production "$v" | tee -a "$LOG"
  ;;

slow)
  # Chaos C6 and its rollback: --max-num-seqs 1 in the promotion's target spec.
  case "${2:?on | off}" in
    on)  ks get mp qwen -o json | python3 -c 'import json,sys; o=json.load(sys.stdin); a=o["spec"]["target"]["spec"]["extraArgs"]; a += [] if "--max-num-seqs" in a else ["--max-num-seqs", "1"]; print(json.dumps({"spec":{"target":{"spec":{"extraArgs":a}}}}))' > "$STATE/slow.json" ;;
    off) ks get mp qwen -o json | python3 -c 'import json,sys; o=json.load(sys.stdin); a=o["spec"]["target"]["spec"]["extraArgs"]; i=a.index("--max-num-seqs") if "--max-num-seqs" in a else None; a = a if i is None else a[:i]+a[i+2:]; print(json.dumps({"spec":{"target":{"spec":{"extraArgs":a}}}}))' > "$STATE/slow.json" ;;
  esac
  ks patch mp qwen --type merge --patch-file "$STATE/slow.json" | tee -a "$LOG"
  ;;

operator-upgrade)
  # Chaos C3: the operator's newest chart if newer than the installed one
  # (signature verified as in "up"), else a rolling restart of its Deployment.
  latest=$(helm show chart oci://ghcr.io/michelecampi/charts/vllm-coldstart-operator 2>/dev/null | awk '/^version:/{print $2}')
  installed=$(helm list -n vllm-operator-system -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["chart"].rsplit("-",1)[1])')
  if [ -n "$latest" ] && [ "$(printf '%s\n%s\n' "$installed" "$latest" | sort -V | tail -1)" != "$installed" ]; then
    id="^https://github\.com/MicheleCampi/vllm-coldstart-operator/\.github/workflows/release-image\.yml@refs/tags/v${latest//./\\.}\$"
    cosign verify --certificate-identity-regexp "$id" --certificate-oidc-issuer https://token.actions.githubusercontent.com \
      "ghcr.io/michelecampi/charts/vllm-coldstart-operator:$latest" >/dev/null
    helm upgrade vcso oci://ghcr.io/michelecampi/charts/vllm-coldstart-operator --version "$latest" -n vllm-operator-system \
      --reuse-values --wait --timeout 10m >/dev/null
    say "C3: operator $installed -> $latest (signature verified)"
  else
    k -n vllm-operator-system rollout restart deploy
    k -n vllm-operator-system rollout status deploy --timeout=300s
    say "C3: operator $installed is the newest; rolling restart"
  fi
  ;;

down)
  kind delete cluster --name "$CLUSTER"
  docker rm -f s3 >/dev/null 2>&1 || true
  say "down: cluster and S3 container deleted; $SOAK_DIR kept"
  ;;
*) sed -n '2,22p' "$0"; exit 2 ;;
esac
