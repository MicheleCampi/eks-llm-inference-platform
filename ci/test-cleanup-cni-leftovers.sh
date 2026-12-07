#!/usr/bin/env bash
# Offline test of scripts/cleanup-cni-leftovers.sh with a fake aws CLI that
# logs every call: nothing is deleted while the cluster exists; once it is
# gone, only available aws-K8S-* ENIs and the cluster security group of the
# Project VPC are deleted, and the filters that restrict them are sent.
set -euo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
cat > "$T/aws" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
case "$*" in
  *"eks describe-cluster"*) case "$FAKE_CLUSTER" in
      present) echo DELETING; exit 0 ;;
      absent) echo "An error occurred (ResourceNotFoundException) when calling the DescribeCluster operation: No cluster found" >&2; exit 254 ;;
      *) echo "An error occurred (ExpiredTokenException) when calling the DescribeCluster operation" >&2; exit 254 ;;
    esac ;;
  *"ec2 describe-vpcs"*) echo "$FAKE_VPCS" ;;
  *"ec2 describe-network-interfaces"*) echo "eni-0aaa eni-0bbb" ;;
  *"ec2 describe-security-groups"*) echo "sg-0ccc" ;;
  *"ec2 delete-"*) exit 0 ;;
esac
FAKE
chmod +x "$T/aws"
run() { FAKE_LOG="$T/log" FAKE_CLUSTER="$1" FAKE_VPCS="$2" PATH="$T:$PATH" bash scripts/cleanup-cni-leftovers.sh llm-inference; }
fail=0
ok() { echo "ok   $1"; }
ko() { echo "FAIL $1"; fail=1; }

: > "$T/log"; out=$(run present vpc-1)
grep -q "ec2 " "$T/log" && ko "cluster present (DELETING): an ec2 call was made" || ok "cluster present (DELETING): nothing touched"
[ -z "$out" ] && ok "cluster present: silent" || ko "cluster present: printed $out"

: > "$T/log"; out=$(run absent vpc-1)
grep -q "delete-network-interface --network-interface-id eni-0aaa" "$T/log" && grep -q "eni-0bbb" "$T/log" && ok "cluster gone: both ENIs deleted" || ko "cluster gone: ENIs not deleted"
grep -q "delete-security-group --group-id sg-0ccc" "$T/log" && ok "cluster gone: cluster SG deleted" || ko "cluster gone: SG not deleted"
grep "describe-network-interfaces" "$T/log" | grep -q "Name=vpc-id,Values=vpc-1 Name=status,Values=available Name=description,Values=aws-K8S-\*" && ok "ENI filter: this VPC, available, aws-K8S-*" || ko "ENI filter missing: $(grep describe-network-interfaces "$T/log")"
grep "describe-security-groups" "$T/log" | grep -q "Name=vpc-id,Values=vpc-1 Name=group-name,Values=eks-cluster-sg-llm-inference-\*" && ok "SG filter: this VPC, eks-cluster-sg-llm-inference-*" || ko "SG filter missing"
grep "describe-vpcs" "$T/log" | grep -q "Name=tag:Project,Values=eks-llm-inference-platform" && ok "VPC chosen by tag Project" || ko "VPC filter missing"
[ "$(grep -c '^cleanup: deleted' <<<"$out")" = 3 ] && ok "one line per deletion" || ko "lines: $out"

: > "$T/log"; run error vpc-1 >/dev/null
grep -q "ec2 " "$T/log" && ko "describe-cluster error (not NotFound): an ec2 call was made" || ok "describe-cluster error (not NotFound): nothing touched"

for v in "" "vpc-1 vpc-2"; do
  : > "$T/log"; run absent "$v" >/dev/null
  grep -q "delete-" "$T/log" && ko "VPCs '$v': something deleted" || ok "VPCs '${v:-none}': nothing deleted"
done
[ $fail -eq 0 ] && echo "cleanup-cni-leftovers: PASS" || { echo "cleanup-cni-leftovers: FAIL"; exit 1; }
