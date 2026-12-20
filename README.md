# Catalog import and search on AWS

Home assignment for a Senior Infrastructure Engineer role: a design for supplier
file import and article search on AWS, and one component of it as code.

| Path | What it is |
|---|---|
| [DESIGN.md](DESIGN.md) | Part 1: the design, within 1,500 words and one diagram |
| [terraform/modules/intake_storage](terraform/modules/intake_storage) | Part 2: file storage and its access rights, as a Terraform module with tests |
| [.github/workflows/checks.yml](.github/workflows/checks.yml) | The checks that run on every pull request |
| [docs/emulator-run.md](docs/emulator-run.md) | What applying the module to two AWS emulators found, and how to repeat it |
| [docs/delivery-pipeline.md](docs/delivery-pipeline.md) | The plan and apply pipeline that belongs in front of the module (not built) |

Nothing here is deployed and no cloud account is needed for any check.

## Part 2: why this component

The landing bucket carries the hardest requirement of the assignment, "no
accepted file may be lost", and it is the boundary where confidential supplier
data enters. So the module is small in resources and strict in rules.

| Requirement | How the module meets it |
|---|---|
| No accepted file may be lost | Versioning, a 7-day Object Lock on every version, `force_destroy` off. None of the three roles can delete a version, lift a lock or reconfigure the bucket. |
| Every file gets parsed | Each object under `incoming/` raises an event to an SQS queue that keeps it for 7 days. After 5 failed attempts the event moves to a dead-letter queue instead of disappearing, and stays there until 14 days after the upload. |
| Confidential data | Encryption with a dedicated KMS key. The bucket policy refuses plain HTTP, any other encryption mode and any other key. Customer-provided keys (SSE-C) are blocked in the bucket's encryption settings. Public access is blocked, ACLs are off, access logs go to a bucket the module does not own. |
| Least privilege | Three roles. Suppliers (SFTP) are confined to `incoming/<their user name>/` by a session policy. The upload API can write and abort uploads but cannot read a file back. The parser can read files and consume the queue, nothing else. |
| Personal data does not pile up | A raw file expires 35 days after upload (28 days as the current version, 7 more as an expired one). S3 removes expired objects asynchronously, so the removal itself can follow later. Unfinished multipart uploads are aborted after 2 days. |

The pod roles use EKS Pod Identity and are bound to one cluster ARN, one
namespace and one service account each.

## Running the checks

Versions used: Terraform 1.17.2, AWS provider 6.75.0, tflint 0.64.0 with the AWS
rule set 0.50.0, Trivy 0.76.2, gitleaks 8.30.1, actionlint 1.7.12.

```sh
cd terraform/modules/intake_storage
terraform fmt -check -recursive
terraform init -input=false -lockfile=readonly   # downloads the AWS provider once
terraform validate
terraform test                                   # 18 runs, mock provider, no credentials
tflint --init && tflint
cd ../../..

trivy config --exit-code 1 --skip-dirs '**/.terraform' .   # the security scan
gitleaks git --redact .                          # secrets in the history
actionlint                                       # the workflow itself
```

The lock file holds provider hashes for linux_amd64 and darwin_arm64. On another
platform, run `terraform providers lock -platform=<os>_<arch>` before `init`.

The workflow runs the same commands on every pull request and on every push to
`main`, plus a check that DESIGN.md stays within 1,500 words and one diagram.
Actions are pinned to a commit and container images to a digest.

Trivy reported one finding during the work: the bucket had no access log. It is
fixed in the module (`aws_s3_bucket_logging`), not suppressed.

## What the tests prove, and what they do not

`terraform test` runs against a mock provider. The tests decode the policies the
module attaches and assert on them: which actions each role holds, which
resources they reach, who may assume a role, what the bucket policy denies, and
which inputs the module refuses.

That proves what the module asks AWS for. It does not prove how AWS evaluates
it, and the next section shows a case where the difference mattered.

## What an integration run found

The mock tests were green while the bucket policy was wrong. Applied locally
to two AWS emulators that evaluate bucket policies, the bucket refused an
upload without encryption headers. That is how AWS Transfer Family writes to
S3, so it would have rejected every SFTP file. The policy is fixed, and the
test run `uploads_without_encryption_headers_are_not_refused` keeps the rule
in place.

[docs/emulator-run.md](docs/emulator-run.md) has the cause, the results on
both emulators after the fix, what is still open for a sandbox account, and
the steps to repeat the run. The run is not part of the workflow: the
emulators are a tool for local debugging.

## Assumptions

- No search cluster or GPU hardware is already paid for. If one is, the design
  keeps search there and builds only the import.
- The embedding model belongs to the product team. Infrastructure provides GPU
  capacity and queues. Vector size is assumed to be 384 dimensions, stored as
  bytes.
- "Searchable within 15 minutes" is measured from the moment S3 confirms the
  complete file.
- The 4 KB per article is taken as everything the search index stores for it,
  the vector included. PostgreSQL keeps the vector at full precision next to
  the document, so a row there is counted as up to 5.5 KB.
- Suppliers resend unchanged records, so about 200 GB of files arrive on a
  normal day although only 4M articles change.
- A parser handles about 2,000 records per second and an indexer fleet 5,000
  documents per second. Both are assumed and are the first things to measure.
  If the parser turns out slower, large line-based files are split by byte
  range and parsed in parallel.
- A parser that dies holds its file for the visibility timeout (2 minutes; a
  working parser keeps extending it), and the next parser starts the file
  again. For the largest files that breaks the 15 minutes. Splitting by byte
  range limits the repeat to one part.
- A file carries upserts: an article that is missing from a file is left
  alone, and deletions arrive as explicit records. Otherwise a truncated file
  would delete articles.
- An AWS organization with a separate log account exists or will be created.
- The application can move from Elasticsearch to OpenSearch. This needs a
  compatibility check of its queries.
- The cost table covers one production environment. A staging copy, an AWS
  support plan and taxes are not in it.
- A supplier's SFTP client uploads a file under its final name. Suppliers
  cannot rename or delete, so a client that uploads to a temporary name first
  (the WinSCP default above 100 KB) has to be reconfigured at onboarding.
- Supplier IDs have one fixed length, so that no ID is the beginning of
  another. S3 compares a list prefix as plain text, and the session policy
  allows the home prefix without the trailing slash, as the AWS example does.

## Left out, and what I would do next

In the code:

- The Transfer Family server and its users, the upload API and the root module
  with remote state that would call this module.
- Replication of the bucket to eu-west-1. It needs a second provider
  configuration and a destination bucket with its own key.
- The break-glass role that may bypass the lock for a GDPR erasure, and the
  alarm on its use.
- CloudTrail data events for the bucket and the log bucket itself.
- Replication of the access-log bucket to the log account. S3 delivers access
  logs only inside the same account and Region and not into a bucket with
  Object Lock.
- The roles of the KEDA operator, which reads the queue depth, and of the
  reconciliation job, which lists the bucket every 5 minutes and re-queues
  missed files.
- The parser itself. The module relies on five things in it: it deletes the
  `s3:TestEvent` message that S3 sends when the notification is saved,
  URL-decodes object keys, extends the visibility timeout while it works,
  tolerates duplicate and out-of-order events, and rejects an incomplete file.
  The last two need more than the parser:
  - Order. S3 orders events for one object key only. Two files of one supplier
    can be parsed in parallel or retried late, so the parser writes a record
    only if its file was uploaded later than the file that last wrote that row.
  - Incomplete files. Transfer Family can store the received part of an
    interrupted SFTP transfer as an object, and that object raises the same
    event as a complete file. A file cut exactly between two records cannot be
    told from a complete one by its content. Transfer Family knows the
    difference: it logs `PARTIAL_CLOSE` and sends the EventBridge event
    `SFTP Server File Upload Failed` with `PARTIAL_UPLOAD`. The next step is to
    start SFTP parsing from `SFTP Server File Upload Completed` instead of the
    S3 event, with SFTP and HTTPS uploads under separate prefixes.
- S3 Replication Time Control and an alarm on replication lag. Replication is
  asynchronous: with RTC AWS commits to 15 minutes for 99.9% of objects,
  without it the documentation names 24 to 48 hours and no commitment. Either
  way a file accepted minutes before the region is destroyed exists only in
  Frankfurt, and the supplier has to send it again.
- An organization policy that denies `kms:ScheduleKeyDeletion` for the landing
  key to everyone but the break-glass role, and an alarm on the call.
  `terraform destroy` cannot delete the bucket while it holds a file, but it
  does schedule the key for deletion, and from then on no file can be read
  until the deletion is cancelled (seen in an emulator run,
  [docs/emulator-run.md](docs/emulator-run.md)).
- Exclusive ownership of the roles' policies
  (`aws_iam_role_policies_exclusive`,
  `aws_iam_role_policy_attachments_exclusive`), so that a policy attached by
  hand is removed by the next apply.
- Automated update pull requests (Renovate) for the pinned actions, image
  digests, Terraform and the provider. Pinning without them means running old
  versions.
- A condition that limits reading from the bucket to requests through the VPC
  endpoint. Uploads cannot have it: suppliers send presigned requests from the
  internet.
- Kubernetes manifests for the parser (KEDA ScaledJob) and the Karpenter node
  pools. They are described in DESIGN.md only.
- The emulator run as a workflow job, and the same run in a real sandbox
  account for what an emulator cannot show (see
  [docs/emulator-run.md](docs/emulator-run.md)).

In the design:

- A load test with real queries: 100 searches per second while 2,000 changes
  per second are indexed, with 95% of the answers under 300 ms. Search sizing
  comes from AWS formulas and one assumed number (10 ms of CPU per shard and
  query), not from measurement.
- The delivery pipeline for Terraform.
  [docs/delivery-pipeline.md](docs/delivery-pipeline.md) describes it.
- Runbooks for each paging alert and for the peak night.

## Time spent

| Part | Time |
|---|---|
| Reading the assignment, numbers, choosing between options | 1 h |
| First version of DESIGN.md, the module, tests and workflow, with the emulator runs | 1 h |
| Line-by-line review of DESIGN.md | 1.25 h |
| Line-by-line review of the module, tests, workflow and README | 0.75 h |
| **Total** | **4 h** |

## How I used AI tools

I worked with Claude Code (Anthropic) for the whole assignment.

- It compared the assignment with my own experience and laid out options for
  each decision. I chose between them: a managed search service instead of
  Elasticsearch inside Kubernetes, SQS for files next to Kafka for changes, and
  one reserved GPU that is always on instead of scaling to zero. The last one
  comes from running GPU node groups myself: on-demand GPU capacity is not
  there when you need it.
- It looked up the AWS, KEDA, Karpenter and OpenSearch documentation and the
  Frankfurt prices, and did the arithmetic. I checked the numbers that carry the
  design.
- It drafted DESIGN.md, the module, the tests and the workflow, and ran the
  checks and the emulator runs locally. I reviewed every line and removed what
  I could not explain.
- Then I went through every file with it line by line and had each claim
  checked against the vendor documentation or a local run. That pass corrected
  the draft in about twenty places. Three examples: a bucket policy condition
  that would have refused every SFTP upload (found by the emulator run), a
  comment claiming that a parser can never see half a file (Transfer Family can
  store a partial object), and a test for dangerous rights that let two of them
  through (shown by giving a role that right on a copy).
- After the first push I had the repository reviewed independently and went
  through the findings with Claude Code, each one checked against the AWS
  documentation or an emulator run. Corrected: the scope of "RPO 0", the
  missing search load numbers, disk for a second index generation, the
  database disk and the queue's visibility timeout. Listed under "Left out":
  everything that needs more code, such as the completion signal for SFTP
  uploads.
