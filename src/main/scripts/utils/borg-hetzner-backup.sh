#!/bin/bash

# Offsite borg backup to the Hetzner storage box (Host "storagebox" in ~/.ssh/config).
# Two repos on the box:
#   ./borg/media  - /mnt/family-home/media (same folders as borg-media-backup.sh)
#   ./borg/home   - $HOME minus games, caches and rebuildable build output
# Passphrase is read from ~/.borg-hetzner-password (mode 600).
# Run nightly by ~/.config/systemd/user/borg-hetzner-backup.timer.
#
# Usage: borg-hetzner-backup.sh [media|home|all]   (default: all)

WHAT="${1:-all}"

REMOTE="ssh://storagebox/./borg"
export BORG_PASSCOMMAND="cat $HOME/.borg-hetzner-password"
# The storage box only offers borg via versioned binaries; match the local 1.4.x.
export BORG_REMOTE_PATH="borg-1.4"
# Long uploads: don't share the multiplexed connection from "Host *", and drop
# dead links instead of hanging forever.
export BORG_RSH="ssh -o ControlMaster=no -o ControlPath=none -o ServerAliveInterval=30 -o ServerAliveCountMax=6"

# The first upload takes days; a nightly run that overlaps a still-running one
# waits for the lock rather than failing.
LOCK_WAIT=43200

SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"
source "$SCRIPT_DIR/borg-media-includes.sh"

# Show progress only when run by hand; under systemd it would flood the journal.
progress=""
if [ -t 1 ]; then
    progress="--progress"
fi

worst=0
note_status() {
    [ "$1" -gt "$worst" ] && worst=$1
}

# borg create exits 1 for warnings (e.g. a file changed while reading); only skip
# pruning on a real error so a failed run never thins out the good archives.
create_and_prune() {
    local repo="$1" prefix="$2"
    shift 2
    borg create --lock-wait $LOCK_WAIT --stats $progress --one-file-system \
        "$@"
    local create_status=$?
    note_status $create_status
    if [ $create_status -ge 2 ]; then
        echo "borg create to $repo failed (exit $create_status). Not pruning." >&2
        return
    fi
    borg prune --lock-wait $LOCK_WAIT --list --glob-archives "$prefix-*" \
        --keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 5 "$repo"
    note_status $?
    borg compact --lock-wait $LOCK_WAIT "$repo"
    note_status $?
}

backup_media() {
    local source_root=/mnt/family-home
    # Source mounts with nofail; an unmounted source would archive an empty dir.
    if ! mountpoint -q "$source_root" || [ ! -d "$source_root/media" ]; then
        echo "Source $source_root is not mounted (LUKS not unlocked?). Skipping media." >&2
        note_status 2
        return
    fi
    cd "$source_root" || { note_status 2; return; }
    local paths=()
    for inc in "${MEDIA_INCLUDES[@]}"; do
        [ -e "$inc" ] && paths+=("$inc")
    done
    # Video is already compressed, so let auto skip incompressible chunks.
    create_and_prune "$REMOTE/media" media \
        --compression auto,zstd,3 \
        "$REMOTE/media::media-{now:%Y-%m-%d_%H%M%S}" \
        "${paths[@]}"
}

backup_home() {
    cd / || { note_status 2; return; }
    # Paths are stored relative to / (home/ben/...).
    create_and_prune "$REMOTE/home" home \
        --compression auto,zstd,3 \
        --exclude-caches \
        --exclude "$HOME/.cache" \
        --exclude "$HOME/.local/share/Steam" \
        --exclude "$HOME/.local/share/Trash" \
        --exclude "$HOME/.local/share/containers" \
        --exclude "$HOME/.var/app/com.spotify.Client" \
        --exclude "$HOME/.ssh/cm-*" \
        --exclude 'sh:**/node_modules' \
        --exclude 'sh:**/target' \
        --exclude 'sh:**/.venv' \
        --exclude 'sh:**/__pycache__' \
        "$REMOTE/home::home-{now:%Y-%m-%d_%H%M%S}" \
        "${HOME#/}"
}

# The timer is Persistent, so a missed run fires right after boot, often before
# the network is up. User units can't usefully order after network-online.target,
# so wait here until the storage box hostname resolves.
DNS_WAIT=600
wait_for_dns() {
    local host
    host=$(ssh -G storagebox 2>/dev/null | awk '$1 == "hostname" { print $2 }')
    [ -n "$host" ] || return 0
    local waited=0
    until getent hosts "$host" >/dev/null; do
        if [ $waited -ge $DNS_WAIT ]; then
            echo "Could not resolve $host after ${DNS_WAIT}s. Giving up." >&2
            return 1
        fi
        sleep 10
        waited=$((waited + 10))
    done
    [ $waited -gt 0 ] && echo "Resolved $host after ${waited}s."
    return 0
}

if [ "$WHAT" != "media" ] && [ "$WHAT" != "home" ] && [ "$WHAT" != "all" ]; then
    echo "Usage: $0 [media|home|all]" >&2
    exit 2
fi

wait_for_dns || exit 2

case "$WHAT" in
    media) backup_media ;;
    home)  backup_home ;;
    all)   backup_home; backup_media ;;
    *) echo "Usage: $0 [media|home|all]" >&2; exit 2 ;;
esac

echo "Hetzner borg backup finished (worst exit $worst)."
exit $worst
