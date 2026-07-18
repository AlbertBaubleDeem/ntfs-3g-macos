#!/bin/zsh
# Auto-mount NTFS volumes read-write via ntfs-3g (macFUSE).
# Triggered by launchd on mount events (StartOnMount) and on a 30s polling
# interval (StartInterval) so that sticks macOS fails to mount natively
# (Windows Fast Startup hibernation / dirty volume) are still picked up —
# those never generate a mount event, which is why the old version left
# them invisible in Finder.

PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/opt/homebrew/sbin

NTFS3G="/opt/homebrew/bin/ntfs-3g"
LOG="/var/log/ntfs3g-automount.log"
LOCKDIR="/var/run/ntfs3g-automount.lock"

log() { print -r -- "$(date) $*" >> "$LOG" }

# Single-instance lock: launchd re-fires on our own FUSE mount events, and
# overlapping runs used to fight diskarbitrationd (repeated forced
# unmount/remount churn that left Finder with a stale view). A lock older
# than 2 minutes is from a crashed run and gets replaced.
if ! mkdir "$LOCKDIR" 2>/dev/null; then
    if find "$LOCKDIR" -maxdepth 0 -mmin +2 2>/dev/null | grep -q .; then
        rmdir "$LOCKDIR" 2>/dev/null
        mkdir "$LOCKDIR" 2>/dev/null || exit 0
    else
        exit 0
    fi
fi
trap 'rmdir "$LOCKDIR" 2>/dev/null' EXIT INT TERM

CONSOLE_USER=$(stat -f "%Su" /dev/console 2>/dev/null)
USER_UID=$(id -u "$CONSOLE_USER" 2>/dev/null || echo 501)
USER_GID=$(id -g "$CONSOLE_USER" 2>/dev/null || echo 20)

# Enumerate NTFS partitions from diskutil, mounted or not — the old version
# grepped the mount table, so a stick whose native mount failed was never
# handled at all. GPT sticks show as "Microsoft Basic Data" (which can also
# be exFAT), MBR sticks as "Windows_NTFS"; the Type (Bundle) check below
# keeps only real NTFS.
for ID in $(diskutil list | awk '/Windows_NTFS|Microsoft Basic Data/ {print $NF}'); do
    DEV="/dev/$ID"

    # Already handled by ntfs-3g — nothing to do. This also makes the
    # launchd re-fire on our own mount event a no-op instead of a remount.
    mount | grep -q "^$DEV on .* (macfuse" && continue

    INFO=$(diskutil info "$ID" 2>/dev/null) || continue
    print -r -- "$INFO" | grep -q '^ *Type (Bundle): *ntfs$' || continue

    VOLNAME=$(print -r -- "$INFO" | sed -n 's/^ *Volume Name: *//p' | head -1)
    [ -z "$VOLNAME" ] && VOLNAME="NTFS_$ID"
    MOUNTPOINT="/Volumes/$VOLNAME"

    log "Handling $DEV (volume: $VOLNAME)"

    if print -r -- "$INFO" | grep -q '^ *Mounted: *Yes'; then
        # Whole-disk unmount, not partition-level: unmountDisk makes Disk
        # Arbitration release its claim on the device, so it cannot race the
        # script back onto the partition before ntfs-3g opens it.
        PARENT_DISK="/dev/${ID%s<->}"
        log "Natively mounted — force-unmounting $PARENT_DISK"
        diskutil unmountDisk force "$PARENT_DISK" >> "$LOG" 2>&1
    fi

    mkdir -p "$MOUNTPOINT"

    # Fast path: clean volume mounts in about a second.
    /bin/launchctl asuser "$USER_UID" sudo -n "$NTFS3G" "$DEV" "$MOUNTPOINT" -o volname="$VOLNAME" -o local -o auto_xattr -o auto_cache -o allow_other -o uid="$USER_UID" -o gid="$USER_GID" >> "$LOG" 2>&1
    if [ $? -eq 0 ]; then
        log "SUCCESS (fast path): $DEV at $MOUNTPOINT"
        continue
    fi

    log "Fast path failed — volume may be hibernated, trying remove_hiberfile"

    # Slow path: removes Windows hiberfil.sys left by Fast Startup.
    OK=0
    for i in 1 2 3; do
        /bin/launchctl asuser "$USER_UID" sudo -n "$NTFS3G" "$DEV" "$MOUNTPOINT" -o volname="$VOLNAME" -o local -o auto_xattr -o auto_cache -o remove_hiberfile -o force -o allow_other -o uid="$USER_UID" -o gid="$USER_GID" >> "$LOG" 2>&1
        if [ $? -eq 0 ]; then
            log "SUCCESS (slow path): $DEV at $MOUNTPOINT"
            OK=1
            break
        fi
        log "Slow attempt $i failed, retrying..."
        sleep 0.5
    done
    [ $OK -eq 1 ] && continue

    # Last resort: hand the volume back to macOS so it at least appears in
    # Finder (read-only) instead of sitting unmounted and invisible.
    log "ntfs-3g failed — falling back to native mount of $ID"
    rmdir "$MOUNTPOINT" 2>/dev/null
    diskutil mount "$ID" >> "$LOG" 2>&1
done

exit 0
