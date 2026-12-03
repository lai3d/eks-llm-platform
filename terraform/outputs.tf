output "region" {
  value = var.region
}

output "cluster_name" {
  value = module.eks.cluster_name
}

output "cluster_endpoint" {
  value = module.eks.cluster_endpoint
}

output "karpenter_queue_name" {
  value = module.karpenter.queue_name
}

output "karpenter_node_role_name" {
  value = module.karpenter.node_iam_role_name
}

output "models_bucket" {
  value = aws_s3_bucket.models.id
}

output "artifacts_bucket" {
  value = aws_s3_bucket.artifacts.id
}

output "burst_fsx_id" {
  value = try(aws_fsx_lustre_file_system.burst[0].id, null)
}

output "burst_fsx_dns_name" {
  value = try(aws_fsx_lustre_file_system.burst[0].dns_name, null)
}

output "burst_fsx_mount_name" {
  value = try(aws_fsx_lustre_file_system.burst[0].mount_name, null)
}

output "kubeconfig_command" {
  value = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}"
}

output "burst_node_count" {
  value = var.burst_node_count
}

output "burst_efa_per_node" {
  description = "EFA interfaces per burst node; the quota for vpc.amazonaws.com/efa is this times the node count."
  value       = var.burst_efa_per_node
}

output "burst_fsx_storage_gib" {
  value = var.burst_fsx_storage_gib
}
