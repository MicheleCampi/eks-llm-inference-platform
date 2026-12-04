# Model pods read their weights from the models bucket (bootstrap/ci-identity/
# models.tf) through EKS Pod Identity: read-only, that bucket only, and bound
# to one service account.
#
# Not standard yet: the binding is inference-test/default, because operator
# v0.19.0 runs model pods with the namespace's default service account (the
# VllmService has no serviceAccountName). Nothing else runs in inference-test.
# The standard form is a dedicated service account set on the VllmService:
# an operator change, tracked as the follow-up of this binding.
resource "aws_iam_role" "model_reader" {
  name                 = "${var.cluster_name}-model-reader"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = ["sts:AssumeRole", "sts:TagSession"]
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "model_reader" {
  name = "read-models-bucket"
  role = aws_iam_role.model_reader.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "ListModels", Effect = "Allow", Action = "s3:ListBucket", Resource = "arn:${data.aws_partition.current.partition}:s3:::${var.models_bucket}" },
      { Sid = "ReadModels", Effect = "Allow", Action = "s3:GetObject", Resource = "arn:${data.aws_partition.current.partition}:s3:::${var.models_bucket}/*" },
    ]
  })
}

resource "aws_eks_pod_identity_association" "model_reader" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = var.models_namespace
  service_account = "default"
  role_arn        = aws_iam_role.model_reader.arn
}
