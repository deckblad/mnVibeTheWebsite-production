#!/usr/bin/env bash
# Set up the ops VM (GlitchTip, Umami and Bouncer) on a fresh Docker host.
# Run as the deploy user, after scripts/bootstrap-vm.sh (and logging back in):
#
#   curl -fsSL https://raw.githubusercontent.com/deckblad/mnVibeTheWebsite-production/main/scripts/setup-ops-vm.sh -o setup-ops-vm.sh
#   bash setup-ops-vm.sh                 # this VM's address is 10.0.0.170
#   bash setup-ops-vm.sh --ip 10.0.0.171 # another address
#   bash setup-ops-vm.sh --from /path/to/repo   # use a local copy of the repo
#
# Copies ops/glitchtip and ops/umami into /srv/glitchtip and /srv/umami, makes
# each .env with new secrets (an existing .env is kept, so it's safe to run
# again), and starts both. Nothing here is backed up: a rebuilt VM starts with
# empty stats and error history. See "Rebuilding the ops VM" in docs/deployment.md.
set -euo pipefail

REPO_URL="https://github.com/deckblad/mnVibeTheWebsite-production.git"
IP="10.0.0.170"
FROM=""
while [ $# -gt 0 ]; do
  case "$1" in
    --ip) IP="$2"; shift 2 ;;
    --from) FROM="$2"; shift 2 ;;
    -h|--help) sed -n 2,14p "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

if ! docker info >/dev/null 2>&1; then
  echo "Can't talk to Docker. Run scripts/bootstrap-vm.sh first, then log out and back in." >&2
  exit 1
fi

# set_env FILE NAME VALUE: set NAME=VALUE in FILE, replacing the line if it's there.
set_env() {
  VALUE="$3" awk -v n="$2" '
    BEGIN { v = ENVIRON["VALUE"] }
    $0 ~ "^" n "=" { print n "=" v; done = 1; next }
    { print }
    END { if (!done) print n "=" v }' "$1" > "$1.new"
  mv "$1.new" "$1"
}

secret() { openssl rand -hex 32; }

if [ -n "$FROM" ]; then
  SRC="$FROM"
else
  SRC="$(mktemp -d)"
  trap 'rm -rf "$SRC"' EXIT
  echo "==> Downloading the ops files"
  git clone --quiet --depth 1 "$REPO_URL" "$SRC"
fi
[ -d "$SRC/ops/glitchtip" ] && [ -d "$SRC/ops/umami" ] || { echo "No ops/glitchtip and ops/umami in $SRC" >&2; exit 1; }

sudo mkdir -p /srv/glitchtip /srv/umami
sudo chown "$USER:$USER" /srv/glitchtip /srv/umami
cp "$SRC"/ops/glitchtip/compose.yml "$SRC"/ops/glitchtip/.env.example /srv/glitchtip/
cp "$SRC"/ops/umami/compose.yml "$SRC"/ops/umami/.env.example /srv/umami/

echo "==> GlitchTip settings"
ENV=/srv/glitchtip/.env
if [ -f "$ENV" ]; then
  echo "    $ENV already exists, kept."
else
  (umask 077; cp /srv/glitchtip/.env.example "$ENV")
  set_env "$ENV" SECRET_KEY "$(secret)"
  set_env "$ENV" POSTGRES_PASSWORD "$(secret)"
  set_env "$ENV" GLITCHTIP_DOMAIN "http://$IP:8000"
  set_env "$ENV" ALLOWED_HOSTS "$IP"
  echo "    Alert emails go out through the site's Gmail: paste EMAIL_URL from the site's .env"
  read -r -p "    EMAIL_URL (blank: alerts only in GlitchTip's log): " EMAIL_URL
  if [ -n "$EMAIL_URL" ]; then set_env "$ENV" EMAIL_URL "$EMAIL_URL"; fi
  echo "    Written $ENV"
fi

echo "==> Umami settings"
ENV=/srv/umami/.env
if [ -f "$ENV" ]; then
  echo "    $ENV already exists, kept."
else
  (umask 077; cp /srv/umami/.env.example "$ENV")
  set_env "$ENV" APP_SECRET "$(secret)"
  set_env "$ENV" POSTGRES_PASSWORD "$(secret)"
  echo "    Written $ENV"
fi
chmod 600 /srv/glitchtip/.env /srv/umami/.env

echo "==> Starting GlitchTip"
(cd /srv/glitchtip && docker compose up -d)
echo "==> Starting Umami and Bouncer"
(cd /srv/umami && docker compose up -d)

echo "==> Waiting for them to answer"
for url in "http://localhost:8000/" "http://localhost:3000/" "http://localhost:3100/script.js"; do
  for _ in $(seq 60); do
    curl -fsS -o /dev/null "$url" && break
    sleep 2
  done
  if curl -fsS -o /dev/null "$url"; then echo "    ok    $url"; else echo "    DOWN  $url (docker compose logs)"; fi
done

cat <<EOF

Done. By hand, once:
  1. GlitchTip (http://$IP:8000): sign up (the first account is the admin), make an
     organization and a Django project called mnVibe, and copy its DSN.
     Put it in SENTRY_DSN in the staging and production .env, then docker compose up -d there.
  2. Umami (http://$IP:3000): sign in as admin / umami and change the password straight away.
     Add a website for mnvibe.com and paste its Website ID into the back office's
     Site settings > Analytics.
  3. Production's .env: UMAMI_UPSTREAM=$IP:3100 (Bouncer), then docker compose up -d there.
EOF
