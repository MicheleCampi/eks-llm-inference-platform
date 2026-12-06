# Operator 0.22.0 from its signed OCI chart (2026-12-06)

Change: `gitops/apps/vllm-coldstart-operator.yaml` moves from the Git tag
v0.21.0 (`path: chart`) to the chart the operator's release workflow
publishes, `oci://ghcr.io/michelecampi/charts/vllm-coldstart-operator` 0.22.0
(operator ADR-0032). Pull request #129, runs on its first commit; all on
GitHub-hosted runners, cost 0.

## Pins (`ci/versions.env`)

| Pin | Value | Read from |
|---|---|---|
| chart version | 0.22.0 | Application `targetRevision` (validate: `pin-operator-chart`) |
| chart manifest digest | `sha256:6eeb27f48dac2f35528729813e9ba38c31ef8968905610f2d9eef7a9c95b1b50` | GHCR `Docker-Content-Digest` of tag 0.22.0 |
| chart .tgz SHA-256 | `a912a1d81636fb2d4415cf8759c24d3d6e67d1a5fdb2a1d67548fe8e3c41d6ea` | OCI layer digest of that manifest |
| image the chart runs | `ghcr.io/michelecampi/vllm-coldstart-operator:0.22.0@sha256:6dc1757bf048b9665868cbcdddb63dd0717594555f65a845baa4d05480713783` | rendered Deployment |

## Results

**Chart signature** (`provenance` / job `chart`, run 47658559415, job 146110575000):

    PASS tag 0.22.0 -> sha256:6eeb27f4...1b50 (pinned)
    PASS cosign: ...@sha256:6eeb27f4...1b50 signed by ^https://github\.com/MicheleCampi/vllm-coldstart-operator/\.github/workflows/release-image\.yml@refs/tags/v0\.22\.0$
    PASS attestation: SLSA provenance from MicheleCampi/vllm-coldstart-operator release-image.yml
    PASS negative: another signer is refused
    PASS negative: a main-branch identity is refused

**Admission** (`provenance` / job `admission`, job 146110574704, Kyverno on
kind): p1 release tag admitted and rewritten to `@sha256:6dc1757b...`; p2 by
digest admitted; **p3 the image the chart renders admitted**, and equal to the
digest of release tag 0.22.0; n1 unattested, n2 main-branch build, n3 tag with
another digest, n4 init container: denied. "all cases as expected".

**Static checks** (`ci` / validate, job 146110574723): `pin-operator-chart`,
`pin-operator-chart-repo`, `chart-operator` (SHA-256), `operator-image-by-digest`,
`operator-render` (for EKS 1.37, chart `kubeVersion >=1.34`), the platform
policies and the system pool on the deployed render: "gitops checks passed".

**Real Argo CD sync** (`dr-rebuild`, run 47658559469, 3 cold runners): Argo
CD v3.6.2 on kind pulls the OCI chart from GHCR with no repository Secret,
the operator Application reaches Synced/Healthy behind Kyverno and the
provenance policy, and a model serves its first HTTP 200.

| rep | platform (root to operator Healthy), s | model Ready, s | RTO kind, s |
|---|---|---|---|
| 1 | 103 | 253 | 423 |
| 2 | 92 | 91 | 254 |
| 3 | 102 | 91 | 263 |

ADR 0004 H2 (RTO <= 900 s) holds in all three. The spread comes from the
model image pull (91 s on two runners, 253 s on the third), not from the operator chart: the platform
step is 92-103 s.

## Not standard, said first

Argo CD does not verify Helm chart signatures at sync (Flux does, with
`verify`). The signature here is a CI gate on the pinned digest, re-run every
Monday; the operator image is verified again at admission by Kyverno. If tag
0.22.0 were moved on GHCR, Argo CD would sync it before the weekly check
fails; only the operator's release workflow pushes there.
`docs/compliance-map.md` records this as partial with the standard fix.
