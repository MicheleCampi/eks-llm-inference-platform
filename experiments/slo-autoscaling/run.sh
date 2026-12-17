#!/usr/bin/env bash
# The SLO autoscaling loop on kind (ROADMAP R2): KEDA scales simulated model
# servers behind R1's Gateway + InferencePool + EPP on vLLM's requests in
# flight, under one hour of the Azure trace in real time, against a pool
# sized for the peak; plus the metrics-outage fallback and the GPU-signal
# path through a fake dcgm-exporter. Protocol and hypotheses: README.md,
# written before any run. Zero cloud cost.
# Phases, one per command:
#   bash run.sh up                 kind + Gateway (../inference-gateway), Prometheus, KEDA,
#                                  fake dcgm-exporter, model pool, router (EPP + InferencePool)
#   bash run.sh calibrate          C1 by the README rule, then the load schedule
#   bash run.sh arm ARM NAME       ARM = fixed | slo: the trace window, sampler on
#   bash run.sh drill fallback NAME   Prometheus down for 180 s under load (H6)
#   bash run.sh drill dcgm NAME       GPU utilisation injected on one pod's GPU (H7)
#   bash run.sh report             tables and verdicts from results/
#   bash run.sh down               delete the kind cluster
set -euo pipefail
cd "$(dirname "$0")"
GW=../inference-gateway
TR=../trace-replay
. "$GW/versions.env"
. ./versions.env
mkdir -p results/in
phase=${1:?phase: up | calibrate | arm | drill | report | down}
LOG="results/run.log"
ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
say() { echo "$(ts) $*" | tee -a "$LOG"; }
k() { kubectl -n "$NS" "$@"; }
HELM_ANON=$(mktemp -d); trap 'rm -rf "${HELM_ANON:?}"' EXIT
echo '{}' > "$HELM_ANON/config.json"
helm() { DOCKER_CONFIG="$HELM_ANON" HELM_REGISTRY_CONFIG="$HELM_ANON/config.json" command helm "$@"; }

# Fixed in README.md; changing one is an amendment.
T=1.0; P=0.15                   # SLO: TTFT and TPOT, seconds
COLD_START_S=${COLD_START_S:-90}
# The smoke job (CI) shortens these through the environment; the
# measurement never sets them.
RATES=${RATES:-"0.5 0.75 1.0 1.25 1.5 1.75 2.0"} # C1 ladder, req/s, one replica
LADDER_S=${LADDER_S:-240}
SEED=20261216
FIXED_REPLICAS=4                # = maxReplicaCount: the pool sized for the peak
FALLBACK_LOAD_X=1.5             # fallback drill load, x C1
PROM_DOWN_S=${PROM_DOWN_S:-180}
FB_DURATION_S=${FB_DURATION_S:-900}
DCGM_HOLD_S=${DCGM_HOLD_S:-240}; DCGM_AFTER_S=${DCGM_AFTER_S:-480}

# promq QUERY: one instant value from Prometheus, through the API server.
promq() {
  local q; q=$(python3 -c 'import sys, urllib.parse as u; print(u.quote(sys.argv[1]))' "$1")
  kubectl get --raw "/api/v1/namespaces/monitoring/services/prometheus:9090/proxy/api/v1/query?query=$q" |
    python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "nan")'
}
promraw() {  # PATH_AND_QUERY: raw Prometheus API answer
  kubectl get --raw "/api/v1/namespaces/monitoring/services/prometheus:9090/proxy$1"
}
gateway_url() {
  local svc
  svc=$(k get svc -l gateway.networking.k8s.io/gateway-name=inference-gateway -o jsonpath='{.items[0].metadata.name}')
  echo "http://$svc:80"
}
pull_chart() {  # OCI VERSION SHA256 -> local path, SHA-256 checked
  local ref=$1 ver=$2 want=$3 f
  f="results/charts/$(basename "$ref")-$ver.tgz"
  [ -f "$f" ] || { mkdir -p results/charts; helm pull "$ref" --version "$ver" -d results/charts >/dev/null; }
  echo "$want  $f" | sha256sum -c --quiet - >&2 || { echo "chart $ref $ver: SHA-256 is not the pin" >&2; exit 1; }
  echo "$f"
}
live_pods() { k get pods -l app=model -o json | python3 -c '
import json, sys
ps = [p for p in json.load(sys.stdin)["items"] if not p["metadata"].get("deletionTimestamp")]
ok = sum(any(c["type"] == "Ready" and c["status"] == "True" for c in p["status"].get("conditions", [])) for p in ps)
print(len(ps), ok)'; }
# pool N: a fresh pool of exactly N Ready replicas (every arm starts cold-started, no state).
pool() {
  k delete scaledobject model --ignore-not-found --wait >/dev/null
  k delete hpa keda-hpa-model --ignore-not-found >/dev/null
  k scale deploy/model --replicas=0 >/dev/null
  until [ "$(k get pods -l app=model --no-headers 2>/dev/null | wc -l)" = 0 ]; do sleep 2; done
  k scale deploy/model --replicas="$1" >/dev/null
  local t0=$SECONDS
  until [ "$(live_pods)" = "$1 $1" ]; do
    [ $((SECONDS - t0)) -lt 600 ] || { k get pods -l app=model; exit 1; }
    sleep 3
  done
  say "pool: $1 replica(s) Ready after $((SECONDS - t0)) s (cold start ${COLD_START_S} s)"
}
scaled() {  # FILE: apply the ScaledObject, wait for its HPA to be active
  # Amendment 1: the in-flight target is the requests in flight one replica
  # held at C1 (results/c1.json), not 0.75 x the batch (the "3" in the file).
  local thr f="results/so-$(basename "$1")"
  # Amendment 2: a fixed target per arm (TARGET) instead.
  thr=${TARGET:-$(python3 -c 'import json; print(json.load(open("results/c1.json"))["inflight_at_c1"])')}
  sed "s|threshold: \"3\"|threshold: \"$thr\"|" "$1" > "$f"
  grep -q "threshold: \"$thr\"" "$f" || { echo "threshold not set in $f"; exit 1; }
  say "in-flight target $thr per replica (${TARGET:+amendment 2, fixed}${TARGET:-amendment 1, in flight at C1})"
  k apply -f "$f" >/dev/null
  local t0=$SECONDS
  until [ "$(k get hpa keda-hpa-model -o jsonpath='{.status.conditions[?(@.type=="ScalingActive")].status}' 2>/dev/null)" = True ]; do
    [ $((SECONDS - t0)) -lt 180 ] || { k describe hpa keda-hpa-model || true; k get scaledobject model -o yaml || true; exit 1; }
    sleep 3
  done
  say "ScaledObject $(basename "$1") active after $((SECONDS - t0)) s"
}
# replay NAME ARGS...: ../trace-replay/replay.py in a pod (inputs from results/in/); returns at once.
replay_start() {
  local name=$1; shift
  k create configmap "$name-in" --from-file=results/in/ --from-file="$TR/replay.py" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  k delete pod "$name" --ignore-not-found --wait >/dev/null
  local args; args=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' /in/replay.py "$@")
  k apply -f - >/dev/null <<YAML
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
    - name: replay
      image: $LOADGEN_IMAGE
      command: ["python3"]
      args: $args
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
      resources:
        requests: {cpu: 300m, memory: 128Mi}
      volumeMounts:
        - {name: in, mountPath: /in}
  volumes:
    - name: in
      configMap: {name: $name-in}
YAML
  until [ "$(k get pod "$name" -o jsonpath='{.status.phase}')" = Running ] ||
        [[ "$(k get pod "$name" -o jsonpath='{.status.phase}')" =~ ^(Succeeded|Failed)$ ]]; do sleep 1; done
}
replay_wait() {  # NAME OUT
  local name=$1 out=$2 t0=$SECONDS
  until [[ "$(k get pod "$name" -o jsonpath='{.status.phase}')" =~ ^(Succeeded|Failed)$ ]]; do
    [ $((SECONDS - t0)) -lt 4000 ] || { echo "$name timed out"; exit 1; }
    sleep 5
  done
  k logs "$name" > "$out"
  [ "$(k get pod "$name" -o jsonpath='{.status.phase}')" = Succeeded ] || { tail -20 "$out"; exit 1; }
  # The bad requests, in the log (artifacts are not always readable).
  python3 -c 'import json,sys
bad = [json.loads(l)["req"] for l in open(sys.argv[1]) if l.startswith("{\"req")]
bad = [r for r in bad if not r.get("good")]
for r in bad[:40]:
    print("bad:", json.dumps({k: r.get(k) for k in ("i", "offset", "code", "ttft", "tpot", "context", "generated", "error")}))' "$out" | tee -a "$LOG"
  grep '"summary"' "$out" | python3 -c 'import json,sys; s=json.load(sys.stdin)["summary"]; print(json.dumps({k: s[k] for k in ("arm","requests","good","good_fraction","ttft_p50","ttft_p99","tpot_p95","failures")}))' | tee -a "$LOG"
}
sampler_start() { python3 sampler.py "results/$1.samples.jsonl" & echo $! > "results/$1.sampler.pid"; }
sampler_stop() { kill "$(cat "results/$1.sampler.pid")" 2>/dev/null || true; rm -f "results/$1.sampler.pid"; }
event() { echo "{\"event\": \"$2\", \"t\": $(date +%s.%N)}" >> "results/$1.events.jsonl"; say "$1: $2"; }
c1() { python3 -c 'import json; print(json.load(open("results/c1.json"))["c1"])'; }

case "$phase" in
up)
  bash "$GW/run.sh" up
  bash "$GW/run.sh" gateway
  # Trace (pinned as in ../trace-replay) and the calibration lengths.
  [ -s results/conv.csv ] || curl -fsSL --retry 3 -o results/conv.csv "$TRACE_URL"
  echo "$TRACE_SHA256  results/conv.csv" | sha256sum -c - | tee -a "$LOG"
  python3 profile.py lengths results/conv.csv 400 "$SEED" results/in/lengths.json | tee -a "$LOG"
  # Monitoring: Prometheus, KEDA (pinned), the fake dcgm-exporter.
  kubectl create namespace gpu --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl apply -f manifests/prometheus.yaml >/dev/null
  kubectl -n gpu create configmap fake-dcgm --from-file=fake_dcgm.py --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  sed "s|PY_IMAGE|$LOADGEN_IMAGE|" manifests/dcgm.yaml | kubectl apply -f - >/dev/null
  curl -fsSL --retry 3 -o results/keda.tgz "$KEDA_CHART_URL"
  echo "$KEDA_CHART_SHA256  results/keda.tgz" | sha256sum -c - | tee -a "$LOG"
  helm upgrade -i keda results/keda.tgz -n keda --create-namespace --wait --timeout 5m \
    --set image.keda.tag="$KEDA_IMAGE_KEDA" --set image.metricsApiServer.tag="$KEDA_IMAGE_METRICS" \
    --set image.webhooks.tag="$KEDA_IMAGE_WEBHOOKS" >/dev/null
  got=$(kubectl -n keda get pods -o jsonpath='{range .items[*]}{.spec.containers[0].image}{"\n"}{end}' | sort)
  want=$(printf '%s\n' "ghcr.io/kedacore/keda:$KEDA_IMAGE_KEDA" "ghcr.io/kedacore/keda-metrics-apiserver:$KEDA_IMAGE_METRICS" \
    "ghcr.io/kedacore/keda-admission-webhooks:$KEDA_IMAGE_WEBHOOKS" | sort)
  [ "$got" = "$want" ] || { echo "KEDA runs [$got], want [$want]"; exit 1; }
  kubectl -n monitoring rollout status deploy/prometheus --timeout=300s >/dev/null
  kubectl -n gpu rollout status deploy/dcgm-exporter --timeout=300s >/dev/null
  # The model pool (1 replica) and the router: R1's gateway chart, FailOpen.
  sed -e "s|SIM_IMAGE|$SIM_IMAGE|" -e "s|INIT_IMAGE|$LOADGEN_IMAGE|" -e "s|COLD_START_S|$COLD_START_S|" manifests/model.yaml | k apply -f - >/dev/null
  chart=$(pull_chart "$ROUTER_GATEWAY_CHART" "$ROUTER_VERSION" "$ROUTER_GATEWAY_CHART_SHA256")
  helm upgrade -i pool-a "$chart" -n "$NS" --wait --timeout 300s -f "$GW/values/gateway.yaml" \
    --set router.epp.image.tag="$EPP_IMAGE_TAG" >/dev/null
  k rollout status deploy/pool-a-epp --timeout=300s >/dev/null
  k rollout status deploy/model --timeout=600s >/dev/null
  kubectl -n "$NS" wait --for=condition=Programmed gateway/inference-gateway --timeout=180s >/dev/null
  t0=$SECONDS
  for job in model dcgm epp; do
    until [ "$(promq "count(up{job=\"$job\"} == 1)")" != nan ]; do
      [ $((SECONDS - t0)) -lt 180 ] || { echo "Prometheus does not scrape job $job"; promraw '/api/v1/targets?state=active' | head -c 3000; exit 1; }
      sleep 5
    done
  done
  say "up: gateway $(gateway_url); Prometheus scrapes model, dcgm, epp; KEDA 2.21.0 on the pinned images"
  promraw "/api/v1/query?query=$(python3 -c 'import urllib.parse as u; print(u.quote("DCGM_FI_DEV_GPU_UTIL"))')" > results/dcgm-series.json
  say "dcgm series: $(python3 -c 'import json; print([r["metric"] for r in json.load(open("results/dcgm-series.json"))["data"]["result"]])')"
  ;;
calibrate)
  # README "C1": one replica, through the Gateway, Poisson at each rate of the
  # ladder for LADDER_S; C1 = the highest rate whose requests are >= 99 % good,
  # every lower rate included. Then the schedule from C1.
  pool 1
  url=$(gateway_url); c1=0
  # 20 requests one at a time, not counted: the first requests through a new
  # pool (connections, the EPP's first scrape) are not the replica's capacity.
  replay_start warm --arm calib-warmup --url "$url" --model sim-qwen2.5-0.5b --lengths /in/lengths.json \
    --closed 20 --ttft-slo "$T" --tpot-slo "$P" --seed "$SEED"
  replay_wait warm results/calib-warmup.jsonl
  for r in $RATES; do
    replay_start calib --arm "calib-$r" --url "$url" --model sim-qwen2.5-0.5b --lengths /in/lengths.json \
      --poisson "$r" --duration "$LADDER_S" --ttft-slo "$T" --tpot-slo "$P" --seed "$SEED"
    replay_wait calib "results/calib-$r.jsonl"
    # Amendment 1: requests in flight (running + waiting) the replica held over this rate.
    inf=$(promq "avg_over_time((sum(vllm:num_requests_running{job=\"model\"}) + sum(vllm:num_requests_waiting{job=\"model\"}))[${LADDER_S}s:5s])")
    inf=$(python3 -c 'import sys; v = float(sys.argv[1]); print(round(v, 4) if v == v else "null")' "$inf")
    echo "{\"rate\": $r, \"inflight\": $inf}" >> results/calib-inflight.jsonl
    say "calib $r req/s: in flight $inf"
    gf=$(grep '"summary"' "results/calib-$r.jsonl" | python3 -c 'import json,sys; print(json.load(sys.stdin)["summary"]["good_fraction"])')
    if python3 -c "import sys; sys.exit(0 if float('$gf') >= 0.99 else 1)"; then c1=$r; else break; fi
    sleep 30   # queue drained before the next rate
  done
  if ! python3 -c "import sys; sys.exit(0 if float('$c1') > 0 else 1)"; then
    # The smoke job only (mechanics): its short ladder is too small a sample to fail on.
    [ -n "${SMOKE_C1:-}" ] || { say "C1: no rate of the ladder held the SLO"; exit 1; }
    c1=$SMOKE_C1; say "C1: smoke, ladder not held, using SMOKE_C1=$c1 (not a measurement)"
  fi
  inflight=$(python3 -c 'import json,sys
c1 = float(sys.argv[1])
rows = [json.loads(l) for l in open("results/calib-inflight.jsonl")]
v = [r["inflight"] for r in rows if abs(r["rate"] - c1) < 1e-9]
print(round(v[0], 2) if v and v[0] is not None and v[0] > 0 else "")' "$c1")
  if [ -z "$inflight" ]; then
    [ -n "${SMOKE_C1:-}" ] || { say "C1: no in-flight reading at $c1 req/s"; exit 1; }
    inflight=2; say "C1: smoke, no in-flight reading at $c1, target 2 (not a measurement)"
  fi
  printf '{"c1": %s, "rates": "%s", "ladder_s": %s, "T": %s, "P": %s, "inflight_at_c1": %s}\n' "$c1" "$RATES" "$LADDER_S" "$T" "$P" "$inflight" > results/c1.json
  say "C1 = $c1 req/s per replica, $inflight requests in flight at C1"
  python3 profile.py schedule results/conv.csv "$c1" "$SEED" results/in/schedule.json | tee -a "$LOG"
  ;;
arm)
  arm=${2:?arm: fixed | slo | slo:TARGET}; name=${3:?name}
  # Amendment 2: slo:1.5 = the loop with a fixed in-flight target of 1.5.
  if [[ $arm == slo:* ]]; then export TARGET=${arm#slo:}; arm=slo; label="slo-t$TARGET"; else label=$arm; fi
  case "$arm" in
    fixed) pool "$FIXED_REPLICAS" ;;
    slo) pool 1; scaled manifests/scaledobject.yaml ;;
    *) echo "unknown arm $arm"; exit 1 ;;
  esac
  : > "results/$name.events.jsonl"
  sampler_start "$name"
  replay_start replay --arm "$arm" --url "$(gateway_url)" --model sim-qwen2.5-0.5b \
    --schedule /in/schedule.json --ttft-slo "$T" --tpot-slo "$P"
  event "$name" replay_start
  replay_wait replay "results/$name.jsonl"
  event "$name" replay_end
  sampler_stop "$name"
  started=$(k get pod replay -o jsonpath='{.status.containerStatuses[0].state.terminated.startedAt}')
  # Requests served per model pod over the arm, from each pod's own counter.
  s=$(python3 -c "import datetime as d; print(int(d.datetime.strptime('$started','%Y-%m-%dT%H:%M:%SZ').replace(tzinfo=d.timezone.utc).timestamp()) - 30)")
  q=$(python3 -c 'import urllib.parse as u; print(u.quote("sum by (pod) (vllm:request_success_total{job=\"model\"})"))')
  promraw "/api/v1/query_range?query=$q&start=$s&end=$(date +%s)&step=5" > "results/$name.served.json"
  q=$(python3 -c 'import urllib.parse as u; print(u.quote("{__name__=~\"llm_d_epp_average_queue_size|llm_d_epp_average_running_requests|llm_d_epp_average_kv_cache_utilization\"}"))')
  promraw "/api/v1/query_range?query=$q&start=$s&end=$(date +%s)&step=15" > "results/$name.epp.json" || true
  if [ "$arm" = slo ]; then
    k describe hpa keda-hpa-model > "results/$name.hpa.txt" 2>&1 || true
    k get scaledobject model -o yaml > "results/$name.scaledobject.yaml" || true
  fi
  k get events --sort-by=.lastTimestamp 2>/dev/null | grep -E 'model|keda|hpa' > "results/$name.k8s-events.txt" || true
  printf '{"name": "%s", "arm": "%s", "target": "%s", "started": "%s", "T": %s, "P": %s, "c1": %s}\n' "$name" "$label" "${TARGET:-}" "$started" "$T" "$P" "$(c1)" > "results/$name.meta.json"
  python3 report.py --one "results/$name" | tee -a "$LOG"
  ;;
drill)
  kind=${2:?drill: fallback | dcgm}; name=${3:?name}
  : > "results/$name.events.jsonl"
  case "$kind" in
  fallback)
    # README H6: the loop at 2 replicas under FALLBACK_LOAD_X x C1; Prometheus to 0 at
    # +240 s for PROM_DOWN_S; KEDA must hold the pool at 4 while it cannot read.
    pool 2; scaled manifests/scaledobject.yaml
    sampler_start "$name"
    rate=$(python3 -c "print(round($FALLBACK_LOAD_X * $(c1), 3))")
    replay_start fb --arm fallback --url "$(gateway_url)" --model sim-qwen2.5-0.5b --lengths /in/lengths.json \
      --poisson "$rate" --duration "$FB_DURATION_S" --ttft-slo "$T" --tpot-slo "$P" --seed "$SEED"
    event "$name" replay_start
    sleep 240
    event "$name" prom_down
    kubectl -n monitoring scale deploy/prometheus --replicas=0 >/dev/null
    until [ -z "$(kubectl -n monitoring get pods -l app=prometheus -o name)" ]; do sleep 1; done
    event "$name" prom_gone
    sleep "$PROM_DOWN_S"
    event "$name" prom_up
    kubectl -n monitoring scale deploy/prometheus --replicas=1 >/dev/null
    kubectl -n monitoring rollout status deploy/prometheus --timeout=300s >/dev/null
    event "$name" prom_ready
    replay_wait fb "results/$name.jsonl"
    event "$name" replay_end
    sampler_stop "$name"
    k get scaledobject model -o yaml > "results/$name.scaledobject.yaml" || true
    k logs -n keda deploy/keda-operator --since=20m 2>/dev/null | grep -iE 'fallback|error' | tail -40 > "results/$name.keda.log" || true
    ;;
  dcgm)
    # README H7: no load; the GPU utilisation of the one model pod's fake GPU pinned at 95.
    pool 1; scaled manifests/scaledobject-dcgm.yaml
    sampler_start "$name"
    sleep 60
    pod=$(k get pods -l app=model -o jsonpath='{.items[0].metadata.name}')
    q=$(python3 -c "import urllib.parse as u; print(u.quote('DCGM_FI_DEV_GPU_UTIL{pod=\"$pod\"}'))")
    promraw "/api/v1/query?query=$q" > "results/$name.series.json"
    say "$name: series for $pod: $(python3 -c "import json; print([r['metric'] for r in json.load(open('results/$name.series.json'))['data']['result']])")"
    echo "{\"pod\": \"$pod\"}" > "results/$name.pod.json"
    kubectl get --raw "/api/v1/namespaces/gpu/services/dcgm-exporter:9400/proxy/inject?pod=$pod&field=GPU_UTIL&value=95" >/dev/null
    event "$name" inject
    sleep "$DCGM_HOLD_S"
    kubectl get --raw "/api/v1/namespaces/gpu/services/dcgm-exporter:9400/proxy/clear?pod=$pod" >/dev/null
    event "$name" clear
    sleep "$DCGM_AFTER_S"
    event "$name" end
    sampler_stop "$name"
    k describe hpa keda-hpa-model > "results/$name.hpa.txt" 2>&1 || true
    ;;
  *) echo "unknown drill $kind"; exit 1 ;;
  esac
  k delete scaledobject model --ignore-not-found --wait >/dev/null
  printf '{"name": "%s", "drill": "%s", "c1": %s}\n' "$name" "$kind" "$(c1)" > "results/$name.meta.json"
  python3 report.py --one "results/$name" | tee -a "$LOG"
  ;;
report)
  python3 report.py results | tee results/report.md
  ;;
down)
  kind delete cluster --name "$CLUSTER"
  ;;
*) echo "unknown phase $phase"; exit 1 ;;
esac
