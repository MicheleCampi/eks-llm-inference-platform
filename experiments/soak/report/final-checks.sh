#!/usr/bin/env bash
# Read-only checks on the soak host after the end, before the VM is deleted.
# Run from optim-dev; the output stays there, nothing is written on the host
# except the protocol's own final snapshot (run.sh snapshot):
#   ssh -i ~/.ssh/soak_ed25519 root@HOST 'bash -s' < final-checks.sh > ~/soak-report/final-checks.txt
# Answers the postmortems' open points (INC-001, INC-003/004) and the 23/12
# control-plane restart.
set -u
k() { kubectl --context kind-soak --request-timeout=60s "$@"; }
s() { printf '\n===== %s\n' "$*"; }
nodes=$(docker ps -a --filter label=io.x-k8s.kind.cluster=soak --format '{{.Names}}')

s "host"; date -u; uptime; nproc; free -m | head -2
s "final snapshot (run.sh snapshot)"; (cd ~/eks/experiments/soak && bash run.sh snapshot && ls -l "/srv/soak/evidence/$(date -u +%F)")
s "last termination of every container (lastState)"
k get pods -A -o custom-columns='NS:.metadata.namespace,POD:.metadata.name,NODE:.spec.nodeName,RESTARTS:.status.containerStatuses[*].restartCount,CONTAINER:.status.containerStatuses[*].name,REASON:.status.containerStatuses[*].lastState.terminated.reason,EXIT:.status.containerStatuses[*].lastState.terminated.exitCode,FINISHED:.status.containerStatuses[*].lastState.terminated.finishedAt'
s "CoreDNS replicas and nodes"; k -n kube-system get pods -l k8s-app=kube-dns -o wide
s "kind node containers (restarts, start, exit)"
for n in $nodes; do docker inspect -f '{{.Name}} restarts={{.RestartCount}} started={{.State.StartedAt}} status={{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}}' "$n"; done
s "docker daemon log 23/12 09:40-09:55 UTC"
journalctl -u docker --since "2026-12-23 09:40:00 UTC" --until "2026-12-23 09:55:00 UTC" --no-pager 2>&1 | tail -60
s "host kernel: OOM kills, 16/12 19:00-20:30 and 23/12 09:30-10:00 UTC"
journalctl -k --since "2026-12-16 19:00:00 UTC" --until "2026-12-16 20:30:00 UTC" --no-pager 2>&1 | grep -iE "oom|killed process|out of memory" | tail -40
journalctl -k --since "2026-12-23 09:30:00 UTC" --until "2026-12-23 10:00:00 UTC" --no-pager 2>&1 | grep -iE "oom|killed process|out of memory" | tail -40
s "kubelet 16/12 19:10-20:10 UTC (kills, probes, evictions, leases)"
for n in $nodes; do echo "== $n"; docker exec "$n" journalctl -u kubelet --since "2026-12-16 19:10:00 UTC" --until "2026-12-16 20:10:00 UTC" --no-pager 2>&1 | grep -iE "qwen|probe|killing|evict|oom|lease|deadline" | tail -40; done
s "journal retention inside the kind nodes"
for n in $nodes; do echo "== $n"; docker exec "$n" journalctl --list-boots --no-pager 2>&1 | tail -3; done
s "sshd effective settings"
sshd -T 2>&1 | grep -iE '^(port|permitrootlogin|passwordauthentication|pubkeyauthentication|kbdinteractiveauthentication|x11forwarding|maxauthtries|allowusers|authenticationmethods) '
ls -l /etc/ssh/sshd_config.d
s "end"; date -u
