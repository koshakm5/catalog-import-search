# Unit tests for the landing bucket and its access rules.
#
# They run against a mock provider: no AWS account, no network, nothing is
# created. They prove what the module asks AWS for. They do not prove how AWS
# evaluates it; that needs an integration run in a real sandbox account.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "111122223333"
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition = "aws"
    }
  }
}

# The mock provider fills computed attributes with random strings. The ARNs
# that policies point at get fixed values, so an assertion can tell the file
# queue from the dead-letter queue.
override_resource {
  target = aws_s3_bucket.landing
  values = {
    arn = "arn:aws:s3:::catalog-test-landing-111122223333"
  }
}

override_resource {
  target = aws_kms_key.landing
  values = {
    arn = "arn:aws:kms:eu-central-1:111122223333:key/11111111-2222-3333-4444-555555555555"
  }
}

override_resource {
  target = aws_sqs_queue.files
  values = {
    arn = "arn:aws:sqs:eu-central-1:111122223333:catalog-test-files"
  }
}

override_resource {
  target = aws_sqs_queue.files_dlq
  values = {
    arn = "arn:aws:sqs:eu-central-1:111122223333:catalog-test-files-dlq"
  }
}

variables {
  name_prefix            = "catalog-test"
  eks_cluster_arn        = "arn:aws:eks:eu-central-1:111122223333:cluster/platform"
  access_log_bucket_name = "central-access-logs-111122223333"
}

# -----------------------------------------------------------------------------
# No accepted file may be lost
# -----------------------------------------------------------------------------

run "accepted_file_versions_are_kept_and_locked" {
  command = apply

  assert {
    condition     = one(aws_s3_bucket_versioning.landing.versioning_configuration).status == "Enabled"
    error_message = "Versioning must be on: without it a second upload to the same key replaces an accepted file."
  }

  assert {
    condition     = aws_s3_bucket.landing.object_lock_enabled
    error_message = "Object Lock must be enabled when the bucket is created."
  }

  assert {
    condition     = one(one(aws_s3_bucket_object_lock_configuration.landing.rule).default_retention).mode == "GOVERNANCE"
    error_message = "The lock must be GOVERNANCE so that a GDPR erasure stays possible for a privileged role."
  }

  assert {
    condition     = one(one(aws_s3_bucket_object_lock_configuration.landing.rule).default_retention).days == var.object_lock_days
    error_message = "The default lock period must follow object_lock_days."
  }

  assert {
    condition     = aws_s3_bucket.landing.force_destroy == false
    error_message = "Terraform must not be able to empty the bucket in order to delete it."
  }
}

run "no_intake_role_can_delete_a_file_or_lift_its_lock" {
  command = apply

  assert {
    # A list of what is allowed and not of what is forbidden: an action that
    # nobody thought of is refused too, and a new right for a role has to be
    # added here as well, which puts it in front of a reviewer twice.
    condition = alltrue([
      for action in flatten([
        for policy in [
          aws_iam_role_policy.supplier.policy,
          aws_iam_role_policy.upload_api.policy,
          aws_iam_role_policy.parser.policy,
          output.supplier_session_policy_json,
        ] : [for statement in jsondecode(policy).Statement : statement.Action]
        ]) : contains([
        "s3:ListBucket",
        "s3:PutObject",
        "s3:GetObject",
        "s3:GetObjectVersion",
        "s3:AbortMultipartUpload",
        "s3:ListMultipartUploadParts",
        "kms:GenerateDataKey",
        "kms:Decrypt",
        "sqs:ReceiveMessage",
        "sqs:DeleteMessage",
        "sqs:ChangeMessageVisibility",
      ], action)
    ])
    error_message = "Suppliers, the upload API and the parser must hold no action outside this list: none of them deletes a version, changes a lock or reconfigures the bucket."
  }
}

run "file_events_wait_for_a_parser_and_failures_are_kept" {
  command = apply

  assert {
    condition     = one(aws_s3_bucket_notification.landing.queue).queue_arn == aws_sqs_queue.files.arn
    error_message = "The bucket must send its events to the file queue."
  }

  assert {
    condition     = contains(one(aws_s3_bucket_notification.landing.queue).events, "s3:ObjectCreated:*")
    error_message = "Every way of creating an object must raise an event, including the completion of a multipart upload."
  }

  assert {
    condition     = one(aws_s3_bucket_notification.landing.queue).filter_prefix == "incoming/"
    error_message = "Only uploads under incoming/ are supplier files."
  }

  assert {
    condition     = aws_sqs_queue.files.message_retention_seconds == 604800 && aws_sqs_queue.files_dlq.message_retention_seconds == 1209600
    error_message = "The dead-letter queue must keep an event a week longer than the file queue: a message keeps its original timestamp when it moves."
  }

  assert {
    condition     = aws_sqs_queue.files.visibility_timeout_seconds <= 300
    error_message = "A dead parser must not hold a file for more than five minutes: a change has to be searchable within 15."
  }

  assert {
    condition     = jsondecode(aws_sqs_queue.files.redrive_policy).deadLetterTargetArn == aws_sqs_queue.files_dlq.arn
    error_message = "A file that cannot be parsed must move to the dead-letter queue, not disappear."
  }

  assert {
    condition     = jsondecode(aws_sqs_queue.files.redrive_policy).maxReceiveCount == var.max_receive_count
    error_message = "The number of parse attempts must follow max_receive_count."
  }

  assert {
    condition     = jsondecode(aws_sqs_queue_redrive_allow_policy.files_dlq.redrive_allow_policy).sourceQueueArns == [aws_sqs_queue.files.arn]
    error_message = "Only the file queue may use the dead-letter queue."
  }
}

# -----------------------------------------------------------------------------
# Confidential data
# -----------------------------------------------------------------------------

run "bucket_is_private_and_encrypted_with_the_landing_key" {
  command = apply

  assert {
    condition = alltrue([
      aws_s3_bucket_public_access_block.landing.block_public_acls,
      aws_s3_bucket_public_access_block.landing.block_public_policy,
      aws_s3_bucket_public_access_block.landing.ignore_public_acls,
      aws_s3_bucket_public_access_block.landing.restrict_public_buckets,
    ])
    error_message = "All four public access blocks must be on."
  }

  assert {
    condition     = one(aws_s3_bucket_ownership_controls.landing.rule).object_ownership == "BucketOwnerEnforced"
    error_message = "ACLs must be off."
  }

  assert {
    condition = alltrue([
      for rule in aws_s3_bucket_server_side_encryption_configuration.landing.rule :
      rule.bucket_key_enabled && one(rule.apply_server_side_encryption_by_default).sse_algorithm == "aws:kms" && one(rule.apply_server_side_encryption_by_default).kms_master_key_id == aws_kms_key.landing.arn
    ])
    error_message = "Default encryption must be SSE-KMS with the landing key and a bucket key."
  }

  assert {
    condition = alltrue([
      for rule in aws_s3_bucket_server_side_encryption_configuration.landing.rule :
      contains(rule.blocked_encryption_types, "SSE-C")
    ])
    error_message = "Uploads encrypted with a key that only the uploader holds (SSE-C) must be blocked."
  }

  assert {
    condition     = aws_kms_key.landing.enable_key_rotation
    error_message = "Key rotation must be on."
  }
}

run "access_to_files_is_logged_outside_the_landing_bucket" {
  command = apply

  assert {
    condition     = aws_s3_bucket_logging.landing.target_bucket == var.access_log_bucket_name
    error_message = "Server access logs must go to the central log bucket."
  }

  assert {
    condition     = aws_s3_bucket_logging.landing.target_bucket != aws_s3_bucket.landing.bucket
    error_message = "The landing bucket must not keep its own access log."
  }
}

run "bucket_policy_only_denies" {
  command = apply

  assert {
    condition     = alltrue([for statement in jsondecode(aws_s3_bucket_policy.landing.policy).Statement : statement.Effect == "Deny"])
    error_message = "The bucket policy must not grant anything: access comes from the three roles only."
  }

  assert {
    condition = anytrue([
      for statement in jsondecode(aws_s3_bucket_policy.landing.policy).Statement :
      statement.Action == ["s3:*"] && try(statement.Condition.Bool["aws:SecureTransport"], "") == "false" && length(statement.Resource) == 2
    ])
    error_message = "The bucket policy must refuse every request without TLS, for the bucket and for its objects."
  }

  assert {
    condition = anytrue([
      for statement in jsondecode(aws_s3_bucket_policy.landing.policy).Statement :
      try(statement.Condition.StringNotEquals["s3:x-amz-server-side-encryption-aws-kms-key-id"], "") == aws_kms_key.landing.arn
    ])
    error_message = "The bucket policy must refuse an upload that names another KMS key."
  }

  assert {
    condition = anytrue([
      for statement in jsondecode(aws_s3_bucket_policy.landing.policy).Statement :
      try(statement.Condition.StringNotEquals["s3:x-amz-server-side-encryption"], "") == "aws:kms"
    ])
    error_message = "The bucket policy must refuse an upload that asks for another encryption mode."
  }

  assert {
    condition = anytrue([
      for statement in jsondecode(aws_s3_bucket_policy.landing.policy).Statement :
      try(statement.Condition.Null["s3:x-amz-server-side-encryption"], "") == "false" && try(statement.Condition.Null["s3:x-amz-server-side-encryption-aws-kms-key-id"], "") == "true"
    ])
    error_message = "The bucket policy must refuse an upload that asks for SSE-KMS without naming a key: S3 would use the AWS managed key."
  }
}

run "uploads_without_encryption_headers_are_not_refused" {
  command = apply

  # SFTP uploads through Transfer Family carry no encryption header and rely
  # on the bucket default. A negated operator in a Deny is true when the key
  # is absent, so a statement that compares a header must also require that
  # the request carries it. Otherwise every SFTP upload is refused.
  assert {
    condition = alltrue([
      for statement in jsondecode(aws_s3_bucket_policy.landing.policy).Statement : alltrue([
        for key in keys(try(statement.Condition.StringNotEquals, {})) :
        try(statement.Condition.Null[key], "") == "false"
      ])
    ])
    error_message = "A deny that compares an encryption header must apply only to requests that carry that header."
  }

  assert {
    condition = alltrue([
      for statement in jsondecode(aws_s3_bucket_policy.landing.policy).Statement :
      length([for operator in keys(statement.Condition) : operator if endswith(operator, "IfExists")]) == 0
    ])
    error_message = "IfExists does not help here: on a negated operator in a Deny the request is still denied when the key is absent."
  }
}

run "raw_files_expire" {
  command = apply

  assert {
    condition     = one(one(aws_s3_bucket_lifecycle_configuration.landing.rule).expiration).days == var.raw_file_retention_days
    error_message = "Uploaded files must expire after raw_file_retention_days."
  }

  assert {
    condition     = one(one(aws_s3_bucket_lifecycle_configuration.landing.rule).noncurrent_version_expiration).noncurrent_days == var.object_lock_days
    error_message = "An old version must be removed as soon as its lock has ended."
  }

  assert {
    condition     = one(one(aws_s3_bucket_lifecycle_configuration.landing.rule).abort_incomplete_multipart_upload).days_after_initiation == 2
    error_message = "Unfinished multipart uploads must be cleaned up."
  }
}

# -----------------------------------------------------------------------------
# Access rights: who can do what
# -----------------------------------------------------------------------------

run "only_suppliers_and_the_upload_api_can_write" {
  command = apply

  assert {
    condition     = contains(flatten([for statement in jsondecode(aws_iam_role_policy.supplier.policy).Statement : statement.Action]), "s3:PutObject")
    error_message = "The supplier role must be able to upload."
  }

  assert {
    condition     = contains(flatten([for statement in jsondecode(aws_iam_role_policy.upload_api.policy).Statement : statement.Action]), "s3:PutObject")
    error_message = "The upload API role must be able to sign uploads."
  }

  assert {
    condition = alltrue([
      for action in flatten([for statement in jsondecode(aws_iam_role_policy.parser.policy).Statement : statement.Action]) :
      !can(regex("^s3:(Put|Abort)", action))
    ])
    error_message = "The parser role must not write to the bucket."
  }
}

run "upload_api_cannot_read_files_back" {
  command = apply

  assert {
    condition = alltrue([
      for action in flatten([for statement in jsondecode(aws_iam_role_policy.upload_api.policy).Statement : statement.Action]) :
      !startswith(action, "s3:Get")
    ])
    error_message = "A leaked presigned URL or a compromised upload API must not expose supplier files."
  }
}

run "roles_reach_only_the_incoming_prefix_the_landing_key_and_the_file_queue" {
  command = apply

  assert {
    condition = alltrue([
      for resource in flatten([
        for policy in [
          aws_iam_role_policy.supplier.policy,
          aws_iam_role_policy.upload_api.policy,
          aws_iam_role_policy.parser.policy,
        ] : [for statement in jsondecode(policy).Statement : statement.Resource]
        ]) : contains([
        aws_s3_bucket.landing.arn,
        "${aws_s3_bucket.landing.arn}/incoming/*",
        aws_kms_key.landing.arn,
        aws_sqs_queue.files.arn,
      ], resource)
    ])
    error_message = "No role policy may name a resource outside the landing bucket, its key and the file queue, and none may use a wildcard resource."
  }
}

run "supplier_session_policy_confines_a_supplier_to_its_own_folder" {
  command = apply

  assert {
    condition = alltrue([
      for statement in jsondecode(output.supplier_session_policy_json).Statement :
      statement.Resource == ["${aws_s3_bucket.landing.arn}/incoming/$${transfer:UserName}/*"]
      if anytrue([for action in statement.Action : can(regex("^s3:(Put|Get)Object", action))])
    ])
    error_message = "Object actions of a supplier must be limited to incoming/<its user name>/."
  }

  assert {
    condition = alltrue([
      for statement in jsondecode(output.supplier_session_policy_json).Statement :
      alltrue([for prefix in statement.Condition.StringLike["s3:prefix"] : startswith(prefix, "incoming/$${transfer:UserName}")])
      if contains(statement.Action, "s3:ListBucket")
    ])
    error_message = "A supplier must only be able to list its own folder."
  }

  assert {
    # A session policy narrows the role and grants nothing by itself. If the
    # two action sets drift apart, a supplier silently loses an action (the
    # key, for example) or the session policy names one the role never had.
    condition     = toset(flatten([for statement in jsondecode(output.supplier_session_policy_json).Statement : statement.Action])) == toset(flatten([for statement in jsondecode(aws_iam_role_policy.supplier.policy).Statement : statement.Action]))
    error_message = "The session policy and the supplier role policy must name the same actions."
  }
}

run "parser_takes_events_only_from_the_file_queue" {
  command = apply

  assert {
    condition = alltrue([
      for statement in jsondecode(aws_iam_role_policy.parser.policy).Statement :
      statement.Resource == [aws_sqs_queue.files.arn]
      if anytrue([for action in statement.Action : startswith(action, "sqs:")])
    ])
    error_message = "The parser must not reach any other queue."
  }
}

run "queue_accepts_events_only_from_the_landing_bucket" {
  command = apply

  assert {
    condition     = length(jsondecode(aws_sqs_queue_policy.files.policy).Statement) == 1
    error_message = "The queue policy must hold exactly one statement."
  }

  assert {
    condition = alltrue([
      for statement in jsondecode(aws_sqs_queue_policy.files.policy).Statement :
      statement.Principal == { Service = "s3.amazonaws.com" } && statement.Action == ["sqs:SendMessage"] && statement.Condition.ArnEquals["aws:SourceArn"] == aws_s3_bucket.landing.arn && statement.Condition.StringEquals["aws:SourceAccount"] == "111122223333"
    ])
    error_message = "Only the landing bucket of this account may send to the file queue."
  }
}

run "each_role_can_be_assumed_by_one_caller_only" {
  command = apply

  assert {
    condition = alltrue([
      for statement in jsondecode(aws_iam_role.supplier.assume_role_policy).Statement :
      statement.Principal == { Service = "transfer.amazonaws.com" } && statement.Condition.StringEquals["aws:SourceAccount"] == "111122223333" && statement.Condition.ArnLike["aws:SourceArn"] == "arn:aws:transfer:*:111122223333:user/*"
    ])
    error_message = "The supplier role must be limited to Transfer Family users of this account."
  }

  assert {
    condition = alltrue([
      for statement in jsondecode(aws_iam_role.upload_api.assume_role_policy).Statement :
      statement.Principal == { Service = "pods.eks.amazonaws.com" } &&
      statement.Condition.StringEquals == {
        "aws:RequestTag/eks-cluster-arn"            = var.eks_cluster_arn
        "aws:RequestTag/kubernetes-namespace"       = var.workload_namespace
        "aws:RequestTag/kubernetes-service-account" = var.upload_api_service_account
      }
    ])
    error_message = "The upload API role must be limited to its own cluster, namespace and service account."
  }

  assert {
    condition = alltrue([
      for statement in jsondecode(aws_iam_role.parser.assume_role_policy).Statement :
      statement.Principal == { Service = "pods.eks.amazonaws.com" } &&
      statement.Condition.StringEquals == {
        "aws:RequestTag/eks-cluster-arn"            = var.eks_cluster_arn
        "aws:RequestTag/kubernetes-namespace"       = var.workload_namespace
        "aws:RequestTag/kubernetes-service-account" = var.parser_service_account
      }
    ])
    error_message = "The parser role must be limited to its own cluster, namespace and service account."
  }

  assert {
    # Pod Identity passes cluster, namespace and service account as session
    # tags. Without sts:TagSession the role cannot be assumed at all.
    condition = alltrue([
      for role in [aws_iam_role.upload_api, aws_iam_role.parser] : alltrue([
        for statement in jsondecode(role.assume_role_policy).Statement :
        statement.Action == ["sts:AssumeRole", "sts:TagSession"]
      ])
    ])
    error_message = "A Pod Identity trust policy must allow sts:TagSession next to sts:AssumeRole."
  }
}

# -----------------------------------------------------------------------------
# Inputs that must be refused
# -----------------------------------------------------------------------------

run "retention_shorter_than_the_lock_is_refused" {
  command = plan

  variables {
    object_lock_days        = 30
    raw_file_retention_days = 7
  }

  expect_failures = [var.raw_file_retention_days]
}

run "cluster_name_instead_of_cluster_arn_is_refused" {
  command = plan

  variables {
    eks_cluster_arn = "platform"
  }

  expect_failures = [var.eks_cluster_arn]
}

run "name_prefix_that_breaks_the_bucket_name_is_refused" {
  command = plan

  variables {
    name_prefix = "Catalog_Prod"
  }

  expect_failures = [var.name_prefix]
}
