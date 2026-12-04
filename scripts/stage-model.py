"""Stage a Hugging Face model revision into S3, for vLLM's Run:ai Model
Streamer (--load-format runai_streamer, model s3://...).

The revision is resolved to its Hub commit sha and the files go to
s3://BUCKET/<model, lower case, "/" -> "--">/<sha>/, so a URI names exactly one
set of weights. Objects already there with the same size are kept (re-running
is cheap and never rewrites a revision). Writes staged.json with the URI.
Used by workflow models-stage (real bucket, OIDC role) and by
experiments/weights-s3 (S3-compatible server on the runner, --endpoint).

Usage: stage-model.py MODEL REVISION BUCKET OUT_DIR [--endpoint URL] [--create-bucket]
"""
import argparse, json, os
import boto3
from botocore.exceptions import ClientError
from huggingface_hub import HfApi, snapshot_download

PATTERNS = ["*.json", "*.safetensors", "*.txt", "*.model"]

a = argparse.ArgumentParser()
a.add_argument("model"); a.add_argument("revision"); a.add_argument("bucket"); a.add_argument("out")
a.add_argument("--endpoint"); a.add_argument("--create-bucket", action="store_true")
args = a.parse_args()

sha = HfApi().model_info(args.model, revision=args.revision).sha
d = snapshot_download(args.model, revision=sha, allow_patterns=PATTERNS)
s3 = boto3.client("s3", endpoint_url=args.endpoint)
if args.create_bucket:
    s3.create_bucket(Bucket=args.bucket, CreateBucketConfiguration={"LocationConstraint": s3.meta.region_name})
prefix = f"{args.model.lower().replace('/', '--')}/{sha}"
files, uploaded = [], 0
for f in sorted(os.listdir(d)):
    p, key = os.path.join(d, f), f"{prefix}/{f}"
    size = os.path.getsize(p)
    try:
        same = s3.head_object(Bucket=args.bucket, Key=key)["ContentLength"] == size
    except ClientError as e:
        if e.response["Error"]["Code"] not in ("404", "NoSuchKey", "NotFound"):
            raise
        same = False
    if not same:
        s3.upload_file(p, args.bucket, key); uploaded += 1
    files.append((f, size))
uri = f"s3://{args.bucket}/{prefix}"
os.makedirs(args.out, exist_ok=True)
json.dump({"model": args.model, "revision": sha, "uri": uri, "files": files}, open(f"{args.out}/staged.json", "w"), indent=1)
print(f"staged {args.model}@{sha} to {uri}: {len(files)} files ({uploaded} uploaded), {sum(s for _, s in files)/1e9:.2f} GB")
