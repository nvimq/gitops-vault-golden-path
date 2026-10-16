#!/bin/sh
set -eu

REPO_DIR="/git/repo.git"

if [ ! -d "$REPO_DIR/refs" ]; then
    echo "==> [git-server] Initializing bare repository at $REPO_DIR"
    mkdir -p "$REPO_DIR"
    git init --bare "$REPO_DIR"
    git --git-dir="$REPO_DIR" config daemon.receivepack true
    git --git-dir="$REPO_DIR" config receive.denyNonFastForwards false
    git --git-dir="$REPO_DIR" config receive.denyDeletes false
    git --git-dir="$REPO_DIR" symbolic-ref HEAD refs/heads/main
fi

echo "==> [git-server] Starting git daemon on port 9418 serving /git..."
exec git daemon \
    --verbose \
    --export-all \
    --enable=receive-pack \
    --base-path=/git \
    --listen=0.0.0.0 \
    --port=9418 \
    /git
