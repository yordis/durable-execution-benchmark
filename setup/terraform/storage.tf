# S3 buckets, ECR repositories and the EKS Pod Identity roles of the in-cluster components.

# ---------------------------------------------------------------------------------------------
# S3

resource "aws_s3_bucket" "results" {
  bucket = var.results_bucket
}

resource "aws_s3_bucket" "restate_snapshots" {
  bucket        = var.restate_snapshot_bucket
  force_destroy = true # snapshots are reset between runs
  tags          = { "bench-system" = "restate" }
}

resource "aws_s3_bucket_public_access_block" "this" {
  for_each                = { results = aws_s3_bucket.results.id, restate_snapshots = aws_s3_bucket.restate_snapshots.id }
  bucket                  = each.value
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "results" {
  bucket = aws_s3_bucket.results.id
  versioning_configuration {
    status = "Enabled"
  }
}

# ---------------------------------------------------------------------------------------------
# ECR: images are deployed by digest.

resource "aws_ecr_repository" "this" {
  for_each             = toset(["restate-app", "temporal-app", "dbos-app", "durable-nats-app", "durable-nats-server", "postgres", "loadgen", "orchestrator"])
  name                 = "${var.name}/${each.key}"
  image_tag_mutability = "MUTABLE"
  force_delete         = true
}

# ---------------------------------------------------------------------------------------------
# EKS Pod Identity roles

data "aws_iam_policy_document" "pods_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

locals {
  pod_roles = {
    # EBS CSI driver (gp3 volumes for the ebs profile and the infra tier)
    ebs-csi = { managed = ["arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"], s3_rw = [], s3_ro = [] }
    # Restate server pods: partition snapshots
    restate = { managed = [], s3_rw = [aws_s3_bucket.restate_snapshots.arn], s3_ro = [] }
    # Run orchestrator and load generator pods: write results; the orchestrator also resets snapshots
    harness = { managed = [], s3_rw = [aws_s3_bucket.results.arn, aws_s3_bucket.restate_snapshots.arn], s3_ro = [] }
  }

  # namespace/service account -> role key. The Restate operator names the namespace after the
  # RestateCluster ("restate") and its service account "restate".
  pod_identity_associations = {
    "restate/restate"    = "restate"
    "bench/orchestrator" = "harness"
    "bench/loadgen"      = "harness"
  }
}

resource "aws_iam_role" "pod" {
  for_each           = local.pod_roles
  name               = "${var.name}-pod-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.pods_assume.json
}

resource "aws_iam_role_policy_attachment" "pod" {
  for_each = merge([
    for role, r in local.pod_roles : { for arn in r.managed : "${role} ${arn}" => { role = role, arn = arn } }
  ]...)
  role       = aws_iam_role.pod[each.value.role].name
  policy_arn = each.value.arn
}

data "aws_iam_policy_document" "pod_s3" {
  for_each = { for k, r in local.pod_roles : k => r if length(r.s3_rw) > 0 }
  statement {
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = each.value.s3_rw
  }
  statement {
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
    resources = [for b in each.value.s3_rw : "${b}/*"]
  }
}

resource "aws_iam_role_policy" "pod_s3" {
  for_each = data.aws_iam_policy_document.pod_s3
  name     = "s3"
  role     = aws_iam_role.pod[each.key].id
  policy   = each.value.json
}

resource "aws_eks_pod_identity_association" "this" {
  for_each        = local.pod_identity_associations
  cluster_name    = aws_eks_cluster.this.name
  namespace       = split("/", each.key)[0]
  service_account = split("/", each.key)[1]
  role_arn        = aws_iam_role.pod[each.value].arn
}
