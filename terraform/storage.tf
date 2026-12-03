data "aws_caller_identity" "current" {}

locals {
  # Account ID suffix keeps bucket names globally unique without hardcoding anything.
  models_bucket    = "${var.cluster_name}-models-${data.aws_caller_identity.current.account_id}"
  artifacts_bucket = "${var.cluster_name}-artifacts-${data.aws_caller_identity.current.account_id}"
}

# models/     base models, LoRA adapters, full fine-tuned weights (read by inference)
# artifacts/  datasets, checkpoints, eval results (read/write by training)
resource "aws_s3_bucket" "models" {
  bucket = local.models_bucket
}

resource "aws_s3_bucket" "artifacts" {
  bucket = local.artifacts_bucket
}

resource "aws_s3_bucket_public_access_block" "this" {
  for_each = {
    models    = aws_s3_bucket.models.id
    artifacts = aws_s3_bucket.artifacts.id
  }

  bucket                  = each.value
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  for_each = {
    models    = aws_s3_bucket.models.id
    artifacts = aws_s3_bucket.artifacts.id
  }

  bucket = each.value

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_versioning" "models" {
  bucket = aws_s3_bucket.models.id

  versioning_configuration {
    status = "Enabled"
  }
}

# Full fine-tune checkpoints are tens of GB each; expire them automatically.
resource "aws_s3_bucket_lifecycle_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    id     = "expire-checkpoints"
    status = "Enabled"

    filter {
      prefix = "checkpoints/"
    }

    expiration {
      days = var.checkpoint_retention_days
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 3
    }
  }
}

# ---------------------------------------------------------------------------
# Pod Identity: inference reads models; training reads both and writes
# checkpoints, adapters and full weights.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "inference" {
  statement {
    actions   = ["s3:GetObject", "s3:ListBucket"]
    resources = [aws_s3_bucket.models.arn, "${aws_s3_bucket.models.arn}/*"]
  }
}

data "aws_iam_policy_document" "training" {
  statement {
    actions = ["s3:GetObject", "s3:ListBucket"]
    resources = [
      aws_s3_bucket.models.arn, "${aws_s3_bucket.models.arn}/*",
      aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*",
    ]
  }

  statement {
    actions = ["s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"]
    resources = [
      "${aws_s3_bucket.artifacts.arn}/*",
      "${aws_s3_bucket.models.arn}/adapters/*",
      "${aws_s3_bucket.models.arn}/full/*",
    ]
  }
}

resource "aws_iam_role" "inference" {
  name               = "${var.cluster_name}-inference"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

resource "aws_iam_role_policy" "inference" {
  role   = aws_iam_role.inference.id
  policy = data.aws_iam_policy_document.inference.json
}

resource "aws_iam_role" "training" {
  name               = "${var.cluster_name}-training"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

resource "aws_iam_role_policy" "training" {
  role   = aws_iam_role.training.id
  policy = data.aws_iam_policy_document.training.json
}

resource "aws_eks_pod_identity_association" "inference" {
  cluster_name    = module.eks.cluster_name
  namespace       = var.inference_namespace
  service_account = "vllm"
  role_arn        = aws_iam_role.inference.arn
}

resource "aws_eks_pod_identity_association" "training" {
  cluster_name    = module.eks.cluster_name
  namespace       = var.training_namespace
  service_account = "trainer"
  role_arn        = aws_iam_role.training.arn
}
