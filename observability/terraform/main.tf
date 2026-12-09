# Grafana Cloud as code: dashboards, the email contact point and the
# notification policy. Alert rules are not here: the Prometheus-format
# observability/karpenter-rules.yaml, tested by promtool, is the only source and
# is loaded with mimirtool rules sync (Grafana /api/convert/). Credentials come
# from GRAFANA_URL and GRAFANA_AUTH in the environment, never from files.
terraform {
  required_version = ">= 1.15.0"
  required_providers {
    grafana = { source = "grafana/grafana", version = "= 4.55.0" }
  }
  backend "s3" {
    bucket       = "michele-tfstate-eks-llm"
    key          = "eks-llm-inference-platform/grafana.tfstate"
    region       = "eu-west-1"
    use_lockfile = true
  }
}

provider "grafana" {}

variable "alert_email" {
  description = "Address the alert emails go to."
  type        = string
  sensitive   = true
}

resource "grafana_folder" "platform" {
  title = "eks-llm-inference-platform"
  uid   = "eks-llm-inference-platform"
}

resource "grafana_dashboard" "this" {
  for_each    = toset(["karpenter-dashboard.json", "rightsizing-dashboard.json"])
  folder      = grafana_folder.platform.uid
  config_json = file("${path.module}/../${each.key}")
}

resource "grafana_contact_point" "email" {
  name = "platform-email"
  email {
    addresses = [var.alert_email]
  }
}

variable "oncall_email" {
  description = "Address of platform-oncall-email, which receives severity page."
  type        = string
  sensitive   = true
}

# platform-oncall-email was created by hand for vllm-coldstart-operator
# (its hack/gpu-session/gke-l4/CHECKLIST.md: severity page goes there). It is
# imported by name, not recreated, so the shared stack has one owner as code.
import {
  to = grafana_contact_point.oncall
  id = "platform-oncall-email"
}

resource "grafana_contact_point" "oncall" {
  name = "platform-oncall-email"
  email {
    addresses    = [var.oncall_email]
    single_email = false
  }
}

# The Grafana Cloud stack is shared with vllm-coldstart-operator. A
# notification policy replaces the whole tree, so this repository is its only
# owner: route by severity, the label every rule of both projects carries.
# page -> platform-oncall-email; everything else -> platform-email.
resource "grafana_notification_policy" "this" {
  contact_point = grafana_contact_point.email.name
  group_by      = ["alertname", "nodepool"]

  # Soak pages also go to the phone through Grafana IRM, then on to the email
  # route below (continue).
  policy {
    matcher {
      label = "alertname"
      match = "=~"
      value = "Soak.*"
    }
    matcher {
      label = "severity"
      match = "="
      value = "page"
    }
    contact_point = grafana_contact_point.irm.name
    continue      = true
  }

  policy {
    matcher {
      label = "severity"
      match = "="
      value = "page"
    }
    contact_point = grafana_contact_point.oncall.name
  }
}

# The soak's pager (experiments/soak/README.md, "On-call"), as code: Grafana
# IRM pushes to the phone of the person on call (mobile app, no SMS or call,
# no phone number anywhere), repeats every 5 minutes until acknowledged, and
# records the acknowledgement time (MTTA). The provider reaches IRM with the
# same service account token as the rest (GRAFANA_AUTH) and the stack's IRM API
# URL (GRAFANA_ONCALL_URL, from IRM > Settings > Admin & API).
variable "oncall_username" {
  description = "Grafana username of the person on call during the soak."
  type        = string
  default     = "michelecampi"
}

data "grafana_oncall_user" "oncall" {
  username = var.oncall_username
}

resource "grafana_oncall_escalation_chain" "soak" {
  name = "soak-pager-code"
}

resource "grafana_oncall_escalation" "notify" {
  escalation_chain_id = grafana_oncall_escalation_chain.soak.id
  type                = "notify_persons"
  persons_to_notify   = [data.grafana_oncall_user.oncall.id]
  important           = true
  position            = 0
}

resource "grafana_oncall_escalation" "wait" {
  escalation_chain_id = grafana_oncall_escalation_chain.soak.id
  type                = "wait"
  duration            = 300
  position            = 1
}

resource "grafana_oncall_escalation" "repeat" {
  escalation_chain_id = grafana_oncall_escalation_chain.soak.id
  type                = "repeat_escalation"
  position            = 2
}

resource "grafana_oncall_integration" "soak" {
  name = "soak-pager-code"
  type = "grafana_alerting"
  default_route {
    escalation_chain_id = grafana_oncall_escalation_chain.soak.id
  }
}

resource "grafana_contact_point" "irm" {
  name = "platform-oncall-irm"
  oncall {
    url = grafana_oncall_integration.soak.link
  }
}

# The soak's public status page: a dashboard with no template variables (a
# shared public dashboard cannot have them), so the Prometheus data source is
# written in at apply time.
variable "prom_datasource_uid" {
  description = "UID of the stack's Prometheus data source (vars.GRAFANA_PROM_DATASOURCE_UID)."
  type        = string
}

resource "grafana_dashboard" "soak_status" {
  folder      = grafana_folder.platform.uid
  config_json = replace(file("${path.module}/../soak-status-dashboard.json"), "$${prom_datasource_uid}", var.prom_datasource_uid)
}

resource "grafana_dashboard_public" "soak_status" {
  dashboard_uid          = grafana_dashboard.soak_status.uid
  is_enabled             = true
  share                  = "public"
  time_selection_enabled = true
}

# The page is GRAFANA_URL followed by this path; it is public by design.
output "soak_status_path" {
  description = "Path of the soak's public status page under the stack URL."
  value       = "/public-dashboards/${grafana_dashboard_public.soak_status.access_token}"
}
