data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition

  # The account ID makes the name globally unique without a random suffix,
  # so the name is known before the first apply and can be put in runbooks.
  bucket_name = "${var.name_prefix}-landing-${local.account_id}"

  # Every supplier file lives under incoming/<supplier ID>/. All access rules
  # in policies.tf are written against this one prefix.
  incoming_prefix = "incoming"
}

# -----------------------------------------------------------------------------
# Encryption key
# -----------------------------------------------------------------------------

resource "aws_kms_key" "landing" {
  description = "Encrypts supplier files in the ${var.name_prefix} landing bucket"

  enable_key_rotation = true
  # The longest window AWS offers: a scheduled key deletion makes every file
  # unreadable, so there has to be time to notice and cancel it.
  deletion_window_in_days = 30

  policy = jsonencode(local.key_policy)

  tags = var.tags
}

resource "aws_kms_alias" "landing" {
  name          = "alias/${var.name_prefix}-landing"
  target_key_id = aws_kms_key.landing.key_id
}

# -----------------------------------------------------------------------------
# Landing bucket
# -----------------------------------------------------------------------------

resource "aws_s3_bucket" "landing" {
  bucket = local.bucket_name

  # Object Lock has to be on from creation so that the very first upload is
  # already protected.
  object_lock_enabled = true

  # Terraform must never empty this bucket to delete it: with this off, S3
  # refuses to delete a bucket that still holds a file. prevent_destroy would
  # move that refusal from apply to plan, but Terraform cannot make it
  # conditional, so no sandbox copy of this module could ever be removed.
  force_destroy = false

  tags = var.tags
}

resource "aws_s3_bucket_versioning" "landing" {
  bucket = aws_s3_bucket.landing.id

  # A second upload to the same key becomes a new version and the accepted
  # one stays. Without versions an overwrite would silently lose a file.
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_object_lock_configuration" "landing" {
  bucket = aws_s3_bucket.landing.id

  rule {
    default_retention {
      # GOVERNANCE and not COMPLIANCE: a GDPR erasure request may arrive
      # inside the window, and only a role with s3:BypassGovernanceRetention
      # can then delete. COMPLIANCE would make that impossible for anyone.
      mode = "GOVERNANCE"
      days = var.object_lock_days
    }
  }

  depends_on = [aws_s3_bucket_versioning.landing]
}

resource "aws_s3_bucket_server_side_encryption_configuration" "landing" {
  bucket = aws_s3_bucket.landing.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.landing.arn
    }

    # A bucket-level key that S3 reuses for a short time instead of one KMS
    # call per object: the yearly price update uploads thousands of files in
    # one night. The price: KMS events in CloudTrail then name the bucket, not
    # the file, so the per-file record is the access log below.
    bucket_key_enabled = true

    # SSE-C sends its own headers, so the bucket policy never sees it, and a
    # file encrypted with a key that only the uploader holds is one the parser
    # cannot read. S3 blocks it on new buckets by default; it is stated here
    # so that the protection does not rest on a default.
    blocked_encryption_types = ["SSE-C"]
  }
}

resource "aws_s3_bucket_public_access_block" "landing" {
  bucket = aws_s3_bucket.landing.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "landing" {
  bucket = aws_s3_bucket.landing.id

  rule {
    # Turns ACLs off, so the bucket policy and IAM are the only ways in and
    # an uploader cannot keep ownership of what it wrote.
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_logging" "landing" {
  bucket = aws_s3_bucket.landing.id

  # Who read which supplier file is an audit question. The answer is kept in
  # a bucket this module does not own, so the rights that open the files do
  # not also open, or erase, the record of who opened them.
  target_bucket = var.access_log_bucket_name
  target_prefix = "s3-access/${local.bucket_name}/"
}

resource "aws_s3_bucket_lifecycle_configuration" "landing" {
  bucket = aws_s3_bucket.landing.id

  rule {
    id     = "expire-raw-files"
    status = "Enabled"

    # Empty filter: the rule covers the whole bucket.
    filter {}

    # Raw files are an intake buffer, not an archive. After the parser has
    # stored the articles they only add GDPR exposure and cost. Expiration in
    # a versioned bucket adds a delete marker; S3 removes that marker itself
    # once the versions behind it are gone.
    expiration {
      days = var.raw_file_retention_days
    }

    # A replaced or expired version stays as long as a fresh one is locked,
    # so this rule never asks S3 to delete a version that is still locked.
    noncurrent_version_expiration {
      noncurrent_days = var.object_lock_days
    }

    # HTTPS uploads are multipart. Parts of an upload that a supplier never
    # finished are billed but do not show up in an object listing.
    abort_incomplete_multipart_upload {
      days_after_initiation = 2
    }
  }

  depends_on = [aws_s3_bucket_versioning.landing]
}

resource "aws_s3_bucket_policy" "landing" {
  bucket = aws_s3_bucket.landing.id
  policy = jsonencode(local.bucket_policy)

  # S3 refuses two bucket-level configuration calls that overlap in time.
  depends_on = [aws_s3_bucket_public_access_block.landing]
}
