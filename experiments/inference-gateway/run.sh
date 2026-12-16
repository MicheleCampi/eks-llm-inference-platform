#!/usr/bin/env bash
# Gateway API + InferencePool (llm-d-router gateway mode behind agentgateway)
# against the standalone router the platform runs today, on kind, simulator
# backend, zero cloud cost. Protocol and hypotheses: README.md (written before
# any run). ADR: docs/adr/0005-gateway-api-inference-pool.md.
# Phases, one per command:
#   bash run.sh up                     kind cluster, namespace, scripts as ConfigMaps
#   bash run.sh gateway                Gateway API + InferencePool CRDs, agentgateway, the Gateway (H1)
#   bash run.sh backend                simulators: pool A (4 replicas), pool B (2)
#   bash run.sh arm ARM REP            loadgen run (H2, H3); ARM = service | standalone | gateway
#                                      | gateway-failclose (amendment 1, D1)
#   bash run.sh latency ARM            one request at a time (H4); ARM = service | standalone | gateway
#   bash run.sh drill ARM MODE REP     EPP down for 30 s under a steady probe (H5, H6);
#                                      ARM = standalone | gateway, MODE = failopen | failclose
#   bash run.sh pools                  two InferencePools behind one Gateway (H7)
#   bash run.sh report                 tables and verdicts from results/
#   bash run.sh down                   delete the kind cluster
# Needs: docker, kind, kubectl, helm, python3, curl, sha256sum.
set -euo pipefail
cd "$(dirname "$0")"
. ./versions.env
# Load generator, simulator manifests and the standalone router values are
# the prefix-routing experiment's, unchanged, so the arms compare with it.
PR=../prefix-routing
. "$PR/envoy-idle.sh"
mkdir -p results
phase=${1:?phase: up | gateway | backend | arm | latency | drill | pools | report | down}
LOG="results/run.log"
ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
say() { echo "$(ts) $*" | tee -a "$LOG"; }
k() { kubectl -n "$NS" "$@"; }
# Public charts, pulled anonymously (a stale ghcr.io login gets 403 on public
# charts: kind-serving, 2026-11-19).
HELM_ANON=$(mktemp -d); trap 'rm -rf "${HELM_ANON:?}"' EXIT
echo '{}' > "$HELM_ANON/config.json"
helm() { DOCKER_CONFIG="$HELM_ANON" HELM_REGISTRY_CONFIG="$HELM_ANON/config.json" command helm "$@"; }
CHARTS=results/charts

# pull_chart OCI VERSION SHA256: pull once, refuse a .tgz whose SHA-256 is not
# the pin (the chart's OCI layer digest); prints the local path.
pull_chart() {
  local ref=$1 ver=$2 want=$3 f
  f="$CHARTS/$(basename "$ref")-$ver.tgz"
  if [ ! -f "$f" ]; then
    mkdir -p "$CHARTS"
    helm pull "$ref" --version "$ver" -d "$CHARTS" >/dev/null
  fi
  echo "$want  $f" | sha256sum -c --quiet - >&2 || { echo "chart $ref $ver: SHA-256 is not the pin" >&2; exit 1; }
  echo "$f"
}

ready_targets() {  # LABEL=VALUE -> ip:8000 of Ready, non-terminating pods
  k get pods -l "$1" -o json | python3 -c '
import json, sys
ps = json.load(sys.stdin)["items"]
ok = [p["status"]["podIP"] + ":8000" for p in ps
      if not p["metadata"].get("deletionTimestamp")
      and any(c["type"] == "Ready" and c["status"] == "True" for c in p["status"].get("conditions", []))]
print(",".join(sorted(ok)))'
}

reset_backend() {  # empty simulated prefix caches: restart pool A
  k rollout restart deploy/model >/dev/null
  k rollout status deploy/model --timeout=180s >/dev/null
  for _ in $(seq 1 60); do
    [ "$(k get pods -l app=model --no-headers | wc -l)" = 4 ] && break
    sleep 2
  done
}

gateway_url() {
  local svc
  svc=$(k get svc -l gateway.networking.k8s.io/gateway-name=inference-gateway -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  echo "http://${svc:-inference-gateway}:80"
}

# wiring REL: seconds from now until the Gateway is Programmed, the release's
# HTTPRoute is Accepted with ResolvedRefs and its InferencePool is Accepted
# with ResolvedRefs for that Gateway (H1); statuses kept in results/.
wiring() {
  local rel=$1 t0=$SECONDS out
  while :; do
    out=$(python3 - "$rel" <<'PY'
import json, subprocess, sys
rel = sys.argv[1]
def get(kind, name):
    r = subprocess.run(["kubectl", "-n", "bench", "get", kind, name, "-o", "json"], capture_output=True, text=True)
    return json.loads(r.stdout) if r.returncode == 0 else {}
def true(conds, t):
    return any(c.get("type") == t and c.get("status") == "True" for c in conds or [])
gw = get("gateway", "inference-gateway")
hr = get("httproute", rel)
ip = get("inferencepool", rel)
g = true(gw.get("status", {}).get("conditions"), "Programmed")
h = any(true(p.get("conditions"), "Accepted") and true(p.get("conditions"), "ResolvedRefs")
        for p in hr.get("status", {}).get("parents", []) if p.get("parentRef", {}).get("name") == "inference-gateway")
i = any(true(p.get("conditions"), "Accepted") and true(p.get("conditions"), "ResolvedRefs")
        for p in ip.get("status", {}).get("parents", []) if p.get("parentRef", {}).get("name") == "inference-gateway")
print(f"gateway_programmed={g} httproute_ok={h} inferencepool_ok={i}")
PY
)
    if [[ $out == *"=False"* ]]; then
      [ $((SECONDS - t0)) -lt 180 ] || { say "wiring $rel NOT complete after 180 s: $out"; return 1; }
      sleep 1
    else
      say "wiring $rel complete after $((SECONDS - t0)) s: $out"
      echo "{\"wiring\": {\"release\": \"$rel\", \"seconds\": $((SECONDS - t0))}}" >> results/wiring.jsonl
      for kind in gateway httproute inferencepool; do k get "$kind" -o yaml > "results/status-$rel-$kind.yaml"; done
      return 0
    fi
  done
}

install_router() {  # ARM [failopen|failclose]: install the arm's router, wait for it; prints its URL
  local arm=$1 mode=${2:-failopen} chart fm
  case "$arm" in
    standalone)
      chart=$(pull_chart "$ROUTER_STANDALONE_CHART" "$ROUTER_VERSION" "$ROUTER_STANDALONE_CHART_SHA256")
      helm upgrade -i router "$chart" -n "$NS" --wait --timeout 300s \
        -f "$PR/values/router.yaml" -f "$PR/values/prefix.yaml" \
        --set router.epp.image.tag="$EPP_IMAGE_TAG" --set router.proxy.image="$ENVOY_IMAGE" "${ENVOY_IDLE_SET[@]}" >/dev/null
      envoy_upstream_idle_check "$NS" >> "$LOG"
      k rollout status deploy/router-epp --timeout=300s >/dev/null
      echo "http://router-epp:8081" ;;
    gateway)
      fm=FailOpen; [ "$mode" = failclose ] && fm=FailClose
      chart=$(pull_chart "$ROUTER_GATEWAY_CHART" "$ROUTER_VERSION" "$ROUTER_GATEWAY_CHART_SHA256")
      helm upgrade -i pool-a "$chart" -n "$NS" --wait --timeout 300s -f values/gateway.yaml \
        --set router.epp.image.tag="$EPP_IMAGE_TAG" --set router.inferencePool.failureMode="$fm" >/dev/null
      k rollout status deploy/pool-a-epp --timeout=300s >/dev/null
      wiring pool-a >&2
      gateway_url ;;
    service) echo "http://model:8000" ;;
    *) echo "unknown arm $arm" >&2; exit 1 ;;
  esac
}

uninstall_routers() {
  helm uninstall router -n "$NS" --wait >/dev/null 2>&1 || true
  helm uninstall pool-a -n "$NS" --wait >/dev/null 2>&1 || true
  helm uninstall pool-b -n "$NS" --wait >/dev/null 2>&1 || true
}

# run_pod NAME SCRIPT ARGS...: python3 /app/SCRIPT ARGS in a pod; output to stdout.
run_pod() {
  local name=$1; shift
  local args
  args=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$@")
  k delete pod "$name" --ignore-not-found --wait >/dev/null
  k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $name
spec:
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: run
      image: $LOADGEN_IMAGE
      command: ["python3"]
      args: $args
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
      resources:
        requests: {cpu: 100m, memory: 64Mi}
      volumeMounts:
        - {name: app, mountPath: /app}
  volumes:
    - name: app
      configMap: {name: scripts}
EOF
}

wait_pod() {  # NAME OUT: wait for the pod to finish, keep its log
  local name=$1 out=$2 t0=$SECONDS
  until [[ "$(k get pod "$name" -o jsonpath='{.status.phase}')" =~ ^(Succeeded|Failed)$ ]]; do
    [ $((SECONDS - t0)) -lt 1800 ] || { echo "$name timed out"; exit 1; }
    sleep 2
  done
  k logs "$name" > "$out"
  [ "$(k get pod "$name" -o jsonpath='{.status.phase}')" = Succeeded ] || { tail -20 "$out"; exit 1; }
  grep '"summary"' "$out" | tee -a "$LOG"
}

case "$phase" in
up)
  grep -qx "$CLUSTER" <<<"$(kind get clusters)" || kind create cluster --name "$CLUSTER" --image "$KIND_NODE_IMAGE" --wait 120s | tee -a "$LOG"
  kubectl config use-context "kind-$CLUSTER" >/dev/null
  say "kind $(kind version); kubernetes $(kubectl version -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)["serverVersion"]["gitVersion"])')"
  say "cpu: $(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo | head -1), $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo)"
  kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  k create configmap scripts --from-file="$PR/loadgen.py" --from-file=probe.py --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  k apply -f "$PR/manifests/service.yaml" >/dev/null
  ;;
gateway)
  for c in GW GAIE; do
    url_var=${c}_CRDS_URL; sum_var=${c}_CRDS_SHA256
    curl -fsSLo "results/$c-crds.yaml" "${!url_var}"
    echo "${!sum_var}  results/$c-crds.yaml" | sha256sum -c --quiet -
    kubectl apply --server-side -f "results/$c-crds.yaml" >/dev/null
    say "CRDs $c from ${!url_var} (SHA-256 checked)"
  done
  kubectl wait --for=condition=Established crd/gateways.gateway.networking.k8s.io crd/httproutes.gateway.networking.k8s.io crd/inferencepools.inference.networking.k8s.io --timeout=60s >/dev/null
  crds=$(pull_chart "$AGW_CRDS_CHART" "$AGW_VERSION" "$AGW_CRDS_CHART_SHA256")
  agw=$(pull_chart "$AGW_CHART" "$AGW_VERSION" "$AGW_CHART_SHA256")
  helm upgrade -i agentgateway-crds "$crds" -n agentgateway-system --create-namespace --wait >/dev/null
  helm upgrade -i agentgateway "$agw" -n agentgateway-system --wait --timeout 300s \
    --set inferenceExtension.enabled=true \
    --set image.registry="${AGW_CONTROLLER_IMAGE%/*}" \
    --set controller.image.repository="${AGW_CONTROLLER_IMAGE##*/}" \
    --set controller.image.tag="$AGW_VERSION@$AGW_CONTROLLER_DIGEST" \
    --set controller.resources.requests.cpu=100m --set controller.resources.requests.memory=128Mi >/dev/null
  kubectl wait --for=condition=Accepted gatewayclass/agentgateway --timeout=120s >/dev/null
  sed -e "s|__AGW_REGISTRY__|${AGW_PROXY_IMAGE%/*}|" -e "s|__AGW_REPOSITORY__|${AGW_PROXY_IMAGE##*/}|" \
      -e "s|__AGW_VERSION__|$AGW_VERSION|" -e "s|__AGW_PROXY_DIGEST__|$AGW_PROXY_DIGEST|" manifests/gateway.yaml | k apply -f - >/dev/null
  t0=$SECONDS
  kubectl -n "$NS" wait --for=condition=Programmed gateway/inference-gateway --timeout=180s >/dev/null
  say "gateway inference-gateway Programmed after $((SECONDS - t0)) s; url $(gateway_url)"
  kubectl get gatewayclass agentgateway -o yaml > results/gatewayclass.yaml
  # What runs, by digest (evidence: the pins are what the node pulled).
  { kubectl get pods -A -o json | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    for c in p.get("status", {}).get("containerStatuses", []):
        if "agentgateway" in c["image"] or "agentgateway" in p["metadata"]["namespace"]:
            print(p["metadata"]["namespace"], p["metadata"]["name"], c["image"], c["imageID"])'; } | tee results/images-agentgateway.txt | tee -a "$LOG"
  ;;
backend)
  sed "s|SIM_IMAGE|$SIM_IMAGE|" "$PR/manifests/sim.yaml" | k apply -f - >/dev/null
  sed "s|SIM_IMAGE|$SIM_IMAGE|" manifests/sim-b.yaml | k apply -f - >/dev/null
  k rollout status deploy/model --timeout=300s >/dev/null
  k rollout status deploy/model-b --timeout=300s >/dev/null
  say "pool A: $(ready_targets app=model); pool B: $(ready_targets app=model-b)"
  ;;
arm)
  arm=${2:?arm: service | standalone | gateway | gateway-failclose}; rep=${3:-1}
  reset_backend
  uninstall_routers
  if [ "$arm" = gateway-failclose ]; then url=$(install_router gateway failclose); else url=$(install_router "$arm"); fi
  [ "$arm" = service ] || sleep 15  # EPP discovers the pods and scrapes their metrics at least once
  say "arm $arm rep $rep via $url"
  run_pod loadgen /app/loadgen.py --arm "$arm" --url "$url" --model sim-qwen2.5-0.5b \
    --pods "$(ready_targets app=model)" --requests "${REQUESTS:-800}" --concurrency "${CONCURRENCY:-16}"
  wait_pod loadgen "results/arm-$arm-$rep.jsonl"
  [ "$arm" = service ] || k logs "deploy/$([ "$arm" = standalone ] && echo router-epp || echo pool-a-epp)" -c epp --tail=2000 > "results/arm-$arm-$rep.epp.log" 2>&1 || true
  if [[ $arm == gateway* ]]; then
    k logs -l gateway.networking.k8s.io/gateway-name=inference-gateway --tail=2000 > "results/arm-$arm-$rep.gateway.log" 2>&1 || true
    # The Gateway's data plane by digest (run 49732671548 recorded only the controller).
    k get pods -l gateway.networking.k8s.io/gateway-name=inference-gateway \
      -o jsonpath='{range .items[*]}{.metadata.name} {.status.containerStatuses[0].image} {.status.containerStatuses[0].imageID}{"\n"}{end}' \
      | tee -a results/images-agentgateway.txt >> "$LOG"
  fi
  uninstall_routers
  ;;
latency)
  arm=${2:?arm: service | standalone | gateway}
  uninstall_routers
  url=$(install_router "$arm")
  [ "$arm" = service ] || sleep 15
  say "latency $arm via $url"
  run_pod probe /app/probe.py --mode latency --arm "$arm" --url "$url" --model sim-qwen2.5-0.5b --requests "${REQUESTS:-300}"
  wait_pod probe "results/latency-$arm.jsonl"
  uninstall_routers
  ;;
drill)
  arm=${2:?arm: standalone | gateway}; mode=${3:?mode: failopen | failclose}; rep=${4:-1}
  [ "$arm" = gateway ] || [ "$mode" = failopen ] || { echo "standalone has no failure mode setting"; exit 1; }
  ev="results/drill-$arm-$mode-$rep.events"; : > "$ev"
  uninstall_routers
  url=$(install_router "$arm" "$mode")
  dep=$([ "$arm" = gateway ] && echo pool-a-epp || echo router-epp)
  sleep 15
  say "drill $arm $mode rep $rep via $url: EPP ($dep) to 0 at +30 s for 30 s"
  run_pod probe /app/probe.py --mode steady --arm "$arm-$mode" --url "$url" --model sim-qwen2.5-0.5b --rate 5 --seconds 180
  until [ "$(k get pod probe -o jsonpath='{.status.phase}')" = Running ]; do sleep 1; done
  echo "probe_start $(date +%s.%N)" >> "$ev"
  sleep 30
  echo "scale_down $(date +%s.%N)" >> "$ev"
  k scale "deploy/$dep" --replicas=0 >/dev/null
  until [ -z "$(k get pods -l "$(k get deploy "$dep" -o jsonpath='{.spec.selector.matchLabels}' | python3 -c 'import json,sys; print(",".join(f"{k}={v}" for k, v in json.load(sys.stdin).items()))')" -o name)" ]; do sleep 0.5; done
  echo "epp_gone $(date +%s.%N)" >> "$ev"
  sleep 30
  echo "scale_up $(date +%s.%N)" >> "$ev"
  k scale "deploy/$dep" --replicas=1 >/dev/null
  until [ "$(k get deploy "$dep" -o jsonpath='{.status.readyReplicas}')" = 1 ]; do sleep 0.5; done
  echo "epp_ready $(date +%s.%N)" >> "$ev"
  cat "$ev" | tee -a "$LOG"
  wait_pod probe "results/drill-$arm-$mode-$rep.jsonl"
  uninstall_routers
  ;;
pools)
  uninstall_routers
  url=$(install_router gateway)
  chart=$(pull_chart "$ROUTER_GATEWAY_CHART" "$ROUTER_VERSION" "$ROUTER_GATEWAY_CHART_SHA256")
  helm upgrade -i pool-b "$chart" -n "$NS" --wait --timeout 300s -f values/gateway.yaml -f values/gateway-b.yaml \
    --set router.epp.image.tag="$EPP_IMAGE_TAG" >/dev/null
  k rollout status deploy/pool-b-epp --timeout=300s >/dev/null
  wiring pool-b
  sleep 15
  say "pools via $url: A $(ready_targets app=model), B $(ready_targets app=model-b)"
  run_pod probe /app/probe.py --mode pools --arm gateway --url "$url" --model sim-qwen2.5-0.5b --model-b sim-b \
    --pods-a "$(ready_targets app=model)" --pods-b "$(ready_targets app=model-b)" --requests "${REQUESTS:-400}"
  wait_pod probe results/pools.jsonl
  k get httproute -o yaml > results/status-pools-httproutes.yaml
  uninstall_routers
  ;;
report)
  python3 report.py results | tee results/report.md
  ;;
down)
  kind delete cluster --name "$CLUSTER"
  ;;
*) echo "unknown phase $phase"; exit 1 ;;
esac
