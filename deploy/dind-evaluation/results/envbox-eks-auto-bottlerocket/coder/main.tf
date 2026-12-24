# CORE-872 Option B: Envbox 0.6.9 workspaces on EKS Auto Mode with
# Bottlerocket. From examples/templates/kubernetes-envbox in coder/coder,
# with: envbox pinned, the IDE modules dropped (timing only), in-cluster
# authentication, the prepared Envbox NodePool, the coder-gp3 class, and
# fixed 4 CPU / 8 GB like the other candidates.
terraform {
  required_providers {
    coder = {
      source  = "coder/coder"
      version = "2.20.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.5.0"
    }
  }
}

variable "namespace" {
  type        = string
  description = "Namespace for workspace pods and home volume claims."
}

variable "storage_class" {
  type        = string
  description = "StorageClass for the home volume claim."
}

variable "envbox_image" {
  type    = string
  default = "ghcr.io/coder/envbox:0.6.9"
}

variable "inner_image" {
  type    = string
  default = "index.docker.io/codercom/enterprise-base:ubuntu-20261112"
}

provider "kubernetes" {
  config_path = null # in-cluster, as coderd's service account
}

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

locals {
  name = "coder-${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}"
}

resource "coder_agent" "main" {
  os   = "linux"
  arch = "amd64"
  # Kept short so agent Ready measures the platform. Docker readiness in the
  # inner container is part of Ready.
  startup_script = <<-EOT
    set -e
    for i in $(seq 1 120); do docker info >/dev/null 2>&1 && break; sleep 0.5; done
    docker info --format 'docker {{.ServerVersion}} ready'
  EOT
  metadata {
    display_name = "Kernel"
    key          = "kernel"
    script       = "uname -r"
    interval     = 60
    timeout      = 5
  }
}

resource "kubernetes_persistent_volume_claim_v1" "home" {
  metadata {
    name      = "${local.name}-home"
    namespace = var.namespace
  }
  wait_until_bound = false
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = var.storage_class
    resources {
      requests = {
        storage = "50Gi"
      }
    }
  }
}

resource "kubernetes_pod_v1" "main" {
  count = data.coder_workspace.me.start_count

  metadata {
    name      = local.name
    namespace = var.namespace
    annotations = {
      "karpenter.sh/do-not-disrupt" = "true"
    }
  }

  spec {
    restart_policy                  = "Never"
    service_account_name            = "coder-workspace"
    automount_service_account_token = false
    # The Envbox NodePool's nodes are tainted until the node-prep DaemonSet
    # has set the sysctls Sysbox needs.
    node_selector = {
      "experiment.coder.com/envbox-auto" = "true"
    }
    toleration {
      key      = "experiment.coder.com/envbox-auto"
      operator = "Equal"
      value    = "true"
      effect   = "NoSchedule"
    }

    container {
      name              = "dev"
      image             = var.envbox_image
      image_pull_policy = "IfNotPresent"
      command           = ["/envbox", "docker"]

      security_context {
        privileged = true
      }

      resources {
        requests = {
          "cpu" : "4"
          "memory" : "8G"
        }
        limits = {
          "cpu" : "4"
          "memory" : "8G"
        }
      }

      env {
        name  = "CODER_AGENT_TOKEN"
        value = coder_agent.main.token
      }
      env {
        name  = "CODER_AGENT_URL"
        value = data.coder_workspace.me.access_url
      }
      env {
        name  = "CODER_INNER_IMAGE"
        value = var.inner_image
      }
      env {
        name  = "CODER_INNER_USERNAME"
        value = "coder"
      }
      env {
        name  = "CODER_BOOTSTRAP_SCRIPT"
        value = coder_agent.main.init_script
      }
      env {
        name  = "CODER_MOUNTS"
        value = "/home/coder:/home/coder"
      }
      env {
        name  = "CODER_INNER_HOSTNAME"
        value = data.coder_workspace.me.name
      }
      env {
        name = "CODER_CPUS"
        value_from {
          resource_field_ref {
            resource = "limits.cpu"
          }
        }
      }
      env {
        name = "CODER_MEMORY"
        value_from {
          resource_field_ref {
            resource = "limits.memory"
          }
        }
      }

      volume_mount {
        mount_path = "/home/coder"
        name       = "home"
        sub_path   = "home"
      }
      volume_mount {
        mount_path = "/var/lib/coder/docker"
        name       = "home"
        sub_path   = "cache/docker"
      }
      volume_mount {
        mount_path = "/var/lib/coder/containers"
        name       = "home"
        sub_path   = "cache/containers"
      }
      volume_mount {
        mount_path = "/var/lib/sysbox"
        name       = "sysbox"
      }
      volume_mount {
        mount_path = "/var/lib/containers"
        name       = "home"
        sub_path   = "envbox/containers"
      }
      volume_mount {
        mount_path = "/var/lib/docker"
        name       = "home"
        sub_path   = "envbox/docker"
      }
      volume_mount {
        mount_path = "/usr/src"
        name       = "usr-src"
        read_only  = true
      }
      volume_mount {
        mount_path = "/lib/modules"
        name       = "lib-modules"
        read_only  = true
      }
    }

    volume {
      name = "home"
      persistent_volume_claim {
        claim_name = kubernetes_persistent_volume_claim_v1.home.metadata[0].name
      }
    }
    volume {
      name = "sysbox"
      empty_dir {}
    }
    volume {
      name = "usr-src"
      host_path {
        path = "/usr/src"
        type = ""
      }
    }
    volume {
      name = "lib-modules"
      host_path {
        path = "/lib/modules"
        type = ""
      }
    }
  }
}
