# Unfold production

Production Unfold and Ploeg for `https://app.unfoldhq.dev`. **It is written and tested, and not deployed**: nothing in `kubernetes/clusters/main` names it, so Flux does not see it. This page says what it is, what only the owner can do, and the order in which it goes live. Everything is in `kubernetes/apps/unfold-production/`.

It exists because staging breaks a rule production must keep. On staging, model-directed code shares a node with Ploeg's database, the LiteLLM master key and Unfold's store key, behind one sandbox ([ADR 0017](../adr/0017-staging-runs-here-with-agents-under-gvisor-on-the-hub.md)). In production, agents run on servers of their own ([ADR 0019](../adr/0019-production-agents-run-on-their-own-pool.md)).

## What runs where

| Namespace | What | Placement |
| --- | --- | --- |
| `unfold-production` | Unfold, ploegd, `ploeg-db`, `authentik-relay`, the `clickup-webhook` job | hub |
| `litellm-production` | LiteLLM with production's own provider keys and budgets, `litellm-db` | hub |
| `unfold-production-workers` | Ploeg's credential gateway | hub |
| `unfold-production-workers` | Ploeg's Run pods, started by KEDA when a Run waits, under `gvisor-runs` | `runs` pool only |
| `unfold-production-workspaces` | Unfold's agent workspaces, under `gvisor-runs` | `runs` pool only |

What differs from staging, besides the names:

* **A Run's pod holds no credential.** Ploeg's credential gateway holds the forge token and the model key and makes the calls. The pod references no Secret, mounts no service-account token, and reaches the gateway and DNS only.
* **KEDA starts Runs.** Staging's CronJobs start a pod every two minutes to ask for work, which would keep a server up all day. KEDA counts waiting Runs in `ploeg-db` with a read-only login, and the pool goes back to zero servers about ten minutes after the last Run.
* **A pinned release.** The chart is pinned by tag and digest and moves in a pull request. Staging follows every candidate.
* **GitHub is the forge**, through a GitHub App, so production does not need the homelab's Forgejo. ClickUp is the board.
* **Backups from the first day.** Both databases include the backup component ([postgres databases](postgres-databases.md)).
* **The store key is a Secret**, not a file beside the data it encrypts.

A Run after a quiet period waits about five minutes for its server to boot.

## What proves it

`scripts/test-production-isolation.sh` renders the tree as Flux does, and fails when an agent could land beside the databases or keys, reads a Secret or mounts a token, or when anything else leaves the hub. It sends every built-in object to a throwaway API server that carries this cluster's admission policies and the chart's own. `--mutation-test` breaks each rule and requires the check to notice. CI runs it on every change to the files it reads.

The same script refuses to let `kubernetes/clusters/main` name `unfold-production` while staging's agents are still on the hub, while the cluster-autoscaler has no `runs` group, or while a placeholder is left in `ks.yaml`.

Not proven, because it needs the running cluster: a server booting in the `runs` pool, KEDA reading the queue, the sign-in, and a Run from ticket to pull request.

## Secrets only you can seed

From a homelab-cluster checkout. Each command asks for the value without showing it.

```sh
just secret-set unfold-main/production/litellm fireworks-api-key
just secret-set unfold-main/production/litellm hetzner-inference-api-key
just secret-set unfold-main/production/clickup api-token
just secret-set unfold-main/production/github-app private-key
```

| Value | Where it comes from |
| --- | --- |
| `fireworks-api-key`, `hetzner-inference-api-key` | A production key from each provider, never staging's, with a monthly cap |
| `api-token` | The ClickUp token of a member made for production. Never staging's bot: assigning that member starts paid work |
| `private-key` | The private key of the GitHub App Ploeg works through, as the whole PEM file. The App gets Contents and Pull requests (read and write), Checks and Commit statuses (read), on the repositories Ploeg may change, and nothing more ([Ploeg's guide](https://github.com/ploeg-hq/ploeg/blob/development/docs/how-to/connect-github-as-a-forge.md)) |

The backup keys are shared with staging and are in [postgres databases](postgres-databases.md). Every other Secret is generated in the cluster. ADR 0007 names `secret/unfold-main/litellm/providers/<provider>` for the provider keys; staging settled on `unfold-main/<environment>/litellm`, and production follows staging.

## Going live, in this order

1. **The pool.** Run an `infra` apply after the pull request that adds the `runs` pool is merged. It writes the pool's boot config and creates no server.
2. **Staging's agents leave the hub.** Merge the pull request that gives the cluster-autoscaler its `runs` group (minimum 0, maximum 2, `cpx42`, `nbg1`) and moves staging's Runs and workspaces to `gvisor-runs`. Not before step 1: the autoscaler exits when a group has no boot config, and CI scaling stops with it.
3. **Prove the pool on fixture data.** [One Run on staging](unfold-staging.md#after-the-move-to-the-runs-pool) boots a server, finishes on it and leaves none behind.
4. **Backups.** The bucket and both keys exist, and staging's first restore drill passed.
5. **Secrets.** The four above.
6. **Values in `ks.yaml`.** The ClickUp Workspace, List and member, and the GitHub App's id and login (`<app>[bot]`, in quotes) replace the placeholders.
7. **Sign-in.** An Authentik client `unfold-production`, public with PKCE, with `https://app.unfoldhq.dev/api/auth/oidc/callback` as its redirect.
8. **The public name.** A tunnel, its DNS record and an Access application for `app.unfoldhq.dev` in `infra/`, and `cloudflared` in a namespace `unfold-production-edge`, as [staging's edge](unfold-staging-edge.md) has them. The network policies already admit that namespace.
9. **Turn it on.** Add `../../apps/unfold-production` to `kubernetes/clusters/main/kustomization.yaml`.
10. **The GitHub webhook.** On the target repository, to `https://app.unfoldhq.dev/webhooks/forge/github`, content type JSON, for pull requests, pull request reviews, check runs and statuses. Its secret is generated in the cluster and takes the break-glass kubeconfig to read: `kubectl -n unfold-production get secret ploeg-forge-webhook -o jsonpath='{.data.PLOEG_GITHUB_FORGE_SECRET}' | base64 -d`.
11. **Prove it.** One ticket on the List becomes a pull request. Check the node: `kubectl -n unfold-production-workers get pods -o wide` shows the Run on an `unfold-runs` server and the gateway on `unfold-app-1`. When no Run starts, look at KEDA's access first: `kubectl -n unfold-production logs deploy/ploeg | grep ploeg_observer` must say `grants applied`; `role absent` means ploegd started before the database had the role, and a restart fixes it.

Memory is not in the way. Production requests 2.0 GiB on the hub and staging 2.1 GiB, of the 7.08 GiB a CX33 can give, once no agent runs there.

## What still depends on the homelab

| What | Effect when the homelab is down | Without the homelab |
| --- | --- | --- |
| Secrets, from its OpenBao | Running pods keep theirs. A new or changed secret does not arrive | An OpenBao in this cluster ([ADR 0015](../adr/0015-production-stays-operable-without-the-homelab.md) part 1) |
| Sign-in, through its Authentik | Nobody new signs in | The identity broker of Unfold ADR-0058. Google directly does not work yet: Unfold maps roles from a groups claim and Google sends none |
| Forgejo, for merging and CI, and the `unfold-infra` runner | No change reaches production | GitHub as the source of this repository; its mirror is already what Flux reads |

The forge, the board, the model providers and the images do not depend on it.

## Not covered yet

* The volume `unfold-data`, with Unfold's own database, has no backup. Losing it loses sessions and links, not Ploeg's ledger.
* Alerts for production. Staging's rules name staging's namespaces.
