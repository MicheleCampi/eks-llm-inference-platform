#!/usr/bin/env bash
# The six failure scenarios of the reference architecture 2027 (ROADMAP R3,
# D-0220) as one scripted dry run on kind, zero cloud cost, with OTel through
# the Gateway: R2's bench (../slo-autoscaling: R1's Gateway + InferencePool
# + EPP, simulated model servers with a 90 s cold start, Prometheus, KEDA,
# fake dcgm-exporter) plus a trace backend, the gateway's and the EPP's
# tracing, two traffic classes and a Prometheus alert on Xid. Protocol and
# hypotheses: README.md, written before any run. Phases, one per command:
#   bash run.sh up             R2's bench, then OTel, objectives, Xid alert rule
#   bash run.sh calibrate      C1 by R2's rule (../slo-autoscaling run.sh calibrate)
#   bash run.sh s0             OTel propagation under light load (H0)
#   bash run.sh s1             1 burst: the loop (ADR 0006) against a 3 x C1 step
#   bash run.sh s2 ARM         2 capacity exhausted: ARM = default | guardrail
#   bash run.sh s3 ARM         3 GPU lost: ARM = n2 (a spare replica) | n1 (none)
#   bash run.sh s4             4 observability down: Prometheus and traces, 180 s
#   bash run.sh s6             6 deadline: a detached watchdog tears the cluster down
#   bash run.sh s6check        waits for the watchdog, then a second one (idempotent)
#   bash run.sh report         tables and verdicts from results/
# Scenario 5 (rollback) is the model-promotion-bridge e2e at its release tag,
# its own job in the workflow (README).
set -euo pipefail
cd "$(dirname "$0")"
GW=../inference-gateway
SA=../slo-autoscaling
. "$GW/versions.env"
. "$SA/versions.env"
. ../tracing/versions.env   # JAEGER_IMAGE (the pin of ROADMAP T)
mkdir -p results
phase=${1:?phase}
LOG="results/run.log"
ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
say() { echo "$(ts) $*" | tee -a "$LOG"; }
k() { kubectl -n "$NS" "$@"; }
HELM_ANON=$(mktemp -d); trap 'rm -rf "${HELM_ANON:?}"' EXIT
echo '{}' > "$HELM_ANON/config.json"
helm() { DOCKER_CONFIG="$HELM_ANON" HELM_REGISTRY_CONFIG="$HELM_ANON/config.json" command helm "$@"; }

# Fixed in README.md; changing one is an amendment.
T=1.0; P=0.15                     # SLO (R2's): TTFT and TPOT, seconds
TARGET=2.0                        # the loop's in-flight target, ADR 0006 (D-0224)
IO_CRD_URL=https://raw.githubusercontent.com/llm-d/llm-d-router/v1.1.0/config/crd/bases/llm-d.ai_inferenceobjectives.yaml
IO_CRD_SHA256=ff12ac55b79a8db719be4da2082b02cbf9b35e482cf20c040c9304f766beeaf4
XID_EVICT_S=6                     # A-033 session 3 on a real L4: Xid read 2 s, NoExecute rule 5 s, evicted ~6 s
# Scenario lengths, seconds. The smoke job shortens them through the
# environment; the measurement never sets them.
S0_S=${S0_S:-120}
S1_PRE=${S1_PRE:-120}; S1_BURST=${S1_BURST:-600}; S1_POST=${S1_POST:-180}
S2_S=${S2_S:-300}
S2_X=12                           # amendment 1 (README): 12 x C1, was 6 x C1 in run 1
S3_PRE=${S3_PRE:-120}; S3_POST=${S3_POST:-300}
S4_S=${S4_S:-900}; S4_AT=${S4_AT:-300}; S4_DOWN=${S4_DOWN:-180}
S6_IN=${S6_IN:-90}

promq() {
  local q; q=$(python3 -c 'import sys, urllib.parse as u; print(u.quote(sys.argv[1]))' "$1")
  kubectl get --raw "/api/v1/namespaces/monitoring/services/prometheus:9090/proxy/api/v1/query?query=$q" |
    python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "nan")'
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
router() {  # [EXTRA VALUES FILE]: the gateway chart as R2 installs it, plus tracing (and the arm's file)
  local chart; chart=$(pull_chart "$ROUTER_GATEWAY_CHART" "$ROUTER_VERSION" "$ROUTER_GATEWAY_CHART_SHA256")
  helm upgrade -i pool-a "$chart" -n "$NS" --wait --timeout 300s -f "$GW/values/gateway.yaml" \
    -f values/tracing.yaml ${1:+-f "$1"} --set router.epp.image.tag="$EPP_IMAGE_TAG" >/dev/null
  k rollout restart deploy/pool-a-epp >/dev/null   # a ConfigMap change alone does not restart it
  k rollout status deploy/pool-a-epp --timeout=300s >/dev/null
  sleep 10   # the EPP's first metrics scrape of the pool
}
live_pods() { k get pods -l app=model -o json | python3 -c '
import json, sys
ps = [p for p in json.load(sys.stdin)["items"] if not p["metadata"].get("deletionTimestamp")]
ok = sum(any(c["type"] == "Ready" and c["status"] == "True" for c in p["status"].get("conditions", [])) for p in ps)
print(len(ps), ok)'; }
pool() {  # N: a fresh pool of exactly N Ready replicas, no ScaledObject (R2's pool())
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
  say "pool: $1 replica(s) Ready after $((SECONDS - t0)) s"
}
c1() { python3 -c 'import json; print(json.load(open("'"$SA"'/results/c1.json"))["c1"])'; }
event() { echo "{\"event\": \"$2\", \"t\": $(date +%s.%N)${3:+, $3}}" >> "results/$1.events.jsonl"; say "$1: $2 ${3:-}"; }
sampler_start() { python3 "$SA/sampler.py" "results/$1.samples.jsonl" & echo $! > "results/$1.sampler.pid"; }
sampler_stop() { kill "$(cat "results/$1.sampler.pid")" 2>/dev/null || true; rm -f "results/$1.sampler.pid"; }
# load_start NAME ARGS...: load.py in a pod (lengths of R2's calibration); returns once it runs.
load_start() {
  local name=$1; shift
  k create configmap "load-$name" --from-file=load.py --from-file="$SA/results/in/lengths.json" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  k delete pod "load-$name" --ignore-not-found --wait >/dev/null
  local args; args=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' /in/load.py --name "$name" \
    --url "$(gateway_url)" --model sim-qwen2.5-0.5b --lengths /in/lengths.json --c1 "$(c1)" \
    --ttft-slo "$T" --tpot-slo "$P" "$@")
  k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: load-$name
  labels: {app: load}
spec:
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: load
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
      configMap: {name: load-$name}
YAML
  until [[ "$(k get pod "load-$name" -o jsonpath='{.status.phase}')" =~ ^(Running|Succeeded|Failed)$ ]]; do sleep 1; done
  event "$name" load_running
}
load_wait() {  # NAME
  local name=$1 t0=$SECONDS
  until [[ "$(k get pod "load-$name" -o jsonpath='{.status.phase}')" =~ ^(Succeeded|Failed)$ ]]; do
    [ $((SECONDS - t0)) -lt 3600 ] || { echo "load-$name timed out"; exit 1; }
    sleep 5
  done
  k logs "load-$name" > "results/$name.jsonl"
  [ "$(k get pod "load-$name" -o jsonpath='{.status.phase}')" = Succeeded ] || { tail -20 "results/$name.jsonl"; exit 1; }
  # Up to 10 non-200 answers per code and class, with their bodies, in the log (artifacts are not always readable).
  python3 -c 'import json,sys
seen = {}
for l in open(sys.argv[1]):
    if not l.startswith("{\"req"):
        continue
    r = json.loads(l)["req"]
    if r["code"] == 200:
        continue
    key = (r["code"], r.get("cls"))
    seen[key] = seen.get(key, 0) + 1
    if seen[key] <= 10:
        print("non-200:", json.dumps({k: r.get(k) for k in ("i", "t", "cls", "code", "e2e", "dropped", "error")}))' "results/$name.jsonl" | tee -a "$LOG"
  grep '"summary"' "results/$name.jsonl" | tee -a "$LOG"
}
# traces NAME: each sampled and unsampled request of results/NAME.jsonl looked up in the
# trace backend by its trace id (the client chose it), through the API server's proxy.
traces() {
  python3 - "results/$1.jsonl" "results/$1.traces.jsonl" "$NS" <<'PY'
import json, subprocess, sys
src, out, ns = sys.argv[1:4]
rows = [json.loads(l)["req"] for l in open(src) if l.startswith('{"req"')]
with open(out, "w") as f:
    for r in rows:
        p = subprocess.run(["kubectl", "get", "--raw",
                            f"/api/v1/namespaces/{ns}/services/jaeger:16686/proxy/api/traces/{r['trace_id']}"],
                           capture_output=True, text=True)
        spans, services = [], set()
        if p.returncode == 0:
            for t in json.loads(p.stdout).get("data") or []:
                procs = {k: v["serviceName"] for k, v in t["processes"].items()}
                for s in t["spans"]:
                    svc = procs.get(s["processID"], "?")
                    services.add(svc)
                    parent = next((x["spanID"] for x in s.get("references", []) if x["refType"] == "CHILD_OF"), None)
                    spans.append({"svc": svc, "op": s["operationName"], "id": s["spanID"], "parent": parent,
                                  "us": s["duration"], "start": s["startTime"]})
        f.write(json.dumps({"i": r["i"], "t": r["t"], "trace_id": r["trace_id"], "sampled": r["sampled"],
                            "code": r["code"], "found": p.returncode == 0 and bool(spans),
                            "services": sorted(services), "spans": spans}) + "\n")
print(f"traces: {len(rows)} requests looked up -> {out}")
PY
}

case "$phase" in
up)
  bash "$SA/run.sh" up
  # Traces: the backend (Jaeger v2, OTLP in, query API out; ../tracing's pin),
  # the gateway's tracing policy, the EPP's tracing (chart values).
  sed "s|__JAEGER_IMAGE__|$JAEGER_IMAGE|" ../tracing/manifests/jaeger.yaml | k apply -f - >/dev/null
  k rollout status deploy/jaeger --timeout=300s >/dev/null
  k apply -f manifests/gateway-tracing.yaml >/dev/null
  t0=$SECONDS
  until [ "$(k get agentgatewaypolicy inference-gateway-tracing -o jsonpath='{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}' 2>/dev/null)" = True ]; do
    [ $((SECONDS - t0)) -lt 120 ] || { k get agentgatewaypolicy inference-gateway-tracing -o yaml; exit 1; }
    sleep 3
  done
  say "gateway tracing policy Accepted after $((SECONDS - t0)) s"
  # Two traffic classes (S2): the InferenceObjective CRD, pinned, before the EPP restarts.
  [ -s results/crd-io.yaml ] || curl -fsSL --retry 3 -o results/crd-io.yaml "$IO_CRD_URL"
  echo "$IO_CRD_SHA256  results/crd-io.yaml" | sha256sum -c - | tee -a "$LOG"
  kubectl apply --server-side -f results/crd-io.yaml >/dev/null
  kubectl wait --for=condition=Established crd/inferenceobjectives.llm-d.ai --timeout=60s >/dev/null
  k apply -f manifests/objectives.yaml >/dev/null
  router
  say "EPP tracing on, objectives interactive (10) and batch (-10) on pool-a"
  # The Xid alert (S3): R2's Prometheus config plus one rule file, evaluated every 5 s.
  kubectl -n monitoring get configmap prometheus -o jsonpath='{.data.prometheus\.yml}' > results/prometheus.yml
  python3 - results/prometheus.yml <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
if "rule_files" not in s:
    s = s.replace("global:\n  scrape_interval: 5s\n",
                  "global:\n  scrape_interval: 5s\n  evaluation_interval: 5s\nrule_files:\n  - /etc/prometheus/rules.yml\n", 1)
    assert "rule_files" in s, "global block not as R2 wrote it"
open(p, "w").write(s)
PY
  cat > results/rules.yml <<'RULES'
# A GPU with an Xid error is lost to the platform (Xid 79: fallen off the
# bus). The real exporter names the field DCGM_FI_DEV_XID_ERRORS, the fake
# one DCGM_FI_DEV_XID_ERROR: both match. Pages at once (no `for`).
groups:
  - name: gpu
    rules:
      - alert: GPUXidError
        expr: max by (pod, UUID) ({__name__=~"DCGM_FI_DEV_XID_ERRORS?"}) > 0
        labels: {severity: page}
        annotations:
          summary: "Xid {{ $value }} on the GPU of {{ $labels.pod }}"
RULES
  kubectl -n monitoring create configmap prometheus --from-file=prometheus.yml=results/prometheus.yml \
    --from-file=rules.yml=results/rules.yml --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n monitoring rollout restart deploy/prometheus >/dev/null
  kubectl -n monitoring rollout status deploy/prometheus --timeout=300s >/dev/null
  t0=$SECONDS
  until kubectl get --raw /api/v1/namespaces/monitoring/services/prometheus:9090/proxy/api/v1/rules | grep -q GPUXidError; do
    [ $((SECONDS - t0)) -lt 120 ] || { echo "rule GPUXidError not loaded"; exit 1; }
    sleep 3
  done
  say "Prometheus: rule GPUXidError loaded"
  kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace} {.metadata.name} {range .status.containerStatuses[*]}{.image} {.imageID} {end}{"\n"}{end}' > results/images.txt
  ;;
calibrate)
  bash "$SA/run.sh" calibrate
  cp "$SA/results/c1.json" results/c1.json
  say "C1 = $(c1) req/s per replica ($SA/results/c1.json)"
  ;;
s0)
  # H0: half the requests sampled; every sampled one should leave one trace with
  # the gateway's and the EPP's spans, no unsampled one any trace.
  pool 2
  : > results/s0.events.jsonl
  load_start s0 --phases "0.5:$S0_S" --sampled 0.5
  load_wait s0
  sleep 10   # the exporters' batch interval (5 s by default) before the lookup
  traces s0
  ;;
s1)
  # 1 burst: the loop as ADR 0006 accepted it (in-flight target 2.0, 1-4 replicas),
  # 0.5 x C1, then a step to 3 x C1 (R2's peak, the busiest minute of the trace), then back.
  pool 1
  sed "s|threshold: \"3\"|threshold: \"$TARGET\"|" "$SA/manifests/scaledobject.yaml" > results/s1-scaledobject.yaml
  grep -q "threshold: \"$TARGET\"" results/s1-scaledobject.yaml
  k apply -f results/s1-scaledobject.yaml >/dev/null
  t0=$SECONDS
  until [ "$(k get hpa keda-hpa-model -o jsonpath='{.status.conditions[?(@.type=="ScalingActive")].status}' 2>/dev/null)" = True ]; do
    [ $((SECONDS - t0)) -lt 180 ] || { k describe hpa keda-hpa-model || true; exit 1; }
    sleep 3
  done
  : > results/s1.events.jsonl
  sampler_start s1
  load_start s1 --phases "0.5:$S1_PRE,3:$S1_BURST,0.5:$S1_POST"
  load_wait s1
  sampler_stop s1
  k describe hpa keda-hpa-model > results/s1.hpa.txt 2>&1 || true
  k delete scaledobject model --ignore-not-found --wait >/dev/null
  ;;
s2)
  # 2 capacity exhausted: the pool at the loop's maximum (4), offered 1.5 x its
  # capacity (6 x C1), half interactive (priority 10), half batch (-10).
  arm=${2:?arm: default | guardrail}
  case "$arm" in
    default) router ;;
    guardrail) router values/guardrail.yaml ;;
    *) echo "unknown arm $arm"; exit 1 ;;
  esac
  k get configmap -o yaml | grep -E 'featureGates|concurrency-detector|defaultRequestTTL' | tee "results/s2-$arm.config.txt" || true
  pool 4
  : > "results/s2-$arm.events.jsonl"
  load_start "s2-$arm" --phases "${S2_X}:$S2_S" --classes interactive=0.5,batch
  load_wait "s2-$arm"
  k logs deploy/pool-a-epp --since=15m 2>/dev/null | grep -iE 'flow|saturat|shed|evict|reject|Failed to process' | tail -40 > "results/s2-$arm.epp.log" || true
  # What the EPP answered for the requests it refused (its error, before the gateway maps it):
  # the whole log, not the filtered tail above (amendment 1).
  k logs deploy/pool-a-epp --since=15m 2>/dev/null > "results/s2-$arm.epp-full.log" || true
  say "s2-$arm: EPP log lines 'Failed to process request': $(grep -c 'Failed to process request' "results/s2-$arm.epp-full.log" || true), 'TTL': $(grep -ci 'ttl' "results/s2-$arm.epp-full.log" || true)"
  grep -m 3 'Failed to process request' "results/s2-$arm.epp-full.log" | cut -c1-600 | tee -a "$LOG" || true
  k logs -l gateway.networking.k8s.io/gateway-name=inference-gateway --since=15m 2>/dev/null |
    grep -iE 'ext_proc|external|immediate' | tail -5 | cut -c1-400 | tee -a "$LOG" || true
  [ "$arm" = default ] || router   # back to the chart's defaults for what follows
  ;;
s3)
  # 3 GPU lost: Xid 79 on one replica's GPU, the alert, then the replica evicted
  # as the remediator evicts it on a real L4 (A-033); a replacement cold-starts.
  arm=${2:?arm: n2 | n1}
  case "$arm" in n2) n=2 ;; n1) n=1 ;; *) echo "unknown arm $arm"; exit 1 ;; esac
  name="s3-$arm"
  pool "$n"
  : > "results/$name.events.jsonl"
  sampler_start "$name"
  load_start "$name" --phases "0.5:$((S3_PRE + S3_POST))"
  sleep "$S3_PRE"
  victim=$(k get pods -l app=model -o jsonpath='{.items[0].metadata.name}')
  kubectl get --raw "/api/v1/namespaces/gpu/services/dcgm-exporter:9400/proxy/inject?pod=$victim&field=XID_ERROR&value=79" >/dev/null
  event "$name" xid_injected "\"pod\": \"$victim\""
  t0=$SECONDS; alert=nan
  while [ $((SECONDS - t0)) -lt 60 ]; do
    if kubectl get --raw /api/v1/namespaces/monitoring/services/prometheus:9090/proxy/api/v1/alerts |
       python3 -c 'import json,sys; a=json.load(sys.stdin)["data"]["alerts"]; sys.exit(0 if any(x["labels"].get("alertname")=="GPUXidError" and x["labels"].get("pod")==sys.argv[1] and x["state"]=="firing" for x in a) else 1)' "$victim"; then
      alert=$((SECONDS - t0)); break
    fi
    sleep 1
  done
  event "$name" xid_alert "\"after_s\": \"$alert\""
  # Remediation delay of a real L4, from the injection (A-033 s3); the
  # alert's own latency is measured above, the eviction does not wait for it.
  remaining=$(( XID_EVICT_S - (SECONDS - t0) )); [ "$remaining" -le 0 ] || sleep "$remaining"
  inflight=$(promq "sum(vllm:num_requests_running{pod=\"$victim\"}) + sum(vllm:num_requests_waiting{pod=\"$victim\"})")
  k delete pod "$victim" --grace-period=0 --force >/dev/null 2>&1
  event "$name" fault "\"pod\": \"$victim\", \"inflight\": \"$inflight\""
  t0=$SECONDS
  until [ "$(live_pods)" = "$n $n" ]; do
    [ $((SECONDS - t0)) -lt 600 ] || { k get pods -l app=model; break; }
    sleep 1
  done
  event "$name" replacement_ready "\"after_s\": $((SECONDS - t0))"
  kubectl get --raw "/api/v1/namespaces/gpu/services/dcgm-exporter:9400/proxy/clear?pod=$victim" >/dev/null || true
  load_wait "$name"
  sampler_stop "$name"
  ;;
s4)
  # 4 observability down: every request traced; Prometheus and the trace backend
  # both to 0 replicas for S4_DOWN, at S4_AT into the load; the pool is fixed
  # (KEDA off: its fallback is ADR 0006 H6) so only telemetry changes.
  pool 2
  : > results/s4.events.jsonl
  sampler_start s4
  load_start s4 --phases "1.0:$S4_S" --sampled 1.0
  sleep "$S4_AT"
  event s4 outage_start
  kubectl -n monitoring scale deploy/prometheus --replicas=0 >/dev/null
  k scale deploy/jaeger --replicas=0 >/dev/null
  until [ -z "$(kubectl -n monitoring get pods -l app=prometheus -o name)$(k get pods -l app=jaeger -o name)" ]; do sleep 1; done
  event s4 outage_gone
  sleep "$S4_DOWN"
  event s4 restore
  kubectl -n monitoring scale deploy/prometheus --replicas=1 >/dev/null
  k scale deploy/jaeger --replicas=1 >/dev/null
  kubectl -n monitoring rollout status deploy/prometheus --timeout=300s >/dev/null
  k rollout status deploy/jaeger --timeout=300s >/dev/null
  event s4 restored
  load_wait s4
  sampler_stop s4
  sleep 10
  traces s4
  k logs deploy/pool-a-epp --since=30m 2>/dev/null | grep -iE 'otel|otlp|export|trace' | tail -20 > results/s4.epp.log || true
  k logs -l gateway.networking.k8s.io/gateway-name=inference-gateway --since=30m 2>/dev/null | grep -iE 'otel|otlp|export|trac' | tail -20 > results/s4.gateway.log || true
  ;;
s6)
  # 6 deadline: under load, a watchdog detached from this script (its own session)
  # gets the deadline now + S6_IN; then this script, the "session", exits.
  : > results/s6.events.jsonl
  load_start s6 --phases "0.5:600"
  deadline=$(( $(date +%s) + S6_IN ))
  rm -f results/s6.watchdog.jsonl
  TEARDOWN="kind delete cluster --name $CLUSTER" \
  INVENTORY="kind get clusters 2>/dev/null | grep -x $CLUSTER; docker ps -q --filter label=io.x-k8s.kind.cluster=$CLUSTER" \
    bash deadline.sh start "$deadline" "$PWD/results/s6.watchdog.jsonl" | tee -a "$LOG"
  event s6 armed "\"deadline\": $deadline"
  say "s6: the session ends here, the watchdog does the rest"
  ;;
s6check)
  t0=$SECONDS
  until grep -qE '"step": "(clean|not_clean)"' results/s6.watchdog.jsonl 2>/dev/null; do
    [ $((SECONDS - t0)) -lt 1200 ] || { echo "watchdog gave no verdict"; cat results/s6.watchdog.jsonl* || true; exit 1; }
    sleep 5
  done
  cat results/s6.watchdog.jsonl | tee -a "$LOG"
  # A second watchdog for the same (past) deadline: the teardown finds nothing.
  rm -f results/s6.second.jsonl
  dl=$(python3 -c 'import json; print([json.loads(l) for l in open("results/s6.watchdog.jsonl")][0]["deadline"])')
  TEARDOWN="kind delete cluster --name $CLUSTER" \
  INVENTORY="kind get clusters 2>/dev/null | grep -x $CLUSTER; docker ps -q --filter label=io.x-k8s.kind.cluster=$CLUSTER" \
    bash deadline.sh start "$dl" "$PWD/results/s6.second.jsonl" | tee -a "$LOG"
  t0=$SECONDS
  until grep -qE '"step": "(clean|not_clean)"' results/s6.second.jsonl 2>/dev/null; do
    [ $((SECONDS - t0)) -lt 300 ] || { echo "second watchdog gave no verdict"; exit 1; }
    sleep 2
  done
  cat results/s6.second.jsonl | tee -a "$LOG"
  ;;
report)
  python3 report.py results | tee results/report.md
  ;;
*) echo "unknown phase $phase"; exit 1 ;;
esac
