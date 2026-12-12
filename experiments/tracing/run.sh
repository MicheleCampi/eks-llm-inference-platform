#!/usr/bin/env bash
# Distributed tracing across the inference path on kind, CPU only, zero cloud
# cost: client -> Envoy (router) -> EPP (endpoint picker) -> vLLM, one trace
# per request in Jaeger. Protocol and hypotheses: README.md (written before
# any run). Phases, one per command:
#   bash run.sh up        kind cluster (model cache mounted), namespace, Jaeger
#   bash run.sh backend   vLLM CPU, 2 replicas, tracing on
#   bash run.sh router    llm-d-router (chart of prefix-routing) with tracing on
#   bash run.sh measure   the client: phases low, burst, ab; then the traces
#   bash run.sh report    hypotheses H1-H5 from results/client.jsonl
#   bash run.sh down      delete the kind cluster
# Needs: docker, kind, kubectl, helm, python3; the vLLM image loaded as
# vllm-cpu-ci:pinned and the model in $HF_CACHE (the workflow does both).
set -euo pipefail
cd "$(dirname "$0")"
. ../prefix-routing/versions.env
. ./versions.env
CLUSTER=$TRACING_CLUSTER
mkdir -p results
phase=${1:?phase: up | backend | router | measure | report | down}
LOG="results/run.log"
ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
say() { echo "$(ts) $*" | tee -a "$LOG"; }
k() { kubectl -n "$NS" "$@"; }
HELM_ANON=$(mktemp -d); trap 'rm -rf "${HELM_ANON:?}"' EXIT
echo '{}' > "$HELM_ANON/config.json"
helm() { DOCKER_CONFIG="$HELM_ANON" HELM_REGISTRY_CONFIG="$HELM_ANON/config.json" command helm "$@"; }

case "$phase" in
up)
  HF_CACHE=${HF_CACHE:-$PWD/results/hf-cache}; mkdir -p "$HF_CACHE"
  cat > results/kind.yaml <<KIND
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraMounts:
      - hostPath: $HF_CACHE
        containerPath: /hf-cache
KIND
  kind get clusters | grep -qx "$CLUSTER" || kind create cluster --name "$CLUSTER" --image "$KIND_NODE_IMAGE" --config results/kind.yaml --wait 120s | tee -a "$LOG"
  kubectl config use-context "kind-$CLUSTER" >/dev/null
  say "kind $(kind version); kubernetes $(kubectl version -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)["serverVersion"]["gitVersion"])')"
  say "cpu: $(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo | head -1), $(nproc) cpus"
  kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  k create configmap client --from-file=client.py --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  sed "s|__JAEGER_IMAGE__|$JAEGER_IMAGE|" manifests/jaeger.yaml | k apply -f - >/dev/null
  k rollout status deploy/jaeger --timeout=300s | tee -a "$LOG"
  say "jaeger $JAEGER_IMAGE"
  ;;
backend)
  sed -e "s|__MODEL__|$MODEL|" -e "s|__MODEL_REVISION__|$MODEL_REVISION|" -e "s|__KEEPALIVE__|5|" manifests/vllm.yaml | k apply -f - >/dev/null
  t0=$SECONDS
  until [ "$(k get statefulset model -o jsonpath='{.status.readyReplicas}')" = 2 ]; do
    [ $((SECONDS - t0)) -lt 900 ] || { k logs -l app=model --tail=50 || true; exit 1; }
    echo "$((SECONDS - t0)) s: $(k get pods -l app=model --no-headers | awk '{print $1" "$2" "$3}' | paste -sd' ')"
    sleep 15
  done
  say "vllm $VLLM_CPU_VERSION: 2 replicas Ready after $((SECONDS - t0)) s, tracing to jaeger:4317"
  k logs model-0 | grep -iE 'otlp|opentelemetry|tracing' | head -5 | tee -a "$LOG" || true
  ;;
router)
  helm upgrade -i router "$ROUTER_CHART" --version "$ROUTER_VERSION" -n "$NS" --wait --timeout 300s \
    -f ../prefix-routing/values/router.yaml -f values/tracing.yaml \
    --set router.epp.image.tag="$EPP_IMAGE_TAG" --set router.proxy.image="$ENVOY_IMAGE" \
    --set router.proxy.upstreamIdleTimeout="${ENVOY_UPSTREAM_IDLE_S}s" >/dev/null
  k rollout status deploy/router-epp --timeout=300s | tee -a "$LOG"
  # A ConfigMap without the tracer is not an error; no ConfigMap with it is.
  traced=$(k get configmap -o name | while read -r cm; do if k get "$cm" -o yaml | grep -q 'envoy.tracers.opentelemetry'; then echo "$cm"; fi; done)
  [ -n "$traced" ] || { echo "no Envoy ConfigMap carries the OpenTelemetry tracer"; exit 1; }
  say "envoy tracer configured in $traced"
  sleep 15  # EPP discovers the pods and scrapes their metrics at least once
  say "router $ROUTER_VERSION with tracing (Envoy and EPP, 100 % of client-sampled requests)"
  ;;
measure)
  k delete pod client --ignore-not-found --wait >/dev/null
  args=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' /app/client.py \
    --url http://router-epp:8081 --jaeger http://jaeger:16686 --model "$MODEL")
  k apply -f - >/dev/null <<POD
apiVersion: v1
kind: Pod
metadata:
  name: client
spec:
  restartPolicy: Never
  containers:
    - name: client
      image: $LOADGEN_IMAGE
      command: ["python3"]
      args: $args
      resources:
        requests: {cpu: 100m, memory: 64Mi}
      volumeMounts:
        - {name: app, mountPath: /app}
  volumes:
    - name: app
      configMap: {name: client}
POD
  t0=$SECONDS
  until [[ "$(k get pod client -o jsonpath='{.status.phase}')" =~ ^(Succeeded|Failed)$ ]]; do
    [ $((SECONDS - t0)) -lt 5400 ] || { echo "client timed out"; exit 1; }
    echo "$((SECONDS - t0)) s: $(k logs client 2>&1 | grep progress | tail -1)"
    sleep 20
  done
  k logs client > results/client.jsonl 2> /dev/null || true
  [ "$(k get pod client -o jsonpath='{.status.phase}')" = Succeeded ] || { k logs client | tail -20; exit 1; }
  grep '"summary"' results/client.jsonl | tee -a "$LOG"
  k logs deploy/router-epp --all-containers --prefix --tail=-1 > results/router.log 2>&1 || true
  ;;
report)
  [ -s results/client.jsonl ] || { echo "no results yet"; exit 0; }
  grep '^{' results/client.jsonl > results/client.clean.jsonl || true
  python3 report.py results/client.clean.jsonl | tee results/report.md
  ;;
down)
  kind delete cluster --name "$CLUSTER"
  ;;
*) echo "unknown phase $phase"; exit 1 ;;
esac
