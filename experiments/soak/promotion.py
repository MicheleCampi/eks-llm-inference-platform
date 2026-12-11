#!/usr/bin/env python3
"""The ModelPromotion of the soak (README "Set-up"): the bridge resolves the
MLflow alias `production` and writes the VllmService below with the version's
location. Usage: promotion.py VLLM_IMAGE MODEL SIGNER S3_IP > promotion.json

Same target as the bridge e2e (hack/e2e/run.sh) and the EKS service
(tests/gameday/model.yaml), with the soak's topology: 2 replicas, one per
model worker (zoneSpread Required over the kind workers' zone labels; the
system worker has none, so no replica lands there), 2 exclusive cores each
(cpuPolicy Exclusive, Guaranteed QoS on the static CPU manager), 8 GiB each (float32 weights 3.2 GiB + 1 GiB KV cache)
(about 4.8 GB peak under load, experiments/canary-rollback amendment 5)."""
import json
import sys

image, model, signer, s3_ip = sys.argv[1:5]
print(json.dumps({
    "apiVersion": "promotion.michelecampi.dev/v1alpha1",
    "kind": "ModelPromotion",
    "metadata": {"name": "qwen", "namespace": "soak"},
    "spec": {
        "registry": {"url": "http://mlflow.mlflow:5000"},
        "model": "qwen2.5-0.5b-instruct",
        "alias": "production",
        "interval": "15s",
        "target": {
            "kind": "VllmService",
            "name": "qwen",
            "spec": {
                "image": image,
                "gpu": 0,
                "cpu": "2",
                "cpuPolicy": "Exclusive",
                "memory": "8Gi",
                "replicas": 2,
                "zoneSpread": "Required",
                "healthPath": "/health",
                "warmupStrategy": "Eager",
                "extraArgs": ["--load-format", "runai_streamer", "--served-model-name", model,
                              # float32: the soak host's CPU (AMD EPYC Rome) has AVX2
                              # but no AVX-512/bf16, where bfloat16 is emulated and
                              # prefill ran at 15-28 tokens/s (phase 0, 11/12).
                              "--max-model-len", "2048", "--dtype", "float32"],
                "modelSignature": {"identity": signer, "sizeLimit": "3Gi"},
                "env": [
                    {"name": "VLLM_CPU_KVCACHE_SPACE", "value": "1"},
                    # One OpenMP thread per exclusive core: guard in case the
                    # pod sees more cores than its quota (phase 0, 10/12).
                    {"name": "OMP_NUM_THREADS", "value": "2"},
                    # Both exclusive cores for the OpenMP threads: vLLM's CPU
                    # backend keeps one for the frontend by default, half of a
                    # 2-core replica (vLLM #69464 notes, phase 0, 11/12).
                    {"name": "VLLM_CPU_NUM_OF_RESERVED_CPU", "value": "0"},
                    {"name": "HF_HUB_OFFLINE", "value": "1"},
                    {"name": "AWS_REGION", "value": "eu-west-1"},
                    {"name": "AWS_DEFAULT_REGION", "value": "eu-west-1"},
                    # The soak's S3 server and its local keys (on EKS: Pod Identity).
                    {"name": "AWS_ENDPOINT_URL", "value": f"http://{s3_ip}:8333"},
                    {"name": "AWS_ACCESS_KEY_ID", "value": "soak"},
                    {"name": "AWS_SECRET_ACCESS_KEY", "value": "soak"},
                    {"name": "RUNAI_STREAMER_S3_USE_VIRTUAL_ADDRESSING", "value": "0"},
                    {"name": "AWS_EC2_METADATA_DISABLED", "value": "true"},
                ],
            },
        },
    },
}))
