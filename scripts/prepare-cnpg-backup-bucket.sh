#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: prepare-cnpg-backup-bucket.sh HETZNER_PROJECT_ID

Makes the bucket the Postgres backups go to and proves who may do what in it.
Run it once, signed in to the homelab OpenBao, after generating two pairs of S3
credentials in the Hetzner Console, in the project whose id you pass (the
number in the Console's address, /projects/<id>/).

  1. Takes the writer and the reader pair from OpenBao
     (secret/unfold-main/cnpg-backup/hetzner-nbg1-writer and -reader), or asks
     for them without showing them.
  2. Creates the bucket when it does not exist, and expires objects after 35
     days.
  3. Sets a bucket policy: the writer may not delete, the reader may not write,
     and neither may change the policy or the expiry. A Hetzner key can do
     everything in its project until a policy says otherwise.
  4. Proves it with real requests: the writer writes, the reader reads that
     back, the reader is refused a write, and the writer is refused a delete.
  5. Only then stores pairs it asked for in OpenBao.

Running it again changes nothing and repeats the proof. No value is printed.

Environment, all optional: BUCKET (unfold-cnpg), S3_REGION (nbg1), S3_ENDPOINT
(https://nbg1.your-objectstorage.com), EXPIRE_DAYS (35), BAO_ADDR
(http://unfold-gateway.webgrip.dev:8200)."

case "${1:-}" in
  -h | --help) echo "${usage}"; exit 0 ;;
esac
[ "$#" -eq 1 ] || { echo "${usage}" >&2; exit 2; }

fail() {
  echo "prepare-cnpg-backup-bucket: $*" >&2
  exit 1
}

readonly project_id="$1"
[[ "${project_id}" =~ ^[0-9]+$ ]] || fail "the project id is the number in the Console's address"
for tool in bao base64 curl jq md5sum; do
  command -v "${tool}" >/dev/null || fail "${tool} is not installed"
done

readonly bucket="${BUCKET:-unfold-cnpg}"
readonly region="${S3_REGION:-nbg1}"
readonly endpoint="${S3_ENDPOINT:-https://nbg1.your-objectstorage.com}"
readonly expire_days="${EXPIRE_DAYS:-35}"
[[ "${expire_days}" =~ ^[1-9][0-9]*$ ]] || fail "EXPIRE_DAYS must be a whole number of days"
export BAO_ADDR="${BAO_ADDR:-http://unfold-gateway.webgrip.dev:8200}"

umask 077
work="$(mktemp -d)"
readonly work
trap 'rm -rf "${work:?}"' EXIT

openbao_path() {
  echo "secret/unfold-main/cnpg-backup/hetzner-nbg1-$1"
}

ask_hidden() {
  local value
  IFS= read -rsp "$1: " value </dev/tty
  echo >/dev/tty
  [ -n "${value}" ] || fail "$1 is empty"
  printf '%s' "${value}"
}

load_pair() {
  local role="$1" id secret
  if bao kv get -format=json "$(openbao_path "${role}")" 2>/dev/null \
    | jq -e '.data.data | select(."access-key-id" and ."secret-access-key")' >"${work}/${role}.json"; then
    echo "${role}: the pair in OpenBao"
  else
    id="$(ask_hidden "${role}, access key")"
    secret="$(ask_hidden "${role}, secret key")"
    printf '%s\n%s\n' "${id}" "${secret}" \
      | jq -Rn '{"access-key-id": input, "secret-access-key": input}' >"${work}/${role}.json"
    touch "${work}/${role}.asked"
  fi
  jq -r '"user = \"\(."access-key-id"):\(."secret-access-key")\""' "${work}/${role}.json" >"${work}/${role}.curl"
}

store_pair() {
  local role="$1"
  [ -f "${work}/${role}.asked" ] || return 0
  bao kv put "$(openbao_path "${role}")" - <"${work}/${role}.json" >/dev/null
  echo "${role}: stored in OpenBao"
}

access_key() {
  jq -r '."access-key-id"' "${work}/$1.json"
}

content_md5() {
  printf '%b' "$(md5sum "$1" | cut -d' ' -f1 | sed 's/../\\x&/g')" | base64
}

request() {
  local role="$1" method="$2" path="$3" body="${4:-}"
  local arguments=(-sS --config "${work}/${role}.curl" --aws-sigv4 "aws:amz:${region}:s3"
    -o "${work}/answer" -w '%{http_code}' -X "${method}")
  if [ -n "${body}" ]; then
    arguments+=(-H "Content-MD5: $(content_md5 "${body}")" --data-binary "@${body}")
  fi
  curl "${arguments[@]}" "${endpoint}/${bucket}${path}" || true
}

answer() {
  head -c 300 "${work}/answer" 2>/dev/null | tr '\n' ' '
}

create_bucket() {
  local code
  code="$(request writer GET '?list-type=2&max-keys=1')"
  case "${code}" in
    200) echo "bucket ${bucket}: exists"; return ;;
    404) ;;
    *) fail "asking for ${bucket} answered HTTP ${code}: $(answer)" ;;
  esac
  code="$(request writer PUT '')"
  [ "${code}" = 200 ] || fail "creating ${bucket} answered HTTP ${code}: $(answer)"
  echo "bucket ${bucket}: created in ${region}"
}

configure() {
  local what="$1" body="$2" code
  code="$(request writer PUT "?${what}" "${body}")"
  case "${code}" in
    200 | 204) echo "${what}: set" ;;
    403) echo "${what}: already locked by the policy, left as it is" ;;
    *) fail "setting the ${what} answered HTTP ${code}: $(answer)" ;;
  esac
}

write_lifecycle() {
  printf '<LifecycleConfiguration><Rule><ID>expire-after-%s-days</ID><Status>Enabled</Status><Filter><Prefix></Prefix></Filter><Expiration><Days>%s</Days></Expiration></Rule></LifecycleConfiguration>' \
    "${expire_days}" "${expire_days}" >"${work}/lifecycle.xml"
}

write_policy() {
  jq -n --arg bucket "${bucket}" --arg project "${project_id}" \
    --arg writer "$(access_key writer)" --arg reader "$(access_key reader)" '
    def key($id): {AWS: "arn:aws:iam:::user/p\($project):\($id)"};
    def bucket_and_objects: ["arn:aws:s3:::\($bucket)", "arn:aws:s3:::\($bucket)/*"];
    ["s3:DeleteObject", "s3:DeleteObjectVersion", "s3:DeleteBucket", "s3:DeleteBucketPolicy", "s3:PutBucketPolicy", "s3:PutLifecycleConfiguration"] as $destructive
    | {Version: "2012-10-17", Statement: [
        {Sid: "WriterNeverDeletes", Effect: "Deny", Principal: key($writer), Action: $destructive, Resource: bucket_and_objects},
        {Sid: "ReaderNeverWrites", Effect: "Deny", Principal: key($reader), Action: ($destructive + ["s3:PutObject", "s3:PutObjectAcl", "s3:PutBucketAcl"]), Resource: bucket_and_objects}
      ]}' >"${work}/policy.json"
}

expect_answer() {
  local claim="$1" wanted="$2" role="$3" method="$4" path="$5" body="${6:-}" code
  code="$(request "${role}" "${method}" "${path}" "${body}")"
  [ "${code}" = "${wanted}" ] || fail "${claim}: expected HTTP ${wanted}, got ${code}. Nothing was stored in OpenBao. $(answer)"
  echo "proven: ${claim}"
}

prove_policy() {
  local object
  object="/policy-proof/$(date -u +%Y%m%dT%H%M%SZ)"
  echo "written by prepare-cnpg-backup-bucket.sh" >"${work}/proof"
  expect_answer "the writer writes" 200 writer PUT "${object}" "${work}/proof"
  expect_answer "the reader reads" 200 reader GET "${object}"
  cmp -s "${work}/proof" "${work}/answer" || fail "the reader got other bytes than the writer wrote"
  expect_answer "the reader is refused a write" 403 reader PUT "${object}-by-reader" "${work}/proof"
  expect_answer "the reader is refused a delete" 403 reader DELETE "${object}"
  expect_answer "the writer is refused a delete" 403 writer DELETE "${object}"
  expect_answer "the writer is refused another policy" 403 writer PUT '?policy' "${work}/policy.json"
}

bao token lookup >/dev/null 2>&1 || fail "sign in first: BAO_ADDR=${BAO_ADDR} bao login -method=oidc"
load_pair writer
load_pair reader
[ "$(access_key writer)" != "$(access_key reader)" ] || fail "the writer and the reader are the same pair"
create_bucket
write_lifecycle
configure lifecycle "${work}/lifecycle.xml"
write_policy
configure policy "${work}/policy.json"
prove_policy
store_pair writer
store_pair reader
echo "the bucket is ready; merge the pull request that includes the backup component"
