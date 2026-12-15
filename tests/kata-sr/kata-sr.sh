#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: kata-sr.sh COMMAND

Drives the kata-sr snapshot/restore test on unfold-metal-1
(docs/runbooks/kata-sr-test.md). It prints manifests and runs commands in
the helper pod; it never creates or deletes a Kubernetes object itself.

  probe NAME [SNAPSHOT]   print the probe Pod NAME in kata-sr-test; with
                          SNAPSHOT it restores that snapshot instead of booting
  sandbox POD             the sandbox id of a kata-sr pod in kata-sr-test
  snapshot POD SNAPSHOT   snapshot a running probe; the source keeps running
  size SNAPSHOT           apparent and allocated size of a snapshot
  rss POD                 host memory of the pod's Cloud Hypervisor process
  list                    the snapshots on the node
  wipe                    delete every snapshot on the node

Every command but probe runs kubectl exec in kube-system/kata-sr-helper,
which needs the break-glass admin kubeconfig in KUBECONFIG."

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly here
readonly namespace="kata-sr-test"
readonly helper="kata-sr-helper"
readonly snapshot_root="/var/lib/kata-containers/snapshots"
readonly task_root="/run/containerd/io.containerd.runtime.v2.task/k8s.io"
readonly probe_image="docker.io/library/node:24.21.0-bookworm@sha256:3d27e5c11e5786e309ec3e03f93ae536eb36e6e5eb3714d5eb3300a36157add0"

kubectl_() {
  mise exec -- kubectl "$@" </dev/null
}

in_helper() {
  kubectl_ -n kube-system exec "${helper}" -- "$@"
}

valid_name() {
  [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || {
    echo "$1 is not a lower-case DNS label" >&2
    exit 2
  }
}

print_probe() {
  local name="$1" snapshot="${2:-}" annotations="{}"
  valid_name "${name}"
  if [ -n "${snapshot}" ]; then
    valid_name "${snapshot}"
    annotations="{io.katacontainers.snapshot-name: ${snapshot}}"
  fi
  cat <<EOF
---
apiVersion: v1
kind: Pod
metadata:
  name: ${name}
  namespace: ${namespace}
  labels:
    app.kubernetes.io/name: kata-sr-probe
    app.kubernetes.io/part-of: kata-sr-test
  annotations: ${annotations}
spec:
  runtimeClassName: kata-sr
  automountServiceAccountToken: false
  enableServiceLinks: false
  restartPolicy: Never
  terminationGracePeriodSeconds: 5
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      image: ${probe_image}
      command: ["node", "-e"]
      args:
        - |
$(sed 's/^/          /' "${here}/probe.js")
      env:
        - name: MEM_MB
          value: "512"
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop:
            - ALL
      resources:
        requests:
          cpu: "2"
          memory: 2Gi
          ephemeral-storage: 64Mi
        limits:
          cpu: "2"
          memory: 2Gi
          ephemeral-storage: 256Mi
EOF
}

sandbox_of() {
  local pod="$1"
  valid_name "${pod}"
  # shellcheck disable=SC2016
  in_helper node -e '
    const fs = require("fs");
    const [root, pod, namespace] = process.argv.slice(1);
    for (const id of fs.readdirSync(root)) {
      let annotations;
      try {
        annotations = JSON.parse(fs.readFileSync(`${root}/${id}/config.json`, "utf8")).annotations || {};
      } catch {
        continue;
      }
      if (annotations["io.kubernetes.cri.container-type"] === "sandbox"
        && annotations["io.kubernetes.cri.sandbox-name"] === pod
        && annotations["io.kubernetes.cri.sandbox-namespace"] === namespace) {
        console.log(id);
      }
    }' "${task_root}" "${pod}" "${namespace}"
}

take_snapshot() {
  local pod="$1" snapshot="$2" sandbox
  valid_name "${snapshot}"
  sandbox="$(sandbox_of "${pod}")"
  [ -n "${sandbox}" ] || { echo "no sandbox for ${namespace}/${pod} on the node" >&2; exit 1; }
  in_helper test -S "/run/kata/${sandbox}/shim-monitor.sock" || {
    echo "${pod} has no runtime-rs monitor socket; is it on kata-sr?" >&2
    exit 1
  }
  in_helper curl -sS --fail-with-body --max-time 300 \
    --unix-socket "/run/kata/${sandbox}/shim-monitor.sock" \
    -X PUT --data-binary "${snapshot_root}/${snapshot}" \
    -w "\nsnapshot ${snapshot} of ${pod} (sandbox ${sandbox}): %{time_total} s\n" \
    http://localhost/snapshot
}

case "${1:-}" in
  probe) print_probe "${2:?$usage}" "${3:-}" ;;
  sandbox) sandbox_of "${2:?$usage}" ;;
  snapshot) take_snapshot "${2:?$usage}" "${3:?$usage}" ;;
  size)
    valid_name "${2:?$usage}"
    in_helper sh -c "cd '${snapshot_root}/$2' && du -sh --apparent-size . && du -sh . && find . -type f -exec du -h --apparent-size {} + | sort -h"
    ;;
  rss)
    sandbox="$(sandbox_of "${2:?$usage}")"
    [ -n "${sandbox}" ] || { echo "no sandbox for ${namespace}/$2 on the node" >&2; exit 1; }
    in_helper sh -c "pid=\$(pgrep -f 'cloud-hypervisor.*${sandbox}' | head -n 1) && [ -n \"\$pid\" ] && grep -E 'VmRSS|RssAnon|RssFile|RssShmem' /proc/\$pid/status && grep -E '^(Rss|Pss|Shared_Clean|Private_Dirty)' /proc/\$pid/smaps_rollup"
    ;;
  list) in_helper ls -la "${snapshot_root}" ;;
  wipe) in_helper find "${snapshot_root}" -mindepth 1 -delete ;;
  -h | --help) echo "${usage}" ;;
  *) echo "${usage}" >&2; exit 2 ;;
esac
