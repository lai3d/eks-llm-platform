# AWS-side prerequisites for Karpenter: controller role (via Pod Identity), node role,
# and the SQS queue + EventBridge rules for Spot interruption handling.
# The Karpenter Helm chart itself is installed by `make platform`.
module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "~> 21.30"

  cluster_name = module.eks.cluster_name
  namespace    = "kube-system"

  node_iam_role_use_name_prefix   = false
  node_iam_role_name              = "${var.cluster_name}-karpenter-node"
  create_pod_identity_association = true

  node_iam_role_additional_policies = {
    AmazonSSMManagedInstanceCore = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  }
}
