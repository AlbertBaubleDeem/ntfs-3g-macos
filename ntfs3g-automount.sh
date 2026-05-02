#!/bin/zsh

PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/opt/homebrew/sbin

NTFS3G="/opt/homebrew/bin/ntfs-3g"
LOG="/var/log/ntfs3g-automount.log"

echo "\n$(date) === RUN START ===" >> "$LOG"

# Wait for macOS to finish its own auto-mount before we scan
sleep 2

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

    for i in 1 2 3 4 5; do
        echo "$(date) Attempt $i: mounting $DEV at $MOUNTPOINT" >> "$LOG"

        # launchctl asuser enters the user's GUI session (correct audit token for macFUSE).
        # sudo -n re-escalates to root for device access (needs NOPASSWD in /etc/sudoers.d/ntfs3g).
        /bin/launchctl asuser "$USER_UID" sudo -n "$NTFS3G" "$DEV" "$MOUNTPOINT" -o volname="$VOLNAME" -o local -o auto_xattr -o auto_cache -o remove_hiberfile -o force -o allow_other -o uid="$USER_UID" -o gid="$USER_GID" >> "$LOG" 2>&1

        EC=$?
        if [ $EC -eq 0 ]; then
            echo "$(date) SUCCESS: $DEV mounted at $MOUNTPOINT" >> "$LOG"
            break
        fi
        echo "$(date) Attempt $i failed (exit $EC), retrying..." >> "$LOG"
        sleep 1
    done

done

echo "$(date) === RUN END ===" >> "$LOG"
exit 0
