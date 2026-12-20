# Example values for this Terraform configuration. Copy it outside the repository (or to a name the .gitignore
# excludes), fill in your account's values and pass it with -var-file.
aws_profile         = "<aws-cli-profile>"       # or null for the default credential chain
allowed_account_ids = ["<12-digit account id>"]
az_ids              = ["use1-az1", "use1-az2", "use1-az4"]   # zone IDs, not names (SETUP.md §4)

tags = {
  bench = "durable-exec"
}

# IAM principals that also get cluster-admin access (e.g. your SSO admin role)
cluster_admin_principal_arns = []

results_bucket          = "<results-bucket-name>"
restate_snapshot_bucket = "<restate-snapshot-bucket-name>"

# Systems under test: stack -> storage profile (local | ebs). Stacks: restate, dbos, durable-nats, temporal, temporal-6n.
# Empty: only the infra nodes run.
stacks = {
  # restate = "local"
}

# S4's 3 standby server nodes, for restate and/or temporal (each must also be in stacks). Remove after S4.
standby = []

# Pin the EKS add-on versions once the cluster exists, so later applies don't upgrade them
addon_versions = {}
