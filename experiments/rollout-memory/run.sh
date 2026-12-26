#!/usr/bin/env bash
# Rollout memory on kind (README): one run = one arm, one rollout, fresh
# cluster. Phases, in order:
#   run.sh tools            kind, kubectl, cosign by SHA-256; helm (inference-platform-ci)
#   run.sh vm               docker puts every container under one cgroup, the "VM"
#   run.sh up               kind as the soak (control plane, system, two model workers),
#                           operator v0.24.0 (signature + SHA-256), twin image, driver
#   run.sh steady ARM       S0, then the VllmService (2 replicas), S2 and the copy size C;
#                           arm R first adds matchLabelKeys to the spread (amendment 1)
#   run.sh arm A|P|Q|R      the VM's memory limit; P adds node limits, Q and R the quota
#   run.sh rollout          sampler on, the promotion (new pod template), wait, sampler off
#   run.sh collect          kernel log, events, objects, driver log into $OUT
# Everything goes to $OUT (default results/run). Nothing here costs money.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
. "$REPO/experiments/soak/versions.env"
. "$HERE/params.env"
OUT=${OUT:-$HERE/results/run}
mkdir -p "$OUT"
LOG="$OUT/run.log"
say() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$LOG"; }
k() { kubectl --context "kind-$CLUSTER" --request-timeout=30s "$@"; }
wait_for() { # wait_for what seconds cmd...
  local what=$1 s=$2; shift 2; local end=$((SECONDS + s))
  until "$@" >/dev/null 2>&1; do
    [ $SECONDS -lt $end ] || { say "timeout: $what"; return 1; }; sleep 3
  done; say "ok: $what"
}
vm_dir() { cat "$OUT/vm-cgroup"; }
# Anon-like memory of a cgroup after the file cache is dropped (README "VM").
settle() { sync; echo 1 | sudo tee /proc/sys/vm/drop_caches >/dev/null; sleep "${1:-20}"; cat "$(vm_dir)/memory.current"; }

phase=${1:?phase: see the header}
case "$phase" in
tools)
  fetch() { curl -fsSL --retry 4 -o "$1" "$2"; echo "$3  $1" | sha256sum -c -; sudo install -m 0755 "$1" "/usr/local/bin/$4"; }
  fetch /tmp/kind "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION/kind-linux-amd64" "$KIND_SHA256" kind
  fetch /tmp/kubectl "https://dl.k8s.io/release/$KUBECTL_VERSION/bin/linux/amd64/kubectl" "$KUBECTL_SHA256" kubectl
  fetch /tmp/cosign "https://github.com/sigstore/cosign/releases/download/$COSIGN_VERSION/cosign-linux-amd64" "$COSIGN_SHA256" cosign
  bash "$REPO/ci/install-tools.sh" >/dev/null
  say "tools: kind $KIND_VERSION, kubectl $KUBECTL_VERSION, cosign $COSIGN_VERSION"
  ;;
vm)
  # Every container docker starts (the four kind nodes) goes under one parent
  # cgroup: the VM of the soak, whose memory the nodes shared without limits.
  drv=$(docker info -f '{{.CgroupDriver}}')
  parent=/kindvm; [ "$drv" = systemd ] && parent=kindvm.slice
  sudo python3 -I - "$parent" <<'EOF'
import json, os, sys
p = "/etc/docker/daemon.json"
d = json.load(open(p)) if os.path.exists(p) else {}
d["cgroup-parent"] = sys.argv[1]
json.dump(d, open(p, "w"))
EOF
  sudo systemctl restart docker
  wait_for "docker back" 60 docker info
  # The parent itself, not a node's own cgroup: kind's systemd moves into
  # <node scope>/init.scope, so a node's /proc/PID/cgroup is two levels down.
  echo "/sys/fs/cgroup/${parent#/}" > "$OUT/vm-cgroup"
  say "docker cgroup driver $drv, parent $parent; host $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), swap $(awk '/SwapTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo); kernel $(uname -r)"
  ;;
up)
  cat > "$OUT/kind.yaml" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
  - role: worker
    labels: {pool: system}
  - role: worker
    labels: {pool: model, topology.kubernetes.io/zone: zone-a}
  - role: worker
    labels: {pool: model, topology.kubernetes.io/zone: zone-b}
EOF
  kind create cluster --name "$CLUSTER" --image "$KIND_NODE_IMAGE" --config "$OUT/kind.yaml" --wait 180s >>"$LOG" 2>&1
  vm=$(vm_dir); n_in=0
  for n in $(kind get nodes --name "$CLUSTER"); do
    pid=$(docker inspect -f '{{.State.Pid}}' "$n")
    case "$(sed -n 's/^0:://p' "/proc/$pid/cgroup")" in "${vm#/sys/fs/cgroup}"/*) n_in=$((n_in + 1)) ;; esac
  done
  say "VM cgroup $(vm_dir); kind nodes in it: $n_in of 4"
  [ "$n_in" = 4 ] || { say "the kind nodes are not all in the VM cgroup"; exit 1; }
  # Operator: the chart its release signed, verified before install (as the soak).
  id="^https://github\.com/MicheleCampi/vllm-coldstart-operator/\.github/workflows/release-image\.yml@refs/tags/v${VCSO_CHART_VERSION//./\\.}\$"
  cosign verify --certificate-identity-regexp "$id" --certificate-oidc-issuer https://token.actions.githubusercontent.com \
    "ghcr.io/michelecampi/charts/vllm-coldstart-operator@$VCSO_CHART_DIGEST" >/dev/null 2>&1
  helm pull oci://ghcr.io/michelecampi/charts/vllm-coldstart-operator --version "$VCSO_CHART_VERSION" -d "$OUT" >/dev/null 2>&1
  echo "$VCSO_CHART_SHA256  $OUT/vllm-coldstart-operator-$VCSO_CHART_VERSION.tgz" | sha256sum -c - >/dev/null
  helm --kube-context "kind-$CLUSTER" upgrade -i vcso "$OUT/vllm-coldstart-operator-$VCSO_CHART_VERSION.tgz" -n vllm-operator-system \
    --create-namespace --set example.enabled=false --set networkPolicy.metricsNamespace=monitoring --wait --timeout 5m >/dev/null
  rm -f "$OUT/vllm-coldstart-operator-$VCSO_CHART_VERSION.tgz"
  say "operator $VCSO_CHART_VERSION: cosign signature verified, .tgz SHA-256 pinned"
  # The twin: the operator runs `vllm serve ...`; the image's vllm is twin.py.
  printf 'FROM %s\nCOPY twin.py /usr/local/bin/vllm\nRUN chmod 0755 /usr/local/bin/vllm\n' "$LOADGEN_IMAGE" > "$OUT/Dockerfile"
  docker build -q -t "$TWIN_IMAGE" -f "$OUT/Dockerfile" "$HERE" >/dev/null
  kind load docker-image "$TWIN_IMAGE" --name "$CLUSTER" >/dev/null
  k create namespace "$NS" >/dev/null
  k -n "$NS" create configmap driver-code --from-file="$HERE/driver.py" >/dev/null
  sed "s|__LOADGEN_IMAGE__|$LOADGEN_IMAGE|; s|__RATE__|$RATE|" "$HERE/manifests/driver.yaml" | k apply -f - >/dev/null
  wait_for "driver Ready" 300 k -n "$NS" wait --for=condition=Available deploy/driver --timeout=5s
  ;;
steady)
  s0=$(settle 30)
  sed "s|__TWIN_IMAGE__|$TWIN_IMAGE|; s|__TWIN_MIB__|$TWIN_MIB|; s|__TWIN_MEM_S__|$TWIN_MEM_S|; s|__TWIN_READY_S__|$TWIN_READY_S|; s|__TWIN_LIMIT__|$TWIN_LIMIT|; s|__REV__|A|" \
    "$HERE/manifests/vllmservice.yaml" | k apply -f - >/dev/null
  wait_for "2 replicas Ready" 600 sh -c "[ \"\$(kubectl --context kind-$CLUSTER -n $NS get deploy qwen -o jsonpath='{.status.readyReplicas}')\" = 2 ]"
  if [ "${2:-}" = R ]; then
    # Amendment 1: the spread counts only pods of the same revision, so the
    # second new copy must go to the other zone. Server-side apply under a
    # field manager of its own: the operator's forced apply owns the other
    # fields of the constraint and leaves this one (checked in collect).
    # A patch, not a manifest: the rest of the Deployment (security context
    # included) is the operator's. Kept inline so config scanners do not read
    # it as a whole Deployment.
    k apply --server-side --field-manager=rollout-memory -f - >/dev/null <<'EOF'
{"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "qwen", "namespace": "soak"},
 "spec": {"template": {"spec": {"topologySpreadConstraints": [{"topologyKey": "topology.kubernetes.io/zone",
  "whenUnsatisfiable": "DoNotSchedule", "maxSkew": 1, "matchLabelKeys": ["pod-template-hash"]}]}}}}
EOF
    wait_for "spread rollout done" 900 sh -c "[ \"\$(kubectl --context kind-$CLUSTER -n $NS get deploy qwen -o jsonpath='{.metadata.generation}/{.status.observedGeneration} {.status.updatedReplicas}/{.status.readyReplicas}/{.status.replicas}')\" = \"\$(kubectl --context kind-$CLUSTER -n $NS get deploy qwen -o jsonpath='{.metadata.generation}/{.metadata.generation}') 2/2/2\" ] && [ \"\$(kubectl --context kind-$CLUSTER -n $NS get pods -l app=qwen --no-headers | wc -l)\" = 2 ]"
    say "spread: $(k -n "$NS" get deploy qwen -o jsonpath='{.spec.template.spec.topologySpreadConstraints}')"
  fi
  sleep 60
  s2=$(settle 20)
  python3 -I - "$s0" "$s2" "$OUT/sizes.json" <<'EOF'
import json, sys
s0, s2 = int(sys.argv[1]), int(sys.argv[2])
c = (s2 - s0) / 2
json.dump({"s0": s0, "s2": s2, "copy": c, "vm_max": int(s2 + 1.5 * c)}, open(sys.argv[3], "w"))
print(f"S0 {s0/2**30:.2f} GiB, S2 {s2/2**30:.2f} GiB, copy C {c/2**30:.2f} GiB, VM limit S2 + 1.5 C = {(s2+1.5*c)/2**30:.2f} GiB")
EOF
  say "$(python3 -I -c "import json; d=json.load(open('$OUT/sizes.json')); print('sizes', d)")"
  k -n "$NS" get pods -o wide >> "$LOG"
  ;;
arm)
  arm=${2:?arm A, P or Q}; echo "$arm" > "$OUT/arm"
  vm_max=$(python3 -I -c "import json; print(json.load(open('$OUT/sizes.json'))['vm_max'])")
  echo "$vm_max" | sudo tee "$(vm_dir)/memory.max" >/dev/null
  echo 0 | sudo tee "$(vm_dir)/memory.swap.max" >/dev/null
  say "arm $arm: VM memory.max $vm_max ($(cat "$(vm_dir)/memory.max")), swap.max $(cat "$(vm_dir)/memory.swap.max")"
  case "$arm" in
  A) ;;
  P)
    # The postmortems' first action item as written: memory limits on the
    # kind nodes, a model worker sized for its replica plus one extra copy.
    c=$(python3 -I -c "import json; print(int(json.load(open('$OUT/sizes.json'))['copy']))")
    for n in $(kind get nodes --name "$CLUSTER"); do
      cur=$(cat "$(vm_dir)"/*"$(docker inspect -f '{{.Id}}' "$n")"*/memory.current)
      case $(k get node "$n" -o jsonpath='{.metadata.labels.pool}') in
        model) lim=$((cur + c * 5 / 4)) ;;
        *) lim=$((cur * 3 / 2)) ;;
      esac
      docker update --memory "$lim" --memory-swap "$lim" "$n" >/dev/null
      say "node $n: memory.current $cur, limit $lim"
    done
    ;;
  Q|R)
    sed "s|__QUOTA__|$QUOTA_MEMORY|" "$HERE/manifests/quota.yaml" | k apply -f - >/dev/null
    say "quota: $(k -n "$NS" get resourcequota model-copies -o jsonpath='{.status.used.requests\.memory} used of {.status.hard.requests\.memory}')"
    ;;
  *) say "unknown arm $arm"; exit 1 ;;
  esac
  ;;
rollout)
  python3 -I "$HERE/poll.py" "$(vm_dir)" "$NS" "$OUT/samples.jsonl" & poller=$!
  sleep "$PRE_S"
  date -u +%s > "$OUT/rollout-start"
  # The promotion, as C4: a new pod template (the twin's revision), the
  # VllmService written as the bridge writes it.
  sed "s|__TWIN_IMAGE__|$TWIN_IMAGE|; s|__TWIN_MIB__|$TWIN_MIB|; s|__TWIN_MEM_S__|$TWIN_MEM_S|; s|__TWIN_READY_S__|$TWIN_READY_S|; s|__TWIN_LIMIT__|$TWIN_LIMIT|; s|__REV__|B|" \
    "$HERE/manifests/vllmservice.yaml" | k apply -f - >/dev/null
  say "rollout started (revision B)"
  done_cmd="[ \"\$(kubectl --context kind-$CLUSTER -n $NS get deploy qwen -o jsonpath='{.metadata.generation}/{.status.observedGeneration} {.status.updatedReplicas}/{.status.readyReplicas}/{.status.replicas}')\" = \"\$(kubectl --context kind-$CLUSTER -n $NS get deploy qwen -o jsonpath='{.metadata.generation}/{.metadata.generation}') 2/2/2\" ] && [ \"\$(kubectl --context kind-$CLUSTER -n $NS get pods -l app=qwen --no-headers | wc -l)\" = 2 ]"
  if wait_for "rollout complete, no pod left terminating" "$ROLLOUT_MAX_S" sh -c "$done_cmd"; then date -u +%s > "$OUT/rollout-end"; fi
  sleep "$POST_S"
  kill "$poller"; wait "$poller" || true
  ;;
collect)
  cp "$HERE/params.env" "$OUT/params.env"
  sudo dmesg -T > "$OUT/dmesg.txt" 2>&1 || true
  sudo journalctl -k --no-pager -o short-iso-precise > "$OUT/kernel.txt" 2>&1 || true
  cp "$(vm_dir)/memory.events" "$OUT/vm-memory.events" 2>/dev/null || true
  cat "$(vm_dir)/memory.peak" > "$OUT/vm-memory.peak" 2>/dev/null || true
  k get events -A --sort-by=.lastTimestamp -o wide > "$OUT/events.txt" 2>&1 || true
  k get pods -A -o json > "$OUT/pods.json" 2>&1 || true
  k -n "$NS" get deploy qwen -o json --show-managed-fields > "$OUT/deploy.json" 2>&1 || true
  say "spread at the end: $(k -n "$NS" get deploy qwen -o jsonpath='{.spec.template.spec.topologySpreadConstraints}' 2>&1)"
  say "model pods at the end: $(k -n "$NS" get pods -l app=qwen -o jsonpath='{range .items[*]}{.metadata.name}@{.spec.nodeName} {end}' 2>&1)"
  say "OOM victims (kernel): $(grep -o 'oom-kill:.*task=[^,]*' "$OUT/kernel.txt" 2>/dev/null | sed 's/.*task=//' | sort | uniq -c | tr -s ' ' | paste -sd',' -)"
  k -n "$NS" get vllmservice qwen -o json > "$OUT/vllmservice.json" 2>&1 || true
  k -n "$NS" get resourcequota -o json > "$OUT/quota.json" 2>&1 || true
  docker exec "$CLUSTER-worker" sh -c 'cat /var/lib/kubelet/pods/*/volumes/kubernetes.io~empty-dir/data/driver.jsonl' > "$OUT/driver.jsonl" 2>>"$LOG" || true
  for n in $(kind get nodes --name "$CLUSTER"); do
    docker inspect -f '{{.Name}} oom={{.State.OOMKilled}} status={{.State.Status}} restarts={{.RestartCount}} mem={{.HostConfig.Memory}}' "$n"
  done > "$OUT/nodes.txt" 2>&1 || true
  say "collected into $OUT"
  ;;
*) echo "unknown phase $phase"; exit 1 ;;
esac
