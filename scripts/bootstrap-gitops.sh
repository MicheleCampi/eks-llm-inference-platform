#!/usr/bin/env bash
# GitOps bootstrap in one command (ADR 0004: "automating the bootstrap after a
# successful apply is the next cut of the RTO"). From a cluster with nothing
# on it to the platform Healthy and, with --model, to the first HTTP 200 of
# the model. The same script runs on EKS after apply.yml (live sessions) and
# on kind in the DR drill (tests/dr-rebuild/run.sh), so the drill proves the
# path a live session takes.
#
#   argocd    Argo CD from gitops/argocd (vendored, SHA-256 checked in CI),
#             CRDs Established, repo server and controller ready
#   platform  projects, the root app at REV; on EKS the session label
#             (scripts/label-session.sh); Kyverno, the policies and the
#             operator Synced/Healthy, the operator Available
#   model     (--model FILE) the VllmService file applied, every replica Ready
#   first200  (--model FILE) one completion through the model's Service
#
# Usage: bootstrap-gitops.sh [--eks] [--model FILE] REV
#   --eks    aws eks update-kubeconfig for llm-inference (AWS_REGION, default
#            eu-west-1) and the Session label; run from an address allowed by
#            PUBLIC_ACCESS_CIDRS (the API is not open to CI runners)
#   REV      a release tag (vX.Y.Z) on EKS; any Git revision on kind
# Phase end times (epoch seconds) go to $BOOT_TIMES if set, one "phase=epoch"
# per line. Not in this script, named in ADR 0004: the Grafana secret
# (live.md section 4), a typed token that never enters a file.
set -euo pipefail
cd "$(dirname "$0")/.."
EKS=0 MODEL_FILE=""
while [ $# -gt 1 ]; do
  case "$1" in
    --eks) EKS=1; shift ;;
    --model) MODEL_FILE=$2; shift 2 ;;
    *) echo "usage: $0 [--eks] [--model FILE] REV" >&2; exit 2 ;;
  esac
done
REV=${1:?usage: $0 [--eks] [--model FILE] REV}
if [ "$EKS" = 1 ] && ! [[ "$REV" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "FAIL: on EKS the root app follows a release tag, not '$REV' (ci/check-release-pin.py)" >&2; exit 2
fi
k() { kubectl --request-timeout=60s "$@"; }
now() { date -u +%s; }
say() { echo "$(date -u +%T) $*"; }
mark() { say "phase $1 done"; [ -z "${BOOT_TIMES:-}" ] || echo "$1=$(now)" >> "$BOOT_TIMES"; }
app_ok() { [ "$(k -n argocd get application "$1" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)" = Synced/Healthy ]; }

if [ "$EKS" = 1 ]; then
  aws --region "${AWS_REGION:-eu-west-1}" eks update-kubeconfig --name llm-inference >/dev/null
fi

k create ns argocd --dry-run=client -o yaml | k apply -f - >/dev/null
k apply -k gitops/argocd --server-side >/dev/null
for i in $(seq 1 60); do
  k wait --for=condition=Established crd/applications.argoproj.io crd/appprojects.argoproj.io --timeout=5s >/dev/null 2>&1 && break
  sleep 2
done
k -n argocd rollout status deploy/argocd-repo-server --timeout=600s
k -n argocd rollout status statefulset/argocd-application-controller --timeout=600s
mark argocd

k apply -f gitops/apps/projects.yaml >/dev/null
sed "s|^    targetRevision: .*|    targetRevision: $REV|" gitops/root-app.yaml | k apply -f - >/dev/null
[ "$EKS" = 1 ] && scripts/label-session.sh
for i in $(seq 1 120); do
  app_ok kyverno && app_ok policies && app_ok vllm-coldstart-operator \
    && k -n vllm-operator-system wait --for=condition=Available deploy --all --timeout=5s >/dev/null 2>&1 && break
  [ $((i % 4)) = 0 ] && say "platform: $(k -n argocd get applications --no-headers 2>/dev/null | awk '{print $1"="$2"/"$3}' | paste -sd' ')"
  sleep 10
done
app_ok vllm-coldstart-operator || { say "FAIL: platform not Healthy in 20 min"; exit 1; }
mark platform

[ -n "$MODEL_FILE" ] || { say "DONE: platform Healthy at $REV (no --model)"; exit 0; }

vs=$(k create --dry-run=client -o json -f "$MODEL_FILE" | jq -c '[.items[]? // .] | map(select(.kind == "VllmService")) | .[0] // empty')
ns=$(jq -r '.metadata.namespace // empty' <<<"$vs"); name=$(jq -r '.metadata.name // empty' <<<"$vs")
want=$(jq -r '.spec.replicas // empty' <<<"$vs"); model=$(jq -r '.spec.model // empty' <<<"$vs")
[ -n "$ns" ] && [ -n "$name" ] && [ -n "$want" ] || { say "FAIL: no VllmService with namespace, name and replicas in $MODEL_FILE"; exit 2; }
k apply -f "$MODEL_FILE" >/dev/null
ready() { k -n "$ns" get pods -l "app=$name" --no-headers 2>/dev/null | grep -c ' 1/1 ' || true; }
for i in $(seq 1 120); do
  [ "$(ready)" -ge "$want" ] && break
  [ $((i % 4)) = 0 ] && say "model: $(k -n "$ns" get pods -l "app=$name" --no-headers 2>/dev/null | awk '{print $2"/"$3}' | paste -sd' ')"
  sleep 10
done
[ "$(ready)" -ge "$want" ] || { say "FAIL: $name not $want/$want Ready in 20 min"; exit 1; }
mark model

# Through the Service object: port-forward picks one of its endpoints.
port=$(k -n "$ns" get svc "$name" -o jsonpath='{.spec.ports[0].port}')
k -n "$ns" port-forward "svc/$name" 18000:"$port" > "${TMPDIR:-/tmp}/bootstrap-port-forward.log" 2>&1 &
pf=$! code=000
trap 'kill $pf 2>/dev/null || true' EXIT
served=$(curl -s -m 10 http://127.0.0.1:18000/v1/models 2>/dev/null | jq -r '.data[0].id // empty' 2>/dev/null || true)
for i in $(seq 1 60); do
  [ -n "$served" ] || served=$(curl -s -m 10 http://127.0.0.1:18000/v1/models 2>/dev/null | jq -r '.data[0].id // empty' 2>/dev/null || true)
  code=$(curl -s -o "${TMPDIR:-/tmp}/bootstrap-completion.json" -m 60 -w '%{http_code}' http://127.0.0.1:18000/v1/completions \
    -H 'Content-Type: application/json' -d "{\"model\":\"${served:-$model}\",\"prompt\":\"Kubernetes is\",\"max_tokens\":16}" || true)
  [ "$code" = 200 ] && break
  sleep 2
done
[ "$code" = 200 ] || { say "FAIL: no HTTP 200 from service $ns/$name (last $code)"; exit 1; }
mark first200
say "DONE: first HTTP 200 from $ns/$name at $REV"
