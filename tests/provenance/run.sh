#!/usr/bin/env bash
# ROADMAP 8b: gitops/policies/verify-operator-provenance.yaml and (8b model,
# D-0204) verify-model-verifier-provenance.yaml, enforced by the
# Kyverno chart Argo CD deploys, on kind (cost 0). Each case is a server-side
# dry run of a Pod, so it goes through both admission webhooks (mutate, then
# validate) and nothing is pulled or run.
#   up     kind + Kyverno (chart pinned by SHA-256) + the policy
#   cases  the positive and negative cases; exit 1 if any case differs
#   ready  every file of gitops/policies applied as Argo CD applies it, on a
#          cluster without the operator's CRDs (a fresh bootstrap: policies
#          sync before the operator): every policy must report ready, or
#          Argo CD holds the operator behind a Degraded app (v2.9.0 drill)
# Needs kind, helm, kubectl, curl, python3. Kyverno pins from ci/versions.env
# (the ones validate-gitops.sh checks against gitops/apps/kyverno.yaml); the
# kind node image the other kind workflows use.
set -euo pipefail
cd "$(dirname "$0")/../.."
. ci/versions.env
eval "$(grep -E '^KIND_NODE_IMAGE=' experiments/prefix-routing/versions.env)"
CLUSTER=${CLUSTER:-provenance}
OUT=${OUT:-tests/provenance/results}
REPO=michelecampi/vllm-coldstart-operator
IMG=ghcr.io/$REPO
POLICIES=(gitops/policies/verify-operator-provenance.yaml gitops/policies/verify-model-verifier-provenance.yaml)
# The model weights verifier the operator's model-verify init container runs
# (vllm-coldstart-operator src/main.rs MODEL_VERIFY_IMAGE).
VREPO=sigstore/model-transparency-cli
VIMG=ghcr.io/$VREPO
VTAG=v1.1.1-minimal
mkdir -p "$OUT"
k() { kubectl --request-timeout=60s "$@"; }

up() {
  kind get clusters | grep -qx "$CLUSTER" || kind create cluster --name "$CLUSTER" --image "$KIND_NODE_IMAGE" --wait 120s
  helm pull kyverno --repo https://kyverno.github.io/kyverno/ --version "$KYVERNO_CHART_VERSION" -d "$OUT"
  echo "$KYVERNO_CHART_SHA256  $OUT/kyverno-$KYVERNO_CHART_VERSION.tgz" | sha256sum -c -
  helm upgrade -i kyverno "$OUT/kyverno-$KYVERNO_CHART_VERSION.tgz" -n kyverno --create-namespace --wait --timeout 10m
  # helm --wait returns when the pods are Ready, before Kyverno has written
  # its webhook TLS secret: the policy webhook refuses connections for a few
  # seconds (CI run 47407421260). Retry the apply until the webhook answers.
  local args=(); for p in "${POLICIES[@]}"; do args+=(-f "$p"); done
  for i in $(seq 1 36); do
    k apply "${args[@]}" && return 0
    sleep 5
  done
  k apply "${args[@]}"
}

# Digest of a tag, from the GHCR registry API (anonymous pull token).
# digest TAG [REPO]
digest() {
  local r=${2:-$REPO} t; t=$(curl -fsS "https://ghcr.io/token?scope=repository:$r:pull" | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')
  curl -fsSI -H "Authorization: Bearer $t" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://ghcr.io/v2/$r/manifests/$1" | tr -d '\r' | sed -n 's/^docker-content-digest: //Ip'
}

pod() { # name image [init]
  local key=containers; [ "${3:-}" = init ] && key=initContainers
  cat <<P
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: default}
spec:
  $key: [{name: c, image: "$2"}]
$([ "${3:-}" = init ] && echo '  containers: [{name: main, image: "registry.k8s.io/pause:3.10.1"}]')
P
}

fail=0
row() { echo "| $1 | \`$2\` | $3 | $4 | $5 |" | tee -a "$OUT/cases.md"; [ "$3" = "$4" ] || fail=1; }

# case name image expect(admitted|denied) [init] [grep for the denial message]
case_() {
  local name=$1 image=$2 want=$3 mode=${4:-} msg=${5:-} out got detail
  if out=$(pod "$name" "$image" "$mode" | k create --dry-run=server -o jsonpath='{.spec.initContainers[*].image} {.spec.containers[*].image}' -f - 2>&1); then
    got=admitted detail="admitted as \`$(echo "$out" | xargs)\`"
  else
    got=denied detail=$(echo "$out" | tr '\n' ' ' | sed 's/|/\\|/g' | cut -c1-300)
    [ -n "$msg" ] && ! grep -q "$msg" <<<"$out" && { got="denied, other reason"; }
  fi
  row "$name" "$image" "$want" "$got" "$detail"
}

cases() {
  # The release Argo CD deploys: the signed OCI chart at VCSO_CHART_VERSION
  # (gitops/apps/vllm-coldstart-operator.yaml; validate-gitops.sh checks they
  # are equal), which runs the image tag of the same version, by digest.
  local rel=$VCSO_CHART_VERSION
  local d_rel d_main d_old chart_img
  d_rel=$(digest "$rel"); d_main=$(digest main); d_old=$(digest 0.5.0)
  helm pull oci://ghcr.io/michelecampi/charts/vllm-coldstart-operator --version "$rel" -d "$OUT" >/dev/null
  echo "$VCSO_CHART_SHA256  $OUT/vllm-coldstart-operator-$rel.tgz" | sha256sum -c - >/dev/null
  chart_img=$(helm template vcso "$OUT/vllm-coldstart-operator-$rel.tgz" --kube-version "$(sed -n 's/^ *kubernetes_version *= *"\([0-9.]*\)".*/\1/p' main.tf).0" --show-only templates/deployment.yaml | sed -n 's/^ *image: "\(.*\)"$/\1/p')
  echo "release $rel = $d_rel; main = $d_main; 0.5.0 = $d_old; chart $rel runs $chart_img" | tee "$OUT/digests.txt"
  [ -n "$d_rel" ] && [ -n "$d_main" ] && [ -n "$d_old" ] || { echo "digest lookup failed"; exit 1; }
  # The digest the chart pins is the one the release tag points at.
  [ "$chart_img" = "$IMG:$rel@$d_rel" ] || { echo "FAIL chart image $chart_img is not $IMG:$rel@$d_rel"; exit 1; }
  # Kyverno compiles the policy asynchronously: wait until the negative case is denied.
  for i in $(seq 1 30); do
    pod warmup "$IMG:0.5.0" | k create --dry-run=server -f - >/dev/null 2>&1 || break
    sleep 5
  done
  echo "| case | image | expected | got | detail |" > "$OUT/cases.md"
  echo "|---|---|---|---|---|" >> "$OUT/cases.md"
  local deny="no SLSA provenance signed by the operator's release workflow"
  case_ p1-release-tag "$IMG:$rel" admitted
  case_ p2-release-digest "$IMG@$d_rel" admitted
  case_ p3-chart-image "$chart_img" admitted
  case_ n1-no-attestation "$IMG:0.5.0" denied "" "$deny"
  case_ n2-main-branch-build "$IMG:main" denied "" "$deny"
  case_ n3-tag-lies-about-digest "$IMG:$rel@$d_main" denied "" "$deny"
  case_ n4-init-container "$IMG:0.5.0" denied init "$deny"
  case_ c1-out-of-scope "registry.k8s.io/pause:3.10.1" admitted
  # 8b model: the weights verifier, as the operator runs it (init container,
  # tag and digest), and by tag only (pinned on admission). A digest the
  # repository does not hold cannot be verified and is refused. The identity
  # rule works as in the operator policy, whose n2 refuses another workflow
  # ref; this repository publishes release builds only.
  local d_v
  d_v=$(digest "$VTAG" "$VREPO")
  echo "verifier $VTAG = $d_v" | tee -a "$OUT/digests.txt"
  [ -n "$d_v" ] || { echo "verifier digest lookup failed"; exit 1; }
  case_ v1-verifier-as-init "$VIMG:$VTAG@$d_v" admitted init
  case_ v2-verifier-tag "$VIMG:$VTAG" admitted
  case_ v3-verifier-unknown-digest "$VIMG:$VTAG@$d_rel" denied init
  # P1 must come back pinned to the digest that was verified.
  if grep -q "^| p1-release-tag .*admitted as \`$IMG:$rel@$d_rel\`" "$OUT/cases.md"; then
    echo "p1 pinned to $d_rel"
  else
    echo "FAIL p1: not rewritten to $IMG:$rel@$d_rel"; fail=1
  fi
  if grep -q "^| v2-verifier-tag .*admitted as \`$VIMG:$VTAG@$d_v\`" "$OUT/cases.md"; then
    echo "v2 pinned to $d_v"
  else
    echo "FAIL v2: not rewritten to $VIMG:$VTAG@$d_v"; fail=1
  fi
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] && cat "$OUT/cases.md" >> "$GITHUB_STEP_SUMMARY"
  [ $fail = 0 ] && echo "all cases as expected" || { echo "FAIL: a case differs"; k -n kyverno logs deploy/kyverno-admission-controller --tail=80 || true; }
  return $fail
}

ready() {
  local i bad
  for i in $(seq 1 36); do
    k apply -f gitops/policies/ >/dev/null && break
    sleep 5
  done
  k get crd vllmservices.inference.michelecampi.dev >/dev/null 2>&1 && { echo "FAIL ready: the operator CRD exists, not a fresh bootstrap"; return 1; }
  for i in $(seq 1 36); do
    bad=$(k get validatingpolicies,imagevalidatingpolicies -o json | jq -r '.items[] | select(.status.conditionStatus.ready != true) | "\(.kind)/\(.metadata.name) \([.status.conditionStatus.conditions[]? | select(.status != "True") | "\(.type): \(.message)"] | join("; "))"')
    [ -z "$bad" ] && break
    sleep 5
  done
  k get validatingpolicies,imagevalidatingpolicies -o json | jq -r '.items[] | "\(.kind)/\(.metadata.name) ready=\(.status.conditionStatus.ready)"' | tee "$OUT/ready.txt"
  [ -z "$bad" ] || { echo "FAIL ready: $bad"; return 1; }
  echo "all policies ready without the operator CRDs"
}

"$@"
