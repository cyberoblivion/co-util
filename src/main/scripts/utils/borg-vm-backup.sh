#!/bin/bash

# Offsite borg backup of libvirt VM disks to the Hetzner storage box.
# Repo: ./borg/vms on Host "storagebox" (from the backup user's ~/.ssh/config).
#
# Runs as root (system libvirt, qemu-owned disk images). For each VM:
#   1. If running: take an external disk-only snapshot so the base image stops
#      changing (crash-consistent; quiesced if the guest agent answers).
#   2. Reflink-copy the now-frozen base image into a staging dir (instant on btrfs).
#   3. Merge the overlay back with blockcommit --pivot, so the VM is only on the
#      overlay for seconds, not for the whole upload.
#   4. Save the domain XML next to the copy.
# Then one borg archive holds every VM: vms-YYYY-MM-DD_HHMMSS/<vm>/{disk files,domain.xml}.
#
# Config (environment, set in the systemd unit):
#   VMS          space-separated libvirt domain names (required)
#   BACKUP_USER  user whose borg passphrase and SSH key/config are used (default ben)
#   STAGING      staging dir, must be on the same btrfs as the disks (default /home/vm/.borg-staging)
#
# Usage: borg-vm-backup.sh

set -u

BACKUP_USER="${BACKUP_USER:-ben}"
USER_HOME="$(getent passwd "$BACKUP_USER" | cut -d: -f6)"
STAGING="${STAGING:-/home/vm/.borg-staging}"
VMS="${VMS:-}"

REPO="ssh://storagebox/./borg/vms"
export BORG_PASSCOMMAND="cat $USER_HOME/.borg-hetzner-password"
export BORG_REMOTE_PATH="borg-1.4"
# Root's ssh would expand ~ in the user's config to /root, so name the key and
# known_hosts explicitly. No multiplexing; drop dead links instead of hanging.
export BORG_RSH="ssh -F $USER_HOME/.ssh/config -i $USER_HOME/.ssh/id_ed25519_hetzner_storagebox -o IdentitiesOnly=yes -o UserKnownHostsFile=$USER_HOME/.ssh/known_hosts -o BatchMode=yes -o ControlMaster=no -o ControlPath=none -o ServerAliveInterval=30 -o ServerAliveCountMax=6"
LOCK_WAIT=43200
OVERLAY_TAG="borg-overlay"

if [ "$(id -u)" -ne 0 ]; then
    echo "Must run as root." >&2
    exit 2
fi
if [ -z "$VMS" ]; then
    echo "VMS is empty; nothing to back up." >&2
    exit 2
fi

progress=""
[ -t 1 ] && progress="--progress"

worst=0
note_status() {
    [ "$1" -gt "$worst" ] && worst=$1
}

# "target source" for each file-backed disk (cdroms and empty drives skipped).
vm_disks() {
    virsh domblklist "$1" --details | awk '$1 == "file" && $2 == "disk" { print $3, $4 }'
}

# Merge any overlay left by an interrupted earlier run, so we never stack them.
commit_leftover_overlays() {
    local vm="$1" target src
    while read -r target src; do
        case "$src" in
            *."$OVERLAY_TAG"-*)
                echo "$vm: found leftover overlay $src on $target, committing it."
                if virsh blockcommit "$vm" "$target" --active --pivot --wait --verbose; then
                    rm -f -- "$src"
                else
                    echo "$vm: blockcommit of leftover overlay failed. Fix by hand." >&2
                    return 1
                fi
                ;;
        esac
    done < <(vm_disks "$vm")
    return 0
}

# Reflink copy. btrfs can't clone between NOCOW (chattr +C) and COW files, and
# VM dirs often mix them, so give the empty destination the source's flag first.
reflink_copy() {
    local src="$1" dst="$2"
    rm -f -- "$dst"
    : > "$dst" || return 1
    if lsattr -- "$src" 2>/dev/null | awk '{ exit ($1 ~ /C/) ? 0 : 1 }'; then
        chattr +C -- "$dst" || return 1
    else
        chattr -C -- "$dst" 2>/dev/null
    fi
    cp --reflink=always -- "$src" "$dst"
}

stage_vm() {
    local vm="$1" dest="$STAGING/$1" state ts target src
    state="$(virsh domstate "$vm" 2>/dev/null)" || { echo "$vm: no such domain." >&2; return 2; }
    mkdir -p "$dest" || return 2
    virsh dumpxml --inactive "$vm" > "$dest/domain.xml" || return 2

    if [ "$state" != "running" ]; then
        while read -r target src; do
            reflink_copy "$src" "$dest/$(basename "$src")" || return 2
        done < <(vm_disks "$vm")
        echo "$vm: $state, copied disks directly."
        return 0
    fi

    commit_leftover_overlays "$vm" || return 2

    ts="$(date +%Y%m%d%H%M%S)"
    local specs=() sources=() overlays=()
    while read -r target src; do
        local ov="${src%.*}.$OVERLAY_TAG-$ts.qcow2"
        specs+=(--diskspec "$target,snapshot=external,file=$ov")
        sources+=("$target $src")
        overlays+=("$target $ov")
    done < <(vm_disks "$vm")
    [ ${#sources[@]} -gt 0 ] || { echo "$vm: no file-backed disks." >&2; return 2; }

    local quiesce=()
    if virsh qemu-agent-command "$vm" '{"execute":"guest-ping"}' >/dev/null 2>&1; then
        quiesce=(--quiesce)
    fi
    if ! virsh snapshot-create-as "$vm" --name "$OVERLAY_TAG-$ts" --disk-only --atomic \
            --no-metadata "${quiesce[@]}" "${specs[@]}" >/dev/null; then
        echo "$vm: snapshot failed." >&2
        return 2
    fi
    [ ${#quiesce[@]} -gt 0 ] && echo "$vm: snapshot (quiesced)." || echo "$vm: snapshot (crash-consistent, no guest agent)."

    local rc=0 pair
    for pair in "${sources[@]}"; do
        src="${pair#* }"
        reflink_copy "$src" "$dest/$(basename "$src")" || rc=2
    done

    # Always merge back, even if the copy failed.
    for pair in "${overlays[@]}"; do
        target="${pair%% *}"
        local ov="${pair#* }"
        if virsh blockcommit "$vm" "$target" --active --pivot --wait >/dev/null; then
            rm -f -- "$ov"
        else
            echo "$vm: blockcommit of $target failed; VM is still running on $ov." >&2
            rc=2
        fi
    done
    [ $rc -eq 0 ] && echo "$vm: staged and merged back."
    return $rc
}

# Fresh staging dir each run; it only holds reflinks, so it costs no space.
rm -rf --one-file-system -- "$STAGING"
mkdir -p "$STAGING" && chmod 700 "$STAGING" || exit 2
trap 'rm -rf --one-file-system -- "$STAGING"' EXIT

staged=()
for vm in $VMS; do
    if stage_vm "$vm"; then
        staged+=("$vm")
    else
        note_status 2
    fi
done

if [ ${#staged[@]} -eq 0 ]; then
    echo "No VM staged. Not running borg." >&2
    exit 2
fi

cd "$STAGING" || exit 2
# qcow2 holes and zeroed blocks compress to almost nothing; real data is mixed.
borg create --lock-wait $LOCK_WAIT --stats $progress --one-file-system \
    --compression auto,zstd,3 \
    "$REPO::vms-{now:%Y-%m-%d_%H%M%S}" "${staged[@]}"
create_status=$?
note_status $create_status
if [ $create_status -ge 2 ]; then
    echo "borg create to $REPO failed (exit $create_status). Not pruning." >&2
else
    borg prune --lock-wait $LOCK_WAIT --list --glob-archives 'vms-*' \
        --keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 5 "$REPO"
    note_status $?
    borg compact --lock-wait $LOCK_WAIT "$REPO"
    note_status $?
fi

echo "VM borg backup finished (worst exit $worst)."
exit $worst
