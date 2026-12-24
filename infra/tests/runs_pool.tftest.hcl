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

  mock_resource "hcloud_network_subnet" {
    defaults = {
      id = "101-10.64.2.0/24"
    }
  }

  mock_data "hcloud_images" {
    defaults = {
      images = []
    }
  }
}

mock_provider "talos" {
  mock_data "talos_machine_configuration" {
    defaults = {
      machine_configuration = "version: v1alpha1\nmachine:\n  type: worker\n"
    }
  }
}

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
  state_passphrase        = "mock-passphrase-of-at-least-thirty-two-characters"
  admin_ssh_public_key    = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockOwnerKey owner"
  admin_cidrs             = ["203.0.113.7/32"]
  hcloud_autoscaler_token = "mock-autoscaler-token-of-sixty-four-characters-000000000000000000"
}

run "agents_get_a_pool_of_their_own_that_starts_empty" {
  command = plan

  assert {
    condition = alltrue([
      var.worker_pools.runs.server_type == "cpx42",
      var.worker_pools.runs.location == "nbg1",
      var.worker_pools.runs.node_count == 0,
      var.worker_pools.runs.name_prefix == "unfold-runs",
      var.worker_pools.runs.first_host == 41,
      contains(var.autoscaled_worker_pools, "runs"),
    ])
    error_message = "the runs pool is CPX42 in Nuremberg; OpenTofu creates none of its nodes and the cluster-autoscaler adds them (ADR 0013 part 5)"
  }

  assert {
    condition     = length([for server in hcloud_server.worker : server if server.labels.pool == "runs"]) == 0
    error_message = "a server OpenTofu creates in the runs pool would cost money with no agent running"
  }
}

run "the_runs_template_matches_what_the_node_registers_with" {
  command = plan

  assert {
    condition = local.autoscaler_cluster_config.nodeConfigs.runs.labels == tomap({
      "node.webgrip.io/pool"       = "runs"
      "runtime.webgrip.io/gvisor"  = "true"
      "isolation.webgrip.io/class" = "hardened"
    })
    error_message = "the autoscaler simulates a new runs node with the pool label the gvisor-runs RuntimeClass selects; without it a Pending agent never fits the template and no node comes"
  }

  assert {
    condition = local.autoscaler_cluster_config.nodeConfigs.runs.taints == [
      { key = "node.webgrip.io/pool", value = "runs", effect = "NoSchedule" },
    ]
    error_message = "the simulated node carries the runs taint, which keeps everything but agents off it"
  }

  assert {
    condition = local.autoscaler_cluster_config.nodeConfigs.runs.serverLabels == {
      cluster = "unfold-main"
      role    = "autoscaled-worker"
      pool    = "runs"
    }
    error_message = "a runs server carries the labels the cost exporter and its long-running alert read"
  }

  assert {
    condition = alltrue([
      contains(data.talos_machine_configuration.autoscaled_worker["runs"].config_patches, local.worker_pool_patch["runs"]),
      alltrue([for patch in local.gvisor_runtime_patches.systrap : contains(data.talos_machine_configuration.autoscaled_worker["runs"].config_patches, patch)]),
      alltrue([for patch in local.registry_mirror_patches : contains(data.talos_machine_configuration.autoscaled_worker["runs"].config_patches, patch)]),
      alltrue([for patch in local.host_firewall_patches.worker : contains(data.talos_machine_configuration.autoscaled_worker["runs"].config_patches, patch)]),
    ])
    error_message = "a runs node boots with its pool's labels and taint, gVisor on systrap, the Zot mirrors and the worker host firewall"
  }

  assert {
    condition = alltrue([
      for patch in data.talos_machine_configuration.autoscaled_worker["runs"].config_patches :
      !strcontains(patch, "ExtensionServiceConfig") && !strcontains(patch, "hskey-")
    ])
    error_message = "a runs node joins no tailnet, so an escape from an agent's sandbox reaches no homelab port"
  }
}

run "every_node_group_names_a_pool_the_apply_configures" {
  command = plan

  assert {
    condition = alltrue([
      for group in yamldecode(file("${path.module}/../kubernetes/platform/cluster-autoscaler/app/helmrelease.yaml")).spec.values.autoscalingGroups :
      contains(var.autoscaled_worker_pools, group.name)
      && group.instanceType == var.worker_pools[group.name].server_type
      && group.region == var.worker_pools[group.name].location
      && group.minSize == 0
      && group.maxSize <= 2
    ])
    error_message = "the autoscaler exits at start on a node group without a node config, simulates the wrong node when server type or location differ, and costs money while idle above a minimum of zero"
  }
}

run "a_third_autoscaled_pool_is_refused" {
  command = plan

  variables {
    autoscaled_worker_pools = ["ci", "runs", "system"]
  }

  expect_failures = [
    var.autoscaled_worker_pools,
  ]
}

run "only_agents_can_ask_for_a_runs_node" {
  command = plan

  assert {
    condition = alltrue([
      yamldecode(file("${path.module}/../kubernetes/platform/gvisor/runtimeclass-runs.yaml")).scheduling.nodeSelector == { "node.webgrip.io/pool" = "runs" },
      [for toleration in yamldecode(file("${path.module}/../kubernetes/platform/gvisor/runtimeclass-runs.yaml")).scheduling.tolerations : toleration.value] == ["runs"],
      !contains([for toleration in yamldecode(file("${path.module}/../kubernetes/platform/gvisor/runtimeclass.yaml")).scheduling.tolerations : toleration.value], "runs"),
    ])
    error_message = "gvisor-runs selects and tolerates the runs pool and nothing else, and the gvisor class CI and staging use never tolerates it"
  }
}
