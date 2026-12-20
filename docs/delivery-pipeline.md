# Delivery pipeline (not built)

The workflow in this repository checks a module and nothing else. It does not
plan or apply: there is no account, no root module and no state. This is the
pipeline that belongs in front of the module, with the reason for each part.

- **Remote state.** The S3 backend: one versioned and encrypted bucket, one
  state key per component and environment. State holds every resource ID and
  can hold secrets, so it lives neither on a laptop nor in Git. A key per
  component keeps a broken apply in one component away from the others.
- **State lock.** `use_lockfile = true`: the backend writes a lock object next
  to the state. The DynamoDB lock table is deprecated. A `concurrency` group
  per component makes a second run wait instead of failing on the lock.
- **Plan on the pull request.** With a role that can only read. The plan is
  shown in the pull request, so the reviewer approves the change to the
  infrastructure and not only the change to the code. Nothing that runs from a
  branch can write.
- **Plan again on main.** After the merge a new plan is written with `-out`
  and stored as an artifact. The pull request plan is never applied: another
  merge may have been applied in between, and Terraform invalidates a saved
  plan once a different plan has been applied to the same state. An empty plan
  ends the run here.
- **Approval.** The apply job names a protected environment with required
  reviewers that accepts only the main branch. The approver sees the plan that
  will run, not an earlier one.
- **Apply the artifact.** The apply job downloads the plan file and applies
  exactly that file. It does not plan a second time, so what was approved is
  what runs.
- **Credentials.** GitHub OIDC, no stored keys. The plan role reads. The apply
  role writes and trusts only tokens issued for the protected environment, and
  a job on a branch cannot get such a token.
- **Drift.** A nightly plan; a plan that is not empty opens a ticket.

What I would raise before building it:

- A plan file holds its values in clear text, secrets included. The artifact
  gets the shortest retention and the pipeline belongs in a private
  repository.
- On the GitHub Free, Pro and Team plans required reviewers exist for public
  repositories only, so a private repository needs a higher plan. Without it
  the fallback is an apply workflow that a person starts for a commit on main
  and that applies the plan saved for that commit. The four-eyes rule then
  rests on the pull request review.
- With two engineers the reviewer is always the other one. When one is away
  the other cannot get a second approval, so the break-glass path has to be
  decided, and logged when used, before it is needed.
