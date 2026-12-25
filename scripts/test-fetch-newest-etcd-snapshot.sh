#!/usr/bin/env bash
# shellcheck disable=SC2016
set -euo pipefail

readonly usage="usage: test-fetch-newest-etcd-snapshot.sh

Runs scripts/fetch-newest-etcd-snapshot.sh against a stubbed curl playing
Garage's S3 API, which refuses an address with a bare colon as the real one
does, and checks which snapshot it takes and what it refuses."

case "${1:-}" in
  -h | --help) echo "${usage}"; exit 0 ;;
  "") ;;
  *) echo "${usage}" >&2; exit 2 ;;
esac

repo="$(cd "$(dirname "$0")/.." && pwd)"
readonly tool="${repo}/scripts/fetch-newest-etcd-snapshot.sh"
work="$(mktemp -d)"
readonly work
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/bin"

cat >"${work}/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_DIR}/argv"
out="" url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --config) cp "$2" "${STUB_DIR}/config"; shift 2 ;;
    --aws-sigv4 | -w) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
path="${url#https://}"
case "${path}" in
  *:*) printf '<Error><Code>AccessDenied</Code><Message>Forbidden: Invalid signature</Message></Error>' >"${out}"; printf 403 ;;
  *list-type=2*) cp "${STUB_DIR}/listing" "${out}"; printf 200 ;;
  *) printf '%s' "${EMPTY_OBJECT-contents of ${path##*/}}" >"${out}"; printf 200 ;;
esac
STUB
chmod +x "${work}/bin/curl"

export STUB_DIR="${work}" PATH="${work}/bin:${PATH}"
export S3_ENDPOINT="https://s3.invalid" S3_REGION="garage" S3_ACCESS_KEY="GKreadkey" S3_SECRET_KEY="read-secret-value"
export BUCKET="unfold-cluster-etcd" PREFIX="unfold-main" MAX_AGE_HOURS="7"
failures=0

hours_ago() { date -u -d "@$(($(date -u +%s) - $1 * 3600))" +%Y-%m-%dT%H:%M:%SZ; }

list() {
  local key
  printf '<?xml version="1.0" encoding="UTF-8"?><ListBucketResult>' >"${work}/listing"
  for key in "$@"; do printf '<Contents><Key>unfold-main/%s</Key><Size>1</Size></Contents>' "${key}" >>"${work}/listing"; done
  printf '</ListBucketResult>' >>"${work}/listing"
}

expect() {
  local title="$1" wanted_status="$2" wanted_text="$3" output status=0
  rm -f "${work}/snapshot"
  output="$("${tool}" "${work}/bucket.xml" "${work}/snapshot" 2>&1)" || status=$?
  if [ "${status}" -eq "${wanted_status}" ] && grep -qF -- "${wanted_text}" <<<"${output}"; then
    echo "ok: ${title}"
  else
    echo "FAIL: ${title} (exit ${status}): ${output}"
    failures=$((failures + 1))
  fi
}

expect_that() {
  local title="$1"
  shift
  if "$@"; then echo "ok: ${title}"; else echo "FAIL: ${title}"; failures=$((failures + 1)); fi
}

older="$(hours_ago 8)" old="$(hours_ago 6)" new="$(hours_ago 1)"
readonly older old new

list "unfold-main-${new}.snap.age" "unfold-main-${old}.snap.age"
expect "a snapshot with colons in its name downloads" 0 "newest snapshot unfold-main/unfold-main-${new}.snap.age, taken ${new}, 1h ago"
expect_that "it is the newest one" grep -qx "contents of unfold-main-${new//:/%3A}.snap.age" "${work}/snapshot"
expect_that "the listing is kept for the check on room" cmp -s "${work}/listing" "${work}/bucket.xml"
expect_that "the secret key never reaches the command line" bash -c '! grep -q read-secret-value "$1" && grep -q read-secret-value "$2"' _ "${work}/argv" "${work}/config"

list "unfold-main-${old}.snap.age" "unfold-main-${new}.snap.zst.age" "notes.txt"
expect "a compressed snapshot is found as well" 0 "newest snapshot unfold-main/unfold-main-${new}.snap.zst.age"

list "unfold-main-${older}.snap.age"
expect "a stale snapshot is refused" 1 "the newest snapshot is 8h old; backups have stopped"

list "unfold-main-${new}.snap.age"
EMPTY_OBJECT="" expect "an empty snapshot is refused" 1 "is empty"

list "notes.txt"
expect "a bucket without snapshots is refused" 1 "no snapshot under unfold-cluster-etcd/unfold-main/"

BUCKET="a:b" expect "a refusal by the server says why" 1 "the backup server answered 403 for the listing: Forbidden: Invalid signature"
S3_SECRET_KEY="" expect "a missing key fails before anything is sent" 1 "S3_SECRET_KEY is not set"

[ "${failures}" -eq 0 ] || { echo "${failures} check(s) failed"; exit 1; }
echo "every check passed"
