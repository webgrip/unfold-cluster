#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: test-production-isolation.sh [--mutation-test]

Renders kubernetes/apps/unfold-production the way Flux does (flux build, then
helm template at the pinned chart digest, then the release's post-renderers)
and proves on the result that no agent shares a node with production's
databases, keys or tokens:

  agents           every pod in the two agent namespaces runs under
                   gvisor-runs, never on another pool, with no Secret and no
                   service-account token; Unfold is told to create workspace
                   pods the same way
  everything else  selects the hub pool, the credential gateway included
  admission        every built-in object is admitted by the cluster's own
                   admission policies and by the chart's, on a throwaway API
                   server (test-admission-policies.sh --admits)
  going live       kubernetes/clusters/main may name unfold-production only
                   when staging's agents are off the hub, the
                   cluster-autoscaler has its runs group and no placeholder is
                   left in ks.yaml

  --mutation-test  also break each of these on a copy of the tree and require
                   the check to name it.

Downloads flux, helm, kubectl and yq at the pinned versions below,
checksum-verified, into a cache directory. Needs curl, jq, sha256sum and tar,
and network access to ghcr.io for the charts."

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly repo_root

# renovate: datasource=github-releases depName=fluxcd/flux2
readonly flux_version="v2.9.6"
readonly flux_sha256_linux_amd64="b4d22673e9246cbd628881f1a9ef3b090085dced291e42d804555cee8e8d42c5"

# renovate: datasource=github-releases depName=helm/helm
readonly helm_version="v3.19.0"
readonly helm_sha256_linux_amd64="a7f81ce08007091b86d8bd696eb4d86b8d0f2e1b9f6c714be62f82f96a594496"

# renovate: datasource=github-releases depName=kubernetes/kubernetes
readonly kubernetes_version="v1.37.1"
readonly kubectl_sha256_linux_amd64="65691ff77eb6fa44c908b77a1082c9f092c3b9733b5cefabec0d1104890e21a8"

# renovate: datasource=github-releases depName=mikefarah/yq
readonly yq_version="v4.53.6"
readonly yq_sha256_linux_amd64="c5f056448f973ae7d39b5401949648a78f2dc1947d6a8eb65be60d5c504b9385"

readonly production="kubernetes/apps/unfold-production"
readonly staging_release="kubernetes/apps/unfold-staging/unfold/helmrelease.yaml"
readonly autoscaler_release="kubernetes/platform/cluster-autoscaler/app/helmrelease.yaml"
readonly main_cluster="kubernetes/clusters/main/kustomization.yaml"

mutation_test=false
case "${1:-}" in
  "") ;;
  --mutation-test) mutation_test=true ;;
  -h | --help) echo "${usage}"; exit 0 ;;
  *) echo "${usage}" >&2; exit 2 ;;
esac

[ "$(uname -s)-$(uname -m)" = "Linux-x86_64" ] || { echo "only linux-amd64 binaries are pinned" >&2; exit 2; }

cache_dir="${XDG_CACHE_HOME:-${HOME}/.cache}/unfold-production-isolation-test"
readonly cache_dir
work_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/production-isolation.XXXXXX")"
readonly work_dir
trap 'rm -rf "${work_dir}"' EXIT

download_verified() {
  local url="$1" sha256="$2" target="$3"
  if [ -f "${target}" ] && echo "${sha256}  ${target}" | sha256sum -c --status -; then
    return
  fi
  mkdir -p "$(dirname "${target}")"
  curl -fsSL --retry 3 -o "${target}.partial" "${url}"
  echo "${sha256}  ${target}.partial" | sha256sum -c --quiet -
  mv "${target}.partial" "${target}"
}

install_binaries() {
  local bin="${work_dir}/bin"
  mkdir -p "${bin}"

  local flux_archive="${cache_dir}/flux-${flux_version}.tar.gz"
  download_verified "https://github.com/fluxcd/flux2/releases/download/${flux_version}/flux_${flux_version#v}_linux_amd64.tar.gz" \
    "${flux_sha256_linux_amd64}" "${flux_archive}"
  tar -xzf "${flux_archive}" -C "${bin}" flux

  local helm_archive="${cache_dir}/helm-${helm_version}.tar.gz"
  download_verified "https://get.helm.sh/helm-${helm_version}-linux-amd64.tar.gz" \
    "${helm_sha256_linux_amd64}" "${helm_archive}"
  tar -xzf "${helm_archive}" -C "${work_dir}" linux-amd64/helm
  mv "${work_dir}/linux-amd64/helm" "${bin}/helm"

  download_verified "https://dl.k8s.io/${kubernetes_version}/bin/linux/amd64/kubectl" \
    "${kubectl_sha256_linux_amd64}" "${cache_dir}/kubectl-${kubernetes_version}"
  install -m 0755 "${cache_dir}/kubectl-${kubernetes_version}" "${bin}/kubectl"

  download_verified "https://github.com/mikefarah/yq/releases/download/${yq_version}/yq_linux_amd64" \
    "${yq_sha256_linux_amd64}" "${cache_dir}/yq-${yq_version}"
  install -m 0755 "${cache_dir}/yq-${yq_version}" "${bin}/yq"

  PATH="${bin}:${PATH}"
}

as_json_lines() {
  yq -o=json -I=0 '.' "$@" | jq -c 'select(type == "object" and .kind != null)'
}

chart_archive() {
  local url="$1" digest="$2" archive="${cache_dir}/chart-${2#sha256:}.tgz"
  if [ ! -f "${archive}" ]; then
    local download="${work_dir}/chart"
    rm -rf "${download}"
    mkdir -p "${download}"
    helm pull "${url}@${digest}" --destination "${download}" >/dev/null 2>&1
    mv "${download}"/*.tgz "${archive}"
  fi
  echo "${archive}"
}

build_kustomization() {
  local tree="$1" name="$2" definition="${work_dir}/kustomization.yaml" path
  yq "select(.metadata.name == \"${name}\")" "${tree}/${production}/ks.yaml" >"${definition}"
  path="$(yq '.spec.path' "${definition}")"
  (cd "${tree}" && flux build kustomization "${name}" --path "${path}" --kustomization-file "${definition}" --dry-run)
}

render_release() {
  local objects="$1" release="$2" scratch="${work_dir}/release"
  local name namespace source chart
  rm -rf "${scratch}"
  mkdir -p "${scratch}"
  name="$(jq -r '.metadata.name' <<<"${release}")"
  namespace="$(jq -r '.metadata.namespace' <<<"${release}")"
  source="$(jq -c --arg namespace "${namespace}" --argjson release "${release}" \
    'select(.kind == "OCIRepository" and .metadata.namespace == $namespace and .metadata.name == $release.spec.chartRef.name) | .spec' "${objects}")"
  chart="$(chart_archive "$(jq -r '.url' <<<"${source}")" "$(jq -r '.ref.digest' <<<"${source}")")"
  jq '.spec.values' <<<"${release}" >"${scratch}/values.json"
  helm template "${name}" "${chart}" --namespace "${namespace}" --kube-version "${kubernetes_version}" \
    --include-crds --values "${scratch}/values.json" >"${scratch}/release.yaml" 2>"${scratch}/helm.log" \
    || { cat "${scratch}/helm.log" >&2; return 1; }
  jq '{apiVersion: "kustomize.config.k8s.io/v1beta1", kind: "Kustomization", resources: ["release.yaml"],
       patches: [.spec.postRenderers[]?.kustomize.patches[]?]}' <<<"${release}" >"${scratch}/kustomization.yaml"
  kubectl kustomize "${scratch}" >"${scratch}/rendered.yaml"
  as_json_lines "${scratch}/rendered.yaml" | jq -c --arg namespace "${namespace}" \
    'if .kind | test("^(Cluster|ValidatingAdmission|Mutating)") then . else .metadata.namespace //= $namespace end'
}

render() {
  local tree="$1" objects="$2" name release
  : >"${objects}"
  while read -r name; do
    build_kustomization "${tree}" "${name}" >"${work_dir}/built.yaml"
    as_json_lines "${work_dir}/built.yaml" >>"${objects}"
  done < <(yq -N '.metadata.name' "${tree}/${production}/ks.yaml")
  jq -c 'select(.kind == "HelmRelease")' "${objects}" >"${work_dir}/releases.json"
  while read -r release; do
    render_release "${objects}" "${release}" >"${work_dir}/release.json"
    cat "${work_dir}/release.json" >>"${objects}"
  done <"${work_dir}/releases.json"
}

placement_problems() {
  jq -rs '
    def pool: "node.webgrip.io/pool";
    def agent_namespaces: ["unfold-production-workers", "unfold-production-workspaces"];
    def credential_gateway: "unfold-production-workers/Deployment/ploeg-credential-gateway";
    def id: "\(.metadata.namespace)/\(.kind)/\(.metadata.name)";
    def pod_spec:
      if .kind == "Pod" then .spec
      elif .kind == "CronJob" then .spec.jobTemplate.spec.template.spec
      elif .kind == "ScaledJob" then .spec.jobTargetRef.template.spec
      elif .kind == "Cluster" then .spec.affinity
      elif (.kind | IN("Deployment", "StatefulSet", "DaemonSet", "Job")) then .spec.template.spec
      else empty end;
    def secrets: [.. | objects | (.secretKeyRef?, .secretRef?, .secret?) | select(. != null) | .name // .secretName];
    def selected_pool: .nodeSelector[pool]?;
    def required_terms: .affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms? // [];
    def on_the_hub:
      selected_pool == "unfold"
      or ((required_terms | length) > 0
        and all(required_terms[]; any(.matchExpressions[]?; .key == pool and .operator == "In" and .values == ["unfold"])));
    . as $objects
    | [$objects[] | select(pod_spec != null) | {id: id, namespace: .metadata.namespace, spec: pod_spec}] as $workloads
    | [$workloads[] | select((.namespace | IN(agent_namespaces[])) and .id != credential_gateway)] as $agents
    | [$workloads[] | select(.id as $id | any($agents[]; .id == $id) | not)] as $others
    | (if ($agents | length) == 0 then "no agent workload was rendered" else empty end),
      (if any($workloads[]; .id == credential_gateway) then empty else "\(credential_gateway) was not rendered, so Run pods would hold the credentials themselves" end),
      ($agents[]
        | (if .spec.runtimeClassName != "gvisor-runs" then "\(.id) is an agent and does not run under gvisor-runs" else empty end),
          (if .spec | (selected_pool // "runs") != "runs" then "\(.id) is an agent and selects the \(.spec | selected_pool) pool" else empty end),
          (if .spec.automountServiceAccountToken != false then "\(.id) is an agent and mounts a service-account token" else empty end),
          (.id as $id | .spec | secrets[] | "\($id) is an agent and reads Secret \(.)")),
      ($others[] | select(.spec | on_the_hub | not) | "\(.id) does not select the hub pool"),
      ([$objects[] | select(.kind == "ConfigMap" and .metadata.name == "unfold-config") | .data["config.json"] | fromjson.kubernetes] as $workspaces
        | if ($workspaces | length) != 1 then "unfold-config was not rendered" else $workspaces[0]
          | (if .runtimeClassName != "gvisor-runs" then "Unfold creates workspace pods under \(.runtimeClassName), not gvisor-runs" else empty end),
            (if .namespace != "unfold-production-workspaces" then "Unfold creates workspace pods in \(.namespace)" else empty end) end)
  ' "$1"
}

wired_into_main() {
  yq -e '.resources[] | select(. == "../../apps/unfold-production")' "$1/${main_cluster}" >/dev/null 2>&1
}

going_live_problems() {
  local tree="$1"
  wired_into_main "${tree}" || return 0
  yq -o=json '.spec.values' "${tree}/${staging_release}" | jq -r '
    (select(.ploeg.executor.runtimeClassName != "gvisor-runs") | "staging Runs still share the hub: ploeg.executor.runtimeClassName is \(.ploeg.executor.runtimeClassName)"),
    (select(.workspacePodRuntimeClassName != "gvisor-runs") | "staging workspaces still share the hub: workspacePodRuntimeClassName is \(.workspacePodRuntimeClassName)")'
  yq -o=json '.spec.values.autoscalingGroups' "${tree}/${autoscaler_release}" \
    | jq -r 'select(any(.[]; .name == "runs") | not) | "the cluster-autoscaler has no runs group, so no agent would get a node"'
  yq -o=json -I=0 '.spec.postBuild.substitute // {}' "${tree}/${production}/ks.yaml" \
    | jq -r 'to_entries[] | select(.value | IN("\"0\"", "nobody")) | "\(.key) still holds its placeholder"'
}

problems_in() {
  local tree="$1" objects="$2"
  render "${tree}" "${objects}" || { echo "production does not render"; return; }
  placement_problems "${objects}"
  going_live_problems "${tree}"
}

write_admission_input() {
  local objects="$1" target="$2"
  mkdir -p "${target}"
  jq -c 'select(.kind | IN("Namespace", "LimitRange", "ValidatingAdmissionPolicy", "ValidatingAdmissionPolicyBinding"))' \
    "${objects}" >"${work_dir}/prerequisites.json"
  yq -p=json -o=yaml '.' "${work_dir}/prerequisites.json" >"${target}/prerequisites.yaml"
  jq -c '
    if .kind == "ScaledJob" then
      {apiVersion: "batch/v1", kind: "Job", metadata: {name: .metadata.name, namespace: .metadata.namespace},
       spec: (.spec.jobTargetRef | del(.rollout))}
    else . end
    | select(.apiVersion | IN("v1", "apps/v1", "batch/v1", "networking.k8s.io/v1", "policy/v1", "rbac.authorization.k8s.io/v1", "external-secrets.io/v1"))
    | select(.kind | IN("Namespace", "LimitRange", "SecretStore") | not)
    | ., (select(.kind == "Job") | {apiVersion: "v1", kind: "Pod", metadata: (.spec.template.metadata + {name: .metadata.name, namespace: .metadata.namespace}), spec: .spec.template.spec})
  ' "${objects}" >"${work_dir}/objects.json"
  local object file
  while read -r object; do
    file="$(jq -r '"\(.metadata.namespace // "cluster")-\(.kind)-\(.metadata.name).yaml" | ascii_downcase' <<<"${object}")"
    jq '.' <<<"${object}" >"${target}/${file}"
  done <"${work_dir}/objects.json"
}

expect_problem() {
  local description="$1" expected="$2"
  shift 2
  local tree="${work_dir}/mutant" found
  rm -rf "${tree}"
  mkdir -p "${tree}"
  cp -R "${repo_root}/kubernetes" "${tree}/kubernetes"
  while (( $# > 0 )); do
    yq -i "$2" "${tree}/$1"
    shift 2
  done
  found="$(problems_in "${tree}" "${work_dir}/mutant.json" 2>/dev/null)"
  if grep -qF "${expected}" <<<"${found}"; then
    echo "ok    mutation: ${description}"
    return
  fi
  echo "FAIL  mutation: ${description}; expected \"${expected}\" and found: ${found:-nothing}" >&2
  return 1
}

run_mutations() {
  local release="${production}/unfold/helmrelease.yaml"
  local wire='.resources += ["../../apps/unfold-production"]'
  expect_problem "Runs under the class that may land on the hub" "agent and does not run under gvisor-runs" \
    "${release}" '.spec.values.ploeg.executor.runtimeClassName = "gvisor" | .spec.values.ploeg.security.workerAdmission.runtimeClassNames = ["gvisor"]'
  expect_problem "Runs that select the hub" "agent and selects the unfold pool" \
    "${release}" '.spec.values.ploeg.executor.nodeSelector["node.webgrip.io/pool"] = "unfold"'
  expect_problem "a credential gateway beside the agents" "ploeg-credential-gateway does not select the hub pool" \
    "${release}" '.spec.values.ploeg.executor.credentialGateway.nodeSelector["node.webgrip.io/pool"] = "runs"'
  expect_problem "no credential gateway, so Runs read Secrets" "is an agent and reads Secret" \
    "${release}" '.spec.values.ploeg.executor.credentialGateway.enabled = false'
  expect_problem "workspaces under the class that may land on the hub" "Unfold creates workspace pods under gvisor, not gvisor-runs" \
    "${release}" '.spec.values.workspacePodRuntimeClassName = "gvisor"'
  expect_problem "databases on the agents' pool" "Cluster/ploeg-db does not select the hub pool" \
    kubernetes/platform/cloudnative-pg/cluster-template/cluster.yaml '.spec.affinity.nodeSelector["node.webgrip.io/pool"] = "runs"'
  expect_problem "going live while staging's Runs are on the hub" "staging Runs still share the hub" \
    "${main_cluster}" "${wire}" "${staging_release}" '.spec.values.ploeg.executor.runtimeClassName = "gvisor"'
  expect_problem "going live while staging's workspaces are on the hub" "staging workspaces still share the hub" \
    "${main_cluster}" "${wire}" "${staging_release}" '.spec.values.workspacePodRuntimeClassName = "gvisor"'
  expect_problem "going live without a runs group" "the cluster-autoscaler has no runs group" \
    "${main_cluster}" "${wire}" "${autoscaler_release}" 'del(.spec.values.autoscalingGroups[] | select(.name == "runs"))'
  expect_problem "going live with placeholders" "UNFOLD_PRODUCTION_CLICKUP_LIST_ID still holds its placeholder" "${main_cluster}" "${wire}"
}

install_binaries

problems="$(problems_in "${repo_root}" "${work_dir}/objects.jsonl")"
if [ -n "${problems}" ]; then
  echo "${problems}" >&2
  exit 1
fi
echo "ok    no agent shares a node with production's databases, keys or tokens"

write_admission_input "${work_dir}/objects.jsonl" "${work_dir}/admission"
"${repo_root}/scripts/test-admission-policies.sh" --admits "${work_dir}/admission"

if [ "${mutation_test}" = true ]; then
  run_mutations
fi
