# CORE-872 GKE Sandbox microvm: Coder workspaces in a GKE-managed Kata VM
# (Cloud Hypervisor) with Docker (a privileged dind sidecar inside the VM),
# or as a plain pod without Docker, the startup baseline. The Kata template
# (gke/templates/kata) with runtimeClassName microvm.
# - Standard: a node pool created with --sandbox type=microvm. The microvm
#   RuntimeClass adds the node affinity and the sandbox.gke.io/runtime
#   toleration itself (GKE Sandbox how-to), so the template sets neither.
# - Autopilot: set compute_class (a ComputeClass with sandbox type microvm and
#   nested virtualization); GKE needs the cloud.google.com/compute-class node
#   selector in the pod.
# Google's docs don't list privileged containers or raw block volumes as
# microvm limitations, and don't confirm them either: both are under test.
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

variable "plain_node_selector" {
  # A string, not a map: Coder template variables are string, number, bool
  # or list(string).
  type        = string
  description = "Node label for plain pods, as key=value (empty: none): N4 nodes that can attach Hyperdisk."
  default     = ""
}

variable "compute_class" {
  type        = string
  description = "Autopilot: ComputeClass for microvm pods (cloud.google.com/compute-class). Empty on Standard."
  default     = ""
}

variable "workspace_image" {
  type    = string
  default = "codercom/enterprise-base:ubuntu-20261112"
}

variable "dind_image" {
  type    = string
  default = "public.ecr.aws/docker/library/docker:29.9.2-dind"
}

provider "kubernetes" {
  config_path = null # in-cluster, as coderd's service account
}

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

data "coder_parameter" "runtime" {
  name         = "runtime"
  display_name = "Runtime"
  description  = "GKE Sandbox microvm (VM with Docker), or plain: ordinary pod without Docker (startup baseline)."
  type         = "string"
  default      = "microvm"
  mutable      = false
  option {
    name  = "GKE Sandbox microvm"
    value = "microvm"
  }
  option {
    name  = "Plain pod, no Docker"
    value = "plain"
  }
}

data "coder_parameter" "devcontainer_demo" {
  name         = "devcontainer_demo"
  display_name = "Dev container demo"
  description  = "Install the devcontainer CLI and start a demo dev container as a sub-agent. Off for timing runs."
  type         = "bool"
  default      = "false"
  mutable      = false
}

locals {
  plain_selector = var.plain_node_selector == "" ? null : { (split("=", var.plain_node_selector)[0]) = split("=", var.plain_node_selector)[1] }
  sandbox        = data.coder_parameter.runtime.value != "plain"
  demo           = local.sandbox && data.coder_parameter.devcontainer_demo.value == "true"
  name           = "coder-${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}"
  node_path      = "/home/coder/.local/node/bin"
  labels = {
    "app.kubernetes.io/part-of" = "coder"
    "com.coder.workspace.id"    = data.coder_workspace.me.id
    "com.coder.workspace.name"  = data.coder_workspace.me.name
    "com.coder.user.username"   = data.coder_workspace_owner.me.name
  }
}

resource "coder_agent" "main" {
  arch = "amd64"
  os   = "linux"
  # Kept short so agent Ready measures the platform, not the script. Docker
  # readiness is part of Ready for sandbox workspaces.
  startup_script = <<-EOT
    set -e
    if [ "${local.sandbox}" = "true" ]; then
      for i in $(seq 1 120); do docker info >/dev/null 2>&1 && break; sleep 0.5; done
      docker info --format 'docker {{.ServerVersion}} ready'
    fi
    if [ "${local.demo}" = "true" ]; then
      if [ ! -x ${local.node_path}/devcontainer ]; then
        mkdir -p /home/coder/.local/node
        curl -fsSL https://nodejs.org/dist/v22.23.5/node-v22.23.5-linux-x64.tar.xz | tar -xJ --strip-components=1 -C /home/coder/.local/node
        ${local.node_path}/npm install -g --prefix /home/coder/.local/node @devcontainers/cli@0.87.0 >/dev/null
      fi
      mkdir -p /home/coder/demo/.devcontainer
      printf '{"name":"demo","image":"alpine:3.20","overrideCommand":true}\n' > /home/coder/demo/.devcontainer/devcontainer.json
    fi
  EOT
  metadata {
    display_name = "Kernel"
    key          = "kernel"
    script       = "uname -r"
    interval     = 60
    timeout      = 5
  }
}

resource "coder_devcontainer" "demo" {
  count            = local.demo ? data.coder_workspace.me.start_count : 0
  agent_id         = coder_agent.main.id
  workspace_folder = "/home/coder/demo"
}

resource "kubernetes_persistent_volume_claim_v1" "home" {
  metadata {
    name      = "${local.name}-home"
    namespace = var.namespace
    labels    = local.labels
  }
  wait_until_bound = false
  spec {
    access_modes       = ["ReadWriteOncePod"]
    storage_class_name = var.storage_class
    resources {
      requests = {
        storage = "10Gi"
      }
    }
  }
}

# Docker's data (/var/lib/docker) as a raw block volume. Like home, it's
# outside start_count, so images, volumes and build cache survive a stop and
# start; it's deleted with the workspace. The init container formats it only
# when it has no ext4 filesystem yet.
resource "kubernetes_persistent_volume_claim_v1" "docker" {
  count = local.sandbox ? 1 : 0
  metadata {
    name      = "${local.name}-docker"
    namespace = var.namespace
    labels    = local.labels
  }
  wait_until_bound = false
  spec {
    access_modes       = ["ReadWriteOnce"]
    volume_mode        = "Block"
    storage_class_name = var.storage_class
    resources {
      requests = {
        storage = "30Gi"
      }
    }
  }
}

resource "kubernetes_deployment_v1" "workspace" {
  count            = data.coder_workspace.me.start_count
  wait_for_rollout = false
  metadata {
    name      = local.name
    namespace = var.namespace
    labels    = local.labels
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        "com.coder.workspace.id" = data.coder_workspace.me.id
      }
    }
    strategy {
      type = "Recreate"
    }
    template {
      metadata {
        labels = local.labels
        annotations = {
          "cluster-autoscaler.kubernetes.io/safe-to-evict" = "false"
        }
      }
      spec {
        runtime_class_name               = local.sandbox ? data.coder_parameter.runtime.value : null
        node_selector                    = local.sandbox ? (var.compute_class == "" ? null : { "cloud.google.com/compute-class" = var.compute_class }) : local.plain_selector
        service_account_name             = "coder-workspace"
        automount_service_account_token  = false
        termination_grace_period_seconds = 5
        security_context {
          fs_group = 1000
        }

        # No init container formats the Docker disk here: GKE Sandbox microvm
        # (Kata runtime-rs with Cloud Hypervisor) keeps a block device locked
        # by the first container that used it, so the dind container then
        # fails with "Failed to get Write lock for disk image ... The file is
        # already locked" (GKE-std run, 2026-12-14). dind formats it on first
        # start instead.
        container {
          name    = "dev"
          image   = var.workspace_image
          command = ["sh", "-c", coder_agent.main.init_script]
          security_context {
            run_as_user = 1000
          }
          env {
            name  = "CODER_AGENT_TOKEN"
            value = coder_agent.main.token
          }
          env {
            name  = "DOCKER_HOST"
            value = local.sandbox ? "unix:///var/run/dind/docker.sock" : ""
          }
          env {
            name  = "PATH"
            value = "${local.node_path}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
          }
          resources {
            requests = {
              cpu    = local.sandbox ? "2" : "4"
              memory = local.sandbox ? "4Gi" : "8Gi"
            }
            limits = {
              cpu    = local.sandbox ? "2" : "4"
              memory = local.sandbox ? "4Gi" : "8Gi"
            }
          }
          volume_mount {
            name       = "home"
            mount_path = "/home/coder"
          }
          dynamic "volume_mount" {
            for_each = local.sandbox ? [1] : []
            content {
              name       = "dind-sock"
              mount_path = "/var/run/dind"
            }
          }
        }

        # Privileged dockerd. The privilege is scoped to this pod's microVM.
        dynamic "container" {
          for_each = local.sandbox ? [1] : []
          content {
            name  = "dind"
            image = var.dind_image
            # /var/lib/docker is a raw block volume, formatted here on first
            # start (busybox blkid exits 0 on a blank disk, so check the type).
            # On an emptyDir, Kata's Go runtime (QEMU, Cloud
            # Hypervisor) shares the directory over virtio-fs, which overlayfs
            # can't use as its upper layer. The image entrypoint then sets up
            # cgroup v2 nesting, which limits and kind need.
            command = ["sh", "-c", "set -e; blkid -o value -s TYPE /dev/docker-disk | grep -q ext4 || { apk add --no-cache e2fsprogs >/dev/null && mkfs.ext4 -q /dev/docker-disk; }; mount /dev/docker-disk /var/lib/docker && exec dockerd-entrypoint.sh dockerd --host=unix:///var/run/dind/docker.sock --group=1000"]
            security_context {
              privileged = true
            }
            resources {
              requests = {
                cpu    = "2"
                memory = "4Gi"
              }
              limits = {
                cpu    = "2"
                memory = "4Gi"
              }
            }
            volume_mount {
              name       = "dind-sock"
              mount_path = "/var/run/dind"
            }
            volume_device {
              name        = "docker-data"
              device_path = "/dev/docker-disk"
            }
            # Bind mounts from dev containers (/home/coder/...) must resolve
            # on the daemon's side too.
            volume_mount {
              name       = "home"
              mount_path = "/home/coder"
            }
          }
        }

        volume {
          name = "home"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.home.metadata[0].name
          }
        }
        # Memory-backed so it's a tmpfs inside the Kata guest. A plain emptyDir
        # is shared from the host over virtio-fs, and Unix socket connections
        # between the containers don't work through it.
        dynamic "volume" {
          for_each = local.sandbox ? [1] : []
          content {
            name = "dind-sock"
            empty_dir {
              medium     = "Memory"
              size_limit = "1Mi"
            }
          }
        }
        dynamic "volume" {
          for_each = local.sandbox ? [1] : []
          content {
            name = "docker-data"
            persistent_volume_claim {
              claim_name = kubernetes_persistent_volume_claim_v1.docker[0].metadata[0].name
            }
          }
        }
      }
    }
  }
}
