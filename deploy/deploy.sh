#!/usr/bin/env bash
# Deploys Cattr to a server from your own computer:
#   1. builds the Docker image cattr-server:local from this repository (linux/amd64)
#   2. uploads the image and the deploy/ folder over SSH
#   3. runs deploy/server-setup.sh on the server
#
#   first install:  ./deploy/deploy.sh root@203.0.113.10 track.example.com admin@example.com
#   IP only (HTTP): ./deploy/deploy.sh root@203.0.113.10 203.0.113.10 admin@example.com
#   update:         ./deploy/deploy.sh root@203.0.113.10
#   rollback:       ./deploy/deploy.sh root@203.0.113.10 --rollback
#
# Needs: Docker on this computer, SSH access to the server as root (or a user with passwordless sudo).
# PROXY=nginx|caddy chooses the HTTPS proxy on the first install (default: nginx if the server has it).
# REMOTE_DIR sets the install folder on the server (default /opt/cattr).
set -euo pipefail

TARGET="${1:-}"
DOMAIN="${2:-}"
ADMIN_EMAIL="${3:-}"
REMOTE_DIR="${REMOTE_DIR:-/opt/cattr}"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE=cattr-server:local

if [ -z "$TARGET" ]; then
    sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
    exit 64
fi

SUDO=""
case "$TARGET" in
    root@*) ;;
    *) SUDO="sudo" ;;
esac

remote() { ssh "$TARGET" "$@"; }

if [ "$DOMAIN" = "--rollback" ]; then
    echo "==> Switching back to the previous image"
    remote "set -e; $SUDO docker image inspect cattr-server:previous >/dev/null
        $SUDO docker tag cattr-server:previous $IMAGE
        cd '$REMOTE_DIR/deploy' && $SUDO docker compose up -d app"
    echo "Done. The database is not rolled back: migrations of the newer version stay applied."
    exit 0
fi

echo "==> Checking the server $TARGET"
remote "set -e
    uname -m | grep -qx x86_64 || { echo 'The server is not x86_64 (amd64).'; exit 1; }
    [ -z '$SUDO' ] || sudo -n true || { echo 'Passwordless sudo is required for this user.'; exit 1; }
    if ! command -v docker >/dev/null 2>&1; then
        echo 'Installing Docker on the server'
        curl -fsSL https://get.docker.com | $SUDO sh >/dev/null
    fi
    $SUDO docker version --format 'Server Docker {{.Server.Version}}'"

echo "==> Building the image $IMAGE (linux/amd64)"
APP_VERSION="$(git -C "$REPO_DIR" describe --tags --always --dirty 2>/dev/null || date +%Y%m%d%H%M)"
docker build --platform linux/amd64 --build-arg APP_VERSION="$APP_VERSION" -t "$IMAGE" "$REPO_DIR"

echo "==> Uploading deploy/ to $TARGET:$REMOTE_DIR/deploy"
# deploy/.env on the server holds its secrets and is never overwritten from here.
(cd "$REPO_DIR/deploy" && COPYFILE_DISABLE=1 tar --exclude='./.env' -czf - .) \
    | remote "set -e; $SUDO mkdir -p '$REMOTE_DIR/deploy'
        $SUDO tar -xzf - -C '$REMOTE_DIR/deploy' --no-same-owner 2>&1 | grep -v 'Ignoring unknown extended header' || true
        test -f '$REMOTE_DIR/deploy/server-setup.sh'"

echo "==> Uploading the image (about 50 MB compressed)"
# Keep the running image as cattr-server:previous for --rollback and delete the one before it
# (only Cattr's own image: other projects on the server are not touched).
remote "if $SUDO docker image inspect $IMAGE >/dev/null 2>&1; then
        old=\$($SUDO docker image inspect -f '{{.Id}}' cattr-server:previous 2>/dev/null || true)
        $SUDO docker tag $IMAGE cattr-server:previous
        new=\$($SUDO docker image inspect -f '{{.Id}}' cattr-server:previous)
        if [ -n \"\$old\" ] && [ \"\$old\" != \"\$new\" ]; then $SUDO docker rmi \"\$old\" >/dev/null 2>&1 || true; fi
    fi" 2>/dev/null || true
docker save --platform linux/amd64 "$IMAGE" | gzip -1 | remote "gunzip | $SUDO docker load"

echo "==> Running server setup"
ssh -t "$TARGET" "cd '$REMOTE_DIR' && $SUDO ${PROXY:+PROXY=$PROXY} bash deploy/server-setup.sh $(printf '%q ' $DOMAIN $ADMIN_EMAIL)"
