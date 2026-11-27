variable "kind_node_image" {
  description = "Docker Image"
  type        = string
  default     = "kindest/node:v1.36.4"
}

variable "kind_cluster_name" {
  description = "The name of the Kind Cluster"
  type        = string
  default     = "test"
}

variable "sops_age_key_path" {
  description = "Location of the sops age.key"
  type        = string
  default     = ""
}
variable "kind_podman_machine" {
  description = "Podman VM receiving the audit policy. Set to null when the runtime can bind-mount files directly from the Terraform host."
  type        = string
  default     = "podman-machine-default"
}
