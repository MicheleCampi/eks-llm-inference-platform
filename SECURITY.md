# Security policy

## Reporting a vulnerability

Please report security issues privately, through GitHub's
[private vulnerability reporting](https://github.com/MicheleCampi/eks-llm-inference-platform/security/advisories/new)
for this repository, not in a public issue or pull request.

Include what is affected (the Terraform, the GitOps manifests, the admission policies or the CI workflows), the version or commit, how to reproduce
it, and the impact you see. One maintainer reads these reports:

- acknowledgement within 3 working days (CET);
- a first assessment, with severity and next steps, within 10 working days;
- a fix or mitigation released as soon as it is ready, with a GitHub
  security advisory that credits the reporter unless they prefer otherwise.

Please allow up to 90 days before public disclosure, or less once a fix is
released.

## Supported versions

`main` and the latest release tag. This is a reference platform that its maintainer applies to their own AWS account; it is not a hosted service.

## How this repository is kept

- Every third-party action and image is pinned by commit SHA or digest;
  Renovate proposes updates, a maintainer reviews and merges them.
- The [OpenSSF Scorecard](https://scorecard.dev/viewer/?uri=github.com/MicheleCampi/eks-llm-inference-platform)
  of this repository is published on every push to `main` and weekly.

