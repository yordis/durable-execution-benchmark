# Node groups (SETUP.md §4): every pool has exactly one node per zone (see node_groups below for how
# the node groups map to pools). Pools other than infra are tainted, so only pods that tolerate the
# taint (and daemonsets) run there.
#
# Each stack (var.stacks) gets its own pools, so stacks can run at the same time without sharing
# nodes: its server pool(s), apps-<stack> and loadgen-<stack>. Only infra is shared.

locals {
  server_instance_type = { local = "c8gd.4xlarge", ebs = "c8g.4xlarge" }

  # Server pools per stack. temporal-6n is Temporal's 6-node layout: Cassandra on its own nodes, and
  # OpenSearch with the Temporal services on the others.
  stack_server_pools = {
    restate       = ["restate"]
    dbos          = ["postgres"]
    durable-nats  = ["durable-nats"]
    temporal      = ["temporal"]
    "temporal-6n" = ["temporal-cassandra", "temporal-services"]
  }
  stack_system = { restate = "restate", dbos = "dbos", durable-nats = "durable-nats", temporal = "temporal", "temporal-6n" = "temporal" }

  pools = merge(
    merge(concat([{}], [
      for stack, profile in var.stacks : merge(
        { for pool in local.stack_server_pools[stack] : pool => {
          instance_type = local.server_instance_type[profile]
          azs           = var.az_ids
          tainted       = true
          system        = local.stack_system[stack]
          labels        = { "bench/stack" = stack, "bench/storage" = profile }
          server        = true # every server pool, including any added later, sets the kernel settings
          local_nvme    = profile == "local"
          per_az        = true
          k8s_pool      = pool # the value of label and taint bench/pool
          standby       = false
        } },
        {
          "apps-${stack}"    = { instance_type = "c8g.4xlarge", azs = var.az_ids, tainted = true, system = local.stack_system[stack], labels = { "bench/stack" = stack }, server = false, local_nvme = false, per_az = false, k8s_pool = "apps-${stack}", standby = false }
          "loadgen-${stack}" = { instance_type = "c8g.2xlarge", azs = var.az_ids, tainted = true, system = local.stack_system[stack], labels = { "bench/stack" = stack }, server = false, local_nvme = false, per_az = false, k8s_pool = "loadgen-${stack}", standby = false }
        },
      )
    ])...),
    # S4's standby nodes (WORKLOAD.md §10), each pool one node group across the zones (one node per zone): 3 nodes
    # of the stack's server type, and 3 app nodes for the doubled app tier. They carry their pool's label and
    # taint (server pool, apps-<stack>), so the system's pods and the app pods may run there, plus the taint
    # bench/standby, which no pod tolerates until the S4 join lifts it.
    { for stack in var.standby : "${local.stack_server_pools[stack][0]}-standby" => {
      instance_type = local.server_instance_type[var.stacks[stack]]
      azs           = var.az_ids
      tainted       = true
      system        = local.stack_system[stack]
      labels        = { "bench/stack" = stack, "bench/storage" = var.stacks[stack], "bench/standby" = "true" }
      server        = true
      local_nvme    = var.stacks[stack] == "local"
      per_az        = false
      k8s_pool      = local.stack_server_pools[stack][0]
      standby       = true
    } if contains(keys(var.stacks), stack) },
    { for stack in var.standby : "apps-${stack}-standby" => {
      instance_type = "c8g.4xlarge"
      azs           = var.az_ids
      tainted       = true
      system        = local.stack_system[stack]
      labels        = { "bench/stack" = stack, "bench/standby" = "true" }
      server        = false
      local_nvme    = false
      per_az        = false
      k8s_pool      = "apps-${stack}"
      standby       = true
    } if contains(keys(var.stacks), stack) },
    {
      infra = { instance_type = "m8g.2xlarge", azs = slice(var.az_ids, 0, 2), tainted = false, system = "shared", labels = {}, server = false, local_nvme = false, per_az = true, k8s_pool = "infra", standby = false }
    },
  )

  # Server and infra pools: one node group per zone with one node, so a node (and its local data) can
  # never be replaced in another zone. apps and loadgen pools: one node group across the zones with one
  # node per zone, because EKS allows 30 managed node groups per cluster and four stacks would need 41.
  # The Auto Scaling group spreads its nodes evenly over the zones; the orchestrator checks the spread.
  node_groups = merge([
    for pool, p in local.pools : p.per_az ? {
      for az in p.azs : "${pool}-${local.az_short[az]}" => merge(p, { pool = pool, subnet_azs = [az] })
    } : { (pool) = merge(p, { pool = pool, subnet_azs = p.azs }) }
  ]...)

  # Boot scripts per pool: server pools set kernel settings, and on `local` they also mount the NVMe.
  node_scripts = {
    for pool, p in local.pools : pool => concat(
      p.server ? [file("${path.module}/server-sysctl.sh")] : [],
      p.local_nvme ? [file("${path.module}/nvme-mount.sh")] : [],
    )
  }

  # MIME multipart user data, merged by EKS with its own node configuration. Scripts must be ASCII.
  user_data = {
    for pool, scripts in local.node_scripts : pool => join("\n", concat(
      ["MIME-Version: 1.0", "Content-Type: multipart/mixed; boundary=\"==BENCH==\"", ""],
      flatten([for s in scripts : ["--==BENCH==", "Content-Type: text/x-shellscript; charset=\"us-ascii\"", "", s]]),
      ["--==BENCH==--", ""],
    )) if length(scripts) > 0
  }
}

data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "node" {
  name               = "${var.name}-eks-node"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

resource "aws_iam_role_policy_attachment" "node" {
  for_each = toset([
    "AmazonEKSWorkerNodePolicy",
    "AmazonEKS_CNI_Policy",
    "AmazonEC2ContainerRegistryPullOnly",
    "AmazonSSMManagedInstanceCore",
  ])
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

resource "aws_launch_template" "pool" {
  for_each               = local.pools
  name                   = "${var.name}-${each.key}"
  update_default_version = true

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = 50
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  # IMDSv2 only, and not reachable from pods (they use EKS Pod Identity).
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  # Managed node groups don't copy their tags to the instances they launch.
  dynamic "tag_specifications" {
    for_each = ["instance", "volume", "network-interface"]
    content {
      resource_type = tag_specifications.value
      tags          = merge(local.tags, { Name = "${var.name}-${each.key}", "bench-system" = each.value.system })
    }
  }

  user_data = contains(keys(local.user_data), each.key) ? base64encode(local.user_data[each.key]) : null
}

resource "aws_eks_node_group" "this" {
  for_each        = local.node_groups
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "${var.name}-${each.key}"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = [for az in each.value.subnet_azs : aws_subnet.private[az].id]
  ami_type        = "AL2023_ARM_64_STANDARD"
  instance_types  = [each.value.instance_type]
  capacity_type   = "ON_DEMAND"

  scaling_config {
    desired_size = length(each.value.subnet_azs)
    min_size     = length(each.value.subnet_azs)
    max_size     = length(each.value.subnet_azs)
  }

  update_config {
    max_unavailable = 1
  }

  launch_template {
    id      = aws_launch_template.pool[each.value.pool].id
    version = aws_launch_template.pool[each.value.pool].latest_version
  }

  labels = merge({ "bench/pool" = each.value.k8s_pool }, each.value.labels)

  dynamic "taint" {
    for_each = concat(each.value.tainted ? [{ key = "bench/pool", value = each.value.k8s_pool }] : [],
    each.value.standby ? [{ key = "bench/standby", value = "true" }] : [])
    content {
      key    = taint.value.key
      value  = taint.value.value
      effect = "NO_SCHEDULE"
    }
  }

  tags = { "bench-system" = each.value.system }

  depends_on = [aws_iam_role_policy_attachment.node, aws_eks_addon.pre_node]
}
