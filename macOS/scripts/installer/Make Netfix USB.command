#!/bin/bash
# Make Netfix USB: erases a USB drive you choose (after you type ERASE) and puts Netfix on it, ready to use on any
# Mac. Everything on that drive is deleted. Only USB and other external drives are offered; this Mac's own disk
# never is. Needs Netfix.app next to this file (or NETFIX_APP=/path/to/Netfix.app).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
app="${NETFIX_APP:-$here/Netfix.app}"
[ -d "$app" ] || { echo "Netfix.app isn't next to this file. Put them in the same folder, then try again."; exit 1; }

# External, physical drives only (a test can pass NETFIX_USB_DISK=diskN to use a disk image instead).
if [ -n "${NETFIX_USB_DISK:-}" ]; then
  disks=("$NETFIX_USB_DISK")
else
  disks=($(diskutil list external physical | awk '/^\/dev\/disk/ {sub("/dev/","",$1); print $1}'))
fi
[ ${#disks[@]} -gt 0 ] || { echo "No USB drive found. Plug one in, then try again."; exit 1; }

echo "USB drives:"
i=1
for d in "${disks[@]}"; do
  name=$(diskutil info "$d" | awk -F': *' '/Media Name/ {print $2; exit}')
  size=$(diskutil info "$d" | awk -F': *' '/Disk Size/ {print $2; exit}' | cut -d'(' -f1)
  volumes=$(diskutil list "$d" | awk 'NR>3 && $NF ~ /^disk/ {for (i=3;i<NF-2;i++) printf "%s ", $i; print ""}' | sed 's/ *$//' | paste -sd, -)
  echo "  $i) $name, $size${volumes:+ (has: $volumes)}"
  i=$((i+1))
done
read -r -p "Number of the drive to erase: " pick
[[ "$pick" =~ ^[0-9]+$ ]] && [ "$pick" -ge 1 ] && [ "$pick" -le ${#disks[@]} ] || { echo "Cancelled."; exit 1; }
disk="${disks[$((pick-1))]}"
echo
echo "Everything on this drive will be deleted:"
diskutil list "$disk" | sed 's/^/  /'
read -r -p "Type ERASE to erase it and put Netfix on it: " answer
[ "$answer" = "ERASE" ] || { echo "Cancelled. Nothing was changed."; exit 1; }

# Mac format (APFS), named Netfix. Antivirus often scans a drive that was just plugged in, which
# stops macOS from unmounting it: force the unmount and try a few times.
erased=no
for attempt in 1 2 3; do
  diskutil unmountDisk force "$disk" >/dev/null 2>&1 || true
  if diskutil eraseDisk APFS Netfix GPT "$disk"; then erased=yes; break; fi
  echo "The drive is busy (often antivirus checking it). Trying again in 5 seconds…"
  sleep 5
done
[ "$erased" = yes ] || { echo "Couldn't erase the drive because something is still using it. Wait a minute, then try again."; exit 1; }
volume=$(diskutil info "${disk}s2" 2>/dev/null | awk -F': *' '/Mount Point/ {print $2; exit}')
[ -n "$volume" ] || volume=$(diskutil list "$disk" | awk '/APFS Volume Netfix/ {print "/Volumes/Netfix"; exit}')
[ -d "$volume" ] || volume=/Volumes/Netfix

ditto "$app" "$volume/Netfix.app"
echo
echo "Done: Netfix is on the USB drive \"Netfix\". Open it from there on any Mac."
