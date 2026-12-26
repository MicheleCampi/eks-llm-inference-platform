# Rollout memory on kind: results (2026-12-26)

Protocol, hypotheses and amendment 1: [experiments/rollout-memory/README.md](../../experiments/rollout-memory/README.md),
written before the measured runs. Measured run: workflow `rollout-memory`,
run 51996876059 (label `measure`), 12 jobs, one fresh `ubuntu-24.04` runner
and cluster each, commit `d2d3dbc`. Smoke runs 51992359103 and 51994409383
count for nothing; what they found is amendment 1. Cost: zero.

**In one paragraph.** A rollout of the soak's two-replica model, rendered by
operator v0.24.0, runs **four copies at once for 45-55 s** in every run,
although the Deployment says `maxSurge: 1`: the old copy keeps its memory for
its 120 s grace and the Deployment controller no longer counts it. On a VM
that holds three and a half copies, all three runs as the soak (A) ran out of
memory, killed CoreDNS, the operator, the client and node processes, and
failed 33 to 3,104 requests. Memory limits on the kind nodes (P, the
postmortems' first action item) changed nothing that matters: 11-16 kills,
163-707 errors, two of three clusters lost. A ResourceQuota of 3.5 copies on
the model's namespace (Q) kept every rollout at three copies, with no kill
and no error, but in **all three runs** both replicas ended on one node. The
quota plus `matchLabelKeys: [pod-template-hash]` on the zone spread (R) held
everything: three copies, 0 kills, 0 errors, two Ready replicas throughout,
one replica per zone, `VllmService` Ready, 470 s per rollout. H1-H5 hold.

## Runs

The VM's limit by the protocol's rule: S2 + 1.5 C, with the copy C = 2.03-2.05
GiB and the limit 8.6-8.7 GiB in every run.

| Run | Copies running at once (max) | s with 4 running | Ready replicas (min) | OOM kills | Errors | Rollout s | Nodes at end |
|---|---|---|---|---|---|---|---|
| A-1 | 4 | 55.2 | 0 | 11 | 33 (32 timeouts, 1 DNS) | 384 | 2 |
| A-2 | 4 | 46.0 | 0 | 14 | 749 (DNS) | 751 | 2 |
| A-3 | 4 | 45.0 | 0 | 16 | 3,104 (DNS) | not finished in 900 s; API server gone | – |
| P-1 | 4 | 47.1 | 0 | 11 | 453 (DNS) | 415 | 2 |
| P-2 | 4 | 45.0 | 0 | 16 | 707 (DNS) | not finished; API server gone | – |
| P-3 | 4 | 45.0 | 0 | 16 | 163 (DNS) | not finished; API server gone | – |
| Q-1 | 3 | 0 | 2 | 0 | 0 | 471 | **1** |
| Q-2 | 3 | 0 | 2 | 0 | 0 | 469 | **1** |
| Q-3 | 3 | 0 | 2 | 0 | 0 | 470 | **1** |
| R-1 | 3 | 0 | 2 | 0 | 0 | 471 | 2 |
| R-2 | 3 | 0 | 2 | 0 | 0 | 470 | 2 |
| R-3 | 3 | 0 | 2 | 0 | 0 | 470 | 2 |

Victims, in kernel order, the same set in every A and P run: the
local-path provisioner, the operator, the client (`python3`), CoreDNS (both
replicas), and the `systemd` of kind node containers. Killing a node's
`systemd` takes that node down: in A-3, P-2 and P-3 the control plane went
with it, which is why the rollout never finished there. No model process
(`vllm`) was among the first victims; one model container restarted in A-1.

## Hypotheses

| | As written (amendment 1) | Result |
|---|---|---|
| H1 | Four running copies at once for at least 30 s in every A run | **Holds**: 45-55 s |
| H2 | Every A run: at least one OOM kill, one client error, first victim not a model copy | **Holds**: 11-16 kills, 33-3,104 errors, first victim the local-path provisioner |
| H3 | Every P run four running copies, and in at least 2 of 3 an OOM kill or an error | **Holds**: 3 of 3 |
| H4 | Every Q and R run: at most 3 running copies, 0 OOM kills, 0 errors, never fewer than 2 Ready replicas | **Holds**: 6 of 6 |
| H5 | Every R run: rollout within 600 s, replicas on two nodes, `VllmService` Ready | **Holds**: 470-471 s, 3 of 3 |
| Q on one node (reported, no rule) | "about half" expected | **3 of 3**, not half: the tie is not a coin toss on this set-up. The cause was not measured; R removes the question |

## What it means for the platform

- **The postmortems' first action item is not the fix.** `maxSurge: 1,
  maxUnavailable: 0` is what ran in the soak; node memory limits move the
  kills, they do not stop the fourth copy (H3).
- **The fix has two parts, both standard Kubernetes:** a ResourceQuota that
  counts a pod until it is gone, and a spread that counts per revision.
  Each alone is not enough: the quota alone stops the memory fault and
  breaks the zone spread in 3 of 3 runs.
- **What it costs:** the second step of a rollout waits for the old copy's
  grace. 470 s per rollout here; without the quota and without a fault the
  same rollout took about 306 s (first smoke run, where the limit missed the
  VM: indicative, not measured under the protocol). Every rollout leaves
  `FailedCreate ... exceeded quota` events: expected, not an incident.
- **Not standard, said here:** in R the `matchLabelKeys` field is applied
  to the operator's Deployment under a field manager of its own and survives
  the operator's forced apply (checked at the end of every R run). The
  standard way is the operator setting it; that is a change to
  vllm-coldstart-operator.

## Limits

As the protocol states: kind on a 4-core runner, a twin instead of vLLM,
the VM sized by rule (three copies fit, four do not), a memory-cgroup kill
instead of a global one, fewer small processes than the soak (so the kernel
reached node `systemd` here, which it did not on the soak host), three runs
per arm. **Whether three real copies fit in the CX53's 31 GB with the soak's
other components is not shown here.**

## Decision for 13 January (rule of the protocol)

H2, H4 and H5 hold, so the kind part says **yes**. The last condition is
not met yet: one promotion on the second soak's host in phase 0, with the
quota and the spread, keeping the host's `MemAvailable` above 2 GB at its
lowest. That is a change to the second soak's protocol and is proposed to
Michele, not applied.
