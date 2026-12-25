#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: test-open-etcd-snapshot.sh

Encrypts a plain and a zstd-compressed snapshot with a throwaway age key and
feeds them to scripts/open-etcd-snapshot.sh, next to snapshots it must refuse."

case "${1:-}" in
  -h | --help) echo "${usage}"; exit 0 ;;
  "") ;;
  *) echo "${usage}" >&2; exit 2 ;;
esac

repo="$(cd "$(dirname "$0")/.." && pwd)"
readonly tool="${repo}/scripts/open-etcd-snapshot.sh"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
failures=0

age-keygen -o "${work}/identity" 2>/dev/null
age-keygen -o "${work}/other-identity" 2>/dev/null
recipient="$(age-keygen -y "${work}/identity")"

node -e '
const { createHash } = require("node:crypto");
const { writeFileSync } = require("node:fs");
const { zstdCompressSync } = require("node:zlib");
const [snapshot, compressed, cutOff, garbled] = process.argv.slice(1);
const pages = Array.from({ length: 2000 }, (_, id) => {
  const page = Buffer.alloc(4096);
  page.writeBigUInt64LE(BigInt(id));
  page.write(`/registry/pods/namespace-${id % 7}/pod-${id}`, 64);
  return page;
});
const database = Buffer.concat(pages);
const bytes = Buffer.concat([database, createHash("sha256").update(database).digest()]);
const zst = zstdCompressSync(bytes);
const middle = Math.floor(zst.length / 2);
writeFileSync(snapshot, bytes);
writeFileSync(compressed, zst);
writeFileSync(cutOff, zst.subarray(0, middle));
writeFileSync(garbled, Buffer.concat([zst.subarray(0, middle), Buffer.alloc(64, 0xff), zst.subarray(middle + 64)]));
' "${work}/snapshot" "${work}/snapshot.zst" "${work}/cut-off.zst" "${work}/garbled.zst"
head -c 5000000 "${work}/snapshot" >"${work}/cut-off"

for name in snapshot snapshot.zst cut-off cut-off.zst garbled.zst; do
  age --recipient "${recipient}" --output "${work}/${name}.age" "${work}/${name}"
done

opens_to_the_snapshot() {
  local title="$1" encrypted="$2"
  rm -f "${work}/opened"
  if AGE_IDENTITY_FILE="${work}/identity" "${tool}" "${encrypted}" "${work}/opened" 2>"${work}/errors" \
    && cmp -s "${work}/snapshot" "${work}/opened"; then
    echo "ok: ${title}"
  else
    echo "FAIL: ${title}: $(cat "${work}/errors")"
    failures=$((failures + 1))
  fi
}

is_refused() {
  local title="$1" encrypted="$2" identity="$3" wanted_text="$4" status=0
  rm -f "${work}/opened"
  AGE_IDENTITY_FILE="${identity}" "${tool}" "${encrypted}" "${work}/opened" 2>"${work}/errors" || status=$?
  if [ "${status}" -ne 0 ] && [ ! -e "${work}/opened" ] && grep -qF -- "${wanted_text}" "${work}/errors"; then
    echo "ok: ${title}"
  else
    echo "FAIL: ${title} (exit ${status}): $(cat "${work}/errors")"
    failures=$((failures + 1))
  fi
}

opens_to_the_snapshot "a snapshot from before compression opens" "${work}/snapshot.age"
opens_to_the_snapshot "a compressed snapshot opens to the same bytes" "${work}/snapshot.zst.age"
is_refused "a snapshot that is cut off is refused" "${work}/cut-off.age" "${work}/identity" "is damaged"
is_refused "a compressed snapshot that is cut off is refused" "${work}/cut-off.zst.age" "${work}/identity" "is damaged"
is_refused "a compressed snapshot with changed bytes is refused" "${work}/garbled.zst.age" "${work}/identity" "is damaged"
is_refused "another key is refused" "${work}/snapshot.zst.age" "${work}/other-identity" "cannot decrypt"

[ "$(stat -c %s "${work}/snapshot.zst.age")" -lt "$(stat -c %s "${work}/snapshot.age")" ] \
  || { echo "FAIL: the compressed snapshot is not smaller, so this test does not tell the two apart"; failures=$((failures + 1)); }

[ "${failures}" -eq 0 ] || { echo "${failures} check(s) failed"; exit 1; }
echo "every check passed"
