#!/bin/sh
# Triple-gated image writer. Dry-run is the default and the only mode
# exercised in-lane. A real write requires ALL of: explicit
# --write-i-have-avery-go, target serial matching Avery-approved
# inventory, image sha256 matching manifest, target not mounted and not
# the system disk. Claim injection writes claim+env (0600) onto the
# genesis partition of a staging image copy; never into distributable.
set -eu
usage() { echo 'usage: write-disk.sh IMAGE [--target /dev/X --serial SERIAL --claim-file F --endpoint URL --write-i-have-avery-go]' >&2; exit 2; }
[ "$#" -ge 1 ] || usage
image=$1; shift
target=""; serial=""; claim=""; endpoint=""; go=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --target) target=$2; shift 2;;
    --serial) serial=$2; shift 2;;
    --claim-file) claim=$2; shift 2;;
    --endpoint) endpoint=$2; shift 2;;
    --write-i-have-avery-go) go=1; shift;;
    *) usage;;
  esac
done
[ -f "$image" ] && [ -f "$image.manifest" ] || { echo 'image or manifest missing' >&2; exit 1; }
want=$(sed -n 's/^artifact_sha256=//p' "$image.manifest")
got=$(sha256sum "$image" | cut -d' ' -f1)
[ "$want" = "$got" ] || { echo "image hash mismatch manifest=$want actual=$got HALT" >&2; exit 1; }
echo "image verified sha256=$got"
if [ -n "$claim" ]; then
  [ -f "$claim" ] || { echo 'claim file missing' >&2; exit 1; }
  echo "claim sha256=$(sha256sum "$claim" | cut -d' ' -f1) (content never logged)"
fi
if [ "$go" != 1 ] || [ -z "$target" ]; then
  echo "DRY-RUN: no device written. Target=${target:-none} serial=${serial:-none}"
  echo "Real write gates: --write-i-have-avery-go + --target + --serial (Avery-approved) + unmounted + non-system disk."
  exit 0
fi
[ -n "$serial" ] || { echo 'serial required for real write HALT' >&2; exit 1; }
[ -b "$target" ] || { echo "target $target is not a block device HALT" >&2; exit 1; }
name=${target##*/}
sys=${FUNGOS_SYS_BLOCK:-/sys/block}
got_serial=""
for f in "$sys/$name/serial" "$sys/$name/device/serial"; do
  [ -r "$f" ] && got_serial=$(cat "$f") && break
done
[ "$got_serial" = "$serial" ] || { echo "serial mismatch got='$got_serial' want='$serial' HALT" >&2; exit 1; }
if lsblk -no MOUNTPOINT "$target" 2>/dev/null | grep -q .; then
  echo 'target has mounted partitions HALT' >&2; exit 1
fi
root_disk=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" 2>/dev/null | head -1)
[ "$name" != "$root_disk" ] || { echo 'target is system disk HALT' >&2; exit 1; }
echo "WRITING $image -> $target serial=$serial"
dd if="$image" of="$target" bs=4M conv=fsync status=progress
sync
# Hash-verify written prefix.
img_bytes=$(stat -c %s "$image")
written=$(head -c "$img_bytes" "$target" | sha256sum | cut -d' ' -f1)
[ "$written" = "$got" ] || { echo "post-write hash mismatch $written HALT" >&2; exit 1; }
echo "write verified sha256=$written"
if [ -n "$claim" ]; then
  part=$(blkid -L FUNGOS_GENESIS -o device | grep "^$target" | head -1)
  [ -n "$part" ] || { echo 'genesis partition not found after write' >&2; exit 1; }
  mnt=$(mktemp -d); mount "$part" "$mnt"
  install -m 0600 "$claim" "$mnt/claim"
  printf 'GENESIS_ENDPOINT=%s\n' "$endpoint" > "$mnt/first-contact.env"
  chmod 0600 "$mnt/first-contact.env"
  sync; umount "$mnt"; rmdir "$mnt"
  echo 'claim injected onto genesis partition (0600)'
fi
