locals {
  robot_program           = "${path.module}/../scripts/robot.sh"
  metal_record_prefix     = "unfold-cluster/metal"
  metal_image_pull_record = "unfold-cluster/metal-image-pull"
  metal_name_prefix       = "unfold-metal-"
  metal_vswitch_name      = "unfold-main"
  metal_vswitch_link      = "vswitch0"
  metal_public_link       = "public0"
  metal_vswitch_mtu       = 1400
  metal_system_disk       = "nvme0n1"
  metal_vswitch_router    = cidrhost(local.vswitch_subnet_range, 1)

  metal_image                = yamldecode(file("${path.module}/${var.metal_image_file}"))
  metal_image_digest_pattern = "@sha256:[0-9a-f]{64}$"
  metal_image_unpinned       = "@sha256:0000000000000000000000000000000000000000000000000000000000000000"
  metal_image_pinned = alltrue([
    for key in ["installerImage", "diskImage"] : can(regex(local.metal_image_digest_pattern, local.metal_image[key])) && !endswith(local.metal_image[key], local.metal_image_unpinned)
  ])
  metal_image_registry = split("/", local.metal_image.installerImage)[0]
  metal_image_tag = {
    for key in ["installerImage", "diskImage"] : key => try(regex(":([^:@/]+)@sha256:", local.metal_image[key])[0], "")
  }
  metal_ordered    = { for name, server in var.metal_servers : name => server if server.mode == "order" }
  metal_adopted    = { for name, server in var.metal_servers : name => server if server.mode == "adopt" && server.server_number != null }
  metal_auctioned  = { for name, server in var.metal_servers : name => server if server.mode == "auction" }
  metal_auction_on = { for name, server in local.metal_auctioned : name => server if data.external.metal_auction_pick[name].result.state != "unavailable" }
  metal_active     = merge(local.metal_ordered, local.metal_adopted, local.metal_auction_on)

  metal_installable = local.metal_image_pinned ? local.metal_active : {}

  metal_nodes = {
    for name, server in var.metal_servers : name => {
      private_ip = cidrhost(local.vswitch_subnet_range, server.private_host)
    }
  }

  metal_labels = {
    "node.webgrip.io/pool"               = "metal"
    "runtime.webgrip.io/kata"            = "true"
    "runtime.webgrip.io/kata-sr"         = "true"
    (local.gvisor_capability_label)      = "true"
    "runtime.webgrip.io/kvm"             = "true"
    "instance.hetzner.cloud/provided-by" = "robot"
  }

  metal_taints = {
    "node.webgrip.io/pool" = "metal:NoSchedule"
  }

  metal_admin_ipv4_cidrs = [for cidr in var.admin_cidrs : cidr if !strcontains(cidr, ":")]

  metal_robot_firewall = {
    input = concat([
      { name = "private-network", ip_version = "ipv4", src_ip = local.network_range, action = "accept" },
      { name = "icmp", ip_version = "ipv4", protocol = "icmp", action = "accept" },
      { name = "dhcp", ip_version = "ipv4", protocol = "udp", dst_port = "68", action = "accept" },
      { name = "tcp-replies", ip_version = "ipv4", protocol = "tcp", dst_port = "32768-65535", tcp_flags = "ack", action = "accept" },
      { name = "udp-replies", ip_version = "ipv4", protocol = "udp", dst_port = "32768-65535", action = "accept" },
      { name = "tailscale", ip_version = "ipv4", protocol = "udp", dst_port = "41641", action = "accept" },
      ], [
      for index, cidr in local.metal_admin_ipv4_cidrs : {
        name       = "admin-tcp-${index + 1}"
        ip_version = "ipv4"
        protocol   = "tcp"
        src_ip     = cidr
        action     = "accept"
      }
    ])
    output = [
      { name = "all", action = "accept" },
    ]
  }

  metal_kvm_module = {
    intel = "kvm_intel"
    amd   = "kvm_amd"
  }

  metal_kata_sr_module_patch = yamlencode({
    apiVersion = "v1alpha1"
    kind       = "KernelModuleConfig"
    name       = "erofs"
  })

  metal_official_extensions = yamldecode(file("${path.module}/../talos/schematics/metal.yaml")).customization.systemExtensions.officialExtensions

  metal_install_patch = yamlencode({
    apiVersion = "v1alpha1"
    kind       = "UnattendedInstallConfig"
    installer = {
      image = try(local.metal_image.installerImage, "")
    }
    provisioning = {
      diskSelector = {
        match = "disk.dev_path == \"/dev/${local.metal_system_disk}\""
      }
    }
  })

  metal_pool_patch = yamlencode({
    apiVersion = "v1alpha1"
    kind       = "KubeNodeConfig"
    labels     = local.metal_labels
    taints     = local.metal_taints
  })

  metal_kubelet_reservations = {
    systemReserved = {
      cpu                 = "1"
      memory              = "2Gi"
      "ephemeral-storage" = "10Gi"
    }
    kubeReserved = {
      cpu    = "500m"
      memory = "1Gi"
    }
    evictionHard = {
      "memory.available"  = "1Gi"
      "nodefs.available"  = "10%"
      "imagefs.available" = "15%"
    }
  }
}

data "external" "metal_quote" {
  for_each = local.metal_ordered

  program = [local.robot_program, "quote"]
  query = {
    name            = each.key
    product         = each.value.product
    location        = each.value.location
    max_monthly_eur = tostring(each.value.max_monthly_eur)
    max_setup_eur   = tostring(each.value.max_setup_eur)
  }
}

resource "terraform_data" "metal_order" {
  for_each = local.metal_ordered

  triggers_replace = [each.key]

  input = {
    product         = each.value.product
    location        = each.value.location
    primary_ipv4    = true
    quoted_state    = data.external.metal_quote[each.key].result.state
    monthly_net_eur = data.external.metal_quote[each.key].result.monthly_net_eur
    setup_net_eur   = data.external.metal_quote[each.key].result.setup_net_eur
  }

  lifecycle {
    ignore_changes = [input]

    precondition {
      condition     = data.external.metal_quote[each.key].result.product == each.value.product
      error_message = "Robot quoted another product than the one declared for ${each.key}; refusing."
    }
  }

  provisioner "local-exec" {
    command = "${local.robot_program} order"
    environment = {
      NAME               = each.key
      PRODUCT            = each.value.product
      LOCATION           = each.value.location
      MAX_MONTHLY_EUR    = tostring(each.value.max_monthly_eur)
      MAX_SETUP_EUR      = tostring(each.value.max_setup_eur)
      SERVER_LIMIT       = tostring(length(var.metal_servers))
      METAL_NAME_PREFIX  = local.metal_name_prefix
      RECORD_PATH        = "${local.metal_record_prefix}/${each.key}"
      ORDER_WAIT_SECONDS = "7200"
      ORDER_POLL_SECONDS = "60"
    }
  }
}

data "external" "metal_auction_pick" {
  for_each = local.metal_auctioned

  program = [local.robot_program, "auction-pick"]
  query = {
    name        = each.key
    record_path = "${local.metal_record_prefix}/${each.key}"
    criteria    = jsonencode(each.value.auction)
  }
}

check "metal_auction_offer" {
  assert {
    condition     = alltrue([for name in keys(local.metal_auctioned) : data.external.metal_auction_pick[name].result.state != "unavailable"])
    error_message = "No server market offer meets the auction criteria of ${join(", ", [for name in keys(local.metal_auctioned) : name if data.external.metal_auction_pick[name].result.state == "unavailable"])}; nothing is ordered for it. A later plan picks one when the market has it, or the criteria change in a reviewed pull request."
  }
}

resource "terraform_data" "metal_auction_order" {
  for_each = local.metal_auction_on

  triggers_replace = [each.key]

  input = {
    offer           = data.external.metal_auction_pick[each.key].result.product_id
    cpu             = data.external.metal_auction_pick[each.key].result.cpu
    memory_gb       = data.external.metal_auction_pick[each.key].result.memory_gb
    disks           = data.external.metal_auction_pick[each.key].result.disks
    datacenter      = data.external.metal_auction_pick[each.key].result.datacenter
    monthly_net_eur = data.external.metal_auction_pick[each.key].result.monthly_net_eur
    setup_net_eur   = data.external.metal_auction_pick[each.key].result.setup_net_eur
    primary_ipv4    = true
    quoted_state    = data.external.metal_auction_pick[each.key].result.state
  }

  lifecycle {
    ignore_changes = [input]
  }

  provisioner "local-exec" {
    command = "${local.robot_program} order"
    environment = {
      ORDER_CATALOGUE    = "server_market"
      NAME               = each.key
      PRODUCT            = data.external.metal_auction_pick[each.key].result.product_id
      CRITERIA           = jsonencode(each.value.auction)
      SERVER_LIMIT       = tostring(length(var.metal_servers))
      METAL_NAME_PREFIX  = local.metal_name_prefix
      RECORD_PATH        = "${local.metal_record_prefix}/${each.key}"
      ORDER_WAIT_SECONDS = "7200"
      ORDER_POLL_SECONDS = "60"
    }
  }
}

resource "terraform_data" "metal_adoption" {
  for_each = local.metal_adopted

  triggers_replace = [each.key, each.value.server_number]

  input = {
    server_number = each.value.server_number
    product       = each.value.product_prefix
    location      = each.value.location
  }

  provisioner "local-exec" {
    command = "${local.robot_program} adopt"
    environment = {
      NAME          = each.key
      SERVER_NUMBER = tostring(each.value.server_number)
      PRODUCT       = each.value.product_prefix
      LOCATION      = each.value.location
      CPU_VENDOR    = each.value.cpu_vendor
      RECORD_PATH   = "${local.metal_record_prefix}/${each.key}"
    }
  }
}

data "external" "metal_server" {
  for_each = local.metal_active

  program = [local.robot_program, "server"]
  query = {
    name          = each.key
    server_number = each.value.server_number == null ? "" : tostring(each.value.server_number)
    product       = each.value.mode == "adopt" ? each.value.product_prefix : each.value.product == null ? "" : each.value.product
    location      = each.value.location == null ? "" : each.value.location
    cpu_vendor    = each.value.cpu_vendor == null ? "" : each.value.cpu_vendor
    record_path   = "${local.metal_record_prefix}/${each.key}"
  }

  depends_on = [terraform_data.metal_order, terraform_data.metal_auction_order]
}

resource "terraform_data" "robot_vswitch" {
  count = length(local.metal_active) > 0 ? 1 : 0

  triggers_replace = [local.metal_vswitch_name, var.metal_vswitch_vlan]

  provisioner "local-exec" {
    command = "${local.robot_program} vswitch-ensure"
    environment = {
      VSWITCH_NAME = local.metal_vswitch_name
      VSWITCH_VLAN = tostring(var.metal_vswitch_vlan)
    }
  }
}

data "external" "robot_vswitch" {
  count = length(local.metal_active) > 0 ? 1 : 0

  program = [local.robot_program, "vswitch-id"]
  query = {
    name = local.metal_vswitch_name
    vlan = tostring(var.metal_vswitch_vlan)
  }

  depends_on = [terraform_data.robot_vswitch]
}

resource "terraform_data" "metal_vswitch_membership" {
  for_each = local.metal_active

  triggers_replace = [data.external.metal_server[each.key].result.server_number, data.external.robot_vswitch[0].result.id]

  provisioner "local-exec" {
    command = "${local.robot_program} vswitch-attach"
    environment = {
      VSWITCH_ID    = data.external.robot_vswitch[0].result.id
      SERVER_NUMBER = data.external.metal_server[each.key].result.server_number
    }
  }

  depends_on = [hcloud_network_subnet.vswitch]
}

resource "terraform_data" "metal_robot_firewall" {
  for_each = local.metal_active

  triggers_replace = [data.external.metal_server[each.key].result.server_number, sha256(jsonencode(local.metal_robot_firewall))]

  lifecycle {
    precondition {
      condition     = length(local.metal_robot_firewall.input) <= 10
      error_message = "The Robot firewall takes 10 input rules and six are fixed; narrow ADMIN_CIDRS to at most four IPv4 ranges."
    }

    precondition {
      condition     = length(local.metal_admin_ipv4_cidrs) > 0
      error_message = "The metal nodes take their Talos configuration over apid from the runners; ADMIN_CIDRS must hold their IPv4 range."
    }
  }

  provisioner "local-exec" {
    command = "${local.robot_program} firewall"
    environment = {
      SERVER_NUMBER  = data.external.metal_server[each.key].result.server_number
      FIREWALL_RULES = jsonencode(local.metal_robot_firewall)
    }
  }
}

resource "terraform_data" "metal_install" {
  for_each = local.metal_installable

  triggers_replace = [data.external.metal_server[each.key].result.server_number, each.value.install_generation]

  lifecycle {
    precondition {
      condition     = contains(local.metal_official_extensions, "siderolabs/${data.external.metal_server[each.key].result.cpu_vendor}-ucode")
      error_message = "${each.key} has a ${data.external.metal_server[each.key].result.cpu_vendor} CPU, but talos/schematics/metal.yaml, the metal image's extension list, carries no siderolabs/${data.external.metal_server[each.key].result.cpu_vendor}-ucode."
    }

    precondition {
      condition     = startswith(local.metal_image_tag.installerImage, "${local.talos_version}-")
      error_message = "talos/metal-image.yaml must pin an installer whose tag starts with Talos ${local.talos_version} from talos/talenv.yaml."
    }

    precondition {
      condition     = local.metal_image_tag.installerImage == local.metal_image_tag.diskImage && split("/", local.metal_image.diskImage)[0] == local.metal_image_registry
      error_message = "talos/metal-image.yaml pins the installer and the disk image of one release, from one registry."
    }
  }

  provisioner "local-exec" {
    command = "${local.robot_program} install"
    environment = {
      NAME               = each.key
      SERVER_NUMBER      = data.external.metal_server[each.key].result.server_number
      SERVER_IP          = data.external.metal_server[each.key].result.server_ip
      INSTALL_GENERATION = tostring(each.value.install_generation)
      DISK_IMAGE         = local.metal_image.diskImage
      PULL_CREDENTIAL    = local.metal_image_pull_record
      EXPECTED_DISK      = local.metal_system_disk
      RECORD_PATH        = "${local.metal_record_prefix}/${each.key}"
    }
  }

  depends_on = [terraform_data.metal_robot_firewall, terraform_data.metal_vswitch_membership, terraform_data.metal_adoption]
}

data "external" "metal_link" {
  for_each = local.metal_installable

  program = [local.robot_program, "mac"]
  query = {
    name        = each.key
    record_path = "${local.metal_record_prefix}/${each.key}"
  }

  depends_on = [terraform_data.metal_install]
}

locals {
  metal_tailnet_key_slot = {
    for name in keys(local.metal_installable) : name => "${data.external.metal_server[name].result.server_number}${replace(var.tailnet_key_generation, "-", "")}"
  }
}

data "external" "metal_tailnet_key" {
  for_each = local.metal_installable

  program = ["${path.module}/../scripts/read-tailnet-key.sh"]
  query   = merge(local.tailnet_key_query, { request = "worker ${local.metal_tailnet_key_slot[each.key]} ${local.tailnet_tag_by_pool["metal"]}" })

  depends_on = [hcloud_server.headscale, terraform_data.metal_install, terraform_data.tailnet_key_tool]
}

resource "terraform_data" "metal_tailnet_key" {
  for_each = local.metal_installable

  input            = sensitive(data.external.metal_tailnet_key[each.key].result.key)
  triggers_replace = [var.tailnet_key_generation, hcloud_server.headscale.id]

  lifecycle {
    ignore_changes       = [input]
    replace_triggered_by = [terraform_data.metal_install[each.key].id]

    postcondition {
      condition     = startswith(self.output, "hskey-auth-")
      error_message = "unfold-headscale did not return a metal node's pre-auth key."
    }
  }
}

locals {
  metal_registry_auth_patch = sensitive(yamlencode({
    apiVersion = "v1alpha1"
    kind       = "RegistryAuthConfig"
    name       = local.metal_image_registry
    username   = var.metal_image_pull_username
    password   = var.metal_image_pull_token
  }))
}

data "talos_machine_configuration" "metal" {
  cluster_name       = local.cluster_name
  cluster_endpoint   = local.cluster_endpoint
  machine_type       = "worker"
  machine_secrets    = talos_machine_secrets.cluster.machine_secrets
  talos_version      = local.talos_version
  kubernetes_version = local.kubernetes_version
  docs               = false
  examples           = false
  config_patches     = concat(local.node_patches, [local.metal_install_patch, local.metal_pool_patch], local.host_firewall_patches.worker, local.log_shipping_patches)
}

module "metal_node_patches" {
  source   = "./modules/metal-node-patches"
  for_each = local.metal_installable

  name            = each.key
  server_number   = data.external.metal_server[each.key].result.server_number
  public_mac      = data.external.metal_link[each.key].result.mac
  private_address = "${local.metal_nodes[each.key].private_ip}/${split("/", local.vswitch_subnet_range)[1]}"
  vswitch_vlan    = var.metal_vswitch_vlan
  vswitch_mtu     = local.metal_vswitch_mtu
  vswitch_router  = local.metal_vswitch_router
  network_range   = local.network_range
  public_link     = local.metal_public_link
  vswitch_link    = local.metal_vswitch_link
  kubelet_config  = local.metal_kubelet_reservations
}

locals {
  metal_node_patches = {
    for name, server in local.metal_installable : name => concat(
      local.disk_encryption_patches[name],
      local.gvisor_runtime_patches[server.gvisor_platform],
      [yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KernelModuleConfig"
        name       = local.metal_kvm_module[data.external.metal_server[name].result.cpu_vendor]
      })],
      [local.metal_kata_sr_module_patch],
      [local.metal_tailscale_patch[name], local.metal_registry_auth_patch],
      module.metal_node_patches[name].patches,
    )
  }

  metal_tailscale_patch = {
    for name in keys(local.metal_installable) : name => sensitive(yamlencode({
      apiVersion = "v1alpha1"
      kind       = "ExtensionServiceConfig"
      name       = "tailscale"
      environment = [
        "TS_AUTHKEY=${terraform_data.metal_tailnet_key[name].output}",
        "TS_AUTH_ONCE=true",
        "TS_EXTRA_ARGS=${local.tailscale_login_args}",
      ]
    }))
  }
}

resource "talos_machine_configuration_apply" "metal" {
  for_each = local.metal_installable

  client_configuration        = talos_machine_secrets.cluster.client_configuration
  machine_configuration_input = data.talos_machine_configuration.metal.machine_configuration
  node                        = data.external.metal_server[each.key].result.server_ip
  endpoint                    = data.external.metal_server[each.key].result.server_ip
  config_patches              = local.metal_node_patches[each.key]

  lifecycle {
    replace_triggered_by = [terraform_data.metal_install[each.key].id]

    precondition {
      condition     = var.metal_image_pull_username != "" && var.metal_image_pull_token != ""
      error_message = "The metal node pulls its installer from the private webgrip-talos registry; the infra workflow reads the pull token from OpenBao unfold-cluster/metal-image-pull, which homelab-cluster's unfold-metal-image-provisioner fills."
    }
  }
}
