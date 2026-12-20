variable "name_prefix" {
  description = "Prefix of every resource name, for example \"catalog-prod\"."
  type        = string

  validation {
    # The bucket name adds "-landing-<12 digit account ID>" and must stay
    # within the 63 characters S3 allows; IAM role names allow 64.
    condition     = can(regex("^[a-z][a-z0-9-]{2,20}$", var.name_prefix))
    error_message = "name_prefix must be 3 to 21 characters: lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "eks_cluster_arn" {
  description = "ARN of the EKS cluster whose pods may assume the upload API and parser roles."
  type        = string

  validation {
    # The ARN and not the cluster name: names repeat across accounts and
    # Regions, so a name alone would let a same-named cluster in.
    condition     = can(regex("^arn:aws[a-z-]*:eks:[a-z0-9-]+:[0-9]{12}:cluster/.+$", var.eks_cluster_arn))
    error_message = "eks_cluster_arn must be a full EKS cluster ARN."
  }
}

variable "access_log_bucket_name" {
  description = "Name of an existing bucket in the same account and Region that receives the S3 server access logs of the landing bucket. It must already allow logging.s3.amazonaws.com to write and must not use Object Lock."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.access_log_bucket_name))
    error_message = "access_log_bucket_name must be a valid S3 bucket name."
  }
}

variable "workload_namespace" {
  description = "Kubernetes namespace of the upload API and the parser."
  type        = string
  default     = "catalog-import"
}

variable "upload_api_service_account" {
  description = "Kubernetes service account of the upload API, which signs the HTTPS upload URLs."
  type        = string
  default     = "upload-api"
}

variable "parser_service_account" {
  description = "Kubernetes service account of the parser jobs, which read the uploaded files."
  type        = string
  default     = "import-parser"
}

variable "object_lock_days" {
  description = "Days during which no one can delete or replace an accepted file version without the bypass permission."
  type        = number
  default     = 7

  validation {
    condition     = var.object_lock_days >= 1 && floor(var.object_lock_days) == var.object_lock_days
    error_message = "object_lock_days must be a whole number of days, at least 1."
  }
}

variable "raw_file_retention_days" {
  description = "Days after which an uploaded file expires. The expired version stays for object_lock_days more, so a raw file with personal data is due for removal after the sum of both: 35 days with the defaults. S3 removes expired objects asynchronously, so the removal itself can follow later."
  type        = number
  default     = 28

  validation {
    # S3 itself accepts a lock that outlasts the expiry. The check is a guard
    # against swapped values: locking a file for longer than it is wanted at
    # all is a mistake far more often than an intention.
    condition     = var.raw_file_retention_days >= var.object_lock_days && floor(var.raw_file_retention_days) == var.raw_file_retention_days
    error_message = "raw_file_retention_days must be a whole number of days, not shorter than object_lock_days."
  }
}

variable "parse_visibility_timeout_seconds" {
  description = "Seconds a file event stays hidden after a parser takes it. A parser that dies holds its file for this long, so the value is short and a working parser extends it (ChangeMessageVisibility) until it is done."
  type        = number
  default     = 120

  validation {
    # 43200 seconds (12 hours) is the SQS maximum.
    condition     = var.parse_visibility_timeout_seconds >= 60 && var.parse_visibility_timeout_seconds <= 43200
    error_message = "parse_visibility_timeout_seconds must be between 60 and 43200."
  }
}

variable "max_receive_count" {
  description = "Attempts to parse one file before its event moves to the dead-letter queue."
  type        = number
  default     = 5

  validation {
    condition     = var.max_receive_count >= 1 && var.max_receive_count <= 1000
    error_message = "max_receive_count must be between 1 and 1000."
  }
}

variable "tags" {
  description = "Tags for every resource that supports them."
  type        = map(string)
  default     = {}
}
