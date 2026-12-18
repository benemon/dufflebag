#!/bin/sh
set -eu

repo=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
name="dufflebag-nomad-$PPID-$$"
image="localhost/dufflebag-nomad:$PPID-$$"
node_image="dufflebag-nomad-node:$PPID-$$"
work=$(mktemp -d "${TMPDIR:-/tmp}/dufflebag-nomad.XXXXXX")
job=dufflebag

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
	nomad job status "$job" >&2 2>/dev/null || true
	for id in $(nomad job allocs -t '{{range .}}{{println .ID}}{{end}}' "$job" 2>/dev/null); do
		nomad alloc status "$id" >&2 2>/dev/null || true
		for task in migrate postgres ceph dufflebag; do
			printf '=== logs %s %s ===\n' "$id" "$task" >&2
			nomad alloc logs -task "$task" "$id" 2>/dev/null | tail -20 >&2 || true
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
docker run -d --name "$name-vault" --network "$name" \
	-e VAULT_DEV_ROOT_TOKEN_ID="$vault_token" hashicorp/vault:2.0.3 >/dev/null
docker run -d --name "$name-node" --network "$name" --privileged --cgroupns=private \
	-e VAULT_ADDR="http://$name-vault:8200" -p 127.0.0.1::8443 "$node_image" >/dev/null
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
vault secrets enable transit
vault auth enable -path=jwt-nomad jwt
vault write auth/jwt-nomad/config \
	jwks_url="http://$(address_of node):4646/.well-known/jwks.json" jwt_supported_algs=RS256,EdDSA
for id in dufflebag dufflebag-demo; do
	vault write -f "transit/keys/$id" >/dev/null
	vault policy write "$id" - <<POLICY
path "transit/encrypt/$id" { capabilities = ["update"] }
path "transit/decrypt/$id" { capabilities = ["update"] }
path "transit/rewrap/$id" { capabilities = ["update"] }
POLICY
	vault write "auth/jwt-nomad/role/$id" - <<ROLE
{
  "role_type": "jwt",
  "bound_audiences": ["vault.io"],
  "bound_claims": {"nomad_job_id": "$id", "nomad_task": "dufflebag"},
  "user_claim": "nomad_job_id",
  "token_policies": ["$id"],
  "token_period": "20s"
}
ROLE
done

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
nomad job run -detach \
	-var image="$image" \
	-var vault_addr="http://$(address_of vault):8200" \
	-var object_storage_endpoint="http://$(address_of s3):8000" \
	-var object_storage_bucket=dufflebag \
	- < "$repo/deploy/nomad/dufflebag.nomad.hcl"

base="https://localhost:$(docker port "$name-node" 8443/tcp | head -1 | sed 's/.*://')"
request() {
	curl -sS --cacert "$work/tls/ca.pem" "$@"
}
wait_for "dufflebag to serve" request -o /dev/null "$base/sys/health"

initialise() {
	request -f -o "$work/init.json" -X POST -H 'content-type: application/json' -d '{}' "$base/sys/init" || \
		fail "POST /sys/init failed"
}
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
object_storage_ok() {
	request -f -o "$work/health.json" "$base/sys/health" && \
		[ "$(json_field "$work/health.json" object_storage)" = ok ]
}

progress "initialising and proving the keyring works through Vault"
initialise
rewrap "after first login"
object_storage_ok || fail "object storage is not ok"

allocation() {
	nomad job allocs -t '{{range .}}{{if eq .ClientStatus "running"}}{{.ID}} {{(index .TaskStates "dufflebag").Restarts}}{{end}}{{end}}' "$job"
}
before=$(allocation)
[ -n "$before" ] || fail "no allocation is running"

progress "outliving several token periods"
for _ in $(seq 1 8); do
	sleep 10
	rewrap "while Nomad renews the token"
done
[ "$(allocation)" = "$before" ] || fail "the allocation changed: was $before, now $(allocation)"

progress "revoking the token and waiting for Nomad to recover"
revoked=
for accessor in $(vault list -format=json auth/token/accessors | python3 -c 'import json,sys; print(*json.load(sys.stdin))'); do
	vault token lookup -format=json -accessor "$accessor" > "$work/accessor.json" 2>/dev/null || continue
	if [ "$(json_field "$work/accessor.json" data.path)" = auth/jwt-nomad/login ]; then
		vault token revoke -accessor "$accessor" >/dev/null
		revoked=1
	fi
done
[ -n "$revoked" ] || fail "Vault holds no token issued through Nomad's workload identity"
replaced() {
	now=$(allocation)
	[ -n "$now" ] && [ "${now% *}" != "${before% *}" ]
}
wait_for "Nomad to replace the allocation" replaced
wait_for "dufflebag to serve again" request -f -o /dev/null "$base/sys/health"
rewrap "after the token was replaced"

progress "replacing it with the demo job"
nomad job stop -purge "$job" >/dev/null
docker rm -fv "$name-postgres" "$name-s3" >/dev/null
job=dufflebag-demo
DATABASE_PASSWORD="$database_password" python3 - "$work/variable.json" > "$work/demo-variable.json" <<'PY'
import json, os, sys
items = json.load(open(sys.argv[1]))["Items"]
del items["database_url"]
items["database_password"] = os.environ["DATABASE_PASSWORD"]
print(json.dumps({"Items": items}))
PY
nomad var put -in=json "nomad/jobs/$job" - < "$work/demo-variable.json" >/dev/null
docker save postgres:17-alpine quay.io/benjamin_holmes/ceph-aio:v20 | docker exec -i "$name-node" podman load >/dev/null
nomad volume create - < "$repo/deploy/nomad/dufflebag-demo.volume.hcl" >/dev/null
nomad job run -detach \
	-var image="$image" \
	-var vault_addr="http://$(address_of vault):8200" \
	- < "$repo/deploy/nomad/dufflebag-demo.nomad.hcl"
wait_for "the demo job to serve" request -o /dev/null "$base/sys/health"
initialise
rewrap "in the demo job"
wait_for "the demo job's object storage" object_storage_ok

# Nomad does not always replace an allocation that fails while its deployment is
# finishing.
deployed() {
	[ "$(nomad job deployments -latest -t '{{.Status}}' "$job")" = successful ]
}
wait_for "the demo deployment to finish" deployed

before=$(allocation)
progress "checking PostgreSQL refuses its superuser without a password"
if docker exec "$name-node" podman exec "postgres-${before% *}" \
	psql -w -h 127.0.0.1 -U postgres -c 'select 1' >/dev/null 2>&1; then
	fail "PostgreSQL accepts its superuser over loopback without a password"
fi

progress "changing the database password and checking PostgreSQL keeps running"
restarts() {
	nomad alloc status -json "${before% *}" | json_field /dev/stdin "TaskStates.$1.Restarts"
}
DATABASE_PASSWORD=$(openssl rand -hex 16) python3 - "$work/demo-variable.json" > "$work/changed-variable.json" <<'PY'
import json, os, sys
document = json.load(open(sys.argv[1]))
document["Items"]["database_password"] = os.environ["DATABASE_PASSWORD"]
print(json.dumps(document))
PY
nomad var put -force -in=json "nomad/jobs/$job" - < "$work/changed-variable.json" >/dev/null
dufflebag_restarted() {
	[ "$(restarts dufflebag)" -gt "${before#* }" ]
}
wait_for "dufflebag to restart with the changed variable" dufflebag_restarted
[ "$(restarts postgres)" = 0 ] || fail "changing the database password restarted PostgreSQL"
nomad var put -force -in=json "nomad/jobs/$job" - < "$work/demo-variable.json" >/dev/null
wait_for "the demo job to serve with the original password" object_storage_ok
[ "$(allocation | cut -d' ' -f1)" = "${before% *}" ] || fail "changing the variable replaced the allocation"

progress "stopping PostgreSQL and waiting for Nomad to replace the demo job"
ceph_fsid() {
	nomad alloc exec -task ceph "$(allocation | cut -d' ' -f1)" ceph fsid
}
before=$(allocation)
fsid=$(ceph_fsid)
[ -n "$fsid" ] || fail "the demo job's Ceph cluster has no identity"
docker exec "$name-node" podman stop "postgres-${before% *}" >/dev/null
wait_for "Nomad to replace the demo allocation" replaced
wait_for "the demo job's object storage again" object_storage_ok
rewrap "after PostgreSQL was killed"
[ "$(ceph_fsid)" = "$fsid" ] || fail "the demo job came back with a new Ceph cluster"

progress "PASS: the job spec recovers from a revoked Vault token, and the demo job keeps its data when PostgreSQL stops"
