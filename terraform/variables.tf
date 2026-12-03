variable "region" {
  description = "AWS region. Pick one where you have G6e / P5 quota."
  type        = string
  default     = "us-west-2"
}

variable "cluster_name" {
  description = "EKS cluster name. Also used as a prefix for other resources."
  type        = string
  default     = "llm-platform"
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version. Check it is still in standard support and supported by the Karpenter version you install."
  type        = string
  default     = "1.35"
}

variable "vpc_cidr" {
  type    = string
  default = "10.0.0.0/16"
}

variable "az_count" {
  description = "Number of availability zones for the VPC."
  type        = number
  default     = 3
}

variable "endpoint_public_access" {
  description = "Expose the Kubernetes API endpoint publicly. Restrict with endpoint_public_access_cidrs or set to false and use a VPN/bastion."
  type        = bool
  default     = true
}

variable "endpoint_public_access_cidrs" {
  description = "CIDRs allowed to reach the public API endpoint."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "system_node_instance_types" {
  description = "Instance types for the always-on CPU node group (Karpenter, Kueue, monitoring)."
  type        = list(string)
  default     = ["m7i.xlarge"]
}

variable "system_node_count" {
  type    = number
  default = 3
}

variable "inference_namespace" {
  type    = string
  default = "inference"
}

variable "training_namespace" {
  type    = string
  default = "training"
}

variable "checkpoint_retention_days" {
  description = "Days to keep objects under checkpoints/ in the artifacts bucket."
  type        = number
  default     = 14
}

# ---------------------------------------------------------------------------
# Burst training pool (multi-node P5 + EFA + FSx for Lustre). Off by default.
# ---------------------------------------------------------------------------

variable "burst_enabled" {
  description = "Create the multi-node burst training pool, placement group and FSx for Lustre."
  type        = bool
  default     = false
}

variable "burst_instance_type" {
  type    = string
  default = "p5.48xlarge"
}

variable "burst_node_count" {
  description = "Number of nodes in the burst pool. Must match the Capacity Block size."
  type        = number
  default     = 2
}

variable "burst_capacity_reservation_id" {
  description = "Capacity Block (cr-...) to launch the burst pool into. Required when burst_enabled = true."
  type        = string
  default     = null
}

variable "burst_availability_zone" {
  description = "AZ of the Capacity Block. Required when burst_enabled = true."
  type        = string
  default     = null
}

variable "burst_efa_per_node" {
  description = "EFA interfaces the burst instance type exposes (p5.48xlarge: 32, p5en.48xlarge: 16). Used for the Kueue quota only."
  type        = number
  default     = 32
}

variable "burst_fsx_storage_gib" {
  description = "FSx for Lustre capacity in GiB (multiples of 2400 for PERSISTENT_2 at 125-250 MB/s/TiB; 1200 also allowed)."
  type        = number
  default     = 2400
}

variable "burst_fsx_throughput" {
  description = "FSx for Lustre per-unit throughput (MB/s/TiB)."
  type        = number
  default     = 250
}

variable "tags" {
  type = map(string)
  default = {
    Project   = "eks-llm-platform"
    ManagedBy = "terraform"
  }
}
