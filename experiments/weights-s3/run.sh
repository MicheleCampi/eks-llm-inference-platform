#!/usr/bin/env bash
# Finding F2 of live A-028 (docs/evidence/live-a028-2026-12-04.md): the cold
# start hung on the weight download from the Hugging Face Hub. Proposed
# remedy (ROADMAP 9 brought forward): weights staged once, at a pinned
# revision, in an S3 bucket of the account, and vLLM reading them with the
# Run:ai Model Streamer. This proves the serving half on a GitHub-hosted
# runner (cost 0): an S3-compatible server (SeaweedFS) holds the staged files, the
# vLLM CPU image the platform runs serves s3:// with the Hub switched off
# (HF_HUB_OFFLINE=1), and one completion answers.
#   stage   download the pinned revision once, upload it to the local S3
#   serve   vLLM from s3:// (no Hub), wait for /health, one completion
# Needs docker, python3 (venv with huggingface_hub, boto3).
# Why SeaweedFS and not moto: moto answers a ranged GET by reading the whole
# object, so every 8 MiB part of a 1 GB file cost a full read and the
# streamer's 1 s request timeout gave 'File access error' (CI run
# 47409190108). The Run:ai streamer needs a store that serves ranges.
set -euo pipefail
cd "$(dirname "$0")/../.."
MODEL=${MODEL:-Qwen/Qwen2.5-0.5B-Instruct}
REVISION=${REVISION:-main}
IMAGE=$(sed -n 's/^  image: //p' tests/gameday/model.yaml)
BUCKET=models
OUT=${OUT:-experiments/weights-s3/results}
S3=http://127.0.0.1:8333
SEAWEEDFS_IMAGE=chrislusf/seaweedfs:4.56@sha256:01e431db4f26c46be5c9a038e52931e7a067066b4d1fa3cbf08f720481f8466d
mkdir -p "$OUT"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-west-1 AWS_REGION=eu-west-1
PY=${PY:-python3}

stage() {
  # One identity with the test keys: requests are signed as on AWS.
  printf '{"identities":[{"name":"ci","credentials":[{"accessKey":"%s","secretKey":"%s"}],"actions":["Admin","Read","Write","List","Tagging"]}]}' \
    "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" > "$OUT/s3.json"
  docker run -d --name s3 --network host -v "$PWD/$OUT/s3.json:/etc/s3.json:ro" "$SEAWEEDFS_IMAGE" \
    server -ip=127.0.0.1 -dir=/data -s3 -s3.port=8333 -s3.config=/etc/s3.json > /dev/null
  for i in $(seq 1 60); do [ "$(curl -s -o /dev/null -w '%{http_code}' "$S3" || true)" != 000 ] && break; sleep 2; done
  sleep 5
  "$PY" -I scripts/stage-model.py "$MODEL" "$REVISION" "$BUCKET" "$OUT" --endpoint "$S3" --create-bucket
}

# On failure the traceback hides the cause: show the streamer's own lines and
# the S3 server's log (CI run 47408302727: libstreamer 'File access error'
# with nothing else in the last 60 lines).
fail_report() {
  docker logs vllm > "$OUT/vllm.log" 2>&1 || true
  echo "--- streamer / S3 lines from vLLM"; grep -iE "runai|streamer|s3|aws|access" "$OUT/vllm.log" | grep -vE "site-packages|DEBUG" | tail -40 || true
  echo "--- S3 server (SeaweedFS), last 30 lines"; docker logs s3 2>&1 | tail -30 || true
  echo "FAIL: vLLM exited"
}

serve() {
  local uri t0 t1 code
  uri=$("$PY" -c "import json;print(json.load(open('$OUT/staged.json'))['uri'])")
  # The Hub is switched off: anything not in the bucket fails the run.
  docker run -d --name vllm --network host --shm-size 1g \
    -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_DEFAULT_REGION -e AWS_REGION \
    -e RUNAI_STREAMER_LOG_TO_STDERR=1 -e RUNAI_STREAMER_LOG_LEVEL=DEBUG \
    -e AWS_ENDPOINT_URL="$S3" -e RUNAI_STREAMER_S3_USE_VIRTUAL_ADDRESSING=0 -e AWS_EC2_METADATA_DISABLED=true \
    -e HF_HUB_OFFLINE=1 -e VLLM_CPU_KVCACHE_SPACE=1 \
    --entrypoint vllm "$IMAGE" serve "$uri" --load-format runai_streamer \
    --served-model-name "$MODEL" --max-model-len 2048 --dtype bfloat16 --enforce-eager > /dev/null
  t0=$(date +%s)
  for i in $(seq 1 120); do
    curl -fs http://127.0.0.1:8000/health >/dev/null 2>&1 && break
    docker inspect -f '{{.State.Running}}' vllm | grep -q true || { fail_report; return 1; }
    sleep 5
  done
  t1=$(date +%s)
  docker logs vllm > "$OUT/vllm.log" 2>&1
  grep -iE "runai|stream|Loading weights took|Model loading took" "$OUT/vllm.log" | tail -8 || true
  code=$(curl -s -o "$OUT/completion.json" -w '%{http_code}' http://127.0.0.1:8000/v1/completions -H 'Content-Type: application/json' \
    -d "{\"model\":\"$MODEL\",\"prompt\":\"Kubernetes is\",\"max_tokens\":16}")
  { echo "| item | value |"; echo "|---|---|"
    echo "| runner CPU | $(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo | head -1), $(nproc) vCPU, $(free -g | awk '/^Mem:/{print $2}') GiB |"
    echo "| image | \`$IMAGE\` |"
    echo "| source | \`$uri\` (HF_HUB_OFFLINE=1) |"
    echo "| start to /health | $((t1 - t0)) s |"
    echo "| completion | HTTP $code |"; } | tee "$OUT/result.md"
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] && cat "$OUT/result.md" >> "$GITHUB_STEP_SUMMARY"
  [ "$code" = 200 ] && echo "PASS: served from S3 with the Hub off" || {
    # CI run 47413081808: weights loaded and /health up, then the worker died
    # on the first request (exit code None). Record what can tell why.
    echo "--- container state: $(docker inspect -f 'OOMKilled={{.State.OOMKilled}} running={{.State.Running}} exit={{.State.ExitCode}}' vllm)"
    echo "--- memory"; free -m
    echo "--- CPU flags (avx512*, amx*)"; grep -m1 -oE 'avx512[a-z_0-9]*|amx[a-z_0-9]*' /proc/cpuinfo | sort -u | paste -sd' ' || true
    docker logs vllm 2>&1 | grep -iE "warn|error|signal|killed|isa|cpu" | grep -v DEBUG | head -40
    echo "FAIL: completion HTTP $code"; return 1; }
}

"$1"
