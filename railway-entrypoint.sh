#!/bin/bash
# Railway entrypoint for the Hyperswitch router (the payments API, port 8080).
#
# 1. Check the variables; anything wrong shows a notice page (and the deploy logs say the
#    same) instead of a crash loop.
# 2. Wait for Postgres, run this release's migrations, and refuse to start if one of the
#    encryption keys changed since the data was created (old data would be unreadable).
# 3. On a fresh database, create the admin from ADMIN_EMAIL/ADMIN_PASSWORD through a router
#    that listens on 127.0.0.1 only, so nobody else can sign up first.
# 4. Start the router as the image's `app` user with self sign-up closed (ALLOW_SIGNUP=false).
set -u
PORT=8080
cd /local/bin

notice() {
  echo "railway: Hyperswitch did not start: $1" >&2
  mkdir -p /tmp/notice
  msg="$(printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')"
  cat > /tmp/notice/index.html <<HTML
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Hyperswitch needs one fix</title>
<body style="font:16px/1.5 system-ui,sans-serif;max-width:40rem;margin:4rem auto;padding:0 1rem;color:#222">
<h1 style="font-size:1.4rem">Hyperswitch did not start</h1>
<p>$msg</p>
<p>Fix it in the Railway dashboard: open the Hyperswitch service, then Variables. The
service redeploys after you save, and this page goes away once Hyperswitch starts.</p></body>
HTML
  # /health answers 200 so Railway's healthcheck passes and the service stays up showing
  # this page instead of restarting over and over; every other path gets the page itself.
  echo "notice: Hyperswitch did not start, see the deploy logs" > /tmp/notice/health
  echo "E404:/tmp/notice/index.html" > /tmp/notice.conf
  exec busybox httpd -f -p "0.0.0.0:$PORT" -h /tmp/notice -c /tmp/notice.conf
}

trim() { printf '%s' "$1" | tr -d '[:space:]'; }
hex64() { printf '%s' "$1" | grep -Eqx '[0-9a-fA-F]{64}'; }

# --- variables ----------------------------------------------------------------------------
for v in PGHOST PGUSER PGPASSWORD PGDATABASE; do
  [ -n "${!v:-}" ] || notice "$v is empty. It should point at the Postgres service (the template sets it to a reference like \${{Postgres.POSTGRES_USER}})."
done
PGPORT="${PGPORT:-5432}"
export PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE
printf '%s' "$PGPASSWORD$PGUSER$PGDATABASE" | grep -Eqx '[A-Za-z0-9._~-]+' \
  || notice "PGUSER, PGPASSWORD and PGDATABASE may only use letters, digits and . _ ~ - (they go into a database URL)."
[ -n "${REDIS_HOST:-}" ] || notice "REDIS_HOST is empty. It should point at the Redis service."
REDIS_PORT="${REDIS_PORT:-6379}"

ADMIN_API_KEY="$(trim "${ADMIN_API_KEY:-}")"
[ "${#ADMIN_API_KEY}" -ge 24 ] || notice "ADMIN_API_KEY must be at least 24 characters. It is the key for Hyperswitch's admin API (creating merchant accounts); keep the generated one."
JWT_SECRET="$(trim "${JWT_SECRET:-}")"
[ "${#JWT_SECRET}" -ge 24 ] || notice "JWT_SECRET must be at least 24 characters; it signs dashboard sign-ins. Keep the generated one."
for v in MASTER_ENC_KEY API_KEY_HASH_KEY USER_AUTH_ENCRYPTION_KEY; do
  hex64 "${!v:-}" || notice "$v must be exactly 64 hexadecimal characters (a 32-byte key). Keep the generated one, and never change it once you have data: what it encrypted could not be read again."
done

url_ok() { printf '%s' "$1" | grep -Eqx 'https?://[A-Za-z0-9.:-]+'; }
PUBLIC_URL="${PUBLIC_URL%/}"
url_ok "$PUBLIC_URL" || notice "PUBLIC_URL must be the address of this service, like https://hyperswitch.up.railway.app (no path). It is \"$PUBLIC_URL\". If the service has no public domain, generate one under Settings > Networking."
CONTROL_CENTER_URL="${CONTROL_CENTER_URL%/}"
url_ok "$CONTROL_CENTER_URL" || notice "CONTROL_CENTER_URL must be the address of the Dashboard service, like https://dashboard.up.railway.app (no path). It is \"$CONTROL_CENTER_URL\"."
case "${ALLOW_SIGNUP:-false}" in true|false) ;; *) notice "ALLOW_SIGNUP must be true or false." ;; esac
WORKERS="${ROUTER_WORKERS:-2}"
printf '%s' "$WORKERS" | grep -Eqx '[1-9][0-9]?' || notice "ROUTER_WORKERS must be a number from 1 to 99."

# --- Hyperswitch config: the release's docker_compose.toml, overridden by ROUTER__ vars ----
for db in MASTER_DATABASE REPLICA_DATABASE ACCOUNTS_DATABASE GLOBAL_DATABASE ANALYTICS__SQLX; do
  export "ROUTER__${db}__HOST=$PGHOST" "ROUTER__${db}__PORT=$PGPORT" "ROUTER__${db}__USERNAME=$PGUSER" \
         "ROUTER__${db}__PASSWORD=$PGPASSWORD" "ROUTER__${db}__DBNAME=$PGDATABASE"
done
export ROUTER__REDIS__HOST="$REDIS_HOST" ROUTER__REDIS__PORT="$REDIS_PORT"
[ -n "${REDIS_PASSWORD:-}" ] && export ROUTER__REDIS__PRIMARY_PASSWORD="$REDIS_PASSWORD"
export ROUTER__SECRETS__ADMIN_API_KEY="$ADMIN_API_KEY" ROUTER__SECRETS__JWT_SECRET="$JWT_SECRET" \
       ROUTER__SECRETS__MASTER_ENC_KEY="$MASTER_ENC_KEY" ROUTER__API_KEYS__HASH_KEY="$API_KEY_HASH_KEY" \
       ROUTER__USER_AUTH_METHODS__ENCRYPTION_KEY="$USER_AUTH_ENCRYPTION_KEY"
export ROUTER__USER__BASE_URL="$CONTROL_CENTER_URL" \
       ROUTER__MULTITENANCY__TENANTS__PUBLIC__BASE_URL="$PUBLIC_URL" \
       ROUTER__MULTITENANCY__TENANTS__PUBLIC__MTLS_BASE_URL="$PUBLIC_URL" \
       ROUTER__MULTITENANCY__TENANTS__PUBLIC__USER__CONTROL_CENTER_URL="$CONTROL_CENTER_URL"
# Upstream sizes the HTTP workers by CPU count, which on Railway's hosts means dozens of
# workers and memory to match; a small payments API needs two.
export ROUTER__SERVER__WORKERS="$WORKERS" ROUTER__SERVER__HOST=0.0.0.0 ROUTER__SERVER__PORT=$PORT
# No OpenTelemetry collector here, and DEBUG logs would flood Railway's log limit.
export ROUTER__LOG__TELEMETRY__METRICS_ENABLED=false ROUTER__LOG__TELEMETRY__TRACES_ENABLED=false
export ROUTER__LOG__CONSOLE__LEVEL="${LOG_LEVEL:-WARN}"
# No Superposition service: the router reads the release's seed file for config, and a stub
# on 127.0.0.1 answers the experiments request it insists on (superposition-stub.pl).
# Polling once a day: nothing behind the stub ever changes.
if [ -z "${ROUTER__SUPERPOSITION__ENDPOINT:-}" ]; then
  setpriv --reuid=app --regid=app --init-groups perl /railway/superposition-stub.pl 8090 &
  sleep 0.3
  kill -0 $! 2>/dev/null || notice "Could not start the local Superposition stub; the deploy logs show why."
  export ROUTER__SUPERPOSITION__ENDPOINT=http://127.0.0.1:8090 \
         ROUTER__SUPERPOSITION__POLLING_INTERVAL_MILLISECONDS=86400000
fi
export ROUTER__SUPERPOSITION__BACKUP_FILE_PATH=/local/config/superposition_seed.toml
unset ADMIN_API_KEY JWT_SECRET

# --- Postgres -----------------------------------------------------------------------------
export PGOPTIONS="-c client_min_messages=warning"
export DATABASE_URL="postgresql://$PGUSER:$PGPASSWORD@$PGHOST:$PGPORT/$PGDATABASE"
q() { psql -v ON_ERROR_STOP=1 -qAtX "$@"; }
n=0
until err="$(q -c 'select 1' 2>&1 >/dev/null)"; do
  case "$err" in
    *"password authentication failed"*|*"does not exist"*|*"no pg_hba.conf entry"*)
      notice "Postgres refused the connection: $(printf '%s' "$err" | head -c 300). Check PGUSER, PGPASSWORD and PGDATABASE." ;;
  esac
  n=$((n + 1))
  [ $((n % 6)) -eq 1 ] && echo "railway: waiting for Postgres: $(printf '%s' "$err" | head -c 200)"
  [ "$n" -gt 120 ] && notice "Postgres at $PGHOST:$PGPORT did not answer for 10 minutes: $(printf '%s' "$err" | head -c 300)"
  sleep 5
done

echo "railway: running the database migrations"
diesel migration run --migration-dir /railway/migrations --config-file /railway/diesel.toml >/tmp/migrate.log 2>&1 || {
  tail -n 40 /tmp/migrate.log >&2
  notice "A database migration failed; the deploy logs show which. Nothing else was started."
}
grep -c '^Running migration' /tmp/migrate.log | sed 's/^/railway: migrations applied now: /'

# Since v1.131.0 the router refuses to start without a payment_callback policy in the configs
# table, and no migration adds one (upstream's CI inserts it from .github/data). A fresh
# install has no older payment flows to drain, so start at "enforced": every payment callback
# URL carries a single-use token. Never overwrite a policy someone set later.
q -c "insert into configs (key, config) values ('payment_callback', '{\"mode\":\"enforced\"}') on conflict (key) do nothing" \
  || notice "Could not add the payment_callback policy to the configs table; the deploy logs show why."

# The keys encrypt merchant data, API keys and sign-in settings. Remember their fingerprints
# and refuse to start with different ones, which would make the old data unreadable.
q -c 'create table if not exists railway_hyperswitch (name text primary key, value text not null, created_at timestamptz not null default now())' \
  || notice "Could not create the railway_hyperswitch table in Postgres; the deploy logs show why."
for v in MASTER_ENC_KEY API_KEY_HASH_KEY USER_AUTH_ENCRYPTION_KEY; do
  fp="$(printf '%s' "${!v}" | tr 'A-F' 'a-f' | sha256sum | cut -c1-16)"
  # psql only substitutes :'n' in SQL read from stdin, not in -c.
  q -v n="$v" -v fp="$fp" <<< "insert into railway_hyperswitch (name, value) values (:'n', :'fp') on conflict (name) do nothing" \
    || notice "Could not save the key fingerprints in Postgres; the deploy logs show why."
  [ "$(q -v n="$v" <<< "select value from railway_hyperswitch where name = :'n'")" = "$fp" ] \
    || notice "$v is not the key this database was created with, so the data it encrypted could not be read. Put the original value back (the deploy logs of the first deploy and your Railway variable history have it). To start over with an empty database instead, delete the Postgres volume."
done

run_router() { setpriv --reuid=app --regid=app --init-groups "$@" /local/bin/router -f /local/config/docker_compose.toml; }
mkdir -p /local/bin/files && chown app:app /local/bin/files

# --- the first admin, on a fresh database ---------------------------------------------------
users="$(q -c 'select count(*) from users')" || notice "Could not read the users table; the deploy logs show why."
if [ "$users" = 0 ]; then
  ADMIN_EMAIL="$(trim "${ADMIN_EMAIL:-}")"
  printf '%s' "$ADMIN_EMAIL" | grep -Eqx '[^@ ]+@[^@ ]+\.[^@ ]+' \
    || notice "ADMIN_EMAIL must be an email address; it is \"$ADMIN_EMAIL\". The admin signs in to the Dashboard with it, and is created once it is fixed."
  pw="${ADMIN_PASSWORD:-}"
  if [ "${#pw}" -lt 12 ] || [ "${#pw}" -gt 70 ] || printf '%s' "$pw" | grep -q '[[:space:]]' \
     || ! printf '%s' "$pw" | grep -q '[A-Z]' || ! printf '%s' "$pw" | grep -q '[a-z]' \
     || ! printf '%s' "$pw" | grep -q '[0-9]' || ! printf '%s' "$pw" | grep -q '[^A-Za-z0-9]'; then
    notice "ADMIN_PASSWORD must be 12 to 70 characters with an uppercase letter, a lowercase letter, a number and a symbol, and no spaces (Hyperswitch's password rules)."
  fi
  echo "railway: fresh database, creating the admin $ADMIN_EMAIL"
  ROUTER__SERVER__HOST=127.0.0.1 ROUTER__SERVER__PORT=8079 ROUTER__SERVER__WORKERS=1 \
    ROUTER__USER__SIGNUP_DISABLED=false run_router >/tmp/setup-router.log 2>&1 &
  setup_pid=$!
  for _ in $(seq 1 120); do
    curl -fsS -o /dev/null http://127.0.0.1:8079/health 2>/dev/null && break
    kill -0 "$setup_pid" 2>/dev/null || { tail -n 40 /tmp/setup-router.log >&2; notice "The router exited during the first start; the deploy logs show why."; }
    sleep 1
  done
  body="$(jq -n --arg e "$ADMIN_EMAIL" --arg p "$pw" '{email: $e, password: $p}')"
  resp="$(curl -sS -X POST http://127.0.0.1:8079/user/signup -H 'Content-Type: application/json' -d "$body" 2>&1)"
  kill "$setup_pid" 2>/dev/null; wait "$setup_pid" 2>/dev/null
  if [ "$(q -c 'select count(*) from users')" != 1 ]; then
    echo "railway: sign-up answered: $(printf '%s' "$resp" | head -c 400)" >&2
    tail -n 20 /tmp/setup-router.log >&2
    notice "Creating the admin failed; the deploy logs show Hyperswitch's answer."
  fi
  echo "railway: admin $ADMIN_EMAIL created; sign in on the Dashboard service"
fi
unset ADMIN_PASSWORD pw body

if [ "${ALLOW_SIGNUP:-false}" = true ]; then
  echo "railway: ALLOW_SIGNUP=true: anyone who can open the Dashboard can create an account" >&2
  export ROUTER__USER__SIGNUP_DISABLED=false
else
  export ROUTER__USER__SIGNUP_DISABLED=true
fi
echo "railway: starting Hyperswitch on port $PORT ($WORKERS workers, sign-up $([ "$ROUTER__USER__SIGNUP_DISABLED" = true ] && echo closed || echo open))"
exec setpriv --reuid=app --regid=app --init-groups /local/bin/router -f /local/config/docker_compose.toml
