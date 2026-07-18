# ntfs-3g automount for macOS

Automatic read-write NTFS mounting on macOS using ntfs-3g and macFUSE.
When an NTFS drive is inserted, macOS auto-mounts it read-only using its
built-in kernel driver. This setup intercepts that mount, replaces it with
ntfs-3g via macFUSE, and gives you full read-write access — automatically,
with the drive appearing in Finder like any normal volume.

Developed and tested on **macOS 26 (Tahoe)**, Apple Silicon, macFUSE 5.0.7,
ntfs-3g-mac 2022.10.3.

---

## Prerequisites

### 1. macFUSE

Download and install from https://osxfuse.github.io. After installation,
approve the system extension in System Settings → Privacy & Security.

### 2. ntfs-3g-mac (Homebrew)

```bash
brew tap gromgit/fuse
brew install ntfs-3g-mac
```

### 3. Remove any SUID bit from the ntfs-3g binary

The Homebrew build of ntfs-3g-mac uses the external macFUSE library. ntfs-3g
explicitly refuses to run if it detects it is setuid root AND using external
FUSE — it considers this combination insecure. Since the LaunchDaemon runs as
root, SUID is neither needed nor wanted.

```bash
sudo chmod 0755 /opt/homebrew/Cellar/ntfs-3g-mac/2022.10.3/bin/ntfs-3g
```

Verify:

```bash
/opt/homebrew/bin/ntfs-3g --version
# should print: ntfs-3g 2022.10.3 external FUSE 29
```

---

## File layout

| File | Installed path |
|------|----------------|
| `ntfs3g-automount.sh` | `/opt/local/sbin/ntfs3g-automount.sh` |
| `com.local.ntfs3g.automount.plist` | `/Library/LaunchDaemons/com.local.ntfs3g.automount.plist` |
| sudoers fragment | `/etc/sudoers.d/ntfs3g` |

---

## Installation

### Step 1 — Install the script

```bash
sudo mkdir -p /opt/local/sbin
sudo cp ntfs3g-automount.sh /opt/local/sbin/ntfs3g-automount.sh
sudo chown root:wheel /opt/local/sbin/ntfs3g-automount.sh
sudo chmod 755 /opt/local/sbin/ntfs3g-automount.sh
```

### Step 2 — Install the LaunchDaemon plist

```bash
sudo cp com.local.ntfs3g.automount.plist /Library/LaunchDaemons/
sudo chown root:wheel /Library/LaunchDaemons/com.local.ntfs3g.automount.plist
sudo chmod 644 /Library/LaunchDaemons/com.local.ntfs3g.automount.plist
```

### Step 3 — Create the sudoers entry

```bash
echo '%staff ALL=(root) NOPASSWD: /opt/homebrew/bin/ntfs-3g' | sudo tee /etc/sudoers.d/ntfs3g
sudo chmod 440 /etc/sudoers.d/ntfs3g
sudo visudo -c   # must print "parsed OK"
```

The `%staff` group contains every standard macOS user account (it is the
default primary group, gid=20). This allows any logged-in user to trigger the
ntfs-3g mount via `sudo -n` from within their session context, without a
password prompt or TTY. System and service accounts are not in `staff` and are
unaffected.

### Step 4 — Load the daemon

```bash
sudo launchctl bootstrap system /Library/LaunchDaemons/com.local.ntfs3g.automount.plist
```

Verify it loaded:

```bash
sudo launchctl print system/com.local.ntfs3g.automount
# should show: state = running, properties = runatload | start on fs mount
```

### Step 5 — First drive insertion: approve the TCC prompt

On the first NTFS drive insertion after installation, macOS will show a
privacy dialog: **"ntfs-3g" wants to access files on a removable volume.**
Click **OK**. This grant is stored permanently in the TCC database and will
not appear again for this binary.

---

## How it works

### The problem with macOS and NTFS

macOS includes a read-only NTFS kernel driver. When you plug in an NTFS drive,
Disk Arbitration (`diskarbitrationd`) detects it and mounts it automatically
in read-only mode at `/Volumes/<name>`. There is no supported way to override
this with a third-party driver while SIP is enabled.

### The interception approach

The LaunchDaemon uses `StartOnMount: true`, which tells launchd to run the
script every time any filesystem is mounted, plus `StartInterval: 30` as a
polling fallback. The polling matters for hibernated volumes: when Windows
Fast Startup has left the NTFS dirty, macOS's native mount fails silently, so
no mount event ever fires — `StartOnMount` alone never sees the stick and it
sits unmounted and invisible in Finder. The 30-second poll picks it up.

Each run:

1. Takes a single-instance lock (launchd re-fires `StartOnMount` on our own
   macFUSE mounts; without the lock, overlapping runs fight Disk Arbitration
   in repeated unmount/remount cycles)
2. Enumerates NTFS partitions from `diskutil list` — mounted or not — and
   skips any already mounted via macFUSE
3. For each one: force-unmounts the whole parent disk if natively mounted,
   then mounts with ntfs-3g (fast path first, then the `remove_hiberfile`
   slow path)
4. If ntfs-3g fails entirely, hands the volume back to macOS with
   `diskutil mount` so it at least appears read-only instead of staying
   invisible

### Why `diskutil unmountDisk force` (not `unmount`)

`diskutil unmount` only unmounts the partition. `diskutil unmountDisk` unmounts
all partitions on the parent disk and signals Disk Arbitration to release its
claim on the entire device. Using the partition-level unmount alone leaves DA
free to race the script back onto the device before ntfs-3g can open it.

The block device (`/dev/diskNsM`) is used — not the raw device (`/dev/rdiskNsM`).
ntfs-3g on macOS requires the block device; the raw device causes `Invalid
argument` errors on larger reads due to sector-alignment requirements.

### The macOS 26 TCC + audit session problem

This is the core challenge that makes a naive daemon approach fail on modern macOS.

macOS 26 enforces TCC (Transparency, Consent, and Control) for access to
removable volumes. A process must run in the user's GUI session to surface the
TCC approval dialog. A plain LaunchDaemon runs in **audit session 0** (the
system session), which has no associated GUI — TCC silently denies access with
`EPERM`, and the user is never asked.

The error this produces looks identical to an NTFS hibernation error:

```
Error opening '/dev/disk7s1': Operation not permitted
Failed to mount '/dev/disk7s1': Operation not permitted
The NTFS partition is in an unsafe state...
```

This is because ntfs-3g maps a failed `ntfs_mount()` → `EPERM` → exit code 14
(`NTFS_VOLUME_HIBERNATED`), regardless of whether the EPERM came from TCC or
from the NTFS dirty-bit check. The misleading message sent the debugging in
several wrong directions.

### The fix: `launchctl asuser` + `sudo -n`

```bash
/bin/launchctl asuser "$USER_UID" sudo -n "$NTFS3G" "$DEV" "$MOUNTPOINT" -o ...
```

- **`launchctl asuser $USER_UID`** — executes the following command inside
  the specified user's launchd session. This sets the correct bootstrap context
  and, crucially, the correct **audit session ID** for the process. macFUSE and
  TCC both check the audit session to determine whether the process belongs to
  a legitimate GUI session.

- **`sudo -n`** — re-escalates to root so ntfs-3g can open the block device
  for writing (needed to clear the Windows hibernation file). The `-n` flag
  means non-interactive: no TTY or password prompt required. This works because
  the sudoers entry grants `NOPASSWD` for ntfs-3g specifically.

- The result: ntfs-3g runs as **root** (for device access) but with the
  **user's audit token** (for TCC/macFUSE acceptance). This is the same
  privilege context as running `sudo ntfs-3g` from a terminal.

### Mount options explained

| Option | Purpose |
|--------|---------|
| `-o volname=NAME` | Sets the volume name shown in Finder |
| `-o local` | Marks the volume as a local (not network) disk |
| `-o auto_xattr` | Stores macOS extended attributes in a sidecar file |
| `-o auto_cache` | Enables page cache for better read performance |
| `-o remove_hiberfile` | Deletes Windows' `hiberfil.sys` to clear the hibernation lock. Windows Fast Startup leaves NTFS volumes in a "hibernated" state; this clears it so the volume can be mounted read-write |
| `-o force` | Mounts even if the NTFS dirty bit is set (covers unclean unmounts that aren't full hibernation) |
| `-o allow_other` | Allows processes other than the mounting user to access the volume (needed so Finder and other apps can reach a root-mounted filesystem) |
| `-o uid=UID` | Sets the owner of all files to the console user |
| `-o gid=GID` | Sets the group of all files to the console user's primary group |

---

## Logs

```bash
tail -f /var/log/ntfs3g-automount.log   # main script log
cat /var/log/ntfs3g-automount.err       # stderr from the daemon
cat /var/log/ntfs3g-automount.out       # stdout from the daemon
```

Idle runs (nothing to handle) log nothing, so the log only grows when a
drive is actually processed. A successful run looks like:

```
Sat Jul 18 14:30:34 CEST 2026 Handling /dev/disk6s1 (volume: AlbertUSB)
Sat Jul 18 14:30:34 CEST 2026 Natively mounted — force-unmounting /dev/disk6
Forced unmount of all volumes on disk6 was successful
Sat Jul 18 14:30:35 CEST 2026 SUCCESS (fast path): /dev/disk6s1 at /Volumes/AlbertUSB
```

A hibernated volume takes the slow path instead, which spends a few seconds
clearing `hiberfil.sys` before the macFUSE mount comes up.

---

## Reloading after changes

If you edit the script, the daemon picks up the new version on the next
trigger — no reload needed, since the plist points to the script path and
the script is re-executed each time.

If you edit the plist:

```bash
sudo launchctl bootout system/com.local.ntfs3g.automount
sudo launchctl bootstrap system /Library/LaunchDaemons/com.local.ntfs3g.automount.plist
```

---

## After a Homebrew upgrade of ntfs-3g-mac

When `brew upgrade ntfs-3g-mac` installs a new version, the binary moves to a
new Cellar path. Two things break:

1. The symlink `/opt/homebrew/bin/ntfs-3g` is updated automatically by Homebrew — the script continues to work.
2. The **TCC grant** is tied to the binary's path/identity. The new binary will
   trigger the approval dialog once on the first drive insertion. Just click OK.

If the new version has SUID set by Homebrew post-install hooks, remove it:

```bash
sudo chmod 0755 "$(brew --prefix)/bin/ntfs-3g"
```

---

## Known limitation: brief read-only flash in Finder

When a drive is inserted, Finder briefly shows it as read-only before it
disappears and reappears as writable. This is architectural: `StartOnMount`
fires only *after* macOS has completed its own read-only NTFS mount, so the
intercept-unmount-remount sequence always has a visible gap of ~1–2 seconds.

The proper fix is a **Disk Arbitration claim helper** — a small C program
(~100 lines) using `DiskArbitration.framework` that registers
`DARegisterDiskAppearedCallback`, fires before DA decides to mount, calls
`DADiskClaim` to take exclusive ownership, then invokes ntfs-3g. Zero flash;
drive goes from inserted to writable with no intermediate state. Compiles
without Xcode: `cc -framework DiskArbitration -framework CoreFoundation -o helper helper.c`.
This is how proper third-party filesystem drivers work on macOS.

---

## Troubleshooting

**Drive appears but is read-only in Finder**
The ntfs-3g mount did not replace macOS's native mount. Check the log — if
there is no `Handling` line after insertion (and none within 30 seconds from
the polling fallback), the daemon may not be loaded:
`sudo launchctl print system/com.local.ntfs3g.automount`

**"Operation not permitted" / exit 14 in the log**
On macOS 26+: TCC has not been approved for this ntfs-3g binary. Eject and
reinsert — if no dialog appears, grant Full Disk Access manually to ntfs-3g
in System Settings → Privacy & Security → Full Disk Access.

**Exit code 1 from sudo**
The sudoers entry is missing or wrong. Verify with:
`sudo visudo -c && sudo -l -U "$(whoami)" | grep ntfs-3g`

**"Mount is denied because setuid and setgid root ntfs-3g is insecure"**
The SUID bit was set on the binary. Remove it:
`sudo chmod 0755 /opt/homebrew/Cellar/ntfs-3g-mac/*/bin/ntfs-3g`

**Drive mounted (SUCCESS in log, eject warning on unplug) but not in the Finder sidebar**
This is classification, not a mount failure: the `-o local` option makes
Finder file macFUSE volumes under **"Hard disks"**, not "External disks" —
and the sidebar's Hard disks category is unticked by default. Tick it in
Finder → Settings → Sidebar → Locations → "Hard disks", or drag the mounted
volume into the sidebar's Favorites once for a persistent pin. (Native NTFS
mounts classify as external, which is why the sidebar entry vanishes the
moment ntfs-3g takes over.)

**Drive not appearing in Finder after SUCCESS in log**
The macFUSE mount exists but Finder hasn't picked it up. Run:
`killall Finder` — Finder will relaunch and discover the volume. Also check
the desktop: Finder remembers a per-volume icon position and can park the
icon somewhere easy to miss.
