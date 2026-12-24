#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: check-worker-model-path.sh [--mutation-test] [kubernetes-dir]

Fails when the pods that call the model for a Run and the pods LiteLLM's
CiliumNetworkPolicies admit are not the same set. An Unfold HelmRelease says
where Ploeg's workers run (ploeg.executor.namespace) and who calls: the worker
itself, or its credential gateway when ploeg.executor.credentialGateway is
enabled. A caller LiteLLM does not admit claims a Run and then cannot call a
model; a worker admitted beside a gateway could pass the gateway by.

  --mutation-test  also prove the check: it must pass on the tree as it is,
                   fail when a policy admits another namespace, fail when the
                   workers move, fail when the peer is gone, and fail when a
                   policy admits the worker where a gateway calls for it."

kubernetes_dir_default="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/kubernetes"
readonly kubernetes_dir_default

model_callers() {
  local tree="$1"
  find "$tree" -name 'helmrelease.yaml' -print0 |
    xargs -0 awk '
      function indent(line) { match(line, /^ */); return RLENGTH }
      function leave_executor() {
        if (in_executor && namespace != "") print namespace, caller
        in_executor = 0
      }
      FNR == 1 { leave_executor() }
      in_executor && NF && indent($0) <= executor_indent { leave_executor() }
      /^ +executor:$/ { in_executor = 1; in_gateway = 0; executor_indent = indent($0); namespace = ""; caller = "ploeg-worker"; next }
      in_executor && indent($0) == executor_indent + 2 { in_gateway = ($1 == "credentialGateway:") }
      in_executor && indent($0) == executor_indent + 2 && $1 == "namespace:" { namespace = $2 }
      in_gateway && indent($0) == executor_indent + 4 && $1 == "enabled:" && $2 == "true" { caller = "ploeg-credential-gateway" }
      END { leave_executor() }
    ' | sort -u
}

admitted_callers() {
  local tree="$1"
  find "$tree" -path '*/litellm/*' -name 'networkpolicy.yaml' -print0 |
    xargs -0 awk '
      /matchLabels:$/ { namespace = "" }
      $1 == "k8s:io.kubernetes.pod.namespace:" { namespace = $2 }
      $1 == "app.kubernetes.io/name:" && ($2 == "ploeg-worker" || $2 == "ploeg-credential-gateway") { print namespace, $2 }
    ' | sort -u
}

check_tree() {
  local tree="$1"
  local callers admitted
  callers="$(model_callers "$tree")"
  admitted="$(admitted_callers "$tree")"
  if [[ -z "$callers" ]]; then
    echo "no HelmRelease sets ploeg.executor.namespace" >&2
    return 1
  fi
  if [[ "$callers" != "$admitted" ]]; then
    printf 'these pods call the model for a Run:\n%s\nLiteLLM admits:\n%s\n' "$callers" "${admitted:-(nobody)}" >&2
    return 1
  fi
  printf 'LiteLLM admits exactly the pods that call the model for a Run:\n%s\n' "$callers"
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
  local gateway_policy="apps/unfold-production/litellm/app/networkpolicy.yaml"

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

  cp -R "$tree" "${scratch}/past-the-gateway"
  sed -i 's/name: ploeg-credential-gateway$/name: ploeg-worker/' "${scratch}/past-the-gateway/${gateway_policy}"
  expect_refused "${scratch}/past-the-gateway" "a policy that admits the worker where its gateway calls the model"

  echo "mutation test: passes as is, catches another namespace, moved workers, a missing peer and a worker that passes its gateway by"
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
