# Phase 3: one bucket, one folder per user, one IAM role for ALL users.
#
#   s3://<bucket>/users/jupyter-<github-user>/   read/write, that user only
#   s3://<bucket>/datasets/                     read-only for every user
#
# How a user is pinned to their own folder without a role per user:
#   1. The apps stack gives each user their own Kubernetes service account,
#      jupyter-<user>, and an EKS Pod Identity association from it to the
#      role below.
#   2. When the pod asks for credentials, EKS Pod Identity assumes the role and
#      adds session tags, including kubernetes-service-account.
#   3. The policy uses ${aws:PrincipalTag/kubernetes-service-account} in the
#      resource ARN, so the same role resolves to a different folder for each
#      user. Alice's session can never name Bob's prefix.

locals {
  user_bucket = "${var.name}-userdata-${local.account_id}-${var.region}"
  # `$$` stops Terraform interpolating; IAM sees ${aws:PrincipalTag/...}.
  sa_tag = "$${aws:PrincipalTag/kubernetes-service-account}"
  ns_tag = "aws:PrincipalTag/kubernetes-namespace"
}

resource "aws_s3_bucket" "user_data" {
  bucket        = local.user_bucket
  force_destroy = true # portfolio: destroy must be clean. Production: false.
}

resource "aws_s3_bucket_versioning" "user_data" {
  bucket = aws_s3_bucket.user_data.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "user_data" {
  bucket = aws_s3_bucket.user_data.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.platform.arn
    }
    bucket_key_enabled = true # far fewer KMS calls, so lower KMS cost
  }
}

resource "aws_s3_bucket_public_access_block" "user_data" {
  bucket                  = aws_s3_bucket.user_data.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "user_data" {
  bucket = aws_s3_bucket.user_data.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "user_data" {
  bucket = aws_s3_bucket.user_data.id
  rule {
    id     = "tidy-old-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 30
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

data "aws_iam_policy_document" "user_data_bucket" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.user_data.arn,
      "${aws_s3_bucket.user_data.arn}/*",
    ]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "user_data" {
  bucket     = aws_s3_bucket.user_data.id
  policy     = data.aws_iam_policy_document.user_data_bucket.json
  depends_on = [aws_s3_bucket_public_access_block.user_data]
}

# ------------------------------------------------------- shared user role ---

# Only useful with the cluster: pods are the only thing that can assume it.
data "aws_iam_policy_document" "jupyter_user_trust" {
  count = var.enable_eks ? 1 : 0

  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
    # Confused-deputy guard: only this account's cluster can use the role.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [module.eks[0].cluster_arn]
    }
  }
}

resource "aws_iam_role" "jupyter_user" {
  count = var.enable_eks ? 1 : 0

  name               = "${var.name}-jupyter-user"
  description        = "Assumed by every JupyterHub user pod through EKS Pod Identity; S3 access is scoped per user by session tag"
  assume_role_policy = data.aws_iam_policy_document.jupyter_user_trust[0].json
}

data "aws_iam_policy_document" "jupyter_user" {
  # List only inside your own folder (and the shared datasets).
  statement {
    sid       = "ListOwnFolderAndDatasets"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.user_data.arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values = [
        "users/${local.sa_tag}/",
        "users/${local.sa_tag}/*",
        "datasets/",
        "datasets/*",
      ]
    }
    condition {
      test     = "StringEquals"
      variable = local.ns_tag
      values   = [var.jupyterhub_namespace]
    }
  }

  statement {
    sid = "ReadWriteOwnFolder"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:AbortMultipartUpload",
      "s3:ListMultipartUploadParts",
    ]
    resources = ["${aws_s3_bucket.user_data.arn}/users/${local.sa_tag}/*"]
    condition {
      test     = "StringEquals"
      variable = local.ns_tag
      values   = [var.jupyterhub_namespace]
    }
  }

  statement {
    sid       = "ReadSharedDatasets"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.user_data.arn}/datasets/*"]
  }

  # SSE-KMS: S3 calls KMS on the user's behalf, so the role needs key use,
  # but only through S3 and only for this bucket.
  statement {
    sid       = "UseKeyViaS3Only"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
    resources = [aws_kms_key.platform.arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["s3.${var.region}.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "kms:EncryptionContext:aws:s3:arn"
      values   = [aws_s3_bucket.user_data.arn, "${aws_s3_bucket.user_data.arn}/*"]
    }
  }
}

resource "aws_iam_role_policy" "jupyter_user" {
  count = var.enable_eks ? 1 : 0

  name   = "per-user-s3"
  role   = aws_iam_role.jupyter_user[0].id
  policy = data.aws_iam_policy_document.jupyter_user.json
}
