#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: check-worker-model-path.sh [--mutation-test] [kubernetes-dir]

Fails when the namespaces Ploeg's workers run in (ploeg.executor.namespace in
an Unfold HelmRelease) and the namespaces LiteLLM's CiliumNetworkPolicies admit
pods labelled ploeg-worker from are not the same set. A worker whose namespace
is missing there claims a Run and then cannot call a model.

  --mutation-test  also prove the check: it must pass on the tree as it is,
                   fail when a policy admits another namespace, fail when the
                   workers move, and fail when the peer is gone."

kubernetes_dir_default="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/kubernetes"
readonly kubernetes_dir_default

worker_namespaces() {
  local tree="$1"
  find "$tree" -name 'helmrelease.yaml' -print0 |
    xargs -0 awk '
      function indent(line) { match(line, /^ */); return RLENGTH }
      FNR == 1 { in_executor = 0 }
      in_executor && NF && indent($0) <= executor_indent { in_executor = 0 }
      /^ +executor:$/ { in_executor = 1; executor_indent = indent($0); next }
      in_executor && indent($0) == executor_indent + 2 && $1 == "namespace:" { print $2 }
    ' | sort -u
}

admitted_namespaces() {
  local tree="$1"
  find "$tree" -path '*/litellm/*' -name 'networkpolicy.yaml' -print0 |
    xargs -0 awk '
      /matchLabels:$/ { namespace = "" }
      $1 == "k8s:io.kubernetes.pod.namespace:" { namespace = $2 }
      $1 == "app.kubernetes.io/name:" && $2 == "ploeg-worker" { print namespace }
    ' | sort -u
}

check_tree() {
  local tree="$1"
  local workers admitted
  workers="$(worker_namespaces "$tree")"
  admitted="$(admitted_namespaces "$tree")"
  if [[ -z "$workers" ]]; then
    echo "no HelmRelease sets ploeg.executor.namespace" >&2
    return 1
  fi
  if [[ "$workers" != "$admitted" ]]; then
    printf 'workers run in:\n%s\nLiteLLM admits ploeg-worker from:\n%s\n' "$workers" "${admitted:-(no namespace)}" >&2
    return 1
  fi
  printf 'LiteLLM admits the workers where they run: %s\n' "$(tr '\n' ' ' <<<"$workers")"
}

expect_refused() {
  local tree="$1" mutation="$2"
  if check_tree "$tree" 2>/dev/null; then
    echo "mutation test: ${mutation} was not caught" >&2
    return 1
  fi
}

run_mutations() {
  local tree="$1" scratch="$2"
  local policy="apps/unfold-staging/litellm/app/networkpolicy.yaml"
  local release="apps/unfold-staging/unfold/helmrelease.yaml"

  check_tree "$tree" >/dev/null || { echo "mutation test: the unmodified tree must pass" >&2; return 1; }

  cp -R "$tree" "${scratch}/old-namespace"
  sed -i 's/pod.namespace: unfold-staging-workers$/pod.namespace: unfold-staging/' "${scratch}/old-namespace/${policy}"
  expect_refused "${scratch}/old-namespace" "a policy that admits workers from another namespace"

  cp -R "$tree" "${scratch}/moved-workers"
  sed -i 's/namespace: unfold-staging-workers$/namespace: elsewhere/' "${scratch}/moved-workers/${release}"
  expect_refused "${scratch}/moved-workers" "an executor that moved to another namespace"

  cp -R "$tree" "${scratch}/no-peer"
  sed -i '/name: ploeg-worker$/d' "${scratch}/no-peer/${policy}"
  expect_refused "${scratch}/no-peer" "a policy without a worker peer"

  echo "mutation test: passes as is, catches another namespace, moved workers and a missing peer"
}

mutation_test() {
  local tree="$1"
  local scratch result=0
  scratch="$(mktemp -d)"
  run_mutations "$tree" "$scratch" || result=$?
  rm -rf "$scratch"
  return "$result"
}

main() {
  local mutation=false
  local tree="$kubernetes_dir_default"
  while (($#)); do
    case "$1" in
      --mutation-test) mutation=true ;;
      -h | --help) echo "$usage"; return 0 ;;
      *) tree="$1" ;;
    esac
    shift
  done

  check_tree "$tree"
  if [[ "$mutation" == true ]]; then
    mutation_test "$tree"
  fi
}

main "$@"
