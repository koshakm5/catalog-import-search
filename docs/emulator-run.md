# Emulator run

What applying the module to two AWS emulators found, and how to repeat the
run. Nothing here needs an AWS account.

## What the run found

The mock tests were green while the bucket policy was wrong. To see the module
applied at least once, it was applied locally to two AWS emulators that
evaluate bucket policies: AWS Emulator 1.0.1341 and Floci 2.7.0 (with its
enforcement and TLS options on). Then files were uploaded with the AWS CLI.

An upload without encryption headers was refused by both. That is how AWS
Transfer Family writes to S3, so the bucket would have rejected every SFTP
file.

The cause: both encryption statements used `StringNotEqualsIfExists` in a Deny,
meant as "compare the header only if the request has one". The IAM guide says
about exactly this case that "the request is still denied even if the condition
key is not present". The policy now requires with `Null` that the header is
present before it compares it. A third statement closes the gap this opens: a
request for SSE-KMS that names no key would get the AWS managed key instead of
the bucket default. The test run
`uploads_without_encryption_headers_are_not_refused` keeps the rule in place.

With the fix, on both emulators:

| Request | Result |
|---|---|
| Upload without encryption headers | stored, encrypted with the landing key |
| Upload asking for SSE-S3 | refused |
| Upload asking for SSE-KMS without a key | refused |
| Upload asking for SSE-KMS with another existing key | refused |
| Upload asking for SSE-KMS with the landing key ARN | stored |
| Upload with a customer-provided key (SSE-C) | refused |
| Upload over plain HTTP (Floci only; AWS Emulator serves HTTPS only) | refused |
| Delete of a version inside its lock period | refused |
| Upload under `incoming/` | one event in the file queue |
| Upload outside `incoming/` | no event |
| `terraform plan` after apply | no changes |

A second run, on AWS Emulator only, destroyed the stack with one file in the
bucket. The bucket stayed, as `force_destroy = false` intends: S3 answered
with 409. The key did not: Terraform scheduled it for deletion, and reading
the file then failed with `KMSInvalidStateException`. KMS lets the deletion be
cancelled inside the 30-day window; until then nothing can be read. The guard
against this is listed in the README under "Left out".

These runs are not part of the workflow: the emulators are a tool for local
debugging. Floci applies the module as it is, and the section after this one
repeats its run. AWS Emulator needs a workaround in the provider configuration
for an open issue with AWS provider 6.23 and newer (aws/aws-emulator issue 56).

An emulator is not AWS either. Still open for a sandbox account: the supplier
session policy with the Transfer Family user name variable, the Pod Identity
trust conditions, whether Transfer Family works without `s3:GetBucketLocation`,
which the AWS example role includes, and whether a second SFTP upload under the
same file name is accepted while the first version is locked. The Transfer
Family guide says only that writing to a protected object "is not allowed".

## Repeating the run locally

Needs Docker, Terraform and the AWS CLI. No AWS account is involved.

Start Floci 2.7.0 with policy evaluation on. Without these options it accepts
every request and never looks at the bucket policy. With them it has to serve
HTTPS, because the bucket policy refuses plain HTTP.

```sh
docker run -d --name floci -p 127.0.0.1:4566:4566 \
  -e FLOCI_TLS_ENABLED=true \
  -e FLOCI_BASE_URL=https://localhost:4566 \
  -e FLOCI_SERVICES_IAM_ENFORCEMENT_ENABLED=true \
  -e FLOCI_SERVICES_S3_ENFORCE_AUTH=true \
  floci/floci@sha256:a1e100040c3930a17ac3cf475a26688bd9c11b87ddfed37a3064259312338687
```

In an empty directory outside this repository, fetch the certificate authority
that Floci generated at start:

```sh
curl -fsS --retry 10 --retry-all-errors http://localhost:4566/_floci/ca.pem -o floci-ca.pem
```

Save this next to it as `main.tf` and put the path of this repository into
`source`:

```hcl
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.75.0"
    }
  }
}

provider "aws" {
  region     = "eu-central-1"
  access_key = "test" # Floci accepts any value
  secret_key = "test"

  skip_credentials_validation = true # do not check the keys with STS
  skip_metadata_api_check     = true # do not look for keys in EC2 metadata
  skip_requesting_account_id  = true # do not ask AWS for the account ID
  s3_use_path_style           = true # localhost:4566/bucket, not bucket.localhost

  endpoints {
    iam = "https://localhost:4566"
    kms = "https://localhost:4566"
    s3  = "https://localhost:4566"
    sqs = "https://localhost:4566"
    sts = "https://localhost:4566"
  }
}

resource "aws_s3_bucket" "access_logs" {
  bucket = "catalog-local-access-logs"
}

module "intake" {
  source = "<path to this repository>/terraform/modules/intake_storage"

  name_prefix            = "catalog-local"
  eks_cluster_arn        = "arn:aws:eks:eu-central-1:000000000000:cluster/platform"
  access_log_bucket_name = aws_s3_bucket.access_logs.bucket
}
```

This is the real AWS provider. Only the addresses it sends its requests to are
different, and they are set here in the root module, so the module under test
is the same code that would run against AWS.

```sh
unset AWS_PROFILE AWS_SESSION_TOKEN   # keep real credentials away from the emulator
export AWS_CA_BUNDLE="$PWD/floci-ca.pem"
terraform init
terraform apply                       # 23 resources, about 80 seconds
```

Then try the rules with the AWS CLI:

```sh
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test
export AWS_DEFAULT_REGION=eu-central-1 AWS_ENDPOINT_URL=https://localhost:4566
bucket=catalog-local-landing-000000000000
echo "id;price" > a.csv

# Stored and encrypted with the landing key.
aws s3api put-object --bucket "$bucket" --key incoming/supplier-1/a.csv --body a.csv

# AccessDenied: the bucket policy refuses SSE-S3.
aws s3api put-object --bucket "$bucket" --key incoming/supplier-1/b.csv --body a.csv \
  --server-side-encryption AES256

# AccessDenied: the version is inside its lock period.
version=$(aws s3api list-object-versions --bucket "$bucket" \
  --prefix incoming/supplier-1/a.csv --query 'Versions[0].VersionId' --output text)
aws s3api delete-object --bucket "$bucket" --key incoming/supplier-1/a.csv \
  --version-id "$version"

# The test event S3 sends when a notification is set up, then one
# ObjectCreated event for a.csv.
queue=$(aws sqs get-queue-url --queue-name catalog-local-files --query QueueUrl --output text)
aws sqs receive-message --queue-url "$queue" --max-number-of-messages 10
```

To clean up, run `docker rm -f floci` and delete the directory. The emulated
resources live inside the container, so the state file describes nothing
after the container is removed.
