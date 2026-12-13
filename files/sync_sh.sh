#!/bin/bash
# Refresh the estate-config repo and publish a restorable bundle to two places.
# Safe to re-run: refuses to commit if any .env secret value appears in the tree.
# v2 (2026-12-13): full recovery coverage. Adds estate_unified.py and
# estate_watch.py (the live timer actually runs estate_watch.py, which drives
# estate_unified.py, which shells out to estate_engine.py) and the timer unit.
# Each file is verified byte-for-byte against its source before commit; a
# mismatch aborts, because a "backup" that differs from what is running is not
# a backup. targets.json is generated from the live harness on CT107.
set -euo pipefail
umask 077

REPO=/root/estate-config
STAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ)
FAIL=0

mkdir -p "$REPO"/{estate-graph,harness,zurg,qbittorrent,systemd}

# --- stage: live path -> repo path -------------------------------------------------
stage() {   # $1 = source on this host, $2 = destination relative to repo
    if [ ! -r "$1" ]; then echo "MISSING SOURCE: $1" >&2; FAIL=1; return; fi
    cp -p "$1" "$REPO/$2"
    if cmp -s "$1" "$REPO/$2"; then return; fi
    echo "MISMATCH after copy: $1 -> $2" >&2; FAIL=1
}

stage /opt/estate-graph/estate_engine.py       estate-graph/estate_engine.py
stage /opt/estate-graph/canaries.json          estate-graph/canaries.json
stage /opt/estate-graph/estate_unified.py      estate-graph/estate_unified.py
stage /opt/estate-graph/estate_watch.py        estate-graph/estate_watch.py
stage /root/zurg/config.yml.tmpl               zurg/config.yml.tmpl
stage /root/zurg/render-entrypoint.sh          zurg/render-entrypoint.sh
stage /root/zurg/docker-compose.yml            zurg/docker-compose.yml
stage /root/qbittorrent/docker-compose.yml     qbittorrent/docker-compose.yml
stage /usr/local/bin/harness-writer            harness/harness-writer
stage /etc/systemd/system/estate-watch.service systemd/estate-watch.service
stage /etc/systemd/system/estate-watch.timer   systemd/estate-watch.timer

# --- generate: credentials -> sink declarations, from the live harness --------------
TMP_TARGETS=$(mktemp)
if ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=20 root@192.168.55.10 \
        "pct exec 107 -- cat /opt/harness/targets.json" > "$TMP_TARGETS" 2>/dev/null \
        && python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$TMP_TARGETS" 2>/dev/null; then
    install -m 600 "$TMP_TARGETS" "$REPO/harness/targets.json"
else
    echo "WARN: could not generate targets.json from CT107 (harness unreachable or invalid JSON)" >&2
    [ -f "$REPO/harness/targets.json" ] || FAIL=1
fi
rm -f "$TMP_TARGETS"

# --- secret guard: no .env value may appear anywhere in the tree --------------------
LEAK=0
if [ -f /root/zurg/.env ]; then
    while IFS='=' read -r k v; do
        [ -z "$k" ] && continue
        case "$k" in \#*) continue;; ZURG_TAG) continue;; esac
        [ ${#v} -lt 12 ] && continue
        if grep -rqF -- "$v" "$REPO" 2>/dev/null; then
            echo "LEAK: value of $k found in the tree" >&2
            LEAK=1
        fi
    done < /root/zurg/.env
fi
[ "$LEAK" -eq 0 ] || { echo "refusing to publish" >&2; exit 1; }
[ "$FAIL" -eq 0 ] || { echo "refusing to commit: staging mismatches above" >&2; exit 1; }

# --- commit ------------------------------------------------------------------------
cd "$REPO"
[ -d .git ] || { git init -q; git config user.email hermes@sevenbirches.co.uk; git config user.name Hermes; }
git add -A
if git diff --cached --quiet; then
    echo "no changes since last commit"
else
    git commit -q -m "estate config snapshot $STAMP"
    echo "committed: $(git log -1 --format='%h %s')"
fi

# --- publish -----------------------------------------------------------------------
git bundle create /root/estate-config.bundle --all >/dev/null 2>&1
echo "bundle: $(stat -c %s /root/estate-config.bundle) bytes"

DATE=$(date +%Y%m%d)
scp -q /root/estate-config.bundle root@192.168.55.10:/root/estate-config-$DATE.bundle 2>/dev/null \
    && echo "copied to proxmox:/root/estate-config-$DATE.bundle" \
    || echo "WARN: proxmox copy failed"

ssh -o BatchMode=yes root@192.168.55.10 \
    "mkdir -p /mnt/pve/nas/Work/HermesShared/backups && cp /root/estate-config-$DATE.bundle /mnt/pve/nas/Work/HermesShared/backups/estate-config-$DATE.bundle" 2>/dev/null \
    && echo "copied to NAS backups/" \
    || echo "WARN: NAS copy failed"

echo "done: $(git log -1 --format='%h') $(git ls-files | wc -l) files"
