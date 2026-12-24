#!/usr/bin/env bash
# Installs or updates Cattr on this server. Normally started by deploy/deploy.sh from your computer,
# which first loads the Docker image cattr-server:local onto the server. Run as root:
#
#   first install:  bash deploy/server-setup.sh <domain> <admin-email>
#   IP only (HTTP): bash deploy/server-setup.sh <server-ip> <admin-email>
#   update:         bash deploy/server-setup.sh
#
# PROXY=nginx (default when Nginx is installed) configures the server's Nginx with a Let's Encrypt
# certificate from certbot; PROXY=caddy runs the Caddy container instead (for servers without Nginx).
#
# What it does: checks the server, installs Docker, opens the firewall, creates deploy/.env with
# generated secrets (first run only), starts Cattr + MySQL, sets up HTTPS and waits until Cattr answers.
set -euo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$DEPLOY_DIR/.env"
DOMAIN_ARG="${1:-}"
ADMIN_EMAIL_ARG="${2:-}"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*" >&2; }
die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
env_get() { grep "^$1=" "$ENV_FILE" | tail -1 | cut -d= -f2-; }
set_var() { sed -i "s|^$1=.*|$1=$2|" "$ENV_FILE"; }
is_ipv4() { [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; }

# ---------------------------------------------------------------------------
log "Checking the server"
# ---------------------------------------------------------------------------
[ "$(id -u)" -eq 0 ] || die "Run as root (or with sudo)."
[ "$(uname -m)" = "x86_64" ] || die "This server is $(uname -m); the Cattr image is built for x86_64 (amd64)."
command -v apt-get >/dev/null 2>&1 || die "This script supports Ubuntu and Debian."

if [ ! -f "$ENV_FILE" ] && { [ -z "$DOMAIN_ARG" ] || [ -z "$ADMIN_EMAIL_ARG" ]; }; then
    die "First install needs a domain and the administrator email:
       bash deploy/server-setup.sh track.example.com admin@example.com"
fi

# ---------------------------------------------------------------------------
log "Installing Docker (if missing)"
# ---------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
if ! command -v docker >/dev/null 2>&1; then
    command -v curl >/dev/null 2>&1 || { apt-get update -q && apt-get install -y -q curl; }
    curl -fsSL https://get.docker.com | sh
fi
systemctl enable --now docker >/dev/null 2>&1 || true
docker compose version >/dev/null 2>&1 || die "Docker Compose plugin is missing (apt-get install docker-compose-plugin)."
command -v openssl >/dev/null 2>&1 || apt-get install -y -q openssl
echo "Docker $(docker version --format '{{.Server.Version}}'), Compose $(docker compose version --short)"

docker image inspect cattr-server:local >/dev/null 2>&1 \
    || die "Image cattr-server:local is not on this server. Deploy with deploy/deploy.sh from your computer."

# ---------------------------------------------------------------------------
log "Configuration (deploy/.env)"
# ---------------------------------------------------------------------------
rand_hex() { openssl rand -hex "$1"; }
rand_pass() { openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 20; }

FIRST_INSTALL=0
if [ ! -f "$ENV_FILE" ]; then
    FIRST_INSTALL=1

    proxy="${PROXY:-}"
    # Without a domain there is no certificate: Nginx serves Cattr over plain HTTP.
    if is_ipv4 "$DOMAIN_ARG"; then proxy=nginx
    elif [ -z "$proxy" ]; then
        if command -v nginx >/dev/null 2>&1; then proxy=nginx
        elif ss -ltn '( sport = :80 or sport = :443 )' | grep -q LISTEN; then
            die "Ports 80/443 are used by something other than Nginx. Free them, or run with PROXY=nginx or PROXY=caddy."
        else proxy=caddy
        fi
    fi
    case "$proxy" in nginx|caddy) ;; *) die "PROXY must be nginx or caddy, not '$proxy'." ;; esac

    cp "$DEPLOY_DIR/env.production.example" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    set_var DOMAIN "$DOMAIN_ARG"
    set_var ACME_EMAIL "$ADMIN_EMAIL_ARG"
    if is_ipv4 "$DOMAIN_ARG"; then set_var APP_URL "http://$DOMAIN_ARG"; else set_var APP_URL "https://$DOMAIN_ARG"; fi
    set_var PROXY "$proxy"
    if [ "$proxy" = caddy ]; then set_var COMPOSE_PROFILES caddy; else set_var COMPOSE_PROFILES ""; fi
    set_var APP_ADMIN_EMAIL "$ADMIN_EMAIL_ARG"
    set_var APP_KEY "base64:$(openssl rand -base64 32)"
    set_var REVERB_APP_SECRET "$(rand_hex 32)"
    set_var DB_PASSWORD "$(rand_hex 24)"
    set_var MYSQL_ROOT_PASSWORD "$(rand_hex 24)"
    set_var APP_ADMIN_PASSWORD "$(rand_pass)"
    # Shared servers: take the first free port from 8080 on for the app.
    for port in 8080 $(seq 8085 8099); do
        ss -ltn "( sport = :$port )" | grep -q LISTEN || { set_var APP_PORT "$port"; break; }
    done
    echo "Created deploy/.env with new secrets (proxy: $proxy)"
else
    chmod 600 "$ENV_FILE"
    echo "Using existing deploy/.env (secrets unchanged)"
    if [ -n "$DOMAIN_ARG" ] && [ "$(env_get DOMAIN)" != "$DOMAIN_ARG" ]; then
        warn "deploy/.env already has DOMAIN=$(env_get DOMAIN); edit it there to change the domain."
    fi
fi

grep -v '^[[:space:]]*#' "$ENV_FILE" | grep -q '__GENERATED__\|__SET_BY_SETUP__' \
    && die "deploy/.env still has placeholders; fix or delete it and rerun."

DOMAIN="$(env_get DOMAIN)"
PROXY="$(env_get PROXY)"
APP_PORT="$(env_get APP_PORT)"
APP_PORT="${APP_PORT:-8080}"
ACME_EMAIL="$(env_get ACME_EMAIL)"
APP_URL="$(env_get APP_URL)"
IP_ONLY=0
is_ipv4 "$DOMAIN" && IP_ONLY=1

# The app port must be free on the first start (on updates our own container holds it).
if ! docker compose -f "$DEPLOY_DIR/docker-compose.yml" ps -q app 2>/dev/null | grep -q . \
    && ss -ltn "( sport = :$APP_PORT )" | grep -q LISTEN; then
    die "Port $APP_PORT is already in use on this server. Set another APP_PORT in deploy/.env and rerun."
fi

# ---------------------------------------------------------------------------
log "Firewall"
# ---------------------------------------------------------------------------
# Only adds rules to an active ufw: switching it on would block other services running on this server.
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q 'Status: active'; then
    ufw allow OpenSSH >/dev/null
    ufw allow 80/tcp >/dev/null
    ufw allow 443/tcp >/dev/null
    if [ "$PROXY" = caddy ]; then ufw allow 443/udp >/dev/null; fi
    echo "ufw: SSH, 80 and 443 open"
else
    echo "ufw is not active (left as is); make sure ports 22, 80 and 443 are open in your provider's firewall."
fi

# DNS must point here for the certificate.
server_ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="src") print $(i+1)}')"
dns_ip="$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk 'NR==1 {print $1}')"
DNS_OK=0
if [ "$IP_ONLY" -eq 1 ]; then
    echo "No domain: Cattr runs over HTTP on $DOMAIN"
elif [ -z "$dns_ip" ]; then
    warn "$DOMAIN does not resolve yet. Add a DNS A record pointing to ${server_ip:-this server}."
elif [ -n "$server_ip" ] && [ "$dns_ip" != "$server_ip" ]; then
    warn "$DOMAIN points to $dns_ip, but this server is $server_ip."
else
    DNS_OK=1
    echo "DNS: $DOMAIN -> $dns_ip"
fi

# ---------------------------------------------------------------------------
log "Starting Cattr"
# ---------------------------------------------------------------------------
cd "$DEPLOY_DIR"
docker compose up -d --remove-orphans

echo -n "Waiting for Cattr to answer"
ready=0
for _ in $(seq 1 90); do
    if docker compose exec -T app wget -q -O /dev/null http://127.0.0.1:8080/api/status 2>/dev/null; then
        ready=1
        echo " - ready"
        break
    fi
    if ! docker compose ps --status running --services | grep -qx app; then
        echo
        docker compose logs --tail 60 app
        die "The app container stopped. See the logs above."
    fi
    echo -n "."
    sleep 5
done
[ "$ready" -eq 1 ] || { docker compose logs --tail 60 app; die "Cattr did not answer within 7.5 minutes. See the logs above."; }

# ---------------------------------------------------------------------------
log "HTTPS ($PROXY)"
# ---------------------------------------------------------------------------
HTTPS_OK=1
if [ "$PROXY" = nginx ]; then
    if ! command -v nginx >/dev/null 2>&1; then
        apt-get update -q && apt-get install -y -q nginx
    fi
    command -v certbot >/dev/null 2>&1 || { apt-get update -q && apt-get install -y -q certbot python3-certbot-nginx; }
    dpkg -s python3-certbot-nginx >/dev/null 2>&1 || apt-get install -y -q python3-certbot-nginx

    site="/etc/nginx/sites-available/cattr-$DOMAIN.conf"
    # Without a default_server, Nginx sends requests for unknown names to the first site it loads.
    # The zz- prefix loads Cattr last, so it never takes that role from the server's other sites.
    link="/etc/nginx/sites-enabled/zz-cattr-$DOMAIN.conf"
    if [ ! -f "$site" ]; then
        sed -e "s|__DOMAIN__|$DOMAIN|g" -e "s|__APP_PORT__|$APP_PORT|g" \
            "$DEPLOY_DIR/nginx/cattr.conf.template" > "$site"
        echo "Created $site"
    else
        echo "Keeping existing $site"
    fi
    rm -f "/etc/nginx/sites-enabled/cattr-$DOMAIN.conf"
    ln -sfn "$site" "$link"
    if ! nginx -t 2>/tmp/cattr-nginx-test.log; then
        cat /tmp/cattr-nginx-test.log
        rm -f "$link"
        die "The Nginx configuration test failed, so the Cattr site was disabled again; the other sites are unchanged."
    fi
    tail -1 /tmp/cattr-nginx-test.log
    systemctl enable --now nginx >/dev/null 2>&1 || true
    systemctl reload nginx

    if [ "$IP_ONLY" -eq 1 ]; then
        HTTPS_OK=0
    elif grep -q 'listen 443' "$site"; then
        echo "Certificate already configured (certbot renews it automatically)"
    elif [ "$DNS_OK" -eq 1 ]; then
        certbot --nginx --non-interactive --agree-tos --redirect -m "$ACME_EMAIL" -d "$DOMAIN" \
            || { HTTPS_OK=0; warn "certbot failed; Cattr is reachable over HTTP only. Fix DNS/ports and rerun this script."; }
    else
        HTTPS_OK=0
        warn "Skipping the certificate until DNS points here; rerun this script afterwards."
    fi
else
    echo "Caddy requests the certificate on start and keeps retrying until DNS points here."
    [ "$DNS_OK" -eq 1 ] || HTTPS_OK=0
fi

# ---------------------------------------------------------------------------
log "Done"
# ---------------------------------------------------------------------------
echo "Cattr:            $APP_URL"
echo "Desktop app URL:  $APP_URL"
if [ "$FIRST_INSTALL" -eq 1 ]; then
    echo "Admin email:      $(env_get APP_ADMIN_EMAIL)"
    echo "Admin password:   $(env_get APP_ADMIN_PASSWORD)"
    echo
    echo "Log in and change this password in the dashboard. The secrets are stored in $ENV_FILE:"
    echo "keep a copy somewhere safe."
fi
if [ "$IP_ONLY" -eq 1 ]; then
    echo
    warn "No HTTPS: logins and screenshots travel unencrypted. Switch to a domain before real use (see deploy/README.md)."
elif [ "$HTTPS_OK" -ne 1 ]; then
    echo
    warn "HTTPS is not active yet (see the warnings above)."
fi
