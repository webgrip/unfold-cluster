---
status: proposed
date: 2026-12-24
---

# ADR 0019: Production agents run on their own server pool, which a RuntimeClass of its own opens to them alone

## Context and problem statement

[ADR 0017](0017-staging-runs-here-with-agents-under-gvisor-on-the-hub.md) accepts that staging's agents share the hub node with `ploeg-db`, the LiteLLM master key and Unfold's store key, behind one sandbox, and says production does not inherit it: before production, Runs move to a `runs` pool or a metal node. The metal node is not ordered. [ADR 0013](0013-control-planes-stay-small-and-a-system-pool-carries-the-platform.md) part 5 describes the pool, but expects workloads to tolerate its taint themselves, and neither chart can: Ploeg's worker pods and Unfold's workspace pods accept no tolerations and no pod annotations (checked in chart `0.4.0-rc.214`).

How do production's agents get to the pool, and how does nothing else get there?

## Considered options

* **A. A second RuntimeClass, `gvisor-runs`,** with the pool's node selector and toleration in its `scheduling` block. The charts already take a RuntimeClass name.
* **B. Wait for both charts to accept tolerations.** The pool then waits for two releases, and a forgotten value puts an agent back on the hub or leaves it Pending.
* **C. Let the `gvisor` class tolerate `runs` too.** CI and staging use that class, so a CI job could land beside a production agent.
* **D. Patch the CronJobs with a Helm post-renderer.** It does not reach the workspace pods, which Unfold creates at run time.

## Decision

Option A.

1. **The pool** is `runs` as ADR 0013 part 5 describes it: CPX42 in nbg1, 0 to 2, `first_host` 41, labels `node.webgrip.io/pool=runs`, `runtime.webgrip.io/gvisor=true` and `isolation.webgrip.io/class=hardened`, taint `node.webgrip.io/pool=runs:NoSchedule`. OpenTofu creates none of its nodes. They boot like CI nodes, without a tailnet key, so an escape from a sandbox reaches no homelab port.
2. **`gvisor-runs`** has the same handler as `gvisor`, selects `node.webgrip.io/pool: runs` and tolerates only that pool.
3. **Admission holds both directions.** `sandboxed-workloads` requires `gvisor-runs` of every pod in `unfold-production-workers` and `unfold-production-workspaces`, unless the pod asks for `isolated`, which stays Kata. It refuses `gvisor-runs`, and a toleration for the pool, everywhere else. Node agents that tolerate every taint still run there, except from a sandboxed namespace.
4. **The credential gateway stays away from the agents.** Ploeg renders it in the workers' namespace, and it holds what a Run may not. The policy names that one Deployment, keeps it outside the sandboxes and refuses it on the `runs` pool.
5. **An agent's node stays until the agent is done.** The mutating policy `agent-pods-stay-until-done` adds `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` to every pod on `gvisor-runs`, and `sandboxed-workloads` refuses one that says otherwise.
6. **Staging's agents leave the hub before production's database arrives there.** ADR 0017 accepts them on the hub because everything beside them is fixture data and staging keys. Production's database and keys on the same node end that. Staging's two agent namespaces may already use `gvisor-runs`; the switch itself is part of going live.
7. **The node group comes after the apply.** The cluster-autoscaler exits at start when a node group has no node config (`No node config present for node group id`, `hetzner_cloud_provider.go`, 1.36.1), and the infra apply writes that config. The HelmRelease gets the `runs` group in a later change.

## Consequences

* Good, because a production agent that escapes gVisor lands on a node with no database, no master key, no store key and no tailnet.
* Good, because neither chart has to change, and a wrong RuntimeClass is refused instead of quietly scheduled on the hub.
* Good, because it costs nothing while no agent runs. A CPX42 is €0.1122 an hour ([capacity and scale](../architecture/capacity-and-scale.md)).
* Bad, because the first Run after a quiet period waits for a server to boot, about five minutes by the CI runbook.
* Bad, because an executor that polls with a pod every two minutes, as staging's CronJobs do, would keep a server up all day. Production uses Ploeg's KEDA executor, which starts a pod only for a waiting Run, and staging has to switch to it with the move.
* Bad, because the disk of an autoscaled node is not encrypted, as on the CI pool. Workspace volumes are, a Run's scratch space is not.
* Bad, because staging and production agents then share `runs` nodes. Both are `hardened`, neither pod holds a standing credential of the other, and a server of its own for staging would double the pool.

## Confirmation

* `infra/tests/runs_pool.tftest.hcl` proves the pool starts empty, that its node template matches what the node registers with, and that only `gvisor-runs` tolerates it.
* `scripts/test-admission-policies.sh --mutation-test` refuses an agent on the hub, without a sandbox or marked evictable, and a CI pod that names the class or tolerates the pool. It admits a correct agent that says nothing about eviction, which proves the mutating policy ran. It admits the credential gateway on the hub, and refuses it on the pool and refuses a look-alike of it.
* After the apply, a Pending agent creates exactly one CPX42 labelled `hcloud/node-group=runs`, deleted about ten minutes after the agent ends.
