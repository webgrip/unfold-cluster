#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: check-etcd-bucket-room.sh < listing.xml

Reads an S3 ListObjectsV2 answer for the etcd backup bucket and prints how many
snapshots it holds, their total size and the newest one's size. Fails when
fewer than a day of snapshots of that size still fit under the bucket's quota,
because a full bucket refuses every new backup.

Environment: QUOTA_MIB, the least the bucket's quota can be according to
homelab-cluster's garage-fsn1/state.yaml. Optional: SNAPSHOTS_PER_DAY (default 4)."

case "${1:-}" in
  -h | --help) echo "${usage}"; exit 0 ;;
  "") ;;
  *) echo "${usage}" >&2; exit 2 ;;
esac

fail() {
  echo "::error::check-etcd-bucket-room: $*" >&2
  exit 1
}

readonly quota_mib="${QUOTA_MIB:-}"
readonly snapshots_per_day="${SNAPSHOTS_PER_DAY:-4}"
[[ "${quota_mib}" =~ ^[1-9][0-9]*$ ]] || fail "QUOTA_MIB must be a whole number of MiB"
[[ "${snapshots_per_day}" =~ ^[1-9][0-9]*$ ]] || fail "SNAPSHOTS_PER_DAY must be a whole number"

listing="$(tr -d '\n')"
readonly listing
grep -q '<ListBucketResult' <<<"${listing}" || fail "the input is not a bucket listing"
! grep -q '<IsTruncated>true</IsTruncated>' <<<"${listing}" || fail "the listing is cut off, so its total would be too low"

snapshots="$(sed 's/<Contents>/\n&/g' <<<"${listing}" \
  | sed -nE 's#^<Contents>.*<Key>([^<]*\.snap(\.zst)?\.age)</Key>.*<Size>([0-9]+)</Size>.*#\1 \3#p' | sort)"
readonly snapshots
[ -n "${snapshots}" ] || fail "the listing holds no snapshot"

read -r count total newest < <(awk '{ total += $2; newest = $2 } END { printf "%d %.0f %.0f\n", NR, total, newest }' <<<"${snapshots}")
readonly count total newest
readonly mib=$((1024 * 1024))
readonly free=$((quota_mib * mib - total))
readonly fits=$((free > 0 ? free / newest : 0))

echo "${count} snapshots, $((total / mib)) MiB of the ${quota_mib} MiB quota; the newest is $((newest / mib)) MiB, so ${fits} more fit"
[ "${fits}" -ge "${snapshots_per_day}" ] \
  || fail "fewer than ${snapshots_per_day} snapshots still fit; the bucket refuses backups once it is full"
