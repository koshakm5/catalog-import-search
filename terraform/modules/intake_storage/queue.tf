# One event per uploaded file. A queue and not a Kafka topic: a file is a long
# job that needs its own retry and its own dead-letter handling, and SQS hides
# a message while one parser works on it and returns it if that parser dies.

resource "aws_sqs_queue" "files_dlq" {
  name = "${var.name_prefix}-files-dlq"

  # The SQS maximum (14 days), and longer than the file queue on purpose: a
  # message keeps its original timestamp when it moves here, so a file that
  # failed every attempt still has at least a week to wait for a person.
  message_retention_seconds = 1209600

  # The messages hold bucket and key names, not file content, so the key that
  # SQS manages is enough. The customer key would only add a key policy grant
  # for the S3 service with nothing gained.
  sqs_managed_sse_enabled = true

  tags = var.tags
}

resource "aws_sqs_queue" "files" {
  name = "${var.name_prefix}-files"

  # Short on purpose: a parser that dies holds its file for this long before
  # another one may take it. A working parser keeps extending the timeout,
  # which is what its ChangeMessageVisibility right is for.
  visibility_timeout_seconds = var.parse_visibility_timeout_seconds

  # Seven days: long enough for every parser to be down over a long weekend,
  # and half of what the dead-letter queue keeps (see there). An event that
  # expires in a longer outage is re-queued by the reconciliation job that
  # compares bucket and file ledger (DESIGN.md, section 5).
  message_retention_seconds = 604800

  # Long polling: an idle parser waits on one open request instead of paying
  # for empty responses.
  receive_wait_time_seconds = 20

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.files_dlq.arn
    maxReceiveCount     = var.max_receive_count
  })

  sqs_managed_sse_enabled = true

  tags = var.tags
}

resource "aws_sqs_queue_redrive_allow_policy" "files_dlq" {
  queue_url = aws_sqs_queue.files_dlq.id

  # Only the file queue may use this dead-letter queue, so an alert on its
  # depth always means "a supplier file could not be parsed".
  redrive_allow_policy = jsonencode({
    redrivePermission = "byQueue"
    sourceQueueArns   = [aws_sqs_queue.files.arn]
  })
}

resource "aws_sqs_queue_policy" "files" {
  queue_url = aws_sqs_queue.files.id
  policy    = jsonencode(local.queue_policy)
}

resource "aws_s3_bucket_notification" "landing" {
  bucket = aws_s3_bucket.landing.id

  queue {
    id        = "file-accepted"
    queue_arn = aws_sqs_queue.files.arn

    # ObjectCreated:* covers a single PUT and the completion of a multipart
    # upload, whichever one a transfer uses. A multipart upload in progress
    # raises no event. An interrupted SFTP transfer can still leave the part
    # that arrived as an object, so the parser has to reject incomplete files.
    events        = ["s3:ObjectCreated:*"]
    filter_prefix = "${local.incoming_prefix}/"
  }

  # S3 sends a test message when the notification is saved and rejects the
  # configuration if the queue does not yet let it in.
  depends_on = [aws_sqs_queue_policy.files]
}
