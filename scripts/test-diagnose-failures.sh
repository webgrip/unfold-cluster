#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: test-diagnose-failures.sh

Feeds scripts/diagnose-cluster.sh --failures-from a cluster with a pod killed
for memory, a finished job, a failed backup and a crashing application, and
checks what it reports and whose logs it would print to the public job log."

case "${1:-}" in
  -h | --help) echo "${usage}"; exit 0 ;;
  "") ;;
  *) echo "${usage}" >&2; exit 2 ;;
esac

repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
readonly work
trap 'rm -rf "${work:?}"' EXIT

jq -n '
  def ended($reason; $code; $at): {terminated: {reason: $reason, exitCode: $code, startedAt: "2026-12-24T12:00:00Z", finishedAt: $at}};
  def pod($namespace; $name; $status): {metadata: {namespace: $namespace, name: $name}, status: {containerStatuses: [{name: "main", restartCount: 3} + $status]}};
  {items: [
    pod("observability"; "metrics"; {state: {waiting: {reason: "CrashLoopBackOff"}}, lastState: ended("OOMKilled"; 137; "2026-12-24T12:03:00Z")}),
    pod("etcd-backup"; "backup"; {state: ended("Error"; 1; "2026-12-24T12:04:00Z"), lastState: {}}),
    pod("unfold-staging"; "application"; {state: {running: {}}, lastState: ended("Error"; 2; "2026-12-24T12:05:00Z")}),
    pod("kube-system"; "finished"; {state: ended("Completed"; 0; "2026-12-24T12:06:00Z"), lastState: {}}),
    pod("kube-system"; "healthy"; {state: {running: {}}, lastState: {}}),
    {metadata: {namespace: "kube-system", name: "pending"}, status: {}}
  ]}' >"${work}/pods.json"
jq -n '{items: [
    {metadata: {namespace: "etcd-backup", name: "backup-1"}, status: {conditions: [{type: "Failed", status: "True", reason: "BackoffLimitExceeded", lastTransitionTime: "2026-12-24T12:04:01Z", message: "too many retries"}]}},
    {metadata: {namespace: "etcd-backup", name: "backup-0"}, status: {conditions: [{type: "Complete", status: "True", lastTransitionTime: "2026-12-24T06:00:00Z"}]}}
  ]}' >"${work}/jobs.json"

output="$("${repo}/scripts/diagnose-cluster.sh" --failures-from "${work}/pods.json" "${work}/jobs.json" | tr '\t' ' ')"
readonly output
failures=0
expect() {
  local title="$1"
  shift
  if "$@" <<<"${output}"; then echo "ok: ${title}"; else echo "FAIL: ${title}"; failures=$((failures + 1)); fi
}
absent() { ! grep -q -- "$1"; }

expect "a pod killed for memory is named with its reason" grep -qx "observability metrics main 3 OOMKilled 137 2026-12-24T12:00:00Z 2026-12-24T12:03:00Z"
expect "an application's crash is named" grep -qx "unfold-staging application main 3 Error 2 2026-12-24T12:00:00Z 2026-12-24T12:05:00Z"
expect "a failed job is named with its reason" grep -qx "etcd-backup backup-1 BackoffLimitExceeded 2026-12-24T12:04:01Z too many retries"
expect "a job that completed is left out" absent "backup-0"
expect "containers that completed, run or wait are left out" absent "kube-system"
expect "the log of a container that restarted is the previous one" grep -qx "observability metrics main previous 2026-12-24T12:03:00Z"
expect "the log of a container that ended is the current one" grep -qx "etcd-backup backup main current 2026-12-24T12:04:00Z"
expect "an application's log is never printed" absent "^unfold-staging application main \(previous\|current\)"

[ "${failures}" -eq 0 ] || { echo "${failures} check(s) failed"; printf '%s\n' "${output}"; exit 1; }
echo "every check passed"
