#!/bin/sh
# fungOS vm-node image: qcow2 (compressed, primary) + raw.
# Wraps build-disk.sh PROFILE=vm-node; no forked builder.
set -eu
image_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
[ "$#" -ge 1 ] && [ "$#" -le 2 ] || {
  echo 'usage: build-vm.sh NEW_OUTPUT.qcow2 [COMPONENT_BUNDLE]' >&2; exit 2; }
command -v qemu-img >/dev/null || { echo 'required tool missing: qemu-img' >&2; exit 1; }
qcow2=$(realpath -m "$1")
case "$qcow2" in *.qcow2) ;; *) echo 'output must end .qcow2' >&2; exit 2 ;; esac
[ ! -e "$qcow2" ] || { echo "output exists: $qcow2" >&2; exit 1; }
raw="${qcow2%.qcow2}.raw"
[ ! -e "$raw" ] || { echo "raw output exists: $raw" >&2; exit 1; }
mkdir -p "$(dirname "$qcow2")"
if [ "$#" -eq 2 ]; then
  PROFILE=vm-node sh "$image_dir/build-disk.sh" "$raw" "$2" verify-vm
else
  PROFILE=vm-node sh "$image_dir/build-disk.sh" "$raw"
fi
qemu-img convert -c -O qcow2 "$raw" "$qcow2"
qemu-img check "$qcow2" >/dev/null
cp "$raw.manifest" "$qcow2.manifest"
{
  echo "qcow2_artifact=$(basename "$qcow2")"
  echo "qcow2_sha256=$(sha256sum "$qcow2" | cut -d' ' -f1)"
  echo "raw_artifact=$(basename "$raw")"
} >> "$qcow2.manifest"
sha256sum "$qcow2" > "$qcow2.sha256"
echo "built $qcow2 (+ raw $raw)"
