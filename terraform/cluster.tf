module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.30"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  endpoint_public_access       = var.endpoint_public_access
  endpoint_public_access_cidrs = var.endpoint_public_access_cidrs

  # The identity that runs `terraform apply` becomes cluster admin.
  enable_cluster_creator_admin_permissions = true

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  addons = merge(
    {
      coredns                = {}
      kube-proxy             = {}
      eks-pod-identity-agent = { before_compute = true }
      vpc-cni                = { before_compute = true }
      metrics-server         = {}
    },
    var.burst_enabled ? { aws-fsx-csi-driver = {} } : {}
  )

  eks_managed_node_groups = merge(
    {
      system = {
        ami_type       = "AL2023_x86_64_STANDARD"
        instance_types = var.system_node_instance_types

        min_size     = var.system_node_count
        max_size     = var.system_node_count + 2
        desired_size = var.system_node_count

        labels = {
          "llm-platform/pool" = "system"
        }
      }
    },
    var.burst_enabled ? { burst = local.burst_node_group } : {}
  )

  # Karpenter discovers the node security group by this tag.
  node_security_group_tags = {
    "karpenter.sh/discovery" = var.cluster_name
  }
}
