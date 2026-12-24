#!/usr/bin/env bash
set -euo pipefail

readonly usage="usage: test-prepare-cnpg-backup-bucket.sh

Runs scripts/prepare-cnpg-backup-bucket.sh against a loopback S3 server that
applies the bucket policy it is given, and a stubbed bao. Proves the script
sets up an empty project, repeats safely, prints no key, and stops before
storing anything when the provider ignores the policy. Needs node, curl, jq
and openssl."

case "${1:-}" in
  -h | --help) echo "${usage}"; exit 0 ;;
  "") ;;
  *) echo "${usage}" >&2; exit 2 ;;
esac

repo="$(cd "$(dirname "$0")/.." && pwd)"
readonly tool="${repo}/scripts/prepare-cnpg-backup-bucket.sh"
work="$(mktemp -d)"
readonly work
server_pid=""
stop_server() {
  [ -z "${server_pid}" ] || kill "${server_pid}" 2>/dev/null || true
}
trap 'stop_server; rm -rf "${work:?}"' EXIT
mkdir -p "${work}/bin" "${work}/seeded" "${work}/same-pair" "${work}/empty"

cat >"${work}/s3.mjs" <<'SERVER'
import { createServer } from 'node:http';
import { createHash } from 'node:crypto';
import { writeFileSync } from 'node:fs';
const [portFile, project, ignoresPolicy] = process.argv.slice(2);
let bucket = false, policy, lifecycle;
const objects = new Map();
const actionOf = (method, query, object) => {
  if (query.has('policy')) return method === 'PUT' ? 's3:PutBucketPolicy' : 's3:DeleteBucketPolicy';
  if (query.has('lifecycle')) return 's3:PutLifecycleConfiguration';
  if (!object) return method === 'GET' ? 's3:ListBucket' : 's3:CreateBucket';
  return { GET: 's3:GetObject', PUT: 's3:PutObject', DELETE: 's3:DeleteObject' }[method];
};
const denied = (key, action, object) => ignoresPolicy !== 'yes' && (policy?.Statement ?? []).some(rule =>
  rule.Effect === 'Deny' && rule.Principal.AWS === `arn:aws:iam:::user/p${project}:${key}` && rule.Action.includes(action)
  && rule.Resource.includes(object ? 'arn:aws:s3:::unfold-cnpg/*' : 'arn:aws:s3:::unfold-cnpg'));
createServer(async (request, response) => {
  const chunks = [];
  for await (const chunk of request) chunks.push(chunk);
  const body = Buffer.concat(chunks);
  const url = new URL(request.url, 'http://s3');
  const [, name, ...rest] = url.pathname.split('/');
  const object = rest.join('/');
  const key = /Credential=([^/]+)\/\d+\/nbg1\/s3\//.exec(request.headers.authorization ?? '')?.[1];
  const end = (status, text = '') => { response.writeHead(status); response.end(text); };
  if (!key || name !== 'unfold-cnpg') return end(400, 'unsigned, or another bucket or region');
  const md5 = request.headers['content-md5'];
  if (body.length && md5 !== createHash('md5').update(body).digest('base64')) return end(400, 'BadDigest');
  if (denied(key, actionOf(request.method, url.searchParams, object), object)) return end(403, 'AccessDenied');
  if (request.method === 'PUT' && url.searchParams.has('policy')) { policy = JSON.parse(body); return end(204); }
  if (request.method === 'PUT' && url.searchParams.has('lifecycle')) { lifecycle = body.toString(); return end(200); }
  if (request.method === 'GET' && object === 'state') return end(200, JSON.stringify({ lifecycle, objects: [...objects.keys()] }));
  if (!object) {
    if (request.method === 'GET') return end(bucket ? 200 : 404);
    bucket = true;
    return end(200);
  }
  if (request.method === 'PUT') { objects.set(object, body); return end(200); }
  if (request.method === 'DELETE') { objects.delete(object); return end(204); }
  return objects.has(object) ? end(200, objects.get(object)) : end(404);
}).listen(0, '127.0.0.1', function () { writeFileSync(portFile, String(this.address().port)); });
SERVER

cat >"${work}/bin/bao" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "$1 ${2:-}" in
  "token lookup") [ -z "${SIGNED_OUT:-}" ] ;;
  "kv get") file="${VAULT}/${4##*/}"; [ -f "${file}" ] || exit 2; jq '{data: {data: .}}' "${file}" ;;
  "kv put") cat >"${VAULT}/${3##*/}" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "${work}/bin/bao"

servers=0
start_server() {
  local port_file
  stop_server
  servers=$((servers + 1))
  port_file="${work}/port-${servers}"
  node "${work}/s3.mjs" "${port_file}" 4242 "$1" &
  server_pid="$!"
  for _ in $(seq 1 100); do [ -s "${port_file}" ] && break; sleep 0.1; done
  S3_ENDPOINT="http://127.0.0.1:$(cat "${port_file}")"
  export S3_ENDPOINT
}

pair() {
  jq -n --arg id "$1" --arg secret "$2" '{"access-key-id": $id, "secret-access-key": $secret}'
}
pair WRITERKEY writer-secret-value | tee "${work}/seeded/hetzner-nbg1-writer" >"${work}/same-pair/hetzner-nbg1-writer"
cp "${work}/same-pair/hetzner-nbg1-writer" "${work}/same-pair/hetzner-nbg1-reader"
pair READERKEY reader-secret-value >"${work}/seeded/hetzner-nbg1-reader"

export VAULT="${work}/seeded" PATH="${work}/bin:${PATH}" NO_PROXY=127.0.0.1 no_proxy=127.0.0.1
failures=0
expect() {
  local title="$1"
  shift
  if "$@"; then echo "ok    ${title}"; else echo "FAIL  ${title}" >&2; failures=$((failures + 1)); fi
}
refuses() {
  ! "$@" >"${work}/refused" 2>&1
}
expires_after_35_days_and_kept_the_object() {
  curl -fsS --user WRITERKEY:writer-secret-value --aws-sigv4 aws:amz:nbg1:s3 "${S3_ENDPOINT}/unfold-cnpg/state" \
    | jq -e '(.lifecycle | contains("<Days>35</Days>")) and (.objects | length == 1)' >/dev/null
}
prints_no_key() {
  ! grep -qE 'WRITERKEY|READERKEY|secret-value' "$@"
}
stored_both_pairs() {
  jq -e '."access-key-id" == "READERKEY"' "$1/hetzner-nbg1-reader" >/dev/null \
    && jq -e '."secret-access-key" == "writer-secret-value"' "$1/hetzner-nbg1-writer" >/dev/null
}

start_server no
"${tool}" 4242 >"${work}/first" 2>&1 || { cat "${work}/first" >&2; exit 1; }
expect "an empty project gets the bucket" grep -q 'bucket unfold-cnpg: created in nbg1' "${work}/first"
expect "all six claims are proven" [ "$(grep -c '^proven: ' "${work}/first")" -eq 6 ]
expect "objects expire after 35 days and the writer's object is still there" expires_after_35_days_and_kept_the_object
"${tool}" 4242 >"${work}/second" 2>&1 || { cat "${work}/second" >&2; exit 1; }
expect "a second run leaves the locked policy alone" grep -q 'policy: already locked' "${work}/second"
expect "a second run repeats the proof" [ "$(grep -c '^proven: ' "${work}/second")" -eq 6 ]
expect "no key is printed" prints_no_key "${work}/first" "${work}/second"

start_server yes
expect "a provider that ignores the policy fails the run" refuses "${tool}" 4242
expect "and the reason names the claim" grep -q 'the reader is refused a write: expected HTTP 403, got 200' "${work}/refused"

start_server no
expect "a policy for another project fails the run" refuses "${tool}" 9999
expect "one pair for both roles is refused" refuses env VAULT="${work}/same-pair" "${tool}" 4242
expect "signed out of OpenBao, the run stops" refuses env SIGNED_OUT=1 "${tool}" 4242
expect "and says how to sign in" grep -q 'bao login -method=oidc' "${work}/refused"

if script --version 2>/dev/null | grep -q util-linux; then
  start_server no
  printf 'WRITERKEY\nwriter-secret-value\nREADERKEY\nreader-secret-value\n' \
    | VAULT="${work}/empty" script -qec "$(printf '%q ' "${tool}" 4242)" /dev/null >"${work}/asked" 2>&1 || cat "${work}/asked" >&2
  expect "it asks for pairs OpenBao does not have and stores them after the proof" stored_both_pairs "${work}/empty"
fi

[ "${failures}" -eq 0 ] || { echo "${failures} check(s) failed" >&2; exit 1; }
echo "every check passed"
