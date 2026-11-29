# Operator SLSA provenance verified at admission, on kind (2026-11-29)

ROADMAP 8b. Policy `gitops/policies/verify-operator-provenance.yaml`
(Kyverno `ImageValidatingPolicy`, chart 3.10.0 = Kyverno v1.20.0, the pins Argo CD
deploys), cases in `tests/provenance/run.sh`, workflow `provenance.yml`.
Run [46305003086](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46305003086),
job 141478216975, commit fc925d0, GitHub-hosted runner: cost 0 EUR.

Every case is a server-side dry run of a Pod: it goes through Kyverno's mutating
and validating webhooks; nothing is pulled. Digests resolved from GHCR at run time:

- release 0.18.0 (the one Argo CD deploys): `sha256:9da292b0…c9c836ee`, attested by `release-image.yml` on `refs/tags/v0.18.0`
- main: `sha256:11f1eb3c…7bff97`, attested by the same workflow on `refs/heads/main`
- 0.5.0: `sha256:1eeb08a3…a585d2`, no attestation (released before the attest step)

| case | image | expected | got |
|---|---|---|---|
| p1 release tag | `…:0.18.0` | admitted, pinned | admitted as `…:0.18.0@sha256:9da292b0…` |
| p2 release digest | `…@sha256:9da292b0…` | admitted | admitted |
| n1 no attestation | `…:0.5.0` | denied | denied |
| n2 main-branch build | `…:main` | denied | denied |
| n3 tag lies about digest | `…:0.18.0@sha256:11f1eb3c…` (main) | denied | denied |
| n4 init container | `…:0.5.0` as initContainer | denied | denied |
| c1 out of scope | `registry.k8s.io/pause:3.10.1` | admitted, untouched | admitted, untouched |

7 of 7 as expected. Denials carry the policy message "no SLSA provenance signed by the
operator's release workflow on a v* tag" from webhook
`ivpol.validate.kyverno.svc-fail-finegrained-verify-operator-provenance`: a webhook per
policy, failurePolicy Fail.

## What it proves and what it does not

- Proves: only an operator image built by its release workflow on a v* tag, with
  Sigstore-signed SLSA v1 provenance logged in Rekor, is admitted; the Pod runs the
  verified digest (no tag-swap window between check and pull).
- Does not prove: the build itself is hermetic (SLSA Build L2, not L3); third-party
  images (vLLM, Argo CD, Karpenter) are not verified; not yet applied on EKS (needs
  Kyverno egress to ghcr.io, rekor.sigstore.dev, tuf-repo-cdn.sigstore.dev).
- n1 to n3 share one message: the policy does not tell "no bundle" from "wrong identity"
  in the message; the verification details in the denial do.
