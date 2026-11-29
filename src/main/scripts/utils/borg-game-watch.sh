#!/bin/bash

# Pause offsite borg uploads while someone on the LAN is in a game match.
#
# Every INTERVAL seconds, read pfSense's state table over SSH and count game
# UDP flows: any UDP from a GAME_HOSTS device (consoles, gaming PCs) except
# ordinary traffic (IGNORE_PORTS: DNS, NTP, QUIC, STUN/PSN), plus UDP from any
# host to GAME_PORTS. Game servers move between ports and clouds (Fortnite on a
# PS5 was seen on GCP port 22222, not 9000-9100), so the per-device rule is the
# main one. At MIN_STATES or more, SIGSTOP every "borg create" that targets the
# storage box; once none have been seen for COOLDOWN seconds, SIGCONT them. A stopped borg loses nothing: it
# resumes mid-file, and its ssh process keeps the connection alive meanwhile.
# Local backups (repo on a local path) are never touched.
#
# Runs as root (the VM backup's borg runs as root). Fails open: if pfSense
# can't be read, uploads are not paused, and stopping the watcher always
# resumes anything it paused.
#
# pfSense side: the key is restricted with a forced command, for example
#   command="/sbin/pfctl -ss | /usr/bin/grep -E '^all udp'",no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding ssh-ed25519 AAAA... borg-game-watch@baal
#
# Config (environment, set in the systemd unit):
#   PFSENSE       ssh destination, e.g. admin@192.168.2.1 (required)
#   PFSENSE_PORT  ssh port (default 22)
#   KEY           ssh private key (required)
#   KNOWN_HOSTS   known_hosts file holding pfSense's host key (required)
#   GAME_HOSTS    space-separated LAN hostnames or IPs of gaming devices
#                 (resolved every check, so DHCP address changes are fine)
#   IGNORE_PORTS  extended regex of remote UDP ports that are not games, for GAME_HOSTS
#                 (default: 53, 123, 443, 3478-3480)
#   GAME_PORTS    extended regex of game-server UDP ports for any host (default: 9000-9100)
#   MIN_STATES    game flows needed to pause (default 3; idle consoles keep 1-2)
#   INTERVAL      seconds between checks (default 30)
#   COOLDOWN      seconds with no game traffic before resuming (default 300)

set -u

PFSENSE="${PFSENSE:?PFSENSE not set}"
PFSENSE_PORT="${PFSENSE_PORT:-22}"
KEY="${KEY:?KEY not set}"
KNOWN_HOSTS="${KNOWN_HOSTS:?KNOWN_HOSTS not set}"
GAME_HOSTS="${GAME_HOSTS:-}"
IGNORE_PORTS="${IGNORE_PORTS:-53|123|443|347[89]|3480}"
GAME_PORTS="${GAME_PORTS:-90[0-9][0-9]|9100}"
MIN_STATES="${MIN_STATES:-3}"
INTERVAL="${INTERVAL:-30}"
COOLDOWN="${COOLDOWN:-300}"

# Uploads only: borg create with a storage box (ssh://) repo.
UPLOAD_PATTERN='^/usr/bin/python3 -sP /usr/bin/borg create .*ssh://storagebox/'

log() { echo "$*"; }

upload_pids() {
    pgrep -f "$UPLOAD_PATTERN"
}

# Number of game-server UDP states, or empty if pfSense couldn't be read.
game_states() {
    local out
    out=$(timeout 20 ssh -F none -p "$PFSENSE_PORT" -i "$KEY" \
        -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 \
        -o UserKnownHostsFile="$KNOWN_HOSTS" -o StrictHostKeyChecking=yes \
        -o ControlMaster=no -o ControlPath=none -o LogLevel=ERROR \
        "$PFSENSE" 2>/dev/null) || return 1
    local ips="" h ip
    for h in $GAME_HOSTS; do
        ip=$(getent ahostsv4 "$h" 2>/dev/null | awk 'NR == 1 { print $1 }')
        [ -n "$ip" ] && ips="$ips $ip"
    done
    # Outbound NAT states look like:
    #   all udp 68.x.x.x:4512 (192.168.2.50:4512) -> 3.x.x.x:9017  MULTIPLE:MULTIPLE
    printf '%s\n' "$out" | awk -v ips="$ips" -v ignore="^($IGNORE_PORTS)$" \
            -v game="^($GAME_PORTS)$" '
        BEGIN { n = split(ips, a, " "); for (i = 1; i <= n; i++) dev[a[i]] = 1 }
        $1 == "all" && $2 == "udp" && $4 ~ /^\(/ && $5 == "->" {
            lan = $4; gsub(/[()]/, "", lan); sub(/:[0-9]+$/, "", lan)
            port = $6; sub(/^.*:/, "", port)
            if (port ~ game || ((lan in dev) && port !~ ignore)) c++
        }
        END { print c + 0 }'
}

paused=0
last_game=0

pause_uploads() {
    local pids
    pids=$(upload_pids)
    [ -n "$pids" ] || return 0
    # shellcheck disable=SC2086
    kill -STOP $pids 2>/dev/null
}

resume_uploads() {
    local pids
    pids=$(upload_pids)
    # shellcheck disable=SC2086
    [ -n "$pids" ] && kill -CONT $pids 2>/dev/null
}

on_exit() {
    if [ $paused -eq 1 ]; then
        resume_uploads
        log "Watcher stopping: resumed uploads."
    fi
    exit 0
}
trap on_exit EXIT
trap 'exit 0' INT TERM

log "Watching $PFSENSE:$PFSENSE_PORT every ${INTERVAL}s: game devices [${GAME_HOSTS:-none}], game ports /$GAME_PORTS/, pause at $MIN_STATES flows, resume after ${COOLDOWN}s quiet."
read_failed=0

while true; do
    now=$(date +%s)
    if n=$(game_states); then
        if [ $read_failed -eq 1 ]; then
            log "pfSense readable again."
            read_failed=0
        fi
        if [ "$n" -ge "$MIN_STATES" ]; then
            last_game=$now
            if [ $paused -eq 0 ]; then
                paused=1
                log "Game traffic ($n UDP states): pausing uploads (pids: $(upload_pids | tr '\n' ' '))."
            fi
            # Also catches uploads that started while paused.
            pause_uploads
        fi
    elif [ $read_failed -eq 0 ]; then
        read_failed=1
        log "Could not read pfSense state table; not pausing on its account."
    fi

    if [ $paused -eq 1 ] && [ $((now - last_game)) -ge "$COOLDOWN" ]; then
        resume_uploads
        paused=0
        log "No game traffic for ${COOLDOWN}s: resumed uploads."
    fi

    sleep "$INTERVAL"
done
