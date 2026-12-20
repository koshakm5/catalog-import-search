output "bucket_name" {
  description = "Name of the landing bucket."
  value       = aws_s3_bucket.landing.bucket
}

output "bucket_arn" {
  description = "ARN of the landing bucket."
  value       = aws_s3_bucket.landing.arn
}

output "incoming_prefix" {
  description = "Key prefix under which each supplier has its own folder named after its supplier ID."
  value       = local.incoming_prefix
}

output "kms_key_arn" {
  description = "ARN of the key that encrypts the uploaded files."
  value       = aws_kms_key.landing.arn
}

output "files_queue_url" {
  description = "URL of the queue that receives one event per uploaded file. The parser and its autoscaler read it."
  value       = aws_sqs_queue.files.url
}

output "files_queue_arn" {
  description = "ARN of the file event queue."
  value       = aws_sqs_queue.files.arn
}

output "files_dlq_arn" {
  description = "ARN of the dead-letter queue. Alert when it holds any message."
  value       = aws_sqs_queue.files_dlq.arn
}

output "supplier_role_arn" {
  description = "Role to set on every Transfer Family user."
  value       = aws_iam_role.supplier.arn
}

output "supplier_session_policy_json" {
  description = "Session policy to set on every Transfer Family user. It limits the user to the folder named after its user name."
  value       = jsonencode(local.supplier_session_policy)
}

output "upload_api_role_arn" {
  description = "Role for the EKS Pod Identity association of the upload API service account."
  value       = aws_iam_role.upload_api.arn
}

output "parser_role_arn" {
  description = "Role for the EKS Pod Identity association of the parser service account."
  value       = aws_iam_role.parser.arn
}
