#!/usr/bin/env bash
# F1 of R3 isolated (D-0226): why a request held in the EPP's flow-control
# queue reaches the client as 500 "external processing failed" through
# agentgateway, and whether a backend timeout policy on the EPP Service
# restores the EPP's own 429. R1's bench (../inference-gateway: kind,
# Gateway API + InferencePool, agentgateway v1.8.1, EPP v1.1.0) with ONE
# simulated replica and an in-flight limit of 1, so a burst queues in the EPP.
# Protocol and hypotheses: README.md, written before any run.
#   bash run.sh up                 R1's bench (up, gateway, backend), pool A at 1 replica
#   bash run.sh arm ARM            ARM = ttl30 | ttl30-policy | ttl5 | failopen-policy
#   bash run.sh report             table and verdicts from results/
set -euo pipefail
cd "$(dirname "$0")"
GW=../inference-gateway
. "$GW/versions.env"
mkdir -p results
phase=${1:?phase: up | arm | report}
LOG=results/run.log
ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
say() { echo "$(ts) $*" | tee -a "$LOG"; }
k() { kubectl -n "$NS" "$@"; }
HELM_ANON=$(mktemp -d); trap 'rm -rf "${HELM_ANON:?}"' EXIT
echo '{}' > "$HELM_ANON/config.json"
helm() { DOCKER_CONFIG="$HELM_ANON" HELM_REGISTRY_CONFIG="$HELM_ANON/config.json" command helm "$@"; }
# Fixed in README.md; changing one is an amendment.
N=8; MAX_TOKENS=1400   # 1400 x 5 ms inter-token = ~7 s per request: dispatches at ~0, 7, 14, 21, 28, 35 s

pull_chart() {
  local ref=$1 ver=$2 want=$3 f
  f="results/charts/$(basename "$ref")-$ver.tgz"
  [ -f "$f" ] || { mkdir -p results/charts; helm pull "$ref" --version "$ver" -d results/charts >/dev/null; }
  echo "$want  $f" | sha256sum -c --quiet - >&2 || { echo "chart $ref $ver: SHA-256 is not the pin" >&2; exit 1; }
  echo "$f"
}
gateway_url() {
  local svc
  svc=$(k get svc -l gateway.networking.k8s.io/gateway-name=inference-gateway -o jsonpath='{.items[0].metadata.name}')
  echo "http://$svc:80"
}
router() {  # TTL: the gateway chart as R1 installs it, with this experiment's flow control
  local chart vals
  chart=$(pull_chart "$ROUTER_GATEWAY_CHART" "$ROUTER_VERSION" "$ROUTER_GATEWAY_CHART_SHA256")
  vals=$(mktemp); sed "s|__TTL__|$1|" values/flowcontrol.yaml > "$vals"
  helm upgrade -i pool-a "$chart" -n "$NS" --wait --timeout 300s -f "$GW/values/gateway.yaml" -f "$vals" \
    --set router.epp.image.tag="$EPP_IMAGE_TAG" >/dev/null
  rm -f "$vals"
  k scale deploy/pool-a-epp --replicas=1 >/dev/null
  k rollout restart deploy/pool-a-epp >/dev/null   # a ConfigMap change alone does not restart it
  k rollout status deploy/pool-a-epp --timeout=300s >/dev/null
  sleep 15   # the EPP discovers the pod and scrapes its metrics at least once
}
policy() {  # on | off
  if [ "$1" = on ]; then
    local svc t0=$SECONDS
    svc=$(k get inferencepool pool-a -o jsonpath='{.spec.endpointPickerRef.name}')
    sed "s|__EPP_SERVICE__|$svc|" manifests/epp-request-timeout.yaml | k apply -f - >/dev/null
    until [ "$(k get agentgatewaypolicy epp-request-timeout -o jsonpath='{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}' 2>/dev/null)" = True ]; do
      [ $((SECONDS - t0)) -lt 120 ] || { k get agentgatewaypolicy epp-request-timeout -o yaml | tee -a "$LOG"; exit 1; }
      sleep 2
    done
    sleep 5   # xDS push to the data plane
    say "policy epp-request-timeout on Service $svc Accepted after $((SECONDS - t0)) s"
    k get agentgatewaypolicy epp-request-timeout -o yaml > "results/policy-status.yaml"
  else
    k delete agentgatewaypolicy epp-request-timeout --ignore-not-found --wait >/dev/null
    sleep 5
  fi
}
burst() {  # ARM N MAX_TOKENS
  local arm=$1 args
  k create configmap client --from-file=client.py --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  k delete pod "client-$arm" --ignore-not-found --wait >/dev/null
  args=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' /app/client.py --arm "$arm" \
    --url "$(gateway_url)" --model sim-qwen2.5-0.5b --n "$2" --max-tokens "$3")
  k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: client-$arm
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
        requests: {cpu: 50m, memory: 64Mi}
      volumeMounts:
        - {name: app, mountPath: /app}
  volumes:
    - name: app
      configMap: {name: client}
YAML
  local t0=$SECONDS
  until [[ "$(k get pod "client-$arm" -o jsonpath='{.status.phase}' 2>/dev/null)" =~ ^(Succeeded|Failed)$ ]]; do
    [ $((SECONDS - t0)) -lt 400 ] || { say "client-$arm did not finish"; exit 1; }
    sleep 2
  done
  k logs "client-$arm" > "results/$arm.jsonl"
  grep '"summary"' "results/$arm.jsonl" | tee -a "$LOG"
}
logs() {  # ARM: the EPP's and the gateway's own account of the burst
  local arm=$1
  k logs deploy/pool-a-epp -c epp --since=10m > "results/$arm.epp.log" 2>&1 || true
  k logs -l gateway.networking.k8s.io/gateway-name=inference-gateway --since=10m --tail=-1 > "results/$arm.gateway.log" 2>&1 || true
  say "$arm: EPP 'Failed to process request' $(grep -c 'Failed to process request' "results/$arm.epp.log" || true), 'timed out in queue' $(grep -c 'timed out in queue' "results/$arm.epp.log" || true); gateway 'upstream call timeout' $(grep -c 'upstream call timeout' "results/$arm.gateway.log" || true), reason=ExtProc $(grep -c 'reason=ExtProc' "results/$arm.gateway.log" || true)"
  grep -m 2 'upstream call timeout' "results/$arm.gateway.log" | cut -c1-400 | tee -a "$LOG" || true
}

case "$phase" in
up)
  bash "$GW/run.sh" up
  bash "$GW/run.sh" gateway
  bash "$GW/run.sh" backend
  k scale deploy/model --replicas=1 >/dev/null
  k scale deploy/model-b --replicas=0 >/dev/null
  until [ "$(k get pods -l app=model --no-headers 2>/dev/null | wc -l)" = 1 ]; do sleep 2; done
  k rollout status deploy/model --timeout=180s >/dev/null
  say "pool A at 1 replica; agentgateway $AGW_VERSION, EPP $EPP_IMAGE_TAG"
  ;;
arm)
  arm=${2:?arm}
  case "$arm" in
    ttl30)           policy off; router 30s ;;
    ttl30-policy)    policy on;  router 30s ;;
    ttl5)            policy off; router 5s ;;
    failopen-policy) policy on;  router 30s ;;
    *) echo "unknown arm $arm" >&2; exit 1 ;;
  esac
  if [ "$arm" = failopen-policy ]; then
    # H4: the policy must not cost FailOpen (the InferencePool's default):
    # EPP at 0 replicas, short requests still answered by the pool.
    k scale deploy/pool-a-epp --replicas=0 >/dev/null
    until ! k get pods --no-headers 2>/dev/null | grep -q '^pool-a-epp'; do sleep 2; done
    burst "$arm" 4 10
    k scale deploy/pool-a-epp --replicas=1 >/dev/null
  else
    burst "$arm" "$N" "$MAX_TOKENS"
  fi
  logs "$arm"
  ;;
report)
  python3 report.py results | tee results/report.md
  ;;
*) echo "unknown phase $phase" >&2; exit 1 ;;
esac
