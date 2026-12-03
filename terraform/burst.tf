# Multi-node burst training pool. Everything here is created only when
# var.burst_enabled = true, and is meant to live for the duration of one
# Capacity Block: enable, train, copy results to S3, disable.

locals {
  burst_subnet_id = var.burst_enabled ? module.vpc.private_subnets[index(local.azs, var.burst_availability_zone)] : null

  burst_node_group = {
    ami_type       = "AL2023_x86_64_NVIDIA"
    instance_types = [var.burst_instance_type]

    min_size     = var.burst_node_count
    max_size     = var.burst_node_count
    desired_size = var.burst_node_count

    # Capacity Blocks live in a single AZ; all nodes must share it (and the placement group).
    subnet_ids = var.burst_enabled ? [local.burst_subnet_id] : []

    capacity_type = "CAPACITY_BLOCK"
    instance_market_options = {
      market_type = "capacity-block"
    }
    capacity_reservation_specification = {
      capacity_reservation_target = {
        capacity_reservation_id = var.burst_capacity_reservation_id
      }
    }

    # Attaches EFA interfaces, creates a cluster placement group and the
    # self-referencing security group rules EFA needs.
    enable_efa_support = true

    block_device_mappings = {
      xvda = {
        device_name = "/dev/xvda"
        ebs = {
          volume_size           = 500
          volume_type           = "gp3"
          delete_on_termination = true
        }
      }
    }

    labels = {
      "llm-platform/pool" = "train-burst"
      "llm-platform/gpu"  = "true"
    }

    taints = {
      gpu = {
        key    = "nvidia.com/gpu"
        value  = "true"
        effect = "NO_SCHEDULE"
      }
      pool = {
        key    = "llm-platform/pool"
        value  = "train-burst"
        effect = "NO_SCHEDULE"
      }
    }
  }
}

resource "terraform_data" "burst_inputs" {
  count = var.burst_enabled ? 1 : 0

  lifecycle {
    precondition {
      condition     = var.burst_capacity_reservation_id != null && var.burst_availability_zone != null
      error_message = "burst_enabled = true requires burst_capacity_reservation_id and burst_availability_zone."
    }
    precondition {
      condition     = var.burst_availability_zone == null ? true : contains(local.azs, var.burst_availability_zone)
      error_message = "burst_availability_zone must be one of the VPC's AZs. Increase az_count if the Capacity Block is in another AZ."
    }
  }
}

# ---------------------------------------------------------------------------
# FSx for Lustre: shared high-throughput scratch for datasets and checkpoints,
# linked to the artifacts bucket (lazy-load on read, auto-export on write).
# ---------------------------------------------------------------------------

resource "aws_security_group" "fsx" {
  count = var.burst_enabled ? 1 : 0

  name        = "${var.cluster_name}-fsx"
  description = "Lustre traffic between EKS nodes and FSx"
  vpc_id      = module.vpc.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "fsx_lnet" {
  count = var.burst_enabled ? 1 : 0

  security_group_id            = aws_security_group.fsx[0].id
  referenced_security_group_id = module.eks.node_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 988
  to_port                      = 988
}

resource "aws_vpc_security_group_ingress_rule" "fsx_lustre" {
  count = var.burst_enabled ? 1 : 0

  security_group_id            = aws_security_group.fsx[0].id
  referenced_security_group_id = module.eks.node_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 1018
  to_port                      = 1023
}

resource "aws_vpc_security_group_egress_rule" "fsx_all" {
  count = var.burst_enabled ? 1 : 0

  security_group_id = aws_security_group.fsx[0].id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_fsx_lustre_file_system" "burst" {
  count = var.burst_enabled ? 1 : 0

  deployment_type             = "PERSISTENT_2"
  storage_capacity            = var.burst_fsx_storage_gib
  per_unit_storage_throughput = var.burst_fsx_throughput
  data_compression_type       = "LZ4"

  subnet_ids         = [local.burst_subnet_id]
  security_group_ids = [aws_security_group.fsx[0].id]

  tags = {
    Name = "${var.cluster_name}-burst"
  }

  depends_on = [terraform_data.burst_inputs]
}

resource "aws_fsx_data_repository_association" "artifacts" {
  count = var.burst_enabled ? 1 : 0

  file_system_id       = aws_fsx_lustre_file_system.burst[0].id
  data_repository_path = "s3://${aws_s3_bucket.artifacts.id}"
  file_system_path     = "/artifacts"

  s3 {
    auto_import_policy {
      events = ["NEW", "CHANGED", "DELETED"]
    }

    auto_export_policy {
      events = ["NEW", "CHANGED", "DELETED"]
    }
  }
}
