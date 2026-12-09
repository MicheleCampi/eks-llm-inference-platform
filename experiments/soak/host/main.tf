# The soak host (experiments/soak/README.md, "Set-up"): one Hetzner Cloud VM,
# created for the soak and destroyed after it, as code. Spend: BUDGET row H-001
# in platform-notes (hourly list price x hours, cap there). From optim-dev:
#   export HCLOUD_TOKEN=...   (Hetzner Console > project > Security > API tokens, read & write)
#   terraform init && terraform apply
# If the apply fails with resource_unavailable (no CX53 capacity), retry-apply.sh.
# State in the platform's state bucket (as observability/terraform), so the
# VM is never orphaned by a lost laptop or a wiped checkout.
terraform {
  required_version = ">= 1.15.0"
  required_providers {
    hcloud = { source = "hetznercloud/hcloud", version = "= 1.71.0" }
  }
  backend "s3" {
    bucket       = "michele-tfstate-eks-llm"
    key          = "eks-llm-inference-platform/soak-host.tfstate"
    region       = "eu-west-1"
    use_lockfile = true
  }
}

provider "hcloud" {}

variable "server_type" {
  description = "CX53: 16 vCPU, 32 GB (D-0213). The CPU layout in ../versions.env assumes 16 vCPU."
  type        = string
  default     = "cx53"
}

variable "location" {
  description = "Hetzner location; an EU one (fsn1, nbg1, hel1)."
  type        = string
  default     = "fsn1"
}

variable "ssh_public_key" {
  description = "The public key of optim-dev, the only machine that logs in."
  type        = string
}

variable "admin_cidr" {
  description = "SSH allowed from here only: optim-dev (as PUBLIC_ACCESS_CIDRS of the EKS API)."
  type        = string
  default     = "178.104.52.54/32"
}

variable "session" {
  description = "Cost label, the BUDGET row."
  type        = string
  default     = "H-001"
}

locals {
  labels = { project = "eks-llm-inference-platform", session = lower(var.session), purpose = "soak" }
}

resource "hcloud_ssh_key" "optim_dev" {
  name       = "soak-optim-dev"
  public_key = var.ssh_public_key
  labels     = local.labels
}

# Inbound: SSH from optim-dev only. Nothing of the soak listens outside the
# host (S3 on 127.0.0.1, kind's API server on 127.0.0.1); telemetry leaves
# by remote write.
resource "hcloud_firewall" "soak" {
  name   = "soak"
  labels = local.labels
  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "22"
    source_ips = [var.admin_cidr]
  }
}

resource "hcloud_server" "soak" {
  name         = "soak"
  server_type  = var.server_type
  location     = var.location
  image        = "ubuntu-24.04"
  ssh_keys     = [hcloud_ssh_key.optim_dev.id]
  firewall_ids = [hcloud_firewall.soak.id]
  labels       = local.labels
  user_data    = file("${path.module}/cloud-init.yaml")
  public_net {
    ipv4_enabled = true
    ipv6_enabled = true
  }
}

output "ipv4" {
  value = hcloud_server.soak.ipv4_address
}
