terraform {
  required_version = ">= 1.7.0"

  required_providers {
    kind = {
      source  = "tehcyx/kind"
      version = ">= 0.13.0"
    }
    null = {
      source  = "hashicorp/null"
      version = ">= 3.2.4"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.0"
    }
  }
}

locals {
  # Use the kubeconfig file that kind writes into this module directory when present.
  # Fallback to the user's default kubeconfig otherwise.
  module_kubeconfig = "${path.module}/woohoosvcs-config"
  k8s_config_path   = fileexists(local.module_kubeconfig) ? local.module_kubeconfig : pathexpand("~/.kube/config")
  audit_policy_path = abspath("${path.module}/audit-policy.yaml")
  audit_policy_hash = filesha256(local.audit_policy_path)
  # Remote Podman resolves bind sources inside its VM.
  vm_audit_policy_path = "/var/tmp/kind-audit-policy-${sha256(var.kind_cluster_name)}.yaml"
}

resource "terraform_data" "podman_audit_policy" {
  count = var.kind_podman_machine == null ? 0 : 1

  triggers_replace = {
    machine     = var.kind_podman_machine
    destination = local.vm_audit_policy_path
    policy      = local.audit_policy_hash
  }

  provisioner "local-exec" {
    environment = {
      KIND_PODMAN_MACHINE  = var.kind_podman_machine
      KIND_AUDIT_POLICY    = local.audit_policy_path
      KIND_VM_AUDIT_POLICY = local.vm_audit_policy_path
    }
    command = <<-SH
      podman machine ssh "$KIND_PODMAN_MACHINE" "set -eu; tmp=\$(mktemp /var/tmp/kind-audit-policy.XXXXXX); trap 'rm -f \"\$tmp\"' EXIT; cat > \"\$tmp\"; chmod 0644 \"\$tmp\"; mv -fT \"\$tmp\" '$KIND_VM_AUDIT_POLICY'" < "$KIND_AUDIT_POLICY"
    SH
  }
}

provider "kubernetes" {
  config_path    = local.k8s_config_path
  config_context = "kind-${var.kind_cluster_name}"
}

resource "kind_cluster" "this" {
  name           = var.kind_cluster_name
  node_image     = var.kind_node_image
  wait_for_ready = true
  depends_on     = [terraform_data.podman_audit_policy]

  kind_config {
    kind        = "Cluster"
    api_version = "kind.x-k8s.io/v1alpha4"

    node {
      role = "control-plane"

      extra_mounts {
        host_path       = var.kind_podman_machine == null ? local.audit_policy_path : local.vm_audit_policy_path
        container_path  = "/etc/kubernetes/audit-policy.yaml"
        read_only       = true
        selinux_relabel = var.kind_podman_machine != null
      }

      # The API server loads its audit policy at startup. Replace the node when
      # the policy changes so the new server starts with the updated mount.
      kubeadm_config_patches = [<<-YAML
        # Audit policy SHA-256: ${local.audit_policy_hash}
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: audit-policy-file
              value: /etc/kubernetes/audit-policy.yaml
            - name: audit-log-path
              value: /var/log/kubernetes/audit.log
            - name: audit-log-maxsize
              value: "10"
            - name: audit-log-maxbackup
              value: "2"
            - name: audit-log-maxage
              value: "7"
          extraVolumes:
            - name: audit-policy
              hostPath: /etc/kubernetes/audit-policy.yaml
              mountPath: /etc/kubernetes/audit-policy.yaml
              readOnly: true
              pathType: File
            - name: audit-logs
              hostPath: /var/log/kubernetes
              mountPath: /var/log/kubernetes
              pathType: DirectoryOrCreate
      YAML
      ]
    }
  }
}

variable "cluster_name" {
  description = "Name of the target cluster directory"
  type        = string
  default     = "cluster3"
}

resource "null_resource" "kubectl_apply_flux_gotk_components" {
  provisioner "local-exec" {
    command = "kubectl apply -f \"${path.module}/../../clusters/${var.cluster_name}/flux-system/gotk-components.yaml\" --kubeconfig=\"${local.k8s_config_path}\" --context=\"kind-${var.kind_cluster_name}\""
  }

  triggers = {
    components_file_hash = filemd5("${path.module}/../../clusters/${var.cluster_name}/flux-system/gotk-components.yaml")
    cluster_id           = kind_cluster.this.id
  }

  depends_on = [kind_cluster.this, null_resource.wait_for_kube]
}

resource "null_resource" "kubectl_create_sops_secret" {
  provisioner "local-exec" {
    command = "\"${path.module}/scripts/create_sops_secret.sh\" \"${local.k8s_config_path}\" \"kind-${var.kind_cluster_name}\" \"${var.sops_age_key_path}\""
  }

  # Use filemd5 so Terraform only re-runs this when the key file changes.
  triggers = {
    sops_key_hash = filemd5(var.sops_age_key_path)
    cluster_id    = kind_cluster.this.id
  }
  depends_on = [null_resource.kubectl_apply_flux_gotk_components, null_resource.wait_for_kube]
}

resource "null_resource" "wait_for_crds" {
  provisioner "local-exec" {
    command = "\"${path.module}/scripts/wait_for_crds.sh\" \"${local.k8s_config_path}\" \"kind-${var.kind_cluster_name}\" 120"
  }
  triggers = {
    gotk_components = filemd5("${path.module}/../../clusters/${var.cluster_name}/flux-system/gotk-components.yaml")
    cluster_id      = kind_cluster.this.id
  }

  depends_on = [null_resource.kubectl_apply_flux_gotk_components]
}

resource "null_resource" "wait_for_kube" {
  provisioner "local-exec" {
    command = "\"${path.module}/scripts/wait_for_kube.sh\" \"${local.k8s_config_path}\" \"kind-${var.kind_cluster_name}\""
  }

  triggers = {
    # tie the waiter to the cluster resource by name (re-run when cluster recreated)
    cluster_name = kind_cluster.this.name
    # also include the cluster resource id so triggers change when the cluster is destroyed and recreated
    cluster_id = kind_cluster.this.id
  }
}

resource "null_resource" "kubectl_apply_flux_gotk_sync" {
  provisioner "local-exec" {
    command = "kubectl apply -f \"${path.module}/../../clusters/${var.cluster_name}/flux-system/gotk-sync.yaml\" --kubeconfig=\"${local.k8s_config_path}\" --context=\"kind-${var.kind_cluster_name}\""
  }

  triggers = {
    sync_file_hash = filemd5("${path.module}/../../clusters/${var.cluster_name}/flux-system/gotk-sync.yaml")
    cluster_id     = kind_cluster.this.id
  }

  depends_on = [null_resource.kubectl_create_sops_secret, null_resource.wait_for_crds]
}
