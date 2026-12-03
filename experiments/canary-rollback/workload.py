#!/usr/bin/env python3
"""Render the model workload of README.md as JSON for kubectl apply.

  workload.py KIND VERSION BACKEND
    KIND     rollout | deployment | operator (amendment 6: a VllmService for
             vllm-coldstart-operator, which writes the Deployment itself)
    VERSION  v1 | v2-good | v2-bad
    BACKEND  vllm | stub

Every pod: Guaranteed QoS with 1 exclusive core (static CPU manager), label
`version`, readiness on /health, preStop sleep 10 s, grace 60 s, vLLM
--shutdown-timeout 45 (amendment 4: drain in-flight requests on SIGTERM),
--max-num-queued-reqs 8 (amendment 5: HTTP 503 above 8 in-flight requests,
before the response starts) and REPLICAS stable pods (amendment 5: 1, at
6Gi each, so that the stable pod and the surge pod fit the runner). The vLLM
pins come from the environment (../prefix-routing/versions.env). The only
differences between versions are the ones README.md "Versions under test"
names: v2-good changes one environment variable, v2-bad adds
--max-num-seqs 1 (MAX_NUM_SEQS=1 on the stub)."""
import json
import os
import sys

kind, version, backend = sys.argv[1:4]
assert kind in ("rollout", "deployment", "operator") and version in ("v1", "v2-good", "v2-bad") and backend in ("vllm", "stub")
label = "v1" if version == "v1" else "v2"
REPLICAS = int(os.environ.get("REPLICAS", "1"))  # amendment 5 (before: 2)
QUEUED = os.environ.get("MAX_NUM_QUEUED_REQS", "8")  # amendment 5
extra = "--max-num-seqs 1" if version == "v2-bad" else ""

if backend == "vllm":
    # Amendment 5: one stable pod and the surge pod fit Guaranteed on a
    # 15.6 GiB runner node at 6Gi each, above the peak measured under load in
    # amendment 4 (about 4.8 GB with a 4750Mi limit: cgroup OOM). Eager mode
    # as since amendment 1.
    memory = os.environ.get("VLLM_MEMORY", "6Gi")
    container = {
        "name": "vllm",
        "image": "vllm-cpu-ci:pinned",
        "imagePullPolicy": "Never",
        "securityContext": {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True},
        "command": ["bash", "-c"],
        # The static CPU manager gives the container one exclusive core; vLLM
        # binds its OpenMP thread to the cores the process may run on (its
        # affinity: the cgroup's cpuset file is not always visible in kind).
        "args": ["cores=$(python3 -c 'import os; c=sorted(os.sched_getaffinity(0)); "
                 "print(c[0] if len(c) == 1 else f\"{c[0]}-{c[-1]}\")'); "
                 "export VLLM_CPU_OMP_THREADS_BIND=$cores; "
                 "echo \"version $MODEL_REVISION_LABEL bound to cores $cores, extra args: '$EXTRA_ARGS'\"; "
                 "exec vllm serve \"$MODEL\" --revision \"$MODEL_REVISION\" --tokenizer-revision \"$MODEL_REVISION\" "
                 "--port 8000 --dtype bfloat16 --max-model-len 2048 --enforce-eager --kv-cache-memory-bytes 536870912 "
                 # Amendment 4: vLLM aborts in-flight requests on SIGTERM unless
                 # --shutdown-timeout > 0 (default 0 in v0.34.0). preStop 10 s +
                 # 45 s drain stays under the 60 s grace period.
                 "--shutdown-timeout 45 "
                 # Amendment 5: bounded admission, HTTP 503 before the
                 # response starts above this many in-flight requests.
                 "--max-num-queued-reqs $MAX_NUM_QUEUED_REQS $EXTRA_ARGS"],
        "env": [
            {"name": "MODEL", "value": os.environ["MODEL"]},
            {"name": "MODEL_REVISION", "value": os.environ["MODEL_REVISION"]},
            {"name": "MODEL_REVISION_LABEL", "value": label},
            {"name": "EXTRA_ARGS", "value": extra},
            {"name": "MAX_NUM_QUEUED_REQS", "value": QUEUED},
            {"name": "HF_HUB_OFFLINE", "value": "1"},
            {"name": "VLLM_CPU_NUM_OF_RESERVED_CPU", "value": "0"},
            {"name": "VLLM_SERVER_DEV_MODE", "value": "1"},
            {"name": "VLLM_CACHE_ROOT", "value": "/tmp/vllm"},
            {"name": "TRITON_CACHE_DIR", "value": "/tmp/triton"},
            {"name": "XDG_CONFIG_HOME", "value": "/tmp/config"},
        ],
        "volumeMounts": [
            {"name": "hf", "mountPath": "/root/.cache/huggingface"},
            {"name": "shm", "mountPath": "/dev/shm"},
            {"name": "tmp", "mountPath": "/tmp"},
        ],
    }
    volumes = [
        {"name": "hf", "hostPath": {"path": "/hf-cache", "type": "Directory"}},
        {"name": "shm", "emptyDir": {"medium": "Memory", "sizeLimit": "1Gi"}},
        {"name": "tmp", "emptyDir": {}},
    ]
    startup_failures = 120
    # Ready means warm (as vllm-coldstart-operator v0.17.0 does): the startup
    # probe is one real 16-token completion, so a pod joins the Service only
    # after its first request has been served (eager mode pays it there).
    startup = {"exec": {"command": ["python3", "-c",
        "import json, urllib.request as u, os; u.urlopen(u.Request('http://127.0.0.1:8000/v1/completions', "
        "data=json.dumps({'model': os.environ['MODEL'], 'prompt': 'warm up', 'max_tokens': 16, 'min_tokens': 16, "
        "'ignore_eos': True}).encode(), headers={'Content-Type': 'application/json'}), timeout=50).read()"]},
        "timeoutSeconds": 60}
else:
    memory = "128Mi"
    container = {
        "name": "vllm",
        "image": os.environ["LOADGEN_IMAGE"],
        "command": ["python3", "/stub/stub_vllm.py"],
        "env": [{"name": "MODEL_REVISION_LABEL", "value": label},
                {"name": "MAX_NUM_SEQS", "value": "1" if version == "v2-bad" else "256"},
                {"name": "MAX_NUM_QUEUED_REQS", "value": QUEUED}],
        "volumeMounts": [{"name": "stub", "mountPath": "/stub"}],
    }
    volumes = [{"name": "stub", "configMap": {"name": "stub-vllm"}}]
    startup_failures = 24
    startup = {"httpGet": {"path": "/health", "port": 8000}}

container.update({
    "ports": [{"name": "http", "containerPort": 8000}],
    "startupProbe": dict(startup, periodSeconds=5, failureThreshold=startup_failures),
    "readinessProbe": {"httpGet": {"path": "/health", "port": 8000}, "periodSeconds": 5},
    # The pod leaves the Service endpoints before the server stops.
    "lifecycle": {"preStop": {"sleep": {"seconds": 10}}},
    "resources": {"requests": {"cpu": "1", "memory": memory}, "limits": {"cpu": "1", "memory": memory}},
})

template = {
    "metadata": {"labels": {"app": "model", "version": label},
                 "annotations": {"prometheus.io/scrape": "true", "prometheus.io/port": "8000"}},
    "spec": {
        "terminationGracePeriodSeconds": 60,
        "securityContext": {"seccompProfile": {"type": "RuntimeDefault"}},
        "containers": [container],
        "volumes": volumes,
    },
}
surge = {"maxSurge": 1, "maxUnavailable": 0}  # the operator's (vllm-coldstart-operator v0.18.0)

if kind == "operator":
    # Amendment 6: what a team writes. The operator v0.18.0 adds --enforce-eager
    # (Eager), the startup and readiness probes, preStop 110 s, grace 120 s,
    # CPU as a request only, memory request = limit, /dev/shm, its Service
    # and NetworkPolicy. extraArgs only pin the model and match the bench;
    # no --shutdown-timeout and no --max-num-queued-reqs (measured as shipped).
    assert backend == "vllm", "the operator runs `vllm serve`: no stub"
    args = ["--revision", os.environ["MODEL_REVISION"], "--tokenizer-revision", os.environ["MODEL_REVISION"],
            "--dtype", "bfloat16", "--max-model-len", "2048", "--kv-cache-memory-bytes", "536870912"]
    if version == "v2-bad":
        args += ["--max-num-seqs", "1"]
    obj = {
        "apiVersion": "inference.michelecampi.dev/v1alpha1", "kind": "VllmService", "metadata": {"name": "model"},
        "spec": {
            "model": os.environ["MODEL"], "replicas": REPLICAS, "warmupStrategy": "Eager",
            "image": "vllm-cpu-ci:pinned", "gpu": 0, "cpu": "1", "memory": memory, "healthPath": "/health",
            # Amendment 7: operator v0.19.0, ADR-0029. Exclusive = CPU limit =
            # request, a Guaranteed pod on one core of its own (static CPU
            # manager), the one change from amendment 6.
            "cpuPolicy": os.environ.get("OPERATOR_CPU_POLICY", "Exclusive"),
            "modelCacheHostPath": "/hf-cache", "extraArgs": args,
            "env": [{"name": "MODEL_REVISION_LABEL", "value": label},
                    {"name": "HF_HUB_OFFLINE", "value": "1"},
                    {"name": "VLLM_SERVER_DEV_MODE", "value": "1"}],
        },
    }
elif kind == "deployment":
    obj = {
        "apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "model"},
        "spec": {"replicas": REPLICAS, "selector": {"matchLabels": {"app": "model"}},
                 "strategy": {"type": "RollingUpdate", "rollingUpdate": surge}, "template": template},
    }
else:
    obj = {
        "apiVersion": "argoproj.io/v1alpha1", "kind": "Rollout", "metadata": {"name": "model"},
        "spec": {
            "replicas": REPLICAS, "selector": {"matchLabels": {"app": "model"}}, "template": template,
            "strategy": {"canary": dict(surge, steps=[
                {"setWeight": 50},
                {"analysis": {"templates": [{"templateName": "slo-ttft"}],
                              "args": [{"name": "canary-hash", "valueFrom": {"podTemplateHashValue": "Latest"}},
                                       {"name": "le", "value": os.environ.get("TB_LE", "1.0")}]}},
                {"setWeight": 100},
            ])},
        },
    }
print(json.dumps(obj))
