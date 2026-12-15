# The kata-sr snapshot/restore test

**State on 2026-12-15: prepared, not run.** `unfold-metal-1` is declared in `auction` mode
([metal node](metal-node.md)) but not yet bought or installed, and the metal image with the
`kata-sr` handler is not released yet (`talos/metal-image.yaml` still holds the all-zero
placeholder). Nothing below has run on a node.

## What the test is

The question is whether a running Kata guest on our metal node can be frozen to disk and brought
back, and what that costs: snapshot time, the pause of the source, snapshot size, restore time and
the host memory of a restored guest. A restored guest must keep its processes, its memory, a
terminal it owns and its files; its TCP connections break, because a restored pod gets a new IP.

The test uses a second containerd handler, `kata-sr`, beside the stock `kata` handler on the same
node. `kata-sr` is Kata's runtime-rs shim with Cloud Hypervisor, built from Microsoft's
`microsoft/kata-containers` fork (`msft-main`), the only implementation with working
snapshot/restore today; upstream Kata has an open RFC
([kata-containers#14505](https://github.com/kata-containers/kata-containers/issues/14505)) and a
draft that needs a patched kubelet and containerd, which Talos does not ship. The handler is
configured with `shared_fs = "none"` and `memory_restore_mode = "copyonwrite"`, and its rootfs is
EROFS, which Talos's containerd does not serve itself: the extension brings an out-of-process EROFS
snapshotter as an extension service. `webgrip/talos-kata-extension` builds all of it into the
metal installer and disk image; its documentation is the reference for the handler's
configuration.

**Production is not part of this test.** Agent Runs of the `isolated` class keep running under
`kata`, and CI under `gvisor` (ADR 0001, ADR 0002). `kata-sr` is admitted in one namespace,
`kata-sr-test`, and nowhere else.

## What is in place

| Piece | Where | What it does |
| --- | --- | --- |
| Handler `kata-sr` and the EROFS snapshotter | the metal installer and disk image from `webgrip/talos-kata-extension`, pinned in `talos/metal-image.yaml` | a containerd runtime `kata-sr` and the extension service `ext-erofs-snapshotter` |
| `erofs` kernel module | `infra/metal.tf`, `local.metal_kata_sr_module_patch`, a `KernelModuleConfig` on every metal node | the snapshotter refuses to start without it |
| Label `runtime.webgrip.io/kata-sr: "true"` | `infra/metal.tf`, `local.metal_labels` | the capability label the RuntimeClass selects, like `runtime.webgrip.io/kata` |
| RuntimeClass `kata-sr` | `kubernetes/platform/kata-sr/runtimeclass.yaml` | handler `kata-sr`, the same overhead as `kata`, the metal pool's toleration |
| Namespace `kata-sr-test` | `kubernetes/platform/kata-sr/namespace.yaml` | PodSecurity `restricted`; the only place `kata-sr` runs |
| `sandboxed-workloads` | `kubernetes/platform/admission-policies/` | every pod in `kata-sr-test` must use `kata-sr`; no pod anywhere else may. An `isolated` or `hardened` pod still needs `kata` or `gvisor`, so no Run can be moved onto `kata-sr` |
| `sandbox-annotations` | same | grants `io.katacontainers.snapshot-name`, and only that annotation, to a `kata-sr` pod in `kata-sr-test` |
| Runtime alerts | `kubernetes/platform/observability/app/alerting/rules/runtime.yaml` | `containerd-shim-kata-sr-v2` and `cloud-hypervisor-sr` count as a sandbox's own runtime, like their stock counterparts |
| Helper pod and probe | `tests/kata-sr/` | applied by hand during a session, never by Flux (below) |

The containerd configuration of the `kata-sr` handler forwards only the
`io.katacontainers.snapshot-name` pod annotation to the shim. The admission policy is the second
fence: without its grant, `sandbox-annotations` refuses every `io.katacontainers.` annotation.

## Before the first session

The node must run an image that carries `kata-sr`. Check with the `infra` workflow in `diagnose`
mode, or with `talosctl` from the tailnet:

1. `talosctl -n <node> get extensions` lists the `kata-sr` extension beside `kata-containers`.
2. `talosctl -n <node> service ext-erofs-snapshotter` is running, and its log says it is serving.
3. `talosctl -n <node> read /proc/filesystems` lists `erofs`.
4. `kubectl get node unfold-metal-1 -o jsonpath='{.status.runtimeHandlers[*].name}'` names
   `kata`, `kata-sr` and `runsc`, and the node carries `runtime.webgrip.io/kata-sr=true`.
5. A stock `kata` pod still runs there: the `kata-probe` log is green.

If the snapshotter or containerd fails, stop. Nothing else on the node depends on `kata-sr`.

## Who runs it, and with which credential

Every session step is a person's. The operator role cannot create pods or `exec`
([Kubernetes login](kubernetes-login.md#who-may-do-what)), so the session uses the break-glass
admin kubeconfig (`tofu output -raw kubeconfig`), and every call lands in the audit log under it.
The test objects are created with `kubectl` and deleted at the end of the session, outside Flux,
because they exist for an hour and belong to one person's measurement; only the RuntimeClass, the
namespace and the policies are in Git.

## How a snapshot is taken

The runtime-rs shim serves a management socket per sandbox, `/run/kata/<sandbox-id>/shim-monitor.sock`.
A snapshot is one HTTP request on it: `PUT /snapshot` with the target directory as the body, which
is exactly what `kata-ctl snapshot create --sandbox-id <id> --path <dir>` sends. The source VM is
paused while its memory is written and resumes afterwards. The directory holds the VM's
`config.json`, `memory-ranges`, its state files, `kata-snapshot.json` and the container's EROFS
layers.

Talos has no shell and `talosctl` cannot reach the shim, so the request comes from a privileged
helper pod on the node, [tests/kata-sr/helper.yaml](../../tests/kata-sr/helper.yaml):

* It runs in `kube-system`, the only namespace where the admission policies allow a privileged pod
  and host paths (`host-access`, `pod-security-restricted`) and where Talos does not enforce
  PodSecurity. That is an exception for one session, not a grant: the helper is not in any
  policy's grant map, and it is deleted at the end of every session.
* It mounts `/run/kata` (the sockets), the snapshot root `/var/lib/kata-containers/snapshots`
  (with `HostToContainer` propagation, at the host's own path, because the shim reads the body as
  a host path) and, read-only, containerd's task bundles, whose `config.json` maps a pod to its
  sandbox id. `hostPID` lets it read Cloud Hypervisor's memory from `/proc`.
* It is not shipped through Flux: a privileged pod that never goes away would be a standing hole
  in every node policy for a test that runs a few hours.

Tetragon sees everything the helper does: each `kubectl exec` into it fires
`UnfoldPodExecOutsideInitTree` for `kube-system/kata-sr-helper`. That alert is expected during a
session and a finding at any other time.

## How a restore works

No host command is needed. A pod with `runtimeClassName: kata-sr`, the annotation
`io.katacontainers.snapshot-name: <name>` and a spec identical to the source's boots the guest from
`/var/lib/kata-containers/snapshots/<name>` instead of booting it fresh. The shim compares a hash of
the canonical OCI spec (process, environment without `HOSTNAME`, mounts, resources,
`oomScoreAdj`, seccomp) and refuses a restore whose spec differs. On restore it sets the guest's
date, hostname, RNG seed, IP address and routes to the new pod's.

So source and restored pods come from one template, `tests/kata-sr/kata-sr.sh probe`, which keeps
the spec restore-friendly:

* Guaranteed QoS (requests equal limits), so `oomScoreAdj` is the same on every node.
* No service-account token and no service links, so the environment and mounts do not change
  between pods, and no token of a deleted pod lives on in a restored guest.
* No volumes. With `shared_fs = "none"` a volume is copied into the guest once at start and guest
  writes never reach it, so a PersistentVolumeClaim would silently stop being one. This is the
  main gap before any production use: a Run's workspace volume does not survive this mode.

## A session

From a checkout, with the break-glass kubeconfig in `KUBECONFIG`:

```sh
cd tests/kata-sr
k() { mise exec -- kubectl "$@"; }

k apply -f helper.yaml
k -n kube-system wait --for=condition=Ready pod/kata-sr-helper --timeout=120s
k -n kube-system exec kata-sr-helper -- sh -c 'd=/var/lib/kata-containers/snapshots; head -c 1M /dev/urandom > $d/.a && cp --reflink=always $d/.a $d/.b && echo reflink-ok; rm -f $d/.a $d/.b'
```

The reflink check must print `reflink-ok`: the fork falls back to `/bin/cp` when a reflink fails,
and Talos has no `/bin/cp`.

| Step | Commands | Records |
| --- | --- | --- |
| Boot a `kata-sr` guest | `./kata-sr.sh probe sr-src \| k apply -f -`, then `k -n kata-sr-test logs -f sr-src` | one JSON line a second with `pty_ok` and `mem_ok` true; `./kata-sr.sh rss sr-src` after a minute |
| Snapshot | `./kata-sr.sh snapshot sr-src sr-1`, then `./kata-sr.sh size sr-1` | the PUT's duration; the largest `wall_step` in the source's log around it is the pause; the size against the guest's memory |
| Restore while the source runs | `./kata-sr.sh probe sr-dst sr-1 \| k apply -f -` | created, started and Ready times; the log continues with the same `pid` and `boot_id`, `n` and `file_counter` continue from the snapshot, `wall_step` jumps by the snapshot's age while `mono_step` stays near 1; `hostname` is the new pod's |
| A second clone | `./kata-sr.sh probe sr-dst2 sr-1 \| k apply -f -`, then `./kata-sr.sh rss sr-dst` and `rss sr-dst2` | copy-on-write restore shares the snapshot's page cache, so both stay far below the guest size |
| Restore after the source is gone | `k -n kata-sr-test delete pod sr-src sr-dst sr-dst2`, then `./kata-sr.sh probe sr-dst3 sr-1 \| k apply -f -` | the real resume case |
| A changed spec is refused | `./kata-sr.sh probe sr-bad sr-1 \| sed 's/value: "512"/value: "256"/' \| k apply -f -` | a sandbox creation error in `k -n kata-sr-test describe pod sr-bad`, no running guest, and the node unharmed |

`kubectl exec` sessions into a source do not survive a restore: they are CRI streams of the old
pod. The terminal that survives is the one the probe owns inside the guest (`pty_ok`).

A second, identical server joins only after this test passes on `unfold-metal-1`. A cross-node
restore loads the saved vCPU state on another CPU, so that server's auction criteria name exactly
the CPU model `unfold-metal-1` got, and its microcode must match (`talosctl read /proc/cpuinfo`
on both).

## Threats

* **A snapshot is the guest's whole memory, unencrypted.** Keys, tokens and session state of
  whatever ran in the guest land in `/var/lib/kata-containers/snapshots` on the node's EPHEMERAL
  volume. That volume is LUKS2-encrypted at rest (every metal node is, from its first install), but
  anyone with root on the node, or a privileged pod, reads the snapshot in clear. Run only the probe
  in `kata-sr-test`, never a real Run or real credentials, and wipe the directory after every
  session.
* **Any pod allowed to use the handler can restore any snapshot by name.** The annotation is the
  only selector, and every snapshot under the snapshot root is reachable from every `kata-sr` pod.
  That is why `kata-sr` and the annotation are confined to `kata-sr-test`. A production design
  needs a snapshot root per tenant, a check that a pod may restore that name, and encryption of the
  snapshot itself.
* **The helper is a privileged pod with `hostPID`.** It is root on the node for as long as it runs.
  It exists only during a session and is deleted at its end.
* **The fork is one vendor's preview.** Its API and on-disk format will change before upstreaming;
  treat every number as directional.

## Cleanup after every session

```sh
k -n kata-sr-test delete pods --all
./kata-sr.sh wipe
./kata-sr.sh list
k -n kube-system delete pod kata-sr-helper
```

Delete the pods before wiping: a copy-on-write restored guest maps its snapshot file for as long as
it runs.

## Removing everything

One pull request reverts:

1. `kubernetes/platform/kata-sr/` and its line in `kubernetes/clusters/main/kustomization.yaml`
   (the RuntimeClass and the namespace; delete every `kata-sr` pod first).
2. The `kata-sr` entries in `sandboxed-workloads` and `sandbox-annotations`, their fixtures and the
   two RuntimeClass and namespace objects in `tests/admission-policies/cluster-objects.yaml`, and
   the rows in [admission policies](admission-policies.md). The policies merge in the same pull
   request as the removal of the namespace: with no `kata-sr-test` namespace, their grants match
   nothing.
3. The label and the `erofs` module in `infra/metal.tf` and their tests, then an `infra` apply,
   which rewrites the node's config; the module unloads at the next reboot.
4. `tests/kata-sr/` and this runbook.
5. The handler itself leaves with the next metal image released without `kata-sr` in
   `webgrip/talos-kata-extension`, and Renovate's pin of it here.

## Not verified

* Nothing here has run: the handler, the EROFS snapshotter, the helper and the probe are untested
  on a node, and the extension is built in a parallel pull request of `webgrip/talos-kata-extension`.
* That the Talos kernel builds `erofs` as a module rather than in: if it is built in, the
  `KernelModuleConfig` fails and has to go.
* That `/var` (XFS) supports reflinks on this node (the session's first check).
* That `node:24.21.0-bookworm` carries `script`, `bash`, `curl` and `pgrep`, which the probe and
  the helper use.
* That `copyonwrite` restore works with this kernel's settings.
