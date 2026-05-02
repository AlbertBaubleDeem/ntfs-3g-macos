#!/bin/zsh

PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/opt/homebrew/sbin

NTFS3G="/opt/homebrew/bin/ntfs-3g"
LOG="/var/log/ntfs3g-automount.log"

echo "\n$(date) === RUN START ===" >> "$LOG"

# StartOnMount fires after macOS completes its mount, so the volume is already
# in the mount table. A short buffer handles any post-mount bookkeeping.
sleep 0.3

CONSOLE_USER=$(stat -f "%Su" /dev/console 2>/dev/null)
USER_UID=$(id -u "$CONSOLE_USER" 2>/dev/null || echo 501)
USER_GID=$(id -g "$CONSOLE_USER" 2>/dev/null || echo 20)

echo "$(date) Console user: $CONSOLE_USER (uid=$USER_UID gid=$USER_GID)" >> "$LOG"

mount | grep ' (ntfs' | grep -iv 'macfuse\|fuse' | while read -r line; do

    DEV=$(echo "$line" | awk '{print $1}')
    MOUNTPOINT=$(echo "$line" | awk '{print $3}')
    VOLNAME=$(basename "$MOUNTPOINT")
    PARENT_DISK=$(echo "$DEV" | sed 's/s[0-9]*$//')

    echo "$(date) Handling $DEV at $MOUNTPOINT (parent: $PARENT_DISK, volume: $VOLNAME)" >> "$LOG"

    diskutil unmountDisk force "$PARENT_DISK" >> "$LOG" 2>&1

    mkdir -p "$MOUNTPOINT"

    # Phase 1 — fast path: no hibernation handling, mounts in ~1s for clean volumes.
    echo "$(date) Fast mount attempt: $DEV at $MOUNTPOINT" >> "$LOG"
    /bin/launchctl asuser "$USER_UID" sudo -n "$NTFS3G" "$DEV" "$MOUNTPOINT" -o volname="$VOLNAME" -o local -o auto_xattr -o auto_cache -o allow_other -o uid="$USER_UID" -o gid="$USER_GID" >> "$LOG" 2>&1
    EC=$?

    if [ $EC -eq 0 ]; then
        echo "$(date) SUCCESS (fast path): $DEV mounted at $MOUNTPOINT" >> "$LOG"
        continue
    fi

    echo "$(date) Fast path failed (exit $EC) — volume may be hibernated, trying slow path" >> "$LOG"

    # Phase 2 — slow path: removes Windows hiberfil.sys and forces mount.
    # Needed when Windows Fast Startup left the volume in a hibernated state.
    for i in 1 2 3 4 5; do
        echo "$(date) Slow attempt $i: mounting $DEV at $MOUNTPOINT" >> "$LOG"

        /bin/launchctl asuser "$USER_UID" sudo -n "$NTFS3G" "$DEV" "$MOUNTPOINT" -o volname="$VOLNAME" -o local -o auto_xattr -o auto_cache -o remove_hiberfile -o force -o allow_other -o uid="$USER_UID" -o gid="$USER_GID" >> "$LOG" 2>&1

        EC=$?
        if [ $EC -eq 0 ]; then
            echo "$(date) SUCCESS (slow path): $DEV mounted at $MOUNTPOINT" >> "$LOG"
            break
        fi
        echo "$(date) Slow attempt $i failed (exit $EC), retrying..." >> "$LOG"
        sleep 0.5
    done

done

echo "$(date) === RUN END ===" >> "$LOG"
exit 0
