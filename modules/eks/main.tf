resource "aws_iam_role" "cluster" {
  name                 = "${var.cluster_name}-cluster-role"
  permissions_boundary = var.permissions_boundary_arn

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cluster_policy" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_eks_cluster" "this" {
  name     = var.cluster_name
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn

  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = true
  }

  vpc_config {
    subnet_ids              = var.subnet_ids
    endpoint_public_access  = true
    public_access_cidrs     = var.public_access_cidrs
    endpoint_private_access = true
  }

  enabled_cluster_log_types = var.control_plane_log_types

  # The log group must exist first: if EKS creates it, it never expires and
  # outlives terraform destroy (scripts/verify-teardown.sh checks it is gone).
  depends_on = [aws_iam_role_policy_attachment.cluster_policy, aws_cloudwatch_log_group.control_plane]
}

# Control-plane logs (api, audit, authenticator): who did what to the
# cluster, for the audit trail (docs/compliance-map.md, CC7.2 and A.8.15).
# Owned by Terraform so retention is set and destroy removes it. Encrypted
# with the CloudWatch Logs service key; a customer-managed key is the CMK gap
# in the compliance map.
resource "aws_cloudwatch_log_group" "control_plane" {
  count             = length(var.control_plane_log_types) > 0 ? 1 : 0
  name              = "/aws/eks/${var.cluster_name}/cluster"
  retention_in_days = var.control_plane_log_retention_days
}

resource "aws_iam_role" "node" {
  name                 = "${var.cluster_name}-node-role"
  permissions_boundary = var.permissions_boundary_arn

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "node_worker" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

resource "aws_iam_role_policy_attachment" "node_cni" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_iam_role_policy_attachment" "node_ecr" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

resource "aws_eks_node_group" "default" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "${var.cluster_name}-default"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = var.subnet_ids
  instance_types  = var.node_instance_types
  # Pinned image, the same AL2023 release as the Karpenter EC2NodeClass
  # (SSM recommended/release_version for 1.37 in eu-west-1, read 2026-12-04).
  # The node group follows the control plane: an upgrade (v2.6.0, 1.37) updates
  # the cluster first, then rolls these nodes to the release below.
  version         = aws_eks_cluster.this.version
  ami_type        = "AL2023_x86_64_STANDARD"
  release_version = "1.37.1-20261119"

  # Pool "system": platform controllers (Argo CD, Karpenter itself, ESO,
  # Kyverno, Alloy, the operator) on stable On-Demand capacity that Karpenter
  # does not manage, so Karpenter never drains the node it runs on. Karpenter
  # pools are "general" and "gpu" (gitops/karpenter/).
  labels = {
    "platform.michelecampi.dev/pool" = "system"
  }

  # The label attracts the controllers; the taint keeps everything else out
  # (game day #1, S3 postmortem: a model replica ran here once Karpenter was
  # down). CriticalAddonsOnly is the EKS convention for a dedicated add-on
  # node group: CoreDNS and the metrics-server add-on tolerate it by default,
  # the DaemonSets of vpc-cni, kube-proxy and pod identity tolerate every
  # taint, and each platform chart sets the toleration
  # (ci/check-system-pool.py). Teams cannot (policy restrict-system-pool).
  taint {
    key    = "CriticalAddonsOnly"
    value  = "true"
    effect = "NO_SCHEDULE"
  }

  launch_template {
    id      = aws_launch_template.node.id
    version = aws_launch_template.node.latest_version
  }

  scaling_config {
    desired_size = var.node_desired_size
    min_size     = 0
    max_size     = 3
  }

  depends_on = [
    aws_iam_role_policy_attachment.node_worker,
    aws_iam_role_policy_attachment.node_cni,
    aws_iam_role_policy_attachment.node_ecr,
  ]
}

# S4: pods must not borrow the node role. IMDSv2 only, and a hop limit of 1
# so the token answer never reaches a pod's network namespace.
resource "aws_launch_template" "node" {
  name_prefix = "${var.cluster_name}-node-"

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  # Cost allocation: default_tags do not reach instances launched from a
  # template, so the node group's instances, volumes and ENIs get them here.
  dynamic "tag_specifications" {
    for_each = ["instance", "volume", "network-interface"]
    content {
      resource_type = tag_specifications.value
      tags          = data.aws_default_tags.current.tags
    }
  }
}

data "aws_default_tags" "current" {}

# S4: a workload that calls AWS gets its own role, bound to one service account.
resource "aws_iam_openid_connect_provider" "this" {
  url            = aws_eks_cluster.this.identity[0].oidc[0].issuer
  client_id_list = ["sts.amazonaws.com"]
}

locals {
  oidc_host = replace(aws_eks_cluster.this.identity[0].oidc[0].issuer, "https://", "")
}

resource "aws_iam_role" "irsa" {
  for_each             = var.irsa_roles
  name                 = "${var.cluster_name}-${each.key}"
  permissions_boundary = var.permissions_boundary_arn

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRoleWithWebIdentity"
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.this.arn }
      Condition = {
        StringEquals = {
          "${local.oidc_host}:sub" = "system:serviceaccount:${each.value.namespace}:${each.value.service_account}"
          "${local.oidc_host}:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "irsa" {
  for_each = { for pair in flatten([for k, r in var.irsa_roles : [for arn in r.policy_arns : { key = "${k}/${arn}", role = k, arn = arn }]]) : pair.key => pair }

  role       = aws_iam_role.irsa[each.value.role].name
  policy_arn = each.value.arn
}
