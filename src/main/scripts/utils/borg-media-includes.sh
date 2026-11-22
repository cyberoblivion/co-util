# Folders under /mnt/family-home/media that get backed up, relative to /mnt/family-home.
# Sourced by borg-media-backup.sh (local repo) and borg-hetzner-backup.sh (offsite),
# so both back up the same set. Anything in media/ not listed here is NOT backed up.
MEDIA_INCLUDES=(
    media/backups
    media/ben-dashcam
    media/diaspora
    media/Family
    media/Music
    media/mypol.pp
    media/mypol.te
    media/tapoutxt
    media/trail-cam
    media/Video
)
