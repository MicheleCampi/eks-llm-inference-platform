# Model pods read their weights from the models bucket (bootstrap/ci-identity/
# models.tf) through EKS Pod Identity: read-only, that bucket only, and bound
# to one service account of the model, not to the namespace's default one.
#
# The account is declared with the model (tests/gameday/model.yaml) and set
# on the VllmService (spec.serviceAccountName, operator v0.20.0, ADR-0030).
# Live A-030 ran with inference-test/default (operator v0.19.0 had no such
# field), so every pod there, the game day probe included, could read the
# weights; the variable now refuses "default".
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
  service_account = var.models_service_account
  role_arn        = aws_iam_role.model_reader.arn
}
