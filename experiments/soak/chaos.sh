#!/usr/bin/env bash
# One chaos action (README "Chaos calendar"), called by chaos.py run:
#   chaos.sh ID start|end
# Every action prints what it did; chaos.py logs it with its times.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/versions.env"
k() { kubectl --context "kind-$CLUSTER" --request-timeout=60s "$@"; }
ks() { k -n "$NS" "$@"; }
model_node() { ks get pods -l app=qwen -o jsonpath='{.items[0].spec.nodeName}'; }
id=${1:?ID} step=${2:?start|end}
case "$id:$step" in
  C1:start) p=$(ks get pods -l app=qwen -o jsonpath='{.items[0].metadata.name}'); ks delete pod "$p" --grace-period=0 --force --wait=false; echo "deleted $p" ;;
  C2:start) n=$(model_node); echo "$n" > "$SOAK_DIR/state/c2-node"
            k drain "$n" --ignore-daemonsets --delete-emptydir-data --timeout=900s; echo "drained $n" ;;
  C2:end)   n=$(cat "$SOAK_DIR/state/c2-node"); k uncordon "$n"; echo "uncordoned $n" ;;
  C3:start) bash "$HERE/run.sh" operator-upgrade ;;
  C4:start) cur=$(k -n mlflow exec -i deploy/mlflow -- python - show qwen2.5-0.5b-instruct production < "$HERE/registry.py" | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])')
            if [ "$cur" = "$(cat "$SOAK_DIR/state/version-A")" ]; then to=B; else to=A; fi
            bash "$HERE/run.sh" promote "$to"; echo "promoted to $to (was version $cur)" ;;
  C5:start) k -n mlflow exec -i deploy/mlflow -- python - show qwen2.5-0.5b-instruct production < "$HERE/registry.py" \
              | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])' > "$SOAK_DIR/state/c5-previous"
            bash "$HERE/run.sh" promote tampered; echo "promoted the tampered copy (previous version $(cat "$SOAK_DIR/state/c5-previous"))" ;;
  C5:end)   cur=$(k -n mlflow exec -i deploy/mlflow -- python - show qwen2.5-0.5b-instruct production < "$HERE/registry.py" | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])')
            if [ "$cur" = "$(cat "$SOAK_DIR/state/version-tampered")" ]; then
              bash "$HERE/run.sh" promote "$(cat "$SOAK_DIR/state/c5-previous")"; echo "automatic rollback: nobody had acted in 4 h"
            else echo "already rolled back by on-call (alias on version $cur)"; fi ;;
  C6:start) bash "$HERE/run.sh" slow on; echo "slow version promoted" ;;
  C6:end)   if ks get mp qwen -o jsonpath='{.spec.target.spec.extraArgs}' | grep -q -- --max-num-seqs; then
              bash "$HERE/run.sh" slow off; echo "automatic rollback: nobody had mitigated in 6 h"
            else echo "already mitigated by on-call"; fi ;;
  C7:start) echo "2 $(( $(date +%s) + 1800 ))" > "$SOAK_DIR/control/surge"; echo "surge 2x for 30 min" ;;
  C7:end)   rm -f "$SOAK_DIR/control/surge"; echo "surge file removed" ;;
  C8:start) k -n monitoring scale deploy/alloy --replicas=0; echo "Alloy scaled to 0" ;;
  C8:end)   k -n monitoring scale deploy/alloy --replicas=1; echo "Alloy scaled to 1" ;;
  C9:start) k -n kube-system scale deploy/coredns --replicas=0; echo "CoreDNS scaled to 0" ;;
  C9:end)   k -n kube-system scale deploy/coredns --replicas=2; echo "CoreDNS scaled to 2" ;;
  C10:start) docker restart "$CLUSTER-control-plane" >/dev/null; docker update --cpuset-cpus "$CPUS_CONTROL_PLANE" "$CLUSTER-control-plane" >/dev/null
             for i in $(seq 1 40); do k get --raw /readyz >/dev/null 2>&1 && break; echo "api server not ready ($((i * 15)) s)"; sleep 15; done
             echo "control plane restarted" ;;
  # Noisy neighbour: one pod on model-a with no CPU limit, a busy loop per
  # shared core (the cores the model pods' exclusive sets leave free).
  C11:start) k -n default run noisy --image="$LOADGEN_IMAGE" --restart=Never \
               --overrides='{"spec":{"nodeSelector":{"topology.kubernetes.io/zone":"zone-a"}}}' \
               --command -- python3 -c 'import multiprocessing as m, os; [m.Process(target=lambda: [None for _ in iter(int, 1)]).start() for _ in range(len(os.sched_getaffinity(0)))]'
             echo "noisy neighbour on zone-a" ;;
  C11:end)   k -n default delete pod noisy --wait=false; echo "noisy neighbour deleted" ;;
  *) echo "unknown action $id $step"; exit 2 ;;
esac
