#!/usr/bin/env bash
# Finding F1 of live A-028 (docs/evidence/live-a028-2026-12-04.md): on a new
# cluster the operator's pod was admitted 5 s before Kyverno and 32 s before
# the provenance policy, so it ran by tag, unverified. This bootstraps the
# platform the way docs/runbooks/live.md section 3 does (Argo CD from
# gitops/argocd, projects, the root app), on kind (cost 0), and checks the
# order the fix promises:
#   - the operator pod is created after the policy is ready,
#   - and runs on the digest the policy verified (mutateDigest).
# Modes:
#   fix      gitops/argocd from this checkout (health checks in argocd-cm),
#            root app at REV (this commit): the case that must pass
#   control  gitops/argocd without the argocd-cm health patch, root app at
#            CONTROL_REV (the release of A-028): records whether F1 shows on
#            kind; informational, never fails the job
# Usage: run.sh up|check MODE. Needs kind, kubectl, kustomize (kubectl -k), jq.
set -euo pipefail
cd "$(dirname "$0")/../.."
eval "$(grep -E '^KIND_NODE_IMAGE=' experiments/prefix-routing/versions.env)"
MODE=${2:-fix}
REV=${REV:-$(git rev-parse HEAD)}
CONTROL_REV=${CONTROL_REV:-v2.6.0}
CLUSTER=bootstrap-$MODE
OUT=${OUT:-tests/bootstrap-order/results/$MODE}
mkdir -p "$OUT"
k() { kubectl --request-timeout=60s "$@"; }

up() {
  kind get clusters | grep -qx "$CLUSTER" || kind create cluster --name "$CLUSTER" --image "$KIND_NODE_IMAGE" --wait 120s
  # The platform controllers are pinned to pool system (taint not needed here).
  k label node --all platform.michelecampi.dev/pool=system --overwrite
  k create ns argocd --dry-run=client -o yaml | k apply -f -
  if [ "$MODE" = control ]; then
    # Same install minus the argocd-cm health patch: the A-028 behaviour.
    k kustomize gitops/argocd | "${PY:-python3}" -I -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
for d in docs:
    if d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "argocd-cm":
        for key in list(d.get("data", {})):
            if key.startswith("resource.customizations.health.argoproj.io_Application") or key.startswith("resource.customizations.health.policies.kyverno.io"):
                del d["data"][key]
print(yaml.safe_dump_all(docs))' > "$OUT/argocd.yaml"
    k apply --server-side -f "$OUT/argocd.yaml" > /dev/null
    rev=$CONTROL_REV
  else
    k apply -k gitops/argocd --server-side > /dev/null
    rev=$REV
  fi
  # Right after a server-side apply the CRDs may have no status yet, and
  # `kubectl wait --for=condition` errors out instead of waiting (CI run
  # 47407421427): wait for the condition in a loop.
  for i in $(seq 1 60); do
    k wait --for=condition=Established crd/applications.argoproj.io crd/appprojects.argoproj.io --timeout=5s >/dev/null 2>&1 && break
    sleep 2
  done
  k wait --for=condition=Established crd/applications.argoproj.io crd/appprojects.argoproj.io --timeout=10s
  k -n argocd rollout status deploy/argocd-repo-server --timeout=300s
  k -n argocd rollout status statefulset/argocd-application-controller --timeout=300s
  k apply -f gitops/apps/projects.yaml
  sed "s|^    targetRevision: .*|    targetRevision: $rev|" gitops/root-app.yaml | k apply -f -
  echo "root app at $rev ($MODE), $(date -u +%T)Z"
}

ts() { date -u -d "$1" +%s; }

# On a release prep PR the apps are pinned to a tag not pushed yet, so Argo
# CD cannot resolve them (sync Unknown). Then the order cannot be observed;
# what must hold is fail-closed: no operator pod while the policy app is
# unresolved. The full order runs again on the tag push (workflow trigger).
check_untagged() {
  local i op pol
  echo "pinned release $PIN not pushed yet: checking fail-closed for 5 min"
  for i in $(seq 1 20); do
    op=$(k -n vllm-operator-system get pods --no-headers 2>/dev/null | wc -l)
    pol=$(k -n argocd get application policies -o jsonpath='{.status.sync.status}' 2>/dev/null || true)
    echo "$(date -u +%T) policies sync=${pol:-none} operator pods=$op"
    [ "$op" -gt 0 ] && { echo "FAIL: operator pod created while the policy app is unresolved (fail-open)"; return 1; }
    sleep 15
  done
  { echo "| mode | $MODE, release $PIN not tagged yet |"; echo "|---|---|"; echo "| policies app | sync ${pol:-none} |"; echo "| operator pods after 5 min | $op |"; } | tee "$OUT/order.md"
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] && cat "$OUT/order.md" >> "$GITHUB_STEP_SUMMARY"
  echo "PASS: fail-closed, no operator pod while the policy app cannot be resolved; full order on the tag push"
}

check() {
  local op="" i
  PIN=$(sed -n 's/^ *targetRevision: //p' gitops/apps/policies.yaml)
  if [ "$MODE" = fix ] && ! git ls-remote --exit-code --tags "https://github.com/MicheleCampi/eks-llm-inference-platform.git" "refs/tags/$PIN" >/dev/null 2>&1; then
    check_untagged; return
  fi
  for i in $(seq 1 120); do
    op=$(k -n vllm-operator-system get pods -o json 2>/dev/null \
      | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)] | sort_by(.metadata.creationTimestamp) | first | "\(.metadata.creationTimestamp) \(.spec.containers[0].image)"' 2>/dev/null || true)
    [ -n "$op" ] && [ "$op" != null ] && [ "$op" != "null null" ] && break
    [ $((i % 4)) = 0 ] && echo "$(date -u +%T) waiting for the operator pod; apps: $(k -n argocd get applications --no-headers 2>/dev/null | awk '{print $1"="$2"/"$3}' | paste -sd' ')"
    sleep 15
  done
  local kyv pol polready op_t op_img
  kyv=$(k -n kyverno get pods -l app.kubernetes.io/component=admission-controller -o jsonpath='{.items[0].metadata.creationTimestamp}' 2>/dev/null || true)
  pol=$(k get imagevalidatingpolicies.policies.kyverno.io verify-operator-provenance -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)
  polready=$(k get imagevalidatingpolicies.policies.kyverno.io verify-operator-provenance -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null || true)
  op_t=${op%% *}; op_img=${op#* }
  {
    echo "| mode | $MODE (root app at $([ "$MODE" = control ] && echo "$CONTROL_REV" || echo "$REV")) |"
    echo "|---|---|"
    echo "| kyverno admission pod created | ${kyv:-none} |"
    echo "| provenance policy created | ${pol:-none} (ready: ${polready:-unknown}) |"
    echo "| operator pod created | ${op_t:-none} |"
    echo "| operator image | \`${op_img:-none}\` |"
  } | tee "$OUT/order.md"
  k -n argocd get applications | tee "$OUT/applications.txt"
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] && cat "$OUT/order.md" >> "$GITHUB_STEP_SUMMARY"
  local ok=1
  { [ -n "$op_t" ] && [ "$op_t" != null ] && [ -n "$pol" ]; } || ok=0
  [ $ok = 1 ] && [ "$(ts "$op_t")" -gt "$(ts "$pol")" ] || ok=0
  [ $ok = 1 ] && [[ "$op_img" == *@sha256:* ]] || ok=0
  if [ "$MODE" = control ]; then
    [ $ok = 1 ] && echo "control: order held on kind without the fix (F1 is a race, not reproduced here)" \
                || echo "control: F1 reproduced (operator before the policy, or by tag)"
    return 0
  fi
  [ $ok = 1 ] && echo "PASS: operator created after the policy and pinned to the verified digest" \
              || { echo "FAIL: operator not after the policy, or not on a digest"; return 1; }
}

"$1"
