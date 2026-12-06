#!/usr/bin/env bash
# The operator chart Argo CD deploys (gitops/apps/vllm-coldstart-operator.yaml,
# pinned in ci/versions.env) is the one the operator's release workflow
# published: the tag resolves to the pinned manifest digest, cosign verifies
# the keyless signature of exactly release-image.yml at tag v<version>, the
# SLSA provenance attestation verifies, and a check with another signer fails.
# Needs cosign, gh (GH_TOKEN), curl, python3. Exit 1 on the first failure.
set -euo pipefail
cd "$(dirname "$0")/../.."
. ci/versions.env
REPO=michelecampi/charts/vllm-coldstart-operator
REF=ghcr.io/$REPO
SRC=MicheleCampi/vllm-coldstart-operator
ISSUER=https://token.actions.githubusercontent.com
ID="^https://github\.com/${SRC}/\.github/workflows/release-image\.yml@refs/tags/v${VCSO_CHART_VERSION//./\\.}\$"
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; exit 1; }

t=$(curl -fsS "https://ghcr.io/token?scope=repository:$REPO:pull" | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')
got=$(curl -fsSI -H "Authorization: Bearer $t" -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
  "https://ghcr.io/v2/$REPO/manifests/$VCSO_CHART_VERSION" | tr -d '\r' | sed -n 's/^docker-content-digest: //Ip')
[ "$got" = "$VCSO_CHART_DIGEST" ] || fail "tag $VCSO_CHART_VERSION resolves to '$got', pinned $VCSO_CHART_DIGEST"
pass "tag $VCSO_CHART_VERSION -> $got (pinned)"

cosign verify --certificate-identity-regexp "$ID" --certificate-oidc-issuer "$ISSUER" \
  "$REF@$VCSO_CHART_DIGEST" > /dev/null || fail "cosign signature of $REF@$VCSO_CHART_DIGEST by $ID"
pass "cosign: $REF@$VCSO_CHART_DIGEST signed by $ID"

gh attestation verify "oci://$REF@$VCSO_CHART_DIGEST" --repo "$SRC" \
  --signer-workflow "$SRC/.github/workflows/release-image.yml" > /dev/null || fail "SLSA attestation of $REF@$VCSO_CHART_DIGEST"
pass "attestation: SLSA provenance from $SRC release-image.yml"

# Negative controls: the same checks must be able to fail.
! cosign verify --certificate-identity-regexp '^https://github\.com/someone-else/' --certificate-oidc-issuer "$ISSUER" \
  "$REF@$VCSO_CHART_DIGEST" > /dev/null 2>&1 || fail "cosign accepts another signer"
pass "negative: another signer is refused"
ID_MAIN="^https://github\.com/${SRC}/\.github/workflows/release-image\.yml@refs/heads/main\$"
! cosign verify --certificate-identity-regexp "$ID_MAIN" --certificate-oidc-issuer "$ISSUER" \
  "$REF@$VCSO_CHART_DIGEST" > /dev/null 2>&1 || fail "cosign accepts a main-branch identity for a release chart"
pass "negative: a main-branch identity is refused"
