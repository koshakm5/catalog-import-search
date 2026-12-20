terraform {
  # Patch releases only: the checks in CI run on 1.17.2, and the tests use
  # mock providers (1.7) and validation across variables (1.9).
  required_version = "~> 1.17.0"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # The lock file pins the exact build; this constraint only says which
      # major line the resource arguments in this module were written against.
      version = "~> 6.75"
    }
  }
}
