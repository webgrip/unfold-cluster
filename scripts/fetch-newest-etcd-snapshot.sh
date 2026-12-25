#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: fetch-newest-etcd-snapshot.sh <listing file> <snapshot file>

Lists the etcd backup bucket into the first file and downloads its newest
snapshot into the second. Fails when the newest snapshot is older than
MAX_AGE_HOURS, because then the backups have stopped.

The colons in a snapshot's name are sent as %3A: curl signs them that way, and
Garage answers 403 Invalid signature when the address holds a bare colon.

Environment: S3_ENDPOINT, S3_REGION, S3_ACCESS_KEY, S3_SECRET_KEY, BUCKET,
PREFIX and MAX_AGE_HOURS."

case "${1:-}" in
  -h | --help) echo "${usage}"; exit 0 ;;
esac
[ "$#" -eq 2 ] || { echo "${usage}" >&2; exit 2; }

readonly listing="$1" snapshot="$2"

fail() {
  echo "::error::fetch-newest-etcd-snapshot: $*" >&2
  exit 1
}

for name in S3_ENDPOINT S3_REGION S3_ACCESS_KEY S3_SECRET_KEY BUCKET PREFIX MAX_AGE_HOURS; do
  [ -n "${!name:-}" ] || fail "${name} is not set"
done

umask 077
credentials="$(mktemp)"
readonly credentials
trap 'rm -f "${credentials}"' EXIT
printf 'user = "%s:%s"\n' "${S3_ACCESS_KEY}" "${S3_SECRET_KEY}" >"${credentials}"

signed_get() {
  local what="$1" url="$2" out="$3" status
  status="$(curl -sS --config "${credentials}" --aws-sigv4 "aws:amz:${S3_REGION}:s3" -o "${out}" -w '%{http_code}' "${url}")" \
    || fail "cannot reach the backup server for ${what}"
  [ "${status}" = 200 ] \
    || fail "the backup server answered ${status} for ${what}: $(sed -nE 's#.*<Message>([^<]*)</Message>.*#\1#p' "${out}" | head -n 1)"
}

signed_get "the listing" "${S3_ENDPOINT}/${BUCKET}?list-type=2&prefix=${PREFIX}/" "${listing}"

newest="$(sed 's/<Key>/\n&/g' "${listing}" | sed -nE 's#^<Key>([^<]*\.snap(\.zst)?\.age)</Key>.*#\1#p' | sort | tail -n 1)"
readonly newest
[ -n "${newest}" ] || fail "no snapshot under ${BUCKET}/${PREFIX}/"

taken_at="$(sed -nE 's/.*-([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z)\.snap(\.zst)?\.age$/\1/p' <<<"${newest}")"
readonly taken_at
[ -n "${taken_at}" ] || fail "${newest} does not say when it was taken"
readonly age_hours=$((($(date -u +%s) - $(date -u -d "${taken_at}" +%s)) / 3600))
echo "newest snapshot ${newest}, taken ${taken_at}, ${age_hours}h ago"
[ "${age_hours}" -le "${MAX_AGE_HOURS}" ] || fail "the newest snapshot is ${age_hours}h old; backups have stopped"

signed_get "${newest}" "${S3_ENDPOINT}/${BUCKET}/${newest//:/%3A}" "${snapshot}"
[ -s "${snapshot}" ] || fail "${newest} is empty"
echo "downloaded $(wc -c <"${snapshot}") bytes"
