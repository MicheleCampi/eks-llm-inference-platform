#!/usr/bin/env bash
# Deletes what the VPC CNI and EKS leave behind in the session's VPC once the
# cluster is gone, so that terraform destroy can delete the subnets and the
# VPC (live A-026 and A-031: one detached ENI "aws-K8S-i-..." of a node already
# terminated, and the cluster security group "eks-cluster-sg-<cluster>-*" that
# EKS creates outside Terraform, kept a private subnet alive; DeleteSubnet
# retried for 20 min and failed with DependencyViolation).
#
# Only those two kinds, only in the VPC tagged Project=<project>, and only
# when the EKS cluster no longer exists: while it exists, nothing is touched
# (its ENIs and security group are still in use). ENIs must be "available"
# (attached ones are never deleted). The same two kinds live.md section 10
# deletes by hand. Idempotent; prints one line per deletion, none otherwise.
#
# Usage: cleanup-cni-leftovers.sh [CLUSTER]   (AWS_REGION, default eu-west-1)
# destroy.yml runs it every 30 s next to terraform apply of the destroy plan.
set -uo pipefail
C="${1:-llm-inference}"; R="${AWS_REGION:-eu-west-1}"; P="eks-llm-inference-platform"
a() { aws --region "$R" --output text "$@"; }

# Only a definite "not found" counts as gone: any other answer (the cluster
# still DELETING, throttling, a credentials error) leaves everything alone.
if out=$(a eks describe-cluster --name "$C" --query cluster.status 2>&1); then
  exit 0  # cluster still there: its ENIs and security group are in use
fi
case "$out" in *ResourceNotFoundException*) ;; *) exit 0 ;; esac
vpcs=$(a ec2 describe-vpcs --filters "Name=tag:Project,Values=$P" --query 'Vpcs[].VpcId') || exit 0
set -- $vpcs
[ $# -eq 1 ] || exit 0  # none (already gone) or ambiguous: touch nothing
vpc=$1
for eni in $(a ec2 describe-network-interfaces --filters "Name=vpc-id,Values=$vpc" Name=status,Values=available 'Name=description,Values=aws-K8S-*' --query 'NetworkInterfaces[].NetworkInterfaceId'); do
  a ec2 delete-network-interface --network-interface-id "$eni" >/dev/null 2>&1 && echo "cleanup: deleted VPC CNI ENI $eni (available) in $vpc"
done
for sg in $(a ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc" "Name=group-name,Values=eks-cluster-sg-$C-*" --query 'SecurityGroups[].GroupId'); do
  # Fails while an ENI still uses it; the next round retries.
  a ec2 delete-security-group --group-id "$sg" >/dev/null 2>&1 && echo "cleanup: deleted cluster security group $sg in $vpc"
done
exit 0
