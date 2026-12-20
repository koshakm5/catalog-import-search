# Every policy is a plain object here and is encoded where it is attached.
# That keeps each statement readable in a plan and lets the tests decode the
# attached policy and assert on single statements without an AWS account.

locals {
  bucket_arn   = aws_s3_bucket.landing.arn
  incoming_arn = "${aws_s3_bucket.landing.arn}/${local.incoming_prefix}/*"

  # ---------------------------------------------------------------------------
  # Resource policies
  # ---------------------------------------------------------------------------

  key_policy = {
    Version = "2012-10-17"
    Statement = [
      {
        # Hands the decision to IAM: without this statement the role policies
        # below could not grant any use of the key. It names the account, not
        # a person, so nobody gets access by this statement alone.
        Sid       = "IamPoliciesDecide"
        Effect    = "Allow"
        Principal = { AWS = "arn:${local.partition}:iam::${local.account_id}:root" }
        Action    = ["kms:*"]
        Resource  = ["*"]
      },
    ]
  }

  bucket_policy = {
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyPlainHttp"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:*"]
        Resource  = [local.bucket_arn, "${local.bucket_arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
      {
        # An upload that asks for SSE-S3 would bypass the key, and with it the
        # KMS audit trail and the option to revoke access by disabling the key.
        #
        # The Null test limits the deny to requests that carry the header.
        # SFTP uploads through Transfer Family and plain presigned PUTs carry
        # none and get the bucket default, which is the landing key. Without
        # the Null test they would all be refused: a negated operator in a
        # Deny, with or without IfExists, is true when the key is absent.
        Sid       = "DenyOtherEncryptionMode"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:PutObject"]
        Resource  = ["${local.bucket_arn}/*"]
        Condition = {
          Null            = { "s3:x-amz-server-side-encryption" = "false" }
          StringNotEquals = { "s3:x-amz-server-side-encryption" = "aws:kms" }
        }
      },
      {
        # The header has to carry the key ARN. A request that names the right
        # key by its ID or alias is refused as well.
        Sid       = "DenyForeignEncryptionKey"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:PutObject"]
        Resource  = ["${local.bucket_arn}/*"]
        Condition = {
          Null            = { "s3:x-amz-server-side-encryption-aws-kms-key-id" = "false" }
          StringNotEquals = { "s3:x-amz-server-side-encryption-aws-kms-key-id" = aws_kms_key.landing.arn }
        }
      },
      {
        # A request that asks for SSE-KMS and names no key does not get the
        # bucket default: S3 encrypts it with the AWS managed key of the
        # account, which the two statements above would let through.
        Sid       = "DenyKmsWithoutKey"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:PutObject"]
        Resource  = ["${local.bucket_arn}/*"]
        Condition = {
          Null = {
            "s3:x-amz-server-side-encryption"                = "false"
            "s3:x-amz-server-side-encryption-aws-kms-key-id" = "true"
          }
        }
      },
    ]
  }

  queue_policy = {
    Version = "2012-10-17"
    Statement = [
      {
        # The S3 service is shared by every AWS customer. The two conditions
        # tie the permission to this bucket in this account, so no other
        # bucket can put events into the queue.
        Sid       = "LandingBucketSendsFileEvents"
        Effect    = "Allow"
        Principal = { Service = "s3.amazonaws.com" }
        Action    = ["sqs:SendMessage"]
        Resource  = [aws_sqs_queue.files.arn]
        Condition = {
          ArnEquals    = { "aws:SourceArn" = local.bucket_arn }
          StringEquals = { "aws:SourceAccount" = local.account_id }
        }
      },
    ]
  }

  # ---------------------------------------------------------------------------
  # Supplier over SFTP (AWS Transfer Family)
  # ---------------------------------------------------------------------------

  # The role is shared by all suppliers and reaches the whole incoming/ prefix.
  # Transfer Family policy variables do not work in a role policy, so the
  # per-supplier limit is the session policy below, attached to each user.
  supplier_policy = {
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ListIncoming"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = [local.bucket_arn]
      },
      {
        # GetObject is here for HeadObject, which SFTP clients call to confirm
        # an upload. No delete action: a supplier cannot withdraw a file that
        # was accepted, and a second upload only adds a version.
        Sid      = "WriteAndConfirmUploads"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:GetObject"]
        Resource = [local.incoming_arn]
      },
      {
        # Decrypt as well as GenerateDataKey: a multipart upload to a bucket
        # with SSE-KMS reads back its own parts to complete.
        Sid      = "UseLandingKey"
        Effect   = "Allow"
        Action   = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource = [aws_kms_key.landing.arn]
      },
    ]
  }

  # Attached to every Transfer Family user by the supplier onboarding tool.
  # A session policy can only narrow the role, so it repeats the key statement:
  # anything it leaves out is denied. The Transfer Family user name is the
  # supplier ID, which makes the prefix follow the login.
  supplier_session_policy = {
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ListOwnPrefix"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = [local.bucket_arn]
        Condition = {
          StringLike = {
            # The first value has no trailing slash, as in the AWS example
            # session policy. S3 compares a list prefix as plain text, so it
            # also matches a longer supplier ID that starts the same way
            # ("supplier-1" and "supplier-10"): key names only, the object
            # statement below keeps the slash. Supplier IDs of one fixed
            # length rule this out.
            "s3:prefix" = [
              "${local.incoming_prefix}/$${transfer:UserName}",
              "${local.incoming_prefix}/$${transfer:UserName}/*",
            ]
          }
        }
      },
      {
        Sid      = "WriteAndConfirmOwnUploads"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:GetObject"]
        Resource = ["${local.bucket_arn}/${local.incoming_prefix}/$${transfer:UserName}/*"]
      },
      {
        Sid      = "UseLandingKey"
        Effect   = "Allow"
        Action   = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource = [aws_kms_key.landing.arn]
      },
    ]
  }

  # ---------------------------------------------------------------------------
  # Supplier over HTTPS (upload API signs URLs)
  # ---------------------------------------------------------------------------

  # A presigned URL carries the permissions of the role that signed it and is
  # valid for one object key. The API chooses the key, so the per-supplier
  # limit for HTTPS lives in the API. The role cannot read a file back.
  upload_api_policy = {
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "SignUploads"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
        Resource = [local.incoming_arn]
      },
      {
        Sid      = "UseLandingKey"
        Effect   = "Allow"
        Action   = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource = [aws_kms_key.landing.arn]
      },
    ]
  }

  # ---------------------------------------------------------------------------
  # Parser jobs
  # ---------------------------------------------------------------------------

  parser_policy = {
    Version = "2012-10-17"
    Statement = [
      {
        # GetObjectVersion: the file event names an exact version, and the
        # parser reads that one even if the supplier uploaded again meanwhile.
        Sid      = "ReadUploadedFiles"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:GetObjectVersion"]
        Resource = [local.incoming_arn]
      },
      {
        Sid      = "DecryptUploadedFiles"
        Effect   = "Allow"
        Action   = ["kms:Decrypt"]
        Resource = [aws_kms_key.landing.arn]
      },
      {
        # ChangeMessageVisibility lets a parser keep a 5 GB file to itself for
        # longer than the queue default while it is still working on it.
        Sid      = "TakeFileEvents"
        Effect   = "Allow"
        Action   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility"]
        Resource = [aws_sqs_queue.files.arn]
      },
    ]
  }

  # ---------------------------------------------------------------------------
  # Trust policies
  # ---------------------------------------------------------------------------

  transfer_trust_policy = {
    Version = "2012-10-17"
    Statement = [
      {
        # Transfer Family is one service for all AWS customers. The conditions
        # stop another account's server from using this role.
        Sid       = "TransferFamilyUsersOfThisAccount"
        Effect    = "Allow"
        Principal = { Service = "transfer.amazonaws.com" }
        Action    = ["sts:AssumeRole"]
        Condition = {
          StringEquals = { "aws:SourceAccount" = local.account_id }
          ArnLike      = { "aws:SourceArn" = "arn:${local.partition}:transfer:*:${local.account_id}:user/*" }
        }
      },
    ]
  }

  # EKS Pod Identity tags each session with the cluster, namespace and service
  # account of the pod. Without the conditions any Pod Identity association in
  # the account could hand this role to any pod. One role per service account:
  # a shared role with a list of accounts would allow every combination.
  pod_identity_trust_policies = {
    for name, service_account in {
      upload_api = var.upload_api_service_account
      parser     = var.parser_service_account
      } : name => {
      Version = "2012-10-17"
      Statement = [
        {
          Sid       = "PodsOfOneServiceAccount"
          Effect    = "Allow"
          Principal = { Service = "pods.eks.amazonaws.com" }
          Action    = ["sts:AssumeRole", "sts:TagSession"]
          Condition = {
            StringEquals = {
              "aws:RequestTag/eks-cluster-arn"            = var.eks_cluster_arn
              "aws:RequestTag/kubernetes-namespace"       = var.workload_namespace
              "aws:RequestTag/kubernetes-service-account" = service_account
            }
          }
        },
      ]
    }
  }
}
