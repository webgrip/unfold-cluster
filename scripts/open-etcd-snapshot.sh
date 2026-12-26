#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: open-etcd-snapshot.sh <encrypted-snapshot> <output>

Decrypts an etcd snapshot talos-backup wrote and, when it was compressed with
zstd before it was encrypted, decompresses it. Reads the first bytes instead of
the file name, so snapshots from before compression open the same way. Refuses a
snapshot that does not match the SHA-256 sum etcd writes at its end.

Environment: AGE_IDENTITY_FILE, the file with the age private key."

case "${1:-}" in
  -h | --help) echo "${usage}"; exit 0 ;;
esac
[ "$#" -eq 2 ] || { echo "${usage}" >&2; exit 2; }

readonly encrypted_snapshot="$1"
readonly output="$2"
readonly age_identity_file="${AGE_IDENTITY_FILE:?AGE_IDENTITY_FILE must point at the age private key}"
readonly zstd_magic=28b52ffd
readonly checksum_bytes=32

fail() {
  echo "::error::open-etcd-snapshot: $*" >&2
  exit 1
}

workdir="$(mktemp -d "${output}.XXXXXX")"
trap 'rm -rf "${workdir}"' EXIT
umask 077

age --decrypt --identity "${age_identity_file}" --output "${workdir}/decrypted" "${encrypted_snapshot}" \
  || fail "cannot decrypt ${encrypted_snapshot} with the restore key"

hex() {
  od -An -v -tx1 | tr -d ' \n'
}

require_the_checksum_etcd_wrote() {
  local snapshot="$1" written computed
  written="$(tail -c "${checksum_bytes}" "${snapshot}" | hex)"
  computed="$(head -c "-${checksum_bytes}" "${snapshot}" | sha256sum | cut -d' ' -f1)"
  [ "${written}" = "${computed}" ] || fail "${encrypted_snapshot} is damaged: its contents do not match its checksum"
}

decompress() {
  node -e '
const { createReadStream, createWriteStream } = require("node:fs");
const { pipeline } = require("node:stream/promises");
const { createZstdDecompress } = require("node:zlib");
const [compressed, decompressed] = process.argv.slice(1);
pipeline(createReadStream(compressed), createZstdDecompress(), createWriteStream(decompressed)).catch((error) => {
  console.error(error.message);
  process.exit(1);
});
' "$1" "$2" || fail "${encrypted_snapshot} is damaged: it does not decompress"
}

opened="${workdir}/decrypted"
if [ "$(head -c 4 "${opened}" | hex)" = "${zstd_magic}" ]; then
  opened="${workdir}/decompressed"
  decompress "${workdir}/decrypted" "${opened}"
fi
require_the_checksum_etcd_wrote "${opened}"
mv "${opened}" "${output}"
