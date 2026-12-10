# Runbook: the 14-day soak (experiments/soak)

For the person on call (08:00-23:00 CET). Every alert of
`observability/soak-rules.yaml` links to its section here. Commands run on the
soak host, from the checkout of this repository, one at a time:

```
cd ~/eks/experiments/soak
```

**First, for every page:** acknowledge it in the Grafana IRM app (that is
the acknowledgement time, MTTA), then copy `docs/soak/incidents/TEMPLATE.md`
to the next `INC-NNN.md`, fill the first table with the times from the IRM
alert group, and commit it. Then `bash run.sh status` for the one-line state.
Do not try to guess whether a page is a chaos injection: treat it as real.
A fix that stays after the incident is an emergency change: its
`docs/soak/changes/CHG-NNN.md` within 24 hours.

## SoakSLOBurn

`SoakSLOFastBurn`, `SoakSLOSlowBurn` (page) and `SoakSLOBudgetTicket`
(ticket): the share of failed (`slo=availability`) or not-good
(`slo=latency`) requests over both windows is above the threshold. The
`slo` label says which budget.

1. Which one: `bash run.sh status` (errors vs not good), then the pods:
   `kubectl -n soak get pods -o wide` and the promotion:
   `kubectl -n soak get mp qwen -o wide`.
2. **A change in the last 2 hours?** `kubectl -n soak get vllmservice qwen -o jsonpath='{.spec.extraArgs}'`
   and the alias: `kubectl -n mlflow exec -i deploy/mlflow -- python - show qwen2.5-0.5b-instruct production < registry.py`.
   - `--max-num-seqs` in the args (a slow version): roll it back with
     `bash run.sh slow off` and watch the rollout:
     `kubectl -n soak rollout status deploy/qwen --timeout=900s`.
   - The alias on a version that is not the last good one: move it back with
     `bash run.sh promote A` (or `B`, the one that served before).
3. **One replica down?** `kubectl -n soak get pods -l app=qwen -o wide`; a
   `Pending` pod: `kubectl -n soak describe pod <name> | tail -20`. A cordoned
   node: `kubectl get nodes`, then `kubectl uncordon <node>` if nothing is
   draining it on purpose.
4. **Errors without any of the above:** DNS (`kubectl -n kube-system get deploy coredns`),
   the router (`kubectl -n soak get pods -l app.kubernetes.io/name=router-epp`),
   the control plane (`kubectl get --raw /readyz`).
5. **Above capacity without a fault** (the trace's busiest hours): no action;
   the postmortem records it as load.

## SoakTelemetryAbsent

No sample of the driver's counter in Grafana Cloud for 10 minutes. Either
monitoring is dead or the cluster is.

1. `bash run.sh status`: if it prints requests, the service runs and the
   problem is telemetry.
2. Alloy: `kubectl -n monitoring get deploy alloy` (0 replicas: scale it back
   with `kubectl -n monitoring scale deploy/alloy --replicas=1`), then its log:
   `kubectl -n monitoring logs deploy/alloy --tail=30` (401 = token expired or
   revoked: new token of access policy `soak-metrics-write`, then
   `kubectl -n monitoring create secret generic grafana-cloud-credentials ... --dry-run=client -o yaml | kubectl apply -f -`
   and `kubectl -n monitoring rollout restart deploy/alloy`).
3. The driver: `kubectl -n soak get deploy soak-driver` and its log.
4. The host: `docker ps --format '{{.Names}} {{.Status}}'`, `free -g`, `df -h /srv/soak`.

## SoakNoAvailableReplica

No Ready vLLM pod in namespace soak for 2 minutes: every request fails.
`kubectl -n soak get pods -l app=qwen -o wide`, then for each pod
`kubectl -n soak describe pod <name> | tail -30`. Init container
`model-verify` failing = the promoted weights do not verify (a tampered or
unsigned revision): move the alias back (`bash run.sh promote A`). Pending =
see SoakSLOBurn step 3.

## SoakNodeNotReady

A kind node is not Ready for 5 minutes. `kubectl get nodes`; on the host
`docker ps -a --format '{{.Names}} {{.Status}}'`. A stopped node container:
`docker start <name>`, then re-pin its cores as `run.sh up` does
(`docker update --cpuset-cpus ...`, values in `versions.env`).

## SoakDriverLagging

More than 1 % of requests sent over 1 s late: the hours are measuring the
driver, not the service (README: invalid hours). `kubectl -n soak top pod`
(if metrics-server is missing, `docker stats --no-stream`) and the driver's
log. No mitigation that changes the protocol: record it in the weekly report.

## SoakPodRestarted

A container restarted. `kubectl get pods -A | awk '$5 > 0'`, then
`kubectl -n <ns> describe pod <name> | grep -A5 'Last State'`. OOMKilled on a
vLLM pod: note its working set in the postmortem (H4).

## SoakMemoryGrowth

A vLLM container's working set, extrapolated 24 h at the last 6 h's slope,
crosses its limit. A ticket, not a page: record the slope (dashboard) and
the pod's age; it is evidence for H4 (drift). No restart to "fix" it: the
soak measures it.

## SoakPromotionNotServing

The ModelPromotion reads Ready=False for 15 minutes (reason RollingOut or
RolloutStuck). `kubectl -n soak get mp qwen -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'`.
A pod of the new revision in `Init:Error`: the signature check refused it;
the previous revision keeps serving. Move the alias back to it
(`bash run.sh promote A` or `B`) and record the version that was refused.

## End of the soak

At start + 14 days: `bash run.sh snapshot`, then copy `/srv/soak/data`,
`/srv/soak/evidence` and `/srv/soak/state/chaos-log.jsonl` off the host,
reveal the calendar (`python3 chaos.py reveal /srv/soak/state/calendar.json`),
`bash run.sh down`, and delete the VM. The alert rules stop by themselves on
2026-12-26 18:30 UTC (`soak_window_open`); the PR that writes the evidence
also removes `observability/soak-rules.yaml`.
