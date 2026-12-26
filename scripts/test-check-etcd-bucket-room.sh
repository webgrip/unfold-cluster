#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: test-check-etcd-bucket-room.sh

Feeds scripts/check-etcd-bucket-room.sh listings of a roomy, a nearly full and
an over-full bucket, and listings it must not trust."

case "${1:-}" in
  -h | --help) echo "${usage}"; exit 0 ;;
  "") ;;
  *) echo "${usage}" >&2; exit 2 ;;
esac

repo="$(cd "$(dirname "$0")/.." && pwd)"
readonly tool="${repo}/scripts/check-etcd-bucket-room.sh"
readonly mib=$((1024 * 1024))
failures=0

listing() {
  local snapshots="$1" size_mib="$2" truncated="${3:-false}" suffix="${4:-snap.age}" index
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<ListBucketResult><Name>unfold-cluster-etcd</Name><IsTruncated>%s</IsTruncated>' "${truncated}"
  for ((index = 1; index <= snapshots; index++)); do
    printf '<Contents><Key>unfold-main/unfold-main-2026-12-%02dT00:17:02Z.%s</Key><LastModified>2026-12-01T00:00:00Z</LastModified><Size>%d</Size></Contents>' \
      "${index}" "${suffix}" "$((size_mib * mib))"
  done
  printf '<Contents><Key>unfold-main/unrelated.txt</Key><Size>%d</Size></Contents></ListBucketResult>\n' "$((9000 * mib))"
}

expect() {
  local title="$1" wanted_status="$2" wanted_text="$3" input="$4" output status=0
  output="$(QUOTA_MIB="${quota:-1000}" "${tool}" <<<"${input}" 2>&1)" || status=$?
  if [ "${status}" -eq "${wanted_status}" ] && grep -qF -- "${wanted_text}" <<<"${output}"; then
    echo "ok: ${title}"
  else
    echo "FAIL: ${title} (exit ${status}): ${output}"
    failures=$((failures + 1))
  fi
}

expect "a roomy bucket passes and reports its size" 0 "5 snapshots, 500 MiB of the 1000 MiB quota; the newest is 100 MiB, so 5 more fit" "$(listing 5 100)"
expect "compressed snapshots count too" 0 "5 snapshots, 500 MiB of the 1000 MiB quota" "$(listing 5 100 false snap.zst.age)"
expect "exactly a day of room passes" 0 "so 4 more fit" "$(listing 6 100)"
expect "less than a day of room fails" 1 "fewer than 4 snapshots still fit" "$(listing 7 100)"
expect "a bucket over its quota fails" 1 "so 0 more fit" "$(listing 11 100)"
expect "a cut-off listing is refused" 1 "the listing is cut off" "$(listing 5 100 true)"
expect "an empty bucket is refused" 1 "holds no snapshot" "$(listing 0 100)"
expect "an error page is refused" 1 "not a bucket listing" "<Error><Code>AccessDenied</Code></Error>"
quota=none expect "a quota that is no number is refused" 1 "QUOTA_MIB must be a whole number" "$(listing 5 100)"

[ "${failures}" -eq 0 ] || { echo "${failures} check(s) failed"; exit 1; }
echo "every check passed"
