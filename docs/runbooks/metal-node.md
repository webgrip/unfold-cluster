# Metal node: ordering, installing and proving `unfold-metal-1`

**State on 2026-12-15: `unfold-metal-1` is declared in `auction` mode, not yet bought.**
`metal_servers` in `infra/variables.tf` declares one server bought from Hetzner's server market
(below), within 65 EUR a month net with its IPv4 address and no setup fee. Each plan on `main`
picks the cheapest matching offer and shows it; an apply orders exactly that offer. On 2026-12-15
the cheapest offer of any kind on the market cost 86.70 EUR with IPv4 (Hetzner's public market
feed), so a plan finds none and the check `metal_auction_offer` warns until the market has one or
the criteria change in a reviewed pull request. The install waits for the first release of the
metal image (below). A second, identical server follows only after the
[kata-sr test](kata-sr-test.md) passes on this one.

The metal node runs agent Runs of the `isolated` class under Kata Containers 4.3.1 and CI under
gVisor on the KVM platform ([ADR 0001](../adr/0001-kata-4-on-the-metal-node.md),
[ADR 0002](../adr/0002-ci-under-gvisor-on-the-metal-node.md)). Git declares it in `metal_servers`;
the `infra` workflow buys or takes over, wires and installs it. The one hand step is the Robot
webservice user, which Robot creates only in its UI.

## Three ways to get the server

| Mode | When | What the apply does |
| --- | --- | --- |
| `adopt` | A person ordered the server on Hetzner's website, which is the only way to buy an EX44 or AX41 | Never calls the order API. Checks with `GET /server/<server_number>` that the server is on this account, its product starts with `product_prefix`, it is in `location` and not cancelled; refuses anything else; names it in Robot and records it. While `server_number` is null the node is skipped and nothing calls Robot. |
| `auction` | A server market offer is acceptable | The plan picks the cheapest offer that meets the criteria (CPU allowlist with core counts, memory, disk type, eu-central datacenters, a monthly ceiling with the IPv4 address, no setup fee) and shows its id, CPU, memory, disks, datacenter and price; the apply re-checks and orders exactly that id, test order first, and fails without ordering when it was sold in between. |
| `order` | Robot's order API sells the product | Orders it once within `max_monthly_eur` and `max_setup_eur`. |

All three refuse more servers than are declared, keep the order in OpenBao so nothing is bought
twice, and never order when a server with the node's name exists. Every declared metal node is
disk-encrypted from its first install. The CPU vendor (declared for `adopt` and `order`, taken from
the bought CPU for `auction`) picks the KVM module; the metal image carries both `intel-ucode` and
`amd-ucode`.

### The declaration: `auction`

```hcl
"unfold-metal-1" = {
  mode = "auction"
  auction = {
    cpu_cores = {
      "AMD Ryzen 5 3600"    = 6
      "AMD Ryzen 7 3700X"   = 8
      "AMD Ryzen 7 7700"    = 8
      "Intel Core i7-8700"  = 6
      "Intel Core i9-9900K" = 8
      "Intel Core i5-12500" = 6
      "Intel Core i5-13500" = 14
      "Intel XEON E-2176G"  = 6
      "Intel XEON E-2276G"  = 6
    }
    min_cores       = 6
    min_memory_gb   = 64
    disk_type       = "NVMe"
    datacenters     = ["FSN1", "NBG1", "HEL1"]
    max_monthly_eur = 65
    max_setup_eur   = 0
  }
  private_host = 31
}
```

| Criterion | Why |
| --- | --- |
| The CPU allowlist | x86-64 with VT-x or AMD-V, six cores or more, so Kata VMs get whole cores beside gVisor CI (ADR 0009). The names are Robot's spelling (`Intel XEON E-2176G` is upper case there). The Xeon E3-1275 v5/v6 and i7-6700/7700 the market sells most are left out: four cores. |
| `min_cores = 6` | the floor every allowlisted CPU must meet; the variable refuses a CPU listed with fewer |
| 64 GB | Kata guests, gVisor CI and the snapshots of the kata-sr test share the node's memory. On the market 32 GB and 64 GB offers sell at the same floor price, so 32 GB saves nothing |
| `NVMe` | the install writes Talos to `nvme0n1` and wipes both NVMe disks |
| FSN1, NBG1, HEL1 | Hetzner's eu-central zone, where the vSwitch reaches the Cloud Network |
| 65 EUR, setup 0 | the ceiling this runbook has always held, including the primary IPv4 address |

A second server for the cross-node part of the kata-sr test names only the CPU `unfold-metal-1`
got in its `cpu_cores`, so the saved vCPU state loads on it.

### Bringing the EX44 or AX41 in when it is back

This replaces the auction declaration above, and only while the auction has ordered nothing: once
OpenBao records an order for `unfold-metal-1`, that server is the node.

1. Order it on the website: *Dedicated* → EX44 (or AX41) → location FSN1, NBG1 or HEL1, no
   operating system needed, primary IPv4 included. Note the server number Robot shows.
2. One pull request declares it:

   ```hcl
   metal_servers = {
     "unfold-metal-1" = {
       mode           = "adopt"
       server_number  = 2345678
       product_prefix = "EX44"
       cpu_vendor     = "intel"
       location       = "FSN1"
       private_host   = 31
     }
   }
   ```

   (`product_prefix = "AX41"` and `cpu_vendor = "amd"` for an AX41.) Merge it, then plan and apply
   with the digest.

## Once: the Robot webservice user

1. In Robot: *Settings* → *Web service and app settings* → create the webservice user. Robot allows
   one per account and shows its password once.
2. From a homelab-cluster checkout:

   ```sh
   just secret-set hetzner/unfold-robot ROBOT_USER
   just secret-set hetzner/unfold-robot ROBOT_PASSWORD
   ```

The OpenBao policy `ci-unfold-cluster` (homelab-cluster) lets the `infra` workflow read it, and
lets it write `secret/unfold-cluster/metal/*`, where the apply records each server's order,
server number and MAC address.

## What an apply does

A plan-only run reads Robot without changing anything: the product, its monthly price in FSN1 with
the primary IPv4 address, and its setup fee. A price above `max_monthly_eur` (65 EUR net) or a setup
fee above `max_setup_eur` (0) fails the plan. The plan shows `terraform_data.metal_order` with that
price; that plan's digest is what an apply approves.

The apply then runs, in order:

| Step | Resource | What happens |
| --- | --- | --- |
| Order | `terraform_data.metal_order` | `scripts/robot.sh order`: no order when Robot has a server named `unfold-metal-1`, when OpenBao records an order for it, or when an order for the product is in process (that one is adopted). Never past the number of declared servers. It re-checks the price, places a test order, then the real one with the primary IPv4 addon, records the transaction id in OpenBao at once, waits up to two hours for the server, and names it `unfold-metal-1` in Robot. |
| vSwitch | `terraform_data.robot_vswitch`, `hcloud_network_subnet.vswitch`, `terraform_data.metal_vswitch_membership` | Creates the vSwitch `unfold-main` on VLAN 4000 once, couples it to the Cloud Network as the subnet `10.64.1.0/24`, and adds the server. |
| Firewall | `terraform_data.metal_robot_firewall` | Sets the Robot firewall (below). It filters the public port and the vSwitch alike. |
| Install | `terraform_data.metal_install` | `scripts/robot.sh install` (below). Only when `talos/metal-image.yaml` is pinned. |
| Config | `talos_machine_configuration_apply.metal` | Hostname, pool labels and taint, the `kata-sr` capability label and the `erofs` module ([kata-sr test](kata-sr-test.md)), kubelet provider id `hrobot://<number>` and reservations, gVisor on KVM, the public link by MAC with DHCP, VLAN 4000 at MTU 1400 with `10.64.1.31/24` and a route to `10.64.0.0/16` through `10.64.1.1`, the tailnet join, the host firewall. |

The metal node runs without the hcloud cloud provider: it is not a cloud server, and the cloud
controller has no Robot credentials, which would let it order and reset servers. The kubelet sets
the provider id `hrobot://<number>` itself, so the controller cannot take the node for a deleted
cloud server; it logs that it has no Robot client for that node, and that line is expected. The
node sets `instance.hetzner.cloud/provided-by=robot` itself, which keeps the hcloud CSI node plugin
off it.

An order Hetzner has not delivered within two hours fails the apply; the next apply waits for the
same order again and never orders twice.

### The Robot firewall

The Robot firewall is stateless and takes ten input rules. Inbound IPv6 is dropped except ICMPv6.

| Rule | Admits |
| --- | --- |
| `private-network` | everything from `10.64.0.0/16`, the Cloud Network over the vSwitch |
| `icmp` | ICMP |
| `dhcp` | UDP to 68, Hetzner's DHCP answers |
| `tcp-replies` | TCP with ACK to 32768-65535, replies to the node's own connections |
| `udp-replies` | UDP to 32768-65535, replies to DNS, NTP and the tailnet |
| `tailscale` | UDP 41641, direct tailnet paths |
| `admin-tcp-N` | TCP from each IPv4 range in `ADMIN_CIDRS`: the rescue system's SSH during an install, apid after it. At most four ranges. |

No port serves the internet. The Talos host firewall behind it admits only apid from the admin
ranges, the tailnet and the private network, and the cluster's ports from the private network
([host firewall](host-firewall.md)). The node is a worker, so 6443 is not served there.

### The install and its guard

1. If the server answers as Talos in maintenance mode and OpenBao records its MAC address, the
   install has run: nothing happens. If it answers as a configured Talos, the install refuses.
2. A fresh SSH key is registered in Robot, the rescue system armed with it, the server reset. The
   rescue host key must be one Robot announced.
3. Before that, the runner downloads the disk image from the private registry with the pull
   token and checks its manifest and layer digests; a wrong pin or token stops here, before the
   server is touched. The image is copied into the rescue system, which refuses if any disk holds
   Talos partitions, records the MAC address of the public link, checks the image again, wipes
   both NVMe disks and writes it to `nvme0n1`. The SSH key is removed from Robot.
4. The server reboots into Talos maintenance mode and the machine config follows.

**Reinstalling** wipes the node. Raise `install_generation` of that server in `infra/variables.tf`
in a reviewed pull request; nothing else lifts the guard.

## The image pin

`talos/metal-image.yaml` pins the installer and the disk image by tag and digest. Merging a
version bump in `webgrip/talos-kata-extension` releases both to the private organisation
`webgrip-talos`; Renovate here sees the new tag and opens one pull request for both, and CI runs
`scripts/check-metal-image.sh` on it. Merge it, then plan and apply. Until the first release the
file holds all-zero digests and nothing is installed: an apply before it orders the server, puts it
on the vSwitch and sets its Robot firewall, and the install follows in the first apply after the
pin. The first pin must be a release whose installer and disk image carry the `kata-sr` handler
beside `kata`; an older one leaves `kata-sr` pods failing to start, and nothing else.

The images are private. The pull token is minted through Forgejo's API by homelab-cluster's
`unfold-metal-image-provisioner`: user `webgrip-ci`, scope `read:package` only, in OpenBao
`unfold-cluster/metal-image-pull`. It can download any package `webgrip-ci` can read and do
nothing else; Forgejo has no narrower scope for packages (ADR 0001).

## Fallbacks

| Symptom | Change |
| --- | --- |
| gVisor pods fail on KVM | `gvisor_platform = "systrap"` for that server |
| A CI build fails with `operation not permitted` under gVisor | `gvisor_oci_seccomp = false` |
| Kata misbehaves | remove `runtime.webgrip.io/kata` from `local.metal_labels`; new Kata pods stay away |
| `kata-sr` misbehaves | remove `runtime.webgrip.io/kata-sr` from `local.metal_labels`; stock `kata` is not affected ([kata-sr test](kata-sr-test.md#removing-everything)) |
| An order Hetzner cancelled | read the order in Robot, then remove its `transaction_id` from `secret/unfold-cluster/metal/unfold-metal-1` before the next apply |

## The stock watcher

homelab-cluster's CronJob `hetzner-stock-watch` reads, once an hour, the same public data Hetzner's
own configurator uses: `getServerConfig/` of the EX44 and AX41 configurator pages for their product
ids, and `live_data_upfront.json` for the datacenters each product id can be ordered in right now.
It never orders and needs no credential. It publishes
`hetzner_dedicated_orderable{product, datacenter}` to VictoriaMetrics, and the alert
`HetznerMetalServerOrderable` fires once while one of them is orderable in FSN1, NBG1 or HEL1.

Its limits: the data is an undocumented feed of Hetzner's website, not an API, so a site change can
break it; the alert `HetznerStockWatchBroken` fires when the watcher cannot read it. An offer seen
can be gone again by the time someone orders.

## Cancelling a server

Cancellation stays a person's act: Robot → *Servers* → the server → *Cancellation*. Robot's
cancellation API exists and is not automated on purpose. Remove the server from `metal_servers` in
the same week, or the next apply orders it again.

## Proof after the first install

Run the `infra` workflow in `diagnose` mode. It must show:

1. `kubectl get nodes`: `unfold-metal-1` Ready, with runtime handlers `kata`, `kata-sr` and
   `runsc`.
2. `talosctl get extensions`: `kata-containers` `4.3.1-webgrip.1`, `kata-sr`, `gvisor`,
   `tailscale`, and the microcode of the CPU bought; `erofs` in `/proc/filesystems`; `/etc/unfold-sandbox/runsc.toml` with `platform = "kvm"`; `/dev/kvm` present;
   `vswitch0` with MTU 1400.
3. Set `suspend: false` on `kubernetes/platform/sandbox-probes/kata-probe.cronjob.yaml` in a pull request once the node is Ready with the `kata` handler. The declaration alone does not bring the handler: the node is installed only after the image pin, so until then the probe stays suspended, because its pods could only wait Pending. Then the `kata-probe` log: a guest kernel that differs from the node's `kernelVersion`, `seccomp=2`.
4. The `gvisor-probe` log: kernel `4.4.0` on the metal node.
5. The annotation guard refusing the dry-run pod with a Kata annotation (`sandbox-annotations`).
6. The Robot firewall active with the rules above.

Then run the `ci-smoke` workflow: it builds and pushes an image under gVisor and rebuilds it from
the cache alone.
