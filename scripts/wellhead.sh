#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: wellhead.sh <wellhead arguments>

Runs the wellhead CLI at the version pinned below, downloaded on first use,
checksum-verified, into a cache directory; nothing is installed. mise run
wellhead -- <arguments> calls this. Runbook: docs/runbooks/external-secrets.md.
Needs curl, tar and sha256sum or shasum."

# renovate: datasource=github-releases depName=wellhead-dev/wellhead
readonly wellhead_version="v0.5.0"
readonly wellhead_sha256_linux_amd64="11bf451e124742b554de6294ee26d0f243d9b1801bb6f69b8ac7555c1a2c626a"
readonly wellhead_sha256_linux_arm64="aa9545a24331f2d485037844ab8978301ec6ce8f24761039782743df479e0ab4"
readonly wellhead_sha256_darwin_amd64="90f8e794966c4a2d866f63b069bcdf91af42e29063d39d146291c0d28d6c06da"
readonly wellhead_sha256_darwin_arm64="a23601cbc360344caf0f4b42b6ba1326cf9c2ad8080109005f414556882301c0"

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
