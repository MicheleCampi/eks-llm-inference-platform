# Sourced, after versions.env, by run.sh, eks/run.sh and the experiments that
# reuse this set-up. Without an upstream idle timeout on the clusters that
# send to the model servers, Envoy keeps idle pooled connections for its
# default of 1 h and vLLM (keep-alive 5 s) always closes them first; a request
# written in the last milliseconds before that close fails with a 503
# "connection termination" (flag UC). Evidence:
# docs/evidence/keepalive-race-2026-11-26.md.
# Release chart (ROUTER_VERSION, v1.1.0 and later): the chart value
# router.proxy.upstreamIdleTimeout (llm-d-router #4813) sets it: pass
# "${ENVOY_IDLE_SET[@]}" to helm, then envoy_upstream_idle_check.
# Chart at ROUTER_MAIN_COMMIT (older than the value): envoy_upstream_idle
# patches the rendered Envoy ConfigMap with the code the evidence tested
# (../keepalive-race/envoy_patch.py, arm idle).
# ENVOY_UPSTREAM_IDLE_S (versions.env, default 4) = off keeps Envoy's default,
# as every run before 2026-11-26 had it.
# Needs python3 with PyYAML: PY, else the venv of ci/install-tools.sh when
# present (CI), else python3.
ENVOY_IDLE_SET=()
if [ "${ENVOY_UPSTREAM_IDLE_S:-4}" != off ]; then
  ENVOY_IDLE_SET=(--set "router.proxy.upstreamIdleTimeout=${ENVOY_UPSTREAM_IDLE_S:-4}s")
fi
ENVOY_IDLE_PATCH="$(cd "$(dirname "${BASH_SOURCE[0]}")/../keepalive-race" && pwd)/envoy_patch.py"
ENVOY_IDLE_VENV="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/.ci-bin/venv/bin/python"
if [ -z "${PY:-}" ] && [ -x "$ENVOY_IDLE_VENV" ]; then PY=$ENVOY_IDLE_VENV; fi

# envoy_upstream_idle NAMESPACE [restart]: patch the router's Envoy ConfigMap;
# with "restart", roll the router so Envoy loads it (not needed when a
# template change rolls it anyway).
envoy_upstream_idle() {
  local ns=$1 restart=${2:-} s=${ENVOY_UPSTREAM_IDLE_S:-4} cm
  if [ "$s" = off ]; then echo "envoy upstream idle timeout: off (chart default, 1 h)"; return 0; fi
  cm=$(kubectl -n "$ns" get configmap -o json | "${PY:-python3}" -c 'import json,sys; print(next(c["metadata"]["name"] for c in json.load(sys.stdin)["items"] if any(x.endswith("envoy.yaml") for x in c.get("data", {}))))')
  kubectl -n "$ns" get configmap "$cm" -o json | IDLE_S=$s "${PY:-python3}" "$ENVOY_IDLE_PATCH" idle | kubectl -n "$ns" replace -f - >/dev/null
  if [ "$restart" = restart ]; then kubectl -n "$ns" rollout restart deploy/router-epp >/dev/null; fi
  echo "envoy upstream idle timeout: ${s}s on configmap $cm"
}

# envoy_upstream_idle_check NAMESPACE: the release chart rendered the idle
# timeout of ENVOY_UPSTREAM_IDLE_S on every upstream cluster (or none, when
# off); fails otherwise, so a run never measures without the value it records.
envoy_upstream_idle_check() {
  local ns=$1 s=${ENVOY_UPSTREAM_IDLE_S:-4} n
  n=$(kubectl -n "$ns" get configmap -o json | IDLE_S=$s "${PY:-python3}" -c '
import json, os, sys, yaml
cm = next(c for c in json.load(sys.stdin)["items"] if any(x.endswith("envoy.yaml") for x in c.get("data", {})))
conf = yaml.safe_load(next(v for k, v in cm["data"].items() if k.endswith("envoy.yaml")))
want = None if os.environ["IDLE_S"] == "off" else os.environ["IDLE_S"] + "s"
got = [((c.get("typed_extension_protocol_options") or {}).get("envoy.extensions.upstreams.http.v3.HttpProtocolOptions") or {}).get("common_http_protocol_options", {}).get("idle_timeout")
       for c in conf["static_resources"]["clusters"] if c["name"] in ("original_destination_cluster", "inference_pool_fallback")]
print(len(got) if got and all(g == want for g in got) else 0)')
  if [ "$n" = 0 ]; then echo "envoy upstream idle timeout: rendered clusters do not match ENVOY_UPSTREAM_IDLE_S=$s"; return 1; fi
  if [ "$s" = off ]; then echo "envoy upstream idle timeout: off (Envoy default, 1 h) on $n cluster(s)"
  else echo "envoy upstream idle timeout: ${s}s on $n cluster(s), from the chart value"; fi
}
