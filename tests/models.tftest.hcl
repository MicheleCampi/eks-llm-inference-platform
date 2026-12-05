# Model reader: Pod Identity for one service account, read-only on the models
# bucket only (no write, no other bucket).
mock_provider "aws" {
  mock_resource "aws_secretsmanager_secret" {
    defaults = { arn = "arn:aws:secretsmanager:eu-west-1:123456789012:secret:test/grafana-cloud-remote-write-AbCdEf" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_resource "aws_eks_cluster" {
    defaults = { identity = [{ oidc = [{ issuer = "https://oidc.eks.eu-west-1.amazonaws.com/id/EXAMPLE" }] }] }
  }
  mock_resource "aws_iam_policy" {
    defaults = { arn = "arn:aws:iam::123456789012:policy/mock" }
  }
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-0123456789abcdef0", latest_version = 1 }
  }
  mock_resource "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.eu-west-1.amazonaws.com/id/EXAMPLE" }
  }
  mock_resource "aws_sqs_queue" {
    defaults = { arn = "arn:aws:sqs:eu-west-1:123456789012:test", url = "https://sqs.eu-west-1.amazonaws.com/123456789012/test" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_region" {
    defaults = { region = "eu-west-1" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
}

variables {
  permissions_boundary_arn = "arn:aws:iam::123456789012:policy/eks-llm-boundary"
  cluster_name             = "test"
  kubernetes_version       = "1.37"
  subnet_ids               = ["subnet-a", "subnet-b"]
  public_access_cidrs      = ["203.0.113.0/24"]
}

run "model_reader_wiring" {
  command = apply
  module { source = "./modules/eks" }
  assert {
    condition = (jsondecode(aws_iam_role.model_reader.assume_role_policy).Statement[0].Principal == { Service = "pods.eks.amazonaws.com" }
      && aws_eks_pod_identity_association.model_reader.namespace == "inference-test"
      && aws_eks_pod_identity_association.model_reader.service_account == "qwen-model-reader"
    && aws_iam_role.model_reader.permissions_boundary == var.permissions_boundary_arn)
    error_message = "the model reader must trust only inference-test/qwen-model-reader through Pod Identity, with the boundary"
  }
  assert {
    condition = (toset(flatten([for s in jsondecode(aws_iam_role_policy.model_reader.policy).Statement : s.Action])) == toset(["s3:ListBucket", "s3:GetObject"])
      && toset([for s in jsondecode(aws_iam_role_policy.model_reader.policy).Statement : s.Resource]) == toset(["arn:aws:s3:::michele-eks-llm-models", "arn:aws:s3:::michele-eks-llm-models/*"])
    && alltrue([for s in jsondecode(aws_iam_role_policy.model_reader.policy).Statement : s.Effect == "Allow"]))
    error_message = "the model reader may only list and read the models bucket"
  }
}

# The namespace's default account is refused: every pod there would read the
# weights (live A-030 ran that way, before operator v0.20.0).
run "model_reader_refuses_the_default_account" {
  command = plan
  module { source = "./modules/eks" }
  variables {
    models_service_account = "default"
  }
  expect_failures = [var.models_service_account]
}
