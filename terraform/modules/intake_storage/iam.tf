# Three roles, one per way into the bucket. Inline policies and not managed
# ones: each policy belongs to exactly one role and should disappear with it.

resource "aws_iam_role" "supplier" {
  name               = "${var.name_prefix}-supplier-sftp"
  description        = "Suppliers uploading catalog files over SFTP through AWS Transfer Family"
  assume_role_policy = jsonencode(local.transfer_trust_policy)

  tags = var.tags
}

resource "aws_iam_role_policy" "supplier" {
  name   = "landing-bucket-upload"
  role   = aws_iam_role.supplier.id
  policy = jsonencode(local.supplier_policy)
}

resource "aws_iam_role" "upload_api" {
  name               = "${var.name_prefix}-upload-api"
  description        = "Upload API that signs HTTPS upload URLs for suppliers"
  assume_role_policy = jsonencode(local.pod_identity_trust_policies["upload_api"])

  tags = var.tags
}

resource "aws_iam_role_policy" "upload_api" {
  name   = "landing-bucket-sign-uploads"
  role   = aws_iam_role.upload_api.id
  policy = jsonencode(local.upload_api_policy)
}

resource "aws_iam_role" "parser" {
  name               = "${var.name_prefix}-import-parser"
  description        = "Parser jobs that read uploaded catalog files"
  assume_role_policy = jsonencode(local.pod_identity_trust_policies["parser"])

  tags = var.tags
}

resource "aws_iam_role_policy" "parser" {
  name   = "landing-bucket-read"
  role   = aws_iam_role.parser.id
  policy = jsonencode(local.parser_policy)
}
