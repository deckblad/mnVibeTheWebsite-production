#!/usr/bin/env bash
# Set up a staging or production VM for the mnVibe site, on a fresh Docker host.
# Run as the deploy user, after scripts/bootstrap-vm.sh (and logging back in):
#
#   curl -fsSL https://raw.githubusercontent.com/deckblad/mnVibeTheWebsite-production/main/scripts/setup-site-vm.sh -o setup-site-vm.sh
#   bash setup-site-vm.sh production --restore   # rebuild production from its NAS backups
#   bash setup-site-vm.sh staging --restore      # the same for staging
#   bash setup-site-vm.sh staging                # a new, empty site
#
# Options:
#   --restore [dir]  Take .env (env.backup) and the database (latest.sql.gz)
#                    from the newest backup.sh dump in dir (default: this
#                    environment's NAS backups, /mnt/nas/deployBackups).
#   --nas //host/share/folder
#                    Where the environments' NAS folders are (default
#                    //10.0.0.56/mnVibeVMs/mnVibeTheWebsite). The VM mounts
#                    <folder>/prod or <folder>/staging at /mnt/nas; staging also
#                    mounts <folder>/prod read-only at /mnt/prod.
#   --no-nas         Keep media and dumps on the VM's own disk.
#
# Steps: NAS mount, a read-only GitHub deploy key, the code in /srv/mnvibe,
# .env, the database, then scripts/deploy.sh. Each step that's already done
# is skipped, so it's safe to run again. See "Rebuilding a site VM" in
# docs/deployment.md.
set -euo pipefail

REPO="deckblad/mnVibeTheWebsite-production"
GITHUB_FINGERPRINT="SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU"
SITE_DIR=/srv/mnvibe
KEY="$HOME/.ssh/mnvibe_deploy"
SSH_CMD="ssh -i $KEY -o IdentitiesOnly=yes"

ENVIRONMENT=""
NAS="//10.0.0.56/mnVibeVMs/mnVibeTheWebsite"
RESTORE=false
RESTORE_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    staging|production) ENVIRONMENT="$1"; shift ;;
    --restore)
      RESTORE=true; shift
      if [ $# -gt 0 ] && [ "${1#-}" = "$1" ] && [ "$1" != staging ] && [ "$1" != production ]; then
        RESTORE_DIR="$1"; shift
      fi ;;
    --nas) NAS="$2"; shift 2 ;;
    --no-nas) NAS=""; shift ;;
    -h|--help) sed -n 2,25p "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
if [ -z "$ENVIRONMENT" ]; then
  echo "Usage: bash setup-site-vm.sh <staging|production> [--restore [dir]] [--nas //host/share/folder | --no-nas]" >&2
  exit 2
fi
if [ -z "$RESTORE_DIR" ]; then
  if [ -n "$NAS" ]; then RESTORE_DIR=/mnt/nas/deployBackups; else RESTORE_DIR="$SITE_DIR/data/deployBackups"; fi
fi
FOLDER=prod
[ "$ENVIRONMENT" = staging ] && FOLDER=staging

if ! docker info >/dev/null 2>&1; then
  echo "Can't talk to Docker. Run scripts/bootstrap-vm.sh first, then log out and back in." >&2
  exit 1
fi

# set_env NAME VALUE: set NAME=VALUE in ./.env, replacing the line if it's there.
# Values with spaces are quoted.
set_env() {
  local v="$2"
  case "$v" in *" "*) v="\"$v\"" ;; esac
  VALUE="$v" awk -v n="$1" '
    BEGIN { v = ENVIRON["VALUE"] }
    $0 ~ "^" n "=" { print n "=" v; done = 1; next }
    { print }
    END { if (!done) print n "=" v }' .env > .env.new
  mv .env.new .env
}

# ask NAME PROMPT [DEFAULT]: prompt for a value and save it in .env.
ask() {
  local answer
  read -r -p "    $2${3:+ [$3]}: " answer
  set_env "$1" "${answer:-${3:-}}"
}

# mount_line SOURCE TARGET EXTRA_OPTIONS: add a CIFS line to /etc/fstab once.
mount_line() {
  if ! grep -qE "^[^#]*[[:space:]]$2[[:space:]]" /etc/fstab; then
    echo "$1  $2  cifs  ${3}credentials=/etc/nas-credentials,uid=1000,gid=1000,file_mode=0664,dir_mode=0775,vers=3.0,_netdev,nofail  0  0" \
      | sudo tee -a /etc/fstab >/dev/null
    echo "    Added $2 to /etc/fstab"
  fi
  sudo mkdir -p "$2"
}

echo "==> Setting up $ENVIRONMENT"

# --- 1. NAS ---------------------------------------------------------------
if [ -n "$NAS" ]; then
  echo "==> NAS: $NAS/$FOLDER at /mnt/nas"
  if [ ! -f /etc/nas-credentials ]; then
    read -r -p "    NAS user: " NAS_USER
    read -r -s -p "    NAS password: " NAS_PASSWORD; echo
    printf 'username=%s\npassword=%s\n' "$NAS_USER" "$NAS_PASSWORD" | sudo tee /etc/nas-credentials >/dev/null
    sudo chmod 600 /etc/nas-credentials
  fi
  mount_line "$NAS/$FOLDER" /mnt/nas ""
  [ "$ENVIRONMENT" = staging ] && mount_line "$NAS/prod" /mnt/prod "ro,"
  # Docker waits for the share, so uploads never land on the VM's disk under an empty mount point.
  if [ ! -f /etc/systemd/system/docker.service.d/nas.conf ]; then
    sudo mkdir -p /etc/systemd/system/docker.service.d
    printf '[Unit]\nRequiresMountsFor=/mnt/nas\n' | sudo tee /etc/systemd/system/docker.service.d/nas.conf >/dev/null
    sudo systemctl daemon-reload
  fi
  sudo mount -a
  mountpoint -q /mnt/nas || { echo "/mnt/nas didn't mount. Check the NAS address and /etc/nas-credentials." >&2; exit 1; }
  mkdir -p /mnt/nas/media /mnt/nas/deployBackups /mnt/nas/rollingBackups
fi

# --- 2. Deploy key ----------------------------------------------------------
echo "==> GitHub deploy key"
mkdir -p ~/.ssh && chmod 700 ~/.ssh
if [ ! -f "$KEY" ]; then
  ssh-keygen -q -t ed25519 -N '' -C "mnvibe $ENVIRONMENT VM deploy key" -f "$KEY"
fi
if ! ssh-keygen -F github.com >/dev/null; then
  ssh-keyscan -t ed25519 github.com 2>/dev/null > /tmp/github.key
  if ! ssh-keygen -lf /tmp/github.key | grep -q "$GITHUB_FINGERPRINT"; then
    echo "github.com's host key isn't the one GitHub publishes. Stopping." >&2
    exit 1
  fi
  cat /tmp/github.key >> ~/.ssh/known_hosts
  rm /tmp/github.key
fi
until GIT_SSH_COMMAND="$SSH_CMD" git ls-remote "git@github.com:$REPO.git" HEAD >/dev/null 2>&1; do
  echo
  echo "    Add this key to $REPO, read-only:"
  echo
  cat "$KEY.pub"
  echo
  echo "    On your PC: save it to a file, then"
  echo "      gh repo deploy-key add <file> --repo $REPO --title \"$ENVIRONMENT VM (read-only)\""
  echo "    (or the repository's Settings > Deploy keys, \"Allow write access\" off)."
  read -r -p "    Press Enter once it's added. " _
done
echo "    The key can read $REPO."

# --- 3. Code ------------------------------------------------------------------
echo "==> Code in $SITE_DIR"
if [ ! -d "$SITE_DIR/.git" ]; then
  sudo mkdir -p "$SITE_DIR" && sudo chown "$USER:$USER" "$SITE_DIR"
  GIT_SSH_COMMAND="$SSH_CMD" git clone --quiet "git@github.com:$REPO.git" "$SITE_DIR"
fi
cd "$SITE_DIR"
git config core.sshCommand "$SSH_CMD"

# --- 4. .env --------------------------------------------------------------------
echo "==> Settings (.env)"
if [ -f .env ]; then
  echo "    .env already exists, kept."
elif $RESTORE; then
  [ -f "$RESTORE_DIR/env.backup" ] || { echo "No env.backup in $RESTORE_DIR." >&2; exit 1; }
  (umask 077; cp "$RESTORE_DIR/env.backup" .env)
  echo "    Taken from $RESTORE_DIR/env.backup"
else
  (umask 077; cp .env.example .env)
  PASSWORD="$(openssl rand -hex 24)"
  set_env DJANGO_SECRET_KEY "$(openssl rand -base64 48 | tr -d '\n/+=')"
  set_env DJANGO_DEBUG false
  set_env DJANGO_ENV "$ENVIRONMENT"
  set_env POSTGRES_PASSWORD "$PASSWORD"
  set_env DATABASE_URL "postgres://mnvibe:$PASSWORD@db:5432/mnvibe"
  set_env SITE_ADDRESS ":80"
  set_env DEFAULT_FROM_EMAIL "mnVibe <info@mnvibe.com>"
  if [ "$ENVIRONMENT" = staging ]; then
    set_env SITE_DOMAIN staging.mnvibe.com
    set_env SITE_APEX_DOMAIN ""
    set_env ROBOTS_TAG "noindex, nofollow"
    set_env EMAIL_URL "smtp://mailpit:1025"
    set_env COMPOSE_PROFILES "tunnel,mailpit"
  else
    set_env SITE_DOMAIN www.mnvibe.com
    set_env SITE_APEX_DOMAIN mnvibe.com
    set_env ROBOTS_TAG all
    set_env COMPOSE_PROFILES tunnel
    set_env UMAMI_UPSTREAM "10.0.0.170:3100"
  fi
  if [ -n "$NAS" ]; then
    set_env MEDIA_DIR /mnt/nas/media
    set_env BACKUP_DIR /mnt/nas/deployBackups
    set_env ROLLING_BACKUP_DIR /mnt/nas/rollingBackups
    if [ "$ENVIRONMENT" = staging ]; then
      set_env PROD_BACKUP_DIR /mnt/prod/deployBackups
      set_env PROD_MEDIA_DIR /mnt/prod/media
    fi
  fi
  echo "    New secrets made. The rest (blank leaves it off):"
  ask TUNNEL_TOKEN "Cloudflare Tunnel token (Zero Trust > Networks > Tunnels)"
  [ "$ENVIRONMENT" = production ] && ask EMAIL_URL "EMAIL_URL (smtp+tls://you%40gmail.com:app-password@smtp.gmail.com:587)"
  ask TURNSTILE_SITE_KEY "Turnstile site key"
  ask TURNSTILE_SECRET_KEY "Turnstile secret key"
  ask SENTRY_DSN "GlitchTip DSN"
  ask GOOGLE_MAPS_EMBED_KEY "Google Maps Embed API key"
fi
chmod 600 .env

# --- 5. Database ------------------------------------------------------------------
if $RESTORE; then
  echo "==> Database"
  if [ -d data/postgres ] && [ -n "$(sudo ls -A data/postgres 2>/dev/null)" ]; then
    echo "    data/postgres already holds a database, not restoring over it."
    echo "    (To restore anyway: docker compose down, sudo rm -r data/postgres, run this again.)"
  else
    DUMP="$RESTORE_DIR/latest.sql.gz"
    [ -f "$DUMP" ] || { echo "No latest.sql.gz in $RESTORE_DIR." >&2; exit 1; }
    echo "    Loading $DUMP ($(du -h "$DUMP" | cut -f1))"
    docker compose up -d --wait db
    gunzip -c "$DUMP" | docker compose exec -T db sh -c 'psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
  fi
fi

# --- 6. Deploy ------------------------------------------------------------------------
echo "==> Deploying"
./scripts/deploy.sh

if ! $RESTORE; then
  echo "==> The first admin account"
  docker compose exec web python manage.py createsuperuser
fi

cat <<EOF

Done: $ENVIRONMENT runs $(git describe --tags --always) from $SITE_DIR.
By hand, if they aren't set up already:
  - Cloudflare: the tunnel's public hostname points at http://caddy:80.
  - The old VM: shut it down once this one serves the site (both on one tunnel share its traffic).
EOF
if $RESTORE && [ -z "$NAS" ]; then
  echo "  - Media: copy the uploads into $(grep -E '^MEDIA_DIR=' .env | cut -d= -f2- || true) (or ./data/media), e.g. from Backblaze B2."
fi
if ! $RESTORE; then
  echo "  - Back office > Site settings: email sender, Backblaze B2 keys, analytics IDs."
fi
