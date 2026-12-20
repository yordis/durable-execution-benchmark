variable "region" {
  description = "AWS region"
  type        = string
  default     = "us-east-1"
}

variable "aws_profile" {
  description = "AWS CLI profile for the provider; null uses the default credential chain"
  type        = string
  default     = null
}

variable "allowed_account_ids" {
  description = "The provider refuses to run against any other account"
  type        = list(string)
}

variable "az_ids" {
  description = "Availability zone IDs (not names), one node per zone in each pool (SETUP.md §4)"
  type        = list(string)
  default     = ["use1-az1", "use1-az2", "use1-az4"]

  validation {
    condition     = length(var.az_ids) == 3
    error_message = "The benchmark uses exactly 3 zones."
  }
}

variable "name" {
  description = "Prefix for every resource name"
  type        = string
  default     = "bench"
}

variable "tags" {
  description = "Tags on every resource (merged into the provider's default_tags)"
  type        = map(string)
  default     = { bench = "durable-exec" }
}

variable "kubernetes_version" {
  type    = string
  default = "1.37"
}

variable "vpc_cidr" {
  type    = string
  default = "10.42.0.0/16"
}

variable "api_public_cidrs" {
  description = "CIDRs allowed to reach the public EKS API endpoint (authentication is IAM either way)"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "cluster_admin_principal_arns" {
  description = "IAM principals that get cluster-admin access entries, in addition to the cluster creator"
  type        = list(string)
  default     = []
}

variable "addon_versions" {
  description = "Pinned versions of EKS managed add-ons (add-on name -> version); add-ons not listed use EKS's default for the cluster version"
  type        = map(string)
  default     = {}
}

variable "stacks" {
  description = "Systems under test, each on its own server, apps and loadgen node groups (SETUP.md §4): stack -> storage profile. Stacks: restate, dbos, durable-nats, temporal, temporal-6n (Temporal's 6-node layout). Profiles: local (c8gd.4xlarge with NVMe), ebs (c8g.4xlarge with gp3). {} keeps only the infra nodes (to save cost between runs)"
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for s in keys(var.stacks) : contains(["restate", "dbos", "durable-nats", "temporal", "temporal-6n"], s)])
    error_message = "stacks: keys must be restate, dbos, durable-nats, temporal or temporal-6n."
  }

  validation {
    condition     = alltrue([for p in values(var.stacks) : contains(["local", "ebs"], p)])
    error_message = "stacks: values (storage profiles) must be local or ebs."
  }
}

variable "standby" {
  description = "Stacks that get S4's standby nodes (WORKLOAD.md §10), 3 server nodes and 3 app nodes: restate and/or temporal, each also in stacks. Nothing runs on them until the S4 join"
  type        = set(string)
  default     = []

  validation {
    condition     = alltrue([for s in var.standby : contains(["restate", "temporal"], s)])
    error_message = "standby: only restate and temporal run S4."
  }
}

variable "results_bucket" {
  description = "S3 bucket for run results"
  type        = string
}

variable "restate_snapshot_bucket" {
  description = "S3 bucket for Restate partition snapshots"
  type        = string
}
