#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: wellhead.sh <wellhead arguments>

Runs the wellhead CLI at the version pinned below, downloaded on first use,
checksum-verified, into a cache directory; nothing is installed. mise run
wellhead -- <arguments> calls this. Runbook: docs/runbooks/external-secrets.md.
Needs curl, tar and sha256sum or shasum."

# renovate: datasource=github-releases depName=wellhead-dev/wellhead
readonly wellhead_version="v0.4.1"
readonly wellhead_sha256_linux_amd64="20e7091cef51bfe228e897243d341c96b02eb466ce0508c7b2c7dd80a843a2b1"
readonly wellhead_sha256_linux_arm64="7d1adcf8a88b75521a71d3e3bec3f24ed5f2d96f7abe9d57dd67a3d906529269"
readonly wellhead_sha256_darwin_amd64="3b881c1a5afae0fa35129a077a37b3492bd16e63d8f2d4b636aa80536e9c83fb"
readonly wellhead_sha256_darwin_arm64="0ab1607ebc97a6fed8c38d388113071bf6abe0002b9e14469eaf6807a8742d55"

case "${1:-}" in
  "" | -h | --help) echo "${usage}"; [ -n "${1:-}" ] && exit 0; exit 2 ;;
esac

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) platform=linux_amd64 sha256="${wellhead_sha256_linux_amd64}" ;;
  Linux-aarch64 | Linux-arm64) platform=linux_arm64 sha256="${wellhead_sha256_linux_arm64}" ;;
  Darwin-x86_64) platform=darwin_amd64 sha256="${wellhead_sha256_darwin_amd64}" ;;
  Darwin-arm64) platform=darwin_arm64 sha256="${wellhead_sha256_darwin_arm64}" ;;
  *) echo "no wellhead binary is pinned for $(uname -s)-$(uname -m)" >&2; exit 2 ;;
esac

sha256_check() {
  if command -v sha256sum > /dev/null; then
    sha256sum -c --status -
  else
    shasum -a 256 -c --status -
  fi
}

cache_dir="${XDG_CACHE_HOME:-${HOME}/.cache}/unfold-wellhead/${wellhead_version}-${platform}"
readonly cache_dir
readonly archive="${cache_dir}/wellhead.tar.gz"
readonly binary="${cache_dir}/wellhead"

if ! { [ -x "${binary}" ] && [ -f "${archive}" ] && echo "${sha256}  ${archive}" | sha256_check; }; then
  mkdir -p "${cache_dir}"
  curl -fsSL --retry 3 -o "${archive}.partial" \
    "https://github.com/wellhead-dev/wellhead/releases/download/${wellhead_version}/wellhead_${wellhead_version#v}_${platform}.tar.gz"
  echo "${sha256}  ${archive}.partial" | sha256_check || { echo "wellhead ${wellhead_version} ${platform}: checksum mismatch" >&2; rm -f "${archive}.partial"; exit 2; }
  mv "${archive}.partial" "${archive}"
  tar -xzf "${archive}" -C "${cache_dir}" wellhead
fi

exec "${binary}" "$@"
