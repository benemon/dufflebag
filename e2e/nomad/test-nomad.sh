#!/bin/sh
set -eu

repo=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
name="dufflebag-nomad-$PPID-$$"
image="localhost/dufflebag-nomad:$PPID-$$"
node_image="dufflebag-nomad-node:$PPID-$$"
work=$(mktemp -d "${TMPDIR:-/tmp}/dufflebag-nomad.XXXXXX")

cleanup() {
	if [ -n "${KEEP_CLUSTER:-}" ]; then
		printf '[test-nomad] KEEP_CLUSTER set: containers %s-* and %s retained\n' "$name" "$work" >&2
		return
	fi
	for part in node vault postgres s3; do
		docker rm -fv "$name-$part" >/dev/null 2>&1 || true
	done
	docker network rm "$name" >/dev/null 2>&1 || true
	docker rmi "$image" "$node_image" >/dev/null 2>&1 || true
	rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

progress() {
	printf '[test-nomad] %s\n' "$1"
}

nomad() {
	docker exec -i "$name-node" nomad "$@"
}

vault() {
	docker exec -i -e VAULT_ADDR=http://127.0.0.1:8200 -e VAULT_TOKEN="$vault_token" "$name-vault" vault "$@"
}

fail() {
	printf '[test-nomad] FAIL: %s\n' "$1" >&2
	# Vault is left out: a dev server logs its root token.
	for part in node postgres s3; do
		printf '=== container %s ===\n' "$part" >&2
		docker logs "$name-$part" 2>&1 | tail -20 >&2 || true
	done
	nomad job status dufflebag >&2 2>/dev/null || true
	for id in $(nomad job allocs -t '{{range .}}{{println .ID}}{{end}}' dufflebag 2>/dev/null); do
		nomad alloc status "$id" >&2 2>/dev/null || true
		for task in migrate dufflebag; do
			printf '=== logs %s %s ===\n' "$id" "$task" >&2
			nomad alloc logs -stderr -task "$task" "$id" 2>/dev/null | tail -20 >&2 || true
		done
	done
	exit 1
}

json_field() {
	python3 -c 'import json,sys; value=json.load(open(sys.argv[1])); [value:=value[p] for p in sys.argv[2].split(".")]; print(value)' "$1" "$2"
}

address_of() {
	docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$name-$1"
}

wait_for() {
	description=$1
	shift
	for _ in $(seq 1 90); do
		"$@" >/dev/null 2>&1 && return
		sleep 2
	done
	fail "timed out waiting for $description"
}

for command in docker curl python3 openssl; do
	command -v "$command" >/dev/null 2>&1 || fail "$command is required"
done

vault_token=$(openssl rand -hex 16)
database_password=$(openssl rand -hex 16)
s3_access_key=$(openssl rand -hex 10)
s3_secret_key=$(openssl rand -hex 20)

progress "building the dufflebag and Nomad node images"
docker build -f "$repo/Containerfile" -t "$image" "$repo"
docker build -f "$repo/e2e/nomad/Containerfile.node" -t "$node_image" "$repo/e2e/nomad"

progress "starting Nomad, Vault, PostgreSQL and Ceph"
docker network create "$name" >/dev/null
docker run -d --name "$name-node" --network "$name" --privileged --cgroupns=private \
	-p 127.0.0.1::8443 "$node_image" >/dev/null
docker run -d --name "$name-vault" --network "$name" \
	-e VAULT_DEV_ROOT_TOKEN_ID="$vault_token" hashicorp/vault:2.0.3 >/dev/null
docker run -d --name "$name-postgres" --network "$name" \
	-e POSTGRES_PASSWORD="$database_password" postgres:17-alpine >/dev/null
docker run -d --name "$name-s3" --network "$name" quay.io/benjamin_holmes/ceph-aio:v20 >/dev/null

podman_ready() {
	nomad node status -self -verbose | grep -qE '^podman +true +true'
}
ceph_ready() {
	[ "$(docker inspect -f '{{.State.Health.Status}}' "$name-s3")" = healthy ]
}
wait_for "the Podman driver" podman_ready
wait_for "Vault" vault status
wait_for "PostgreSQL" docker exec "$name-postgres" pg_isready -h 127.0.0.1 -U postgres
wait_for "Ceph" ceph_ready
docker save "$image" | docker exec -i "$name-node" podman load >/dev/null

docker exec "$name-postgres" psql -q -v ON_ERROR_STOP=1 -U postgres \
	-c 'CREATE DATABASE dufflebag' \
	-c "CREATE ROLE dufflebag LOGIN PASSWORD '$database_password' NOSUPERUSER NOBYPASSRLS" \
	-c 'ALTER DATABASE dufflebag OWNER TO dufflebag'
docker exec "$name-s3" radosgw-admin user create --uid=dufflebag --display-name=dufflebag \
	--access-key="$s3_access_key" --secret-key="$s3_secret_key" >/dev/null
docker cp "$repo/e2e/support/create-bucket.py" "$name-s3:/tmp/create-bucket.py" >/dev/null
docker exec "$name-s3" python3 /tmp/create-bucket.py "$s3_access_key" "$s3_secret_key" dufflebag

progress "trusting Nomad's workload identities in Vault"
# The 30-second maximum makes every login short-lived enough to outlast the
# identity it was made with.
vault secrets enable transit
vault write -f transit/keys/dufflebag >/dev/null
vault auth enable -path=jwt-nomad jwt
vault write auth/jwt-nomad/config \
	jwks_url="http://$(address_of node):4646/.well-known/jwks.json" jwt_supported_algs=RS256,EdDSA
vault policy write dufflebag - <<'POLICY'
path "transit/encrypt/dufflebag" { capabilities = ["update"] }
path "transit/decrypt/dufflebag" { capabilities = ["update"] }
path "transit/rewrap/dufflebag" { capabilities = ["update"] }
POLICY
vault write auth/jwt-nomad/role/dufflebag - <<'ROLE'
{
  "role_type": "jwt",
  "bound_audiences": ["vault.io"],
  "bound_claims": {"nomad_job_id": "dufflebag", "nomad_task": "dufflebag"},
  "user_claim": "nomad_job_id",
  "token_policies": ["dufflebag"],
  "token_ttl": "15s",
  "token_max_ttl": "30s"
}
ROLE

progress "running the shipped job spec"
"$repo/e2e/support/mint-tls.sh" "$work/tls" localhost
DATABASE_URL="postgres://dufflebag:$database_password@$(address_of postgres):5432/dufflebag?sslmode=disable" \
S3_ACCESS_KEY="$s3_access_key" S3_SECRET_KEY="$s3_secret_key" \
	python3 - "$work/tls" > "$work/variable.json" <<'PY'
import json, os, pathlib, sys
tls = pathlib.Path(sys.argv[1])
print(json.dumps({"Items": {
    "database_url": os.environ["DATABASE_URL"],
    "s3_access_key": os.environ["S3_ACCESS_KEY"],
    "s3_secret_key": os.environ["S3_SECRET_KEY"],
    "tls_cert": (tls / "tls.crt").read_text(),
    "tls_key": (tls / "tls.key").read_text(),
    "vault_ca": (tls / "ca.pem").read_text(),
}}))
PY
nomad var put -in=json nomad/jobs/dufflebag - < "$work/variable.json" >/dev/null
# Only the identity's lifetime differs from what ships, so it rotates in-test.
sed 's/ttl  *= "1h"/ttl = "1m"/' "$repo/deploy/nomad/dufflebag.nomad.hcl" > "$work/dufflebag.nomad.hcl"
grep -q 'ttl = "1m"' "$work/dufflebag.nomad.hcl" || fail "the job spec no longer sets a one-hour identity"
nomad job run -detach \
	-var image="$image" \
	-var vault_addr="http://$(address_of vault):8200" \
	-var object_storage_endpoint="http://$(address_of s3):8000" \
	-var object_storage_bucket=dufflebag \
	- < "$work/dufflebag.nomad.hcl"

base="https://localhost:$(docker port "$name-node" 8443/tcp | head -1 | sed 's/.*://')"
request() {
	curl -sS --cacert "$work/tls/ca.pem" "$@"
}
wait_for "dufflebag to serve" request -o /dev/null "$base/sys/health"

progress "initialising and proving the keyring works through Vault"
request -f -o "$work/init.json" -X POST -H 'content-type: application/json' -d '{}' "$base/sys/init" || \
	fail "POST /sys/init failed"
access_token() {
	request -f -o "$work/token.json" -X POST "$base/oauth2/token" \
		-u "$(json_field "$work/init.json" client_id):$(json_field "$work/init.json" client_secret)" \
		-d 'grant_type=client_credentials&audience=https://api.hashicorp.cloud' || fail "root token exchange failed"
	json_field "$work/token.json" access_token
}
rewrap() {
	code=$(request -o "$work/rewrap.json" -w '%{http_code}' -X POST \
		-H "authorization: Bearer $(access_token)" "$base/api/v1/encryption/rewrap")
	[ "$code" = 200 ] || fail "rewrapping the keyring $1 answered $code, want 200"
}
rewrap "after first login"
request -f -o "$work/health.json" "$base/sys/health" || fail "/sys/health is not healthy after initialisation"
[ "$(json_field "$work/health.json" object_storage)" = ok ] || fail "object storage is not ok"

allocation() {
	nomad job allocs -t '{{range .}}{{.ID}} {{.ClientStatus}} {{(index .TaskStates "dufflebag").Restarts}}{{println}}{{end}}' dufflebag
}
identity_login() {
	vault write auth/jwt-nomad/login role=dufflebag jwt=- < "$work/first.jwt" >/dev/null 2>"$work/login.err"
}
before=$(allocation)
docker exec "$name-node" find /tmp -path '*/dufflebag/secrets/vault.jwt' -exec cat {} + > "$work/first.jwt"
[ -s "$work/first.jwt" ] || fail "Nomad wrote no identity file"
identity_login || fail "Vault refused the identity Nomad wrote: $(cat "$work/login.err")"

progress "outliving the Vault token and the identity it was issued for"
expired=
for _ in $(seq 1 40); do
	sleep 6
	rewrap "while tokens expire"
	if ! identity_login; then
		expired=1
		break
	fi
done
[ -n "$expired" ] || fail "the first identity never expired, so rotation was not exercised"
grep -qi 'expired' "$work/login.err" || fail "Vault refused the first identity for another reason: $(cat "$work/login.err")"
# Longer than token_max_ttl: the token in use now came from a rotated identity.
sleep 35
rewrap "with only a rotated identity"
[ "$(allocation)" = "$before" ] || fail "the allocation changed: was $before, now $(allocation)"

progress "PASS: the shipped spec deploys, logs in with its workload identity, and survives expiry without a restart"
