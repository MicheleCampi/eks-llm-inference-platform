#!/usr/bin/env bash
# Finding F2 of live A-028 (docs/evidence/live-a028-2026-12-04.md): the cold
# start hung on the weight download from the Hugging Face Hub. Proposed
# remedy (ROADMAP 9 brought forward): weights staged once, at a pinned
# revision, in an S3 bucket of the account, and vLLM reading them with the
# Run:ai Model Streamer. This proves the serving half on a GitHub-hosted
# runner (cost 0): an S3-compatible server (moto) holds the staged files, the
# vLLM CPU image the platform runs serves s3:// with the Hub switched off
# (HF_HUB_OFFLINE=1), and one completion answers.
#   stage   download the pinned revision once, upload it to the local S3
#   serve   vLLM from s3:// (no Hub), wait for /health, one completion
# Needs docker, python3 (venv with huggingface_hub, boto3, moto[server]).
set -euo pipefail
cd "$(dirname "$0")/../.."
MODEL=${MODEL:-Qwen/Qwen2.5-0.5B-Instruct}
REVISION=${REVISION:-main}
IMAGE=$(sed -n 's/^  image: //p' tests/gameday/model.yaml)
BUCKET=models
OUT=${OUT:-experiments/weights-s3/results}
S3=http://127.0.0.1:5000
mkdir -p "$OUT"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-west-1 AWS_REGION=eu-west-1
PY=${PY:-python3}

stage() {
  nohup "$PY" -m moto.server -H 127.0.0.1 -p 5000 > "$OUT/moto.log" 2>&1 &
  for i in $(seq 1 30); do curl -fs "$S3" >/dev/null 2>&1 && break; sleep 1; done
  "$PY" -I - "$MODEL" "$REVISION" "$BUCKET" "$S3" "$OUT" <<'PY'
import sys, os, json, boto3
from huggingface_hub import snapshot_download, HfApi
model, rev, bucket, endpoint, out = sys.argv[1:]
sha = HfApi().model_info(model, revision=rev).sha
d = snapshot_download(model, revision=sha, allow_patterns=["*.json", "*.safetensors", "*.txt", "*.model"])
s3 = boto3.client("s3", endpoint_url=endpoint)
s3.create_bucket(Bucket=bucket, CreateBucketConfiguration={"LocationConstraint": "eu-west-1"})
prefix = f"{model.lower().replace('/', '--')}/{sha}"
files = []
for f in sorted(os.listdir(d)):
    p = os.path.join(d, f)
    s3.upload_file(p, bucket, f"{prefix}/{f}"); files.append((f, os.path.getsize(p)))
json.dump({"model": model, "revision": sha, "uri": f"s3://{bucket}/{prefix}", "files": files}, open(f"{out}/staged.json", "w"), indent=1)
print(f"staged {model}@{sha} to s3://{bucket}/{prefix}: {len(files)} files, {sum(s for _, s in files)/1e9:.2f} GB")
PY
}

# On failure the traceback hides the cause: show the streamer's own lines and
# every S3 request that did not answer 2xx (CI run 47408302727: libstreamer
# 'File access error' with nothing else in the last 60 lines).
fail_report() {
  docker logs vllm > "$OUT/vllm.log" 2>&1 || true
  echo "--- streamer / S3 lines from vLLM"; grep -iE "runai|streamer|s3|aws|access" "$OUT/vllm.log" | grep -v site-packages | head -60 || true
  echo "--- S3 requests (moto), non-2xx"; grep -E '"(GET|HEAD|PUT|POST) ' "$OUT/moto.log" | grep -vE '" 20[0-9] ' | tail -30 || true
  echo "--- S3 requests (moto), last 15"; grep -E '"(GET|HEAD) ' "$OUT/moto.log" | tail -15 || true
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
    echo "| image | \`$IMAGE\` |"
    echo "| source | \`$uri\` (HF_HUB_OFFLINE=1) |"
    echo "| start to /health | $((t1 - t0)) s |"
    echo "| completion | HTTP $code |"; } | tee "$OUT/result.md"
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] && cat "$OUT/result.md" >> "$GITHUB_STEP_SUMMARY"
  [ "$code" = 200 ] && echo "PASS: served from S3 with the Hub off" || { echo "FAIL: completion HTTP $code"; return 1; }
}

"$1"
