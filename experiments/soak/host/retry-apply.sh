#!/usr/bin/env bash
# Create the soak host when Hetzner has CX53 capacity again (9/12: placement
# failed with resource_unavailable in fsn1, nbg1 and hel1). Tries the three EU
# locations every EVERY_S seconds, CX53 only (the type of BUDGET H-001: no
# fallback to a pricier type, which would need a new approval), and stops at
# the first server created. One log line per attempt. From optim-dev, in a
# shell where HCLOUD_TOKEN and TF_VAR_ssh_public_key are exported:
#   nohup bash retry-apply.sh > ~/soak-host-retry.log 2>&1 &
#   tail -f ~/soak-host-retry.log
set -u
cd "$(dirname "$0")"
: "${HCLOUD_TOKEN:?export HCLOUD_TOKEN first}" "${TF_VAR_ssh_public_key:?export TF_VAR_ssh_public_key first}"
export TF_VAR_server_type=cx53
max=${MAX_TRIES:-48} every=${EVERY_S:-1800}
for i in $(seq 1 "$max"); do
  for loc in fsn1 nbg1 hel1; do
    out=$(TF_VAR_location=$loc terraform apply -auto-approve -input=false -no-color 2>&1)
    ip=$(terraform output -raw ipv4 2>/dev/null)
    if [ -n "$ip" ]; then
      echo "$(date -u +%FT%TZ) try $i $loc: CREATED, ip $ip (spend H-001 starts now)"
      exit 0
    fi
    echo "$(date -u +%FT%TZ) try $i $loc: $(grep -oE 'resource_unavailable|Error: .*' <<<"$out" | head -1)"
  done
  echo "$(date -u +%FT%TZ) next try in $((every / 60)) min"
  sleep "$every"
done
echo "$(date -u +%FT%TZ) gave up after $max tries: no server created, no spend"
exit 1
