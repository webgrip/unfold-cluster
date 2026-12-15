mock_provider "hcloud" {
  mock_resource "hcloud_network" {
    defaults = {
      id = "101"
    }
  }

  mock_resource "hcloud_firewall" {
    defaults = {
      id = "102"
    }
  }

  mock_resource "hcloud_primary_ip" {
    defaults = {
      id = "103"
    }
  }

  mock_resource "hcloud_ssh_key" {
    defaults = {
      id = "104"
    }
  }

  mock_resource "hcloud_placement_group" {
    defaults = {
      id = "105"
    }
  }

  mock_resource "hcloud_server" {
    defaults = {
      id           = "106"
      ipv4_address = "198.51.100.10"
    }
  }

  mock_data "hcloud_images" {
    defaults = {
      images = []
    }
  }
}

mock_provider "talos" {}

mock_provider "helm" {}

mock_provider "tls" {}

mock_provider "external" {
  mock_data "external" {
    defaults = {
      result = {
        key             = "hskey-auth-mocked"
        state           = "ordered"
        product         = "AX41-NVMe"
        server_number   = "2345678"
        server_ip       = "198.51.100.40"
        monthly_net_eur = ""
        setup_net_eur   = ""
        id              = "31337"
        mac             = "a8:a1:59:0b:1c:2d"
      }
    }
  }
}

variables {
  state_passphrase     = "mock-passphrase-of-at-least-thirty-two-characters"
  admin_ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockOwnerKey owner"
  admin_cidrs          = ["203.0.113.7/32"]
}

run "git_declares_unfold_metal_1_bought_from_the_server_market_within_the_ceiling" {
  command = plan

  override_data {
    target = data.external.metal_auction_pick
    values = {
      result = {
        state     = "to-order", server_number = "", product_id = "2817345", cpu = "AMD Ryzen 7 3700X", cpu_vendor = "amd"
        memory_gb = "64", disks = "2x SSD M.2 NVMe 1 TB", datacenter = "FSN1-DC16", monthly_net_eur = "64.7", setup_net_eur = "0"
      }
    }
  }

  assert {
    condition     = toset(keys(var.metal_servers)) == toset(["unfold-metal-1"]) && var.metal_servers["unfold-metal-1"].mode == "auction" && var.metal_servers["unfold-metal-1"].private_host == 31
    error_message = "git declares one metal server, unfold-metal-1, bought from the server market; a second one follows only after the kata-sr test passes"
  }

  assert {
    condition = alltrue([
      var.metal_servers["unfold-metal-1"].auction.max_monthly_eur == 65,
      var.metal_servers["unfold-metal-1"].auction.max_setup_eur == 0,
      var.metal_servers["unfold-metal-1"].auction.min_memory_gb == 64,
      var.metal_servers["unfold-metal-1"].auction.min_cores == 6,
      var.metal_servers["unfold-metal-1"].auction.disk_type == "NVMe",
      toset(var.metal_servers["unfold-metal-1"].auction.datacenters) == toset(["FSN1", "NBG1", "HEL1"]),
    ])
    error_message = "the auction buys at most 65 EUR a month net with the IPv4 address and no setup fee: 64 GB, six cores or more, NVMe, in eu-central"
  }

  assert {
    condition     = length(terraform_data.metal_auction_order) == 1 && length(terraform_data.metal_order) == 0 && length(data.external.metal_quote) == 0 && length(terraform_data.metal_adoption) == 0
    error_message = "the server is bought through the server market, never the standard order API, and nothing is adopted"
  }

  assert {
    condition     = terraform_data.metal_auction_order["unfold-metal-1"].input.offer == "2817345" && terraform_data.metal_auction_order["unfold-metal-1"].input.monthly_net_eur == "64.7"
    error_message = "the reviewed plan shows the offer the apply orders and its price"
  }

  assert {
    condition     = length(terraform_data.metal_robot_firewall) == 1 && length(terraform_data.metal_vswitch_membership) == 1 && length(terraform_data.metal_install) == 0 && length(talos_machine_configuration_apply.metal) == 0
    error_message = "while talos/metal-image.yaml holds the all-zero placeholder, the bought server is firewalled and on the vSwitch, and nothing is installed"
  }

  assert {
    condition     = local.encrypted_nodes == toset(["unfold-metal-1"])
    error_message = "the declared metal node is disk-encrypted from its first install"
  }
}

run "without_a_matching_offer_the_default_orders_nothing" {
  command = plan

  override_data {
    target = data.external.metal_auction_pick
    values = {
      result = {
        state = "unavailable", server_number = "", product_id = "", cpu = "", cpu_vendor = "", memory_gb = "", disks = "", datacenter = "", monthly_net_eur = "", setup_net_eur = ""
      }
    }
  }

  assert {
    condition = alltrue([
      length(terraform_data.metal_auction_order) == 0,
      length(data.external.metal_server) == 0,
      length(terraform_data.robot_vswitch) == 0,
      length(terraform_data.metal_robot_firewall) == 0,
      length(terraform_data.metal_install) == 0,
    ])
    error_message = "while the market has no offer within the criteria, the plan orders and wires nothing and the check warns"
  }

  expect_failures = [check.metal_auction_offer]
}

run "every_allowlisted_cpu_is_x86_with_at_least_six_cores" {
  command = plan

  override_data {
    target = data.external.metal_auction_pick
    values = {
      result = {
        state = "unavailable", server_number = "", product_id = "", cpu = "", cpu_vendor = "", memory_gb = "", disks = "", datacenter = "", monthly_net_eur = "", setup_net_eur = ""
      }
    }
  }

  assert {
    condition     = alltrue([for cpu, cores in var.metal_servers["unfold-metal-1"].auction.cpu_cores : cores >= 6 && (startswith(cpu, "AMD Ryzen ") || startswith(cpu, "Intel "))])
    error_message = "the allowlist holds x86 desktop and Xeon CPUs with six cores or more, so Kata VMs get whole cores beside gVisor CI"
  }

  expect_failures = [check.metal_auction_offer]
}
