# Terraform language rules: naming, documented and typed variables and
# outputs, unused declarations, standard module layout.
plugin "terraform" {
  enabled = true
  preset  = "all"
}

# AWS rules: invalid argument values and deprecated arguments that
# `terraform validate` accepts and the AWS API would refuse.
plugin "aws" {
  enabled = true
  version = "0.50.0"
  source  = "github.com/terraform-linters/tflint-ruleset-aws"
}
