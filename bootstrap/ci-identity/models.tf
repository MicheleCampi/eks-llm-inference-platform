# Model weights in an S3 bucket of the account (finding F2 of live A-028: the
# cold start hung on the Hugging Face Hub; proof in experiments/weights-s3).
# Here, out of the cluster stack, so a destroy never deletes the weights and a
# new cluster starts without the Hub. Cost: S3 Standard storage only, about
# 1 GB per revision; pods read through the VPC's S3 gateway endpoint
# (modules/vpc), so no NAT or transfer charge.
#
# Layout: s3://<bucket>/<model, lower case, "/" -> "--">/<Hub commit sha>/,
# written once by workflow models-stage (environment models-stage), read by
# the model pods through EKS Pod Identity (modules/eks/models.tf).
locals {
  models_bucket        = "michele-eks-llm-models"
  models_stage_subject = "repo:MicheleCampi@215741962/eks-llm-inference-platform@1299498076:environment:models-stage"
}

# prevent_destroy: removing the weights takes an edit in Git first (end of
# project: remove it, empty every version, destroy; BUDGET entry A-029).
resource "aws_s3_bucket" "models" {
  bucket = local.models_bucket
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_ownership_controls" "models" {
  bucket = aws_s3_bucket.models.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "models" {
  bucket                  = aws_s3_bucket.models.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# SSE-S3: no KMS key to pay for (1 USD/month) or to grant to the pods; the
# weights are public on the Hub, so a customer key would add cost, not secrecy.
resource "aws_s3_bucket_server_side_encryption_configuration" "models" {
  bucket = aws_s3_bucket.models.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Versioning: a revision is written once; an overwrite or delete by mistake
# keeps the previous object for 7 days, then it stops costing.
resource "aws_s3_bucket_versioning" "models" {
  bucket = aws_s3_bucket.models.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "models" {
  bucket     = aws_s3_bucket.models.id
  depends_on = [aws_s3_bucket_versioning.models]
  rule {
    id     = "noncurrent-and-incomplete-uploads"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 7
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

resource "aws_s3_bucket_policy" "models" {
  bucket     = aws_s3_bucket.models.id
  depends_on = [aws_s3_bucket_public_access_block.models]
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.models.arn, "${aws_s3_bucket.models.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
}

# Staging: one GitHub environment, write new objects only. No delete: an old
# revision goes away by a lifecycle rule or by hand, never from CI.
resource "aws_iam_role" "models_stage" {
  name                 = "eks-llm-ci-models-stage"
  description          = "GitHub Actions models-stage: upload model revisions to the models bucket"
  max_session_duration = 3600
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRoleWithWebIdentity"
      Principal = { Federated = data.aws_iam_openid_connect_provider.github.arn }
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = local.models_stage_subject
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "models_stage" {
  name = "models-bucket-write"
  role = aws_iam_role.models_stage.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "ListModels", Effect = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.models.arn },
      { Sid = "PutAndCheckObjects", Effect = "Allow", Action = ["s3:PutObject", "s3:GetObject", "s3:AbortMultipartUpload"], Resource = "${aws_s3_bucket.models.arn}/*" },
    ]
  })
}

output "models_bucket" {
  value = aws_s3_bucket.models.bucket
}

output "models_stage_role_arn" {
  value = aws_iam_role.models_stage.arn
}
