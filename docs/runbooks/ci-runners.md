# CI runners: Forgejo jobs on the CI pool, with overflow on an autoscaled node

A job with `runs-on: unfold-ci` in any repository of the `webgrip` organisation runs on this cluster
inside gVisor and builds container images with a rootless BuildKit that lives and dies with the job.
Jobs run on the `ci` pool only: on `unfold-ci-1`, a fixed CPX42 that stays for now, so a job rarely
waits for a cold node. A job that finds no room there is Pending until the cluster-autoscaler adds a
second CPX42 to the pool, and that node goes away about ten minutes after its last job
([ADR 0004](../adr/0004-ci-baseline-on-the-hub-and-autoscaled-overflow.md),
[ci-autoscaler](ci-autoscaler.md)). RFC 0001 calls CI jobs untrusted: they run Renovate updates,
agent pull requests and anyone's branch. Everything below follows from that.

## The pieces

| Piece | Where | What it does |
| --- | --- | --- |
| KEDA | namespace `keda`, Flux Kustomization `keda`, on the control planes | Every 15 s reads `GET http://unfold-gateway.webgrip.dev:9150/waiting-jobs/unfold-ci` (a `metrics-api` trigger, value `waiting`) and starts one Job per waiting CI job. Nothing runs when nothing waits. |
| ScaledJob `forgejo-runner` | namespace `ci`, Flux Kustomization `ci-runners` | At most 6 job pods at once, RuntimeClass `gvisor`, which places them on a node labelled `runtime.webgrip.io/gvisor=true` and tolerates the `ci` taint. The pods require the `ci` pool (`nodeSelector` `node.webgrip.io/pool: ci`), as every runner ScaledJob does, because on the hub worker staging's agents preempt a runner in the middle of its job; the autoscaler adds a `ci` node when `unfold-ci-1` has no room. Each requests 1.55 CPU and about 3 GiB with gVisor's overhead, so four fit on a CPX42. PriorityClass `ci-runner` (-5, never preempts) keeps a runner from ever displacing another pod, and `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` keeps the autoscaler from moving a running job. |
| Job pod | `unfold-ci-1`, or an autoscaled `ci-<hex>` node | `register` (init): registers an ephemeral runner. `buildctl` (init): copies the BuildKit client and a wrapper that adds the client certificate. `buildkit-tls` (init): makes the pod's own CA and the `buildkitd` and runner certificates. `buildkitd` (sidecar): rootless BuildKit. `runner`: `forgejo-runner one-job`, steps run here. |
| Runner registration token | OpenBao `secret/unfold-main/ci/forgejo-runner`, key `registration-token` | Minted by the homelab's `unfold-ci-runner-provisioner` CronJob. Delivered as Secret `ci/forgejo-runner-registration`, mounted into the `register` init container only. |
| Job count | homelab `forgejo/forgejo-runner-queue`, behind the homelab gateway's tailnet port 9150 | Answers `{"label":"unfold-ci","waiting":N}`: the `webgrip` jobs in status `waiting` whose `runs-on` is `unfold-ci`. It reads Forgejo with the homelab KEDA scaler's existing token, which never leaves the homelab. Any other label is a 404, any other method a 501, and an unreadable queue a 502, never a zero. |

The registration token comes through the ClusterSecretStore `openbao-homelab` (runbook
[external-secrets](external-secrets.md)). Nobody creates or copies it.

## Why KEDA reads a number and not Forgejo

Forgejo 15.0 serves the job queue at three levels, and each needs more than KEDA should hold
(`routers/api/v1/api.go` at v15.0.10): the org's `/orgs/{org}/actions/runners/jobs` needs an
org owner (`reqOrgOwnership`), a repository's `/repos/{owner}/{repo}/actions/runners/jobs`
needs the repository's owner, which for an org repository is again an org owner
(`reqOwner`, access mode owner), and `/admin/actions/runners/jobs` needs a site admin. There
is no read-only or label-limited permission for it, no job-queued webhook (only
`action_run_success`, `action_run_failure` and `action_run_recover`), and no autoscaler of
its own. The homelab already has a site-admin scaler token for its own runners, so the
homelab counts the queue with it and publishes only the number. A CI job, this cluster or a
leaked Unfold secret can learn how many `unfold-ci` jobs wait, and nothing else.

A fixed pool of idle runners would need no count at all, and on a CX43 that is billed per
month it costs no money. It costs capacity and traffic instead: three idle job pods hold 4.5
vCPU and 9 GiB of requests on the node, every idle runner polls Forgejo's `FetchTask` about
every two seconds over the internet, around 130,000 requests a day for three, and a burst
beyond three waits. Restarting a pod after its one job also needs a controller, which is
what KEDA is. The count costs one small pod in the homelab and one request every 15 s.

## Why each pod registers its own ephemeral runner

The homelab's runners share one persistent runner identity across every pod. In host mode a job's
steps run in the runner's own container and can read that identity, and a runner identity can claim
any label: a hostile pull request could keep the token and pick up other repositories' jobs, secrets
included. Forgejo's answer is the ephemeral runner, which receives at most one job and is then
removed by Forgejo itself. So each pod registers a fresh ephemeral runner in an init container,
which is the only container that mounts the registration token. The runner container gets the
ephemeral runner's file and nothing else; after the one job, its token is worthless.

The registration token is the `webgrip` org's, the narrowest scope that serves every repository
of the org: Forgejo 15.0 has registration tokens for the instance, an owner or one repository
(`ActionRunnerToken` holds an owner id, a repository id and nothing else), none limited to a
label, and the API has no way to reset one. A token per repository would need a ScaledJob per
repository. What keeps it narrow is where it lives: only the `register` init container mounts it.

A pod that dies before it gets a job leaves an offline ephemeral runner behind; Forgejo keeps those
until someone removes them. The homelab provisioner removes offline `unfold-ci-*` ephemeral runners
once they are older than its previous run (a high-water mark of runner ids, kept beside the tokens),
so a runner that is still registering is never touched.

## Why BuildKit runs in the job pod, under gVisor

A shared BuildKit daemon, as in the homelab, would run every job's Dockerfile `RUN` steps in one
process tree with one cache: one hostile build could poison another's layers. Here every job gets its
own rootless `buildkitd` as a native sidecar, in the same gVisor sandbox as the steps, and it is gone
when the job ends. Layers are shared only through the registry cache in Zot, which a trusted job
never reads from a branch's tag.

What that costs, and what to check:

- Rootless BuildKit maps a range of user ids with `newuidmap`, which is setuid, so the `buildkitd`
  container needs `allowPrivilegeEscalation: true` and the default capability set. That is why `ci`
  enforces Pod Security `baseline` instead of the cluster's `restricted`. Inside gVisor the
  escalation only reaches gVisor's own kernel. The `pod-security-restricted` admission policy will
  report this container; it needs a recorded exception for container `buildkitd` in `ci` with
  RuntimeClass `gvisor` before that policy moves to Deny.
- Build steps run in BuildKit's process sandbox: each `RUN` step gets its own PID namespace and
  `/proc`, so it sees only its own processes and cannot signal `buildkitd`. Under runc that needs
  an unmasked `/proc`, which is why BuildKit's Kubernetes examples pass
  `--oci-worker-no-process-sandbox`; gVisor gives the pod its own `/proc` and lets runc mount
  another. The smoke workflow fails when the worker reports any `process-mode` other than
  `sandbox`.
- Every gVisor node runs runsc with `--oci-seccomp`, so each pod's seccomp profile applies inside
  the sandbox. Under `RuntimeDefault`, rootlesskit's `unshare` is refused (`failed to start the
  child: fork/exec /proc/self/exe: operation not permitted`) and runc cannot make a build step's
  session keyring. `buildkitd` therefore runs under the Localhost profile `buildkit-rootless.json`
  (`infra/templates/seccomp/`), which Talos installs on every gVisor node: moby's default profile,
  rendered for amd64 without `CAP_SYS_ADMIN`, plus `unshare`, `clone`, `clone3`, `setns`, the mount
  calls, `pivot_root`, `sethostname`, `setdomainname`, `keyctl`, `add_key` and `request_key`.
  Everything else the default refuses stays refused. Pod Security `baseline` allows Localhost;
  Unconfined it does not, and is not needed.
- The `runner` container, where the job's steps run, cannot use `RuntimeDefault` either. That
  profile answers `clone3` with `ENOSYS` so glibc falls back to `clone`, but runsc up to and
  including the release Talos 1.14 ships (gVisor 20260831.0) discards a rule's `errnoRet` and
  answers `EPERM` ([gVisor issue 14688](https://github.com/google/gvisor/issues/14688)). glibc 2.34
  and later on amd64 treat that as fatal, so no thread starts: `git clone` fails with
  `getaddrinfo() thread failed to start`, and so does anything else that starts a thread. The
  container therefore runs under `ci-runner.json`: containerd 2.3.7's `RuntimeDefault` for amd64
  with no capabilities, except that `clone3` hits `SCMP_ACT_TRACE`. Without a tracer the kernel
  answers that with `ENOSYS`, gVisor's sentry included, so glibc falls back to `clone`, which stays
  filtered on namespace flags. A job that traces its own child with `PTRACE_O_TRACESECCOMP` can
  still pass `clone3`; `unshare`, `setns`, `mount` and the keyring calls stay refused. Every gVisor
  node installs both profiles, and the autoscaled CI node gets its config gzipped so both fit in
  Hetzner's 32 KiB of user data. Once Talos ships a gVisor release with the fix (merged
  2026-10-12), the container goes back to `RuntimeDefault` and `ci-runner.json` goes.
- `buildkitd` listens on `tcp://127.0.0.1:1234`, not on a Unix socket in a shared `emptyDir`. Under
  gVisor each container sees an `emptyDir` through its own mount, so a socket `buildkitd` creates in
  one is not there for the runner (`dial unix /run/buildkit/buildkitd.sock: connect: no such file or
  directory`). gVisor can share the volume inside the sandbox, but only through `dev.gvisor.*` pod
  annotations, which the `sandbox-annotations` admission policy refuses. The containers of a pod
  share one network stack, so loopback reaches `buildkitd` from the runner and from nothing outside
  the pod.
- Loopback alone would also let a Dockerfile `RUN` step drive `buildkitd`: build steps share the
  pod's network (`worker.network: host`). `buildkitd` therefore requires mutual TLS on TCP, as
  BuildKit's own Kubernetes examples do. The `buildkit-tls` init container makes a P-256 CA valid
  for one day that can sign only end certificates (`pathlen:0`), issues a server certificate for
  `127.0.0.1` and one client certificate, and deletes the CA key before `buildkitd` starts. The
  server files go into the `buildkit-server-tls` volume, which only `buildkitd` mounts. The
  client files go into `buildkit-client-tls`, which only the runner mounts, outside `/work`.
- The probes use a second listener, the image's default Unix socket
  `/run/user/1000/buildkit/buildkitd.sock`, inside the `buildkitd` container. It is not in a
  volume, so no other container and no build step has it, and the client key stays out of
  `buildkitd`.
- A `RUN` step sees neither TLS volume nor the socket, and cannot reach them through
  `/proc/<pid>/root` either. Its TCP connection fails the handshake (`error reading server
  preface: EOF`). The smoke workflow proves all three under gVisor. RFC
  [0004](../rfc/0004-ci-jobs-cannot-reach-past-their-own-repository.md) part 4.
- `buildctl` has no environment variable for its TLS files, so `/opt/ci/bin/buildctl` is a wrapper
  that runs the real client, `/opt/ci/bin/buildctl.real`, with `--tlsdir /run/buildkit/client`.
- The snapshotter is left to BuildKit's own detection. The smoke workflow prints which one it chose
  (`buildctl debug workers --verbose`); `native` works everywhere but copies every layer.

If rootless BuildKit cannot run under gVisor on the node at all, the fallback is a rootless
`buildkitd` Deployment on the CI node outside gVisor, one per concurrent job. That puts Dockerfile
`RUN` steps on the host kernel behind only a user namespace, so it is the second choice.

## Images and the registry

- Pushes and the layer cache go to Zot under `webgrip/ci/<repository>`, over plain HTTP inside the
  cluster: `zot.zot.svc.cluster.local:5000/webgrip/ci/<repository>:<tag>`, cache at `:buildcache`.
- Pushing needs Zot's `ci` user. `ci` opts in to Zot's credential copy with the RoleBinding
  `zot-push-credentials` (runbook `zot-registry.md`); Zot's Job then keeps the Secret
  `ci/zot-push-credentials` current, and the runner container mounts its `.dockerconfigjson` as
  `$DOCKER_CONFIG/config.json`, which `buildctl` hands to BuildKit for each push. The volume is
  optional, so a job still starts and pulls without it; only a push then fails with 401.
- That credential may write any tag under `webgrip/**`, and every job here can read it. A CI push is
  therefore untrusted until a separate trusted job signs it (RFC 0001, CI rules); production admits
  signed images only. Narrowing it to `webgrip/ci/**` is a change to Zot's access control.
- A push can carry an SPDX SBOM and SLSA provenance in its image index: add
  `--opt attest:sbom=generator=docker.io/docker/buildkit-syft-scanner:<tag>@<digest>` and
  `--opt attest:provenance=mode=max` to `buildctl build`, as `ci-smoke` does. The scanner image comes
  through Zot like any base image; the attestations are unsigned until the trusted job signs
  ([image-signatures](image-signatures.md#sbom-and-provenance-from-ci)).
- Base images are pulled through Zot's mirrors. `buildkitd.toml` sends `docker.io`, `ghcr.io`,
  `quay.io` and `registry.k8s.io` to `zot.zot.svc.cluster.local:5000/<registry>`, the layout Zot's
  sync uses. No registry on the internet is reachable from a job pod.

## Network

A job pod reaches `forgejo.webgrip.dev:443` (its task, the checkout, the actions it uses) and Zot on
5000, and nothing else. DNS answers the same: names under `cluster.local`, which CoreDNS answers
itself without forwarding, and `forgejo.webgrip.dev`. Any other lookup gets `REFUSED` from Cilium's
DNS proxy, so a job cannot carry data out in the names it looks up. Cilium adds up every rule
that selects a pod, and a DNS rule without a name filter on the same port lets every name through,
so the cluster-wide `default-dns` policy leaves the `ci` namespace out. A pipeline that needs another
host, such as a package registry, adds its own egress rule and its `matchName` in the DNS rule to
`kubernetes/platform/ci-runners/app/networkpolicy.yaml`, with the reason in the rule's description.
The `unfold` repository's checks, release-train gate and Ploeg pin check run on `unfold-ci` and
install their toolchain on every run, so the policy `forgejo-runner-toolchains` opens the hosts
they install from: GitHub releases, mise, Node, npm, Go and its module proxy, Helm, PyPI, the
Ploeg contract on `ghcr.io`, and Sigstore's TUF root and Rekor, which mise-action needs to verify
mise's signature (without them it fails with `error refreshing TUF metadata`) ([external dependencies](../architecture/external-dependencies.md) E48).
KEDA's operator reaches `unfold-gateway.webgrip.dev:9150` and the API server, and nothing on the
internet.

Talos's host firewall (runbook `host-firewall.md`) filters only inbound connections to node
addresses. Job pods open connections outward and receive nothing, and the API server reaches the
KEDA and External Secrets webhooks over the pod network, so no host rule is needed for any of this.

The homelab sends exactly these requests straight to Forgejo, past the Anubis bot check, because a
challenge page there would stall every runner outside the homelab: `POST` to
`/api/actions/runner.v1.RunnerService/*` and `/api/actions/ping.v1.PingService/*`, `GET` of a job's
OIDC token (`/api/actions/_apis/pipelines/workflows/<run>/idtoken`) and of the issuer metadata
under `/api/actions/.well-known/`, and the artifact API under
`/api/actions_pipeline/_apis/pipelines/workflows/<run>/artifacts` with the methods Forgejo serves
there. Any other request under those prefixes meets Anubis.

## What a job's credentials reach

Checked against the Forgejo v15.0.10 source:

- **The runner's own token.** It sits in `/run/forgejo-runner/state/.runner` in the `runner`
  container, where the job's steps run, so a step can read it. The runner is ephemeral: Forgejo
  hands an ephemeral runner no second task once it has one (`services/actions/task.go`,
  `PickTask`) and deletes it when its task stops. The token therefore reaches only the job's own
  task, logs and result, which the job's code decides anyway.
- **The automatic token** (`GITHUB_TOKEN`, `FORGEJO_TOKEN`). It has write access to its own
  repository for every event except a pull request from a fork, which gets read access
  (`models/perm/access/repo_permission.go`, `GetActionRepoPermission`). That includes a pull
  request from a branch of the same repository. Forgejo has no `permissions:` key to narrow it.
  Branch protection bounds what it can do: `main` takes no pushes and merges only from the merge
  list, tags only from `webgrip-ci`, and its review does not count as an approval, because the
  Actions user has no write access of its own and is never an official reviewer. A branch
  without protection, such as another open pull request's branch, it can still push to.
- **Why feature branches stay unprotected** (decided 2026-10-30). A rule such as `*/**` would
  keep the automatic token off every pull request branch, but Forgejo v15 then refuses every
  force push to those branches and refuses to delete them, so a rebased branch cannot be pushed
  and merged branches are never cleaned up. A commit pushed into another pull request instead
  shows up in that pull request, dismisses its approval (`dismiss_stale_approvals`), and only the
  merge list can merge it. Revisit when Forgejo can narrow the automatic token or allow force
  pushes per rule.

## The `unfold-check` pool

A second ScaledJob, `forgejo-check-runner`, serves `runs-on: unfold-check`: this repository's checks, moved off the homelab ([RFC 0005](../rfc/0005-take-ci-load-off-the-homelab.md)). It differs from `forgejo-runner` in three ways and shares everything else (gVisor, an ephemeral runner per pod, the registration token, PriorityClass, placement and the `forgejo-runner` network policy):

| | `unfold-ci` | `unfold-check` |
| --- | --- | --- |
| Steps run in | `node:24` with the job's own BuildKit | `forgejo.webgrip.dev/webgrip/infra-runner`, the toolchain the checks ran in as `container:` on the homelab: OpenTofu, age, etcd, node, bash, GNU coreutils, curl, git, jq |
| Zot push credential | mounted | none |
| Egress beyond Forgejo and Zot | none | the check scripts' tool downloads: `github.com` and its release CDNs, `dl.k8s.io` and `cdn.dl.k8s.io`, `helm.cilium.io`, `get.helm.sh` (policy `forgejo-check-runner`) |

The image comes from Forgejo's registry because this cluster cannot reach Harbor; the infrastructure release copies each `infra-runner` release there with its signature. KEDA counts waiting jobs at `/waiting-jobs/unfold-check` on the same homelab endpoint. A host a moved check needs is added to `check-networkpolicy.yaml` in its own rule, named in the description, and listed in [external dependencies](../architecture/external-dependencies.md).

Two checks stay on the homelab's `docker` runners. `observability-check` and `ops-consoles-check` run Alloy and Envoy release binaries, which are linked against glibc and cannot start in the Alpine-based `infra-runner` (`cannot execute: required file not found`); they move once the image carries `gcompat` or a glibc base.

`infra-check`'s `token-mask-canary` and `token-mask-proof` run on `unfold-check`. They prove the masks of the runner that runs `plan-or-apply`, which is the homelab's `unfold-infra` pool on forgejo-runner 12.13.2, while `unfold-check` runs 13.2.1. The masks come from the same code in both, `internal/pkg/report/mask.go`, which is identical in the two releases; when either pin moves to a release that changes that file, compare it again. The proof downloads the canary's log anonymously from the public `https://forgejo.webgrip.dev` address, where a job log download goes past Anubis, and not from `GITHUB_SERVER_URL`, which on the homelab pools is Forgejo's in-cluster address. On the shared `docker` pool these two required checks waited 30 to 90 minutes behind the rest of the homelab's jobs.

## The toolchain pools: `php-ci`, `rust-ci`, `node-ci`

Three more ScaledJobs, `forgejo-php-runner`, `forgejo-rust-runner` and `forgejo-node-runner`, serve the shared quality workflows of `webgrip/workflows` (`laravel-quality`, `rust-quality`, `moon-ci`, `spa-preview`) when a caller passes `runs-on: php-ci`, `rust-ci` or `node-ci` ([RFC 0005](../rfc/0005-take-ci-load-off-the-homelab.md), section 4). Each is the `unfold-check` pod with another main container: the `php-ci-runner`, `rust-ci-runner` or `node-ci-runner` image the workflow's `runner-image` names, copied from Harbor to `forgejo.webgrip.dev/webgrip/*` with its signature. Steps run in host mode inside that image, so the workflows leave out `container:` on these labels.

| | `php-ci`, `node-ci` | `rust-ci` |
| --- | --- | --- |
| Requests | 1 CPU, 2 GiB (limit 4 GiB) | 2 CPU, 4 GiB (limit 8 GiB) |
| Writable paths | `/work` (`HOME`, `TMPDIR`) and `/tmp` | the same, with `CARGO_HOME=/work/home/.cargo` because the image's `/usr/local/cargo` is read-only |
| Egress beyond `forgejo-runner-toolchains` | Composer: `repo.packagist.org`, `packagist.org`, `codeload.github.com` (policy `forgejo-toolchain-runner-packages`) | Cargo and rustup: `index.crates.io`, `static.crates.io`, `static.rust-lang.org` (same policy) |

Each pool runs at most three jobs. KEDA counts waiting jobs at `/waiting-jobs/<label>` on the homelab runner-queue, which answers for these labels once its `RUNNER_LABELS` lists them. A new runner image version is a new digest here and in the workflow's `runner-image` default, in one Renovate pull request each.

### The release pool: `release-ci`

A fourth ScaledJob, `forgejo-release-runner`, serves release jobs with `runs-on: release-ci`. Its main container is the `semantic-release` toolchain image the `semantic-release` workflows of `webgrip/workflows` pin as `toolchain-image`, copied from Harbor to `forgejo.webgrip.dev/webgrip/semantic-release` with its signature, at the same tag and digest. Steps run in host mode inside it, like the other toolchain pools.

| | `release-ci` |
| --- | --- |
| Requests | 500m CPU, 1 GiB (limit 2 GiB) |
| Writable paths | `/work` (`HOME`, `TMPDIR`) and `/tmp`; `PATH` keeps the image's `/opt/semrel/node_modules/.bin`, where `webgrip-release` lives |
| Egress beyond `forgejo-runner-toolchains` | none: a release pushes its tag and creates its release on Forgejo, which `forgejo-runner` allows, and the optional install of the caller's npm lockfile reads `registry.npmjs.org`, which `forgejo-runner-toolchains` allows |

The pool runs at most two jobs. The image copy lands in Forgejo's registry before this pool merges; without it every pod fails to pull.

## Writing a workflow for `unfold-ci`

- `runs-on: unfold-ci`. Steps run in `node:24` (Debian bookworm) as uid 1000 with `node`, `git`,
  `curl` and `buildctl`; `BUILDKIT_HOST` already points at the job's own BuildKit, and `buildctl`
  brings its client certificate. There is no Docker daemon; build with `buildctl`. Another BuildKit
  client needs the files in `/run/buildkit/client` (`ca.pem`, `cert.pem`, `key.pem`).
- Name actions by full URL: `uses: https://forgejo.webgrip.dev/actions/checkout@<sha> # vX.Y.Z`.
  A bare `actions/checkout@...` resolves against the homelab's in-cluster Forgejo address, which this
  cluster cannot reach.
- `actions/cache` finds no cache server and continues without one.
- No secret a trusted job holds (signing, deploy keys) belongs in a job that runs here.

## Proving it end to end

The baseline and the overflow each have their own proof, in [ci-autoscaler](ci-autoscaler.md#proving-it-after-the-apply):
one `ci-smoke` run lands on `unfold-ci-1` with no new server, and five at once make the fifth
land on a new `ci-<hex>` node under gVisor, which is gone again about ten minutes later.

## When it does not start

| Symptom | Look at |
| --- | --- |
| Job waits, no pod | `kubectl -n ci describe scaledjob forgejo-runner` and `kubectl -n keda logs deploy/keda-operator` for the `metrics-api` call. A connection error is the tailnet path (the gateway pod, the `unfold-gateway` DNS record, the Headscale policy's port 9150); a 502 is the homelab endpoint failing to read Forgejo: `kubectl -n forgejo logs deploy/forgejo-runner-queue` in the homelab. |
| Pod stuck `ContainerCreating` | `forgejo-runner-registration` Secret missing: the ExternalSecret, then the store. |
| Push answers 401 | `kubectl -n ci get secret zot-push-credentials`; if missing, the Zot Job's log says `skipped ci` until the RoleBinding exists and `ci` is in its `CONSUMER_NAMESPACES`. |
| `register` fails | Its log. A refused token means the org's registration token was reset; the next provisioner run publishes the new one within 30 minutes, ESO within the hour. |
| `buildkitd` never ready | Its log; see the gVisor notes above. A TLS error names a file: the `buildkit-tls` init container's log. |
| `buildctl` answers `error reading server preface: EOF` | The client sent no certificate: a client other than `/opt/ci/bin/buildctl` needs `--tlsdir /run/buildkit/client`. |
| Job Pending, no new node | [ci-autoscaler](ci-autoscaler.md#when-no-node-comes): the autoscaler's log names why the `ci` group did not grow. |
| Pods pile up waiting | Each waits at most 90 minutes (`activeDeadlineSeconds`), and KEDA starts a new one only for a job no pod is serving yet (`accurate`, with pods counted as pending until a job's workspace exists). |
