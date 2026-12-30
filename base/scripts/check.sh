#!/bin/sh
set -eu

base_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=/dev/null
. "$base_dir/config/release.env"
packages=$($base_dir/scripts/resolve-packages.sh)
[ -n "$packages" ] || { echo "resolved package set is empty" >&2; exit 1; }
[ "$packages" = "$(printf '%s\n' "$packages" | LC_ALL=C sort -u)" ] || {
  echo "package resolution is not deterministic" >&2; exit 1;
}

for arch in amd64 arm64; do
  case "$arch" in amd64|arm64) :;; *) exit 1;; esac
done

case "$DEBIAN_SUITE" in *[!a-z0-9-]*|'') echo "invalid Debian suite" >&2; exit 1;; esac
case "$DEBIAN_SNAPSHOT" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z) :;;
  *) echo "invalid Debian snapshot timestamp" >&2; exit 1;;
esac
case "$SOURCE_DATE_EPOCH" in *[!0-9]*|'') echo "invalid SOURCE_DATE_EPOCH" >&2; exit 1;; esac

while IFS= read -r package; do
  case "$package" in *[!a-z0-9+.-]*|'') echo "invalid package name: $package" >&2; exit 1;; esac
done <<EOF
$packages
EOF

for required in ca-certificates systemd systemd-sysv iproute2 kmod systemd-resolved udev openssh-server; do
  printf '%s\n' "$packages" | grep -Fx "$required" >/dev/null || {
    echo "missing required package: $required" >&2; exit 1;
  }
done

headless=$("$base_dir/scripts/resolve-packages.sh" "$base_dir/profiles/headless-edge.capabilities")
cloud=$("$base_dir/scripts/resolve-packages.sh" "$base_dir/profiles/cloud.capabilities")
for required in cpio curl dnsmasq-base dnsmasq-utils e2fsprogs iptables procps sudo; do
  printf '%s\n' "$cloud" | grep -Fx "$required" >/dev/null || {
    echo "cloud missing workload runtime: $required" >&2; exit 1;
  }
done
for package in $packages; do
  printf '%s\n' "$cloud" | grep -Fx "$package" >/dev/null || {
    echo "cloud failed to inherit base package: $package" >&2; exit 1;
  }
done
if printf '%s\n' "$cloud" | grep -E '^(libgbm1|libwayland-server0|mesa-vulkan-drivers|weston|xserver-xorg-core)$' >/dev/null; then
  echo "cloud includes display dependencies" >&2; exit 1
fi
edge=$("$base_dir/scripts/resolve-packages.sh" "$base_dir/profiles/edge.capabilities")
tooling=$("$base_dir/scripts/resolve-packages.sh" "$base_dir/profiles/edge.capabilities" "$base_dir/../tooling/shroudoci.capabilities")
for required in cpio skopeo squashfs-tools sudo umoci; do
  printf '%s\n' "$tooling" | grep -Fx "$required" >/dev/null || {
    echo "tooling missing converter dependency: $required" >&2; exit 1;
  }
done
for unchanged in "$packages" "$edge" "$headless"; do
  if printf '%s\n' "$unchanged" | grep -E '^(skopeo|umoci|squashfs-tools)$' >/dev/null; then
    echo "conversion tooling leaked into a default profile" >&2; exit 1
  fi
done
for inherited in $edge; do
  printf '%s\n' "$tooling" | grep -Fx "$inherited" >/dev/null || exit 1
done
if "$base_dir/scripts/resolve-packages.sh" "$base_dir/profiles/base.capabilities" "$base_dir/../tooling/does-not-exist" >/dev/null 2>&1; then
  echo "missing overlay was silently accepted" >&2; exit 1
fi
for forbidden in weston xserver-xorg-core sway; do
  if printf '%s\n' "$edge" "$headless" | grep -Fx "$forbidden" >/dev/null; then
    echo "unexpected external compositor: $forbidden" >&2; exit 1
  fi
done
if printf '%s\n' "$headless" | grep -E '^(mesa-vulkan-drivers|libwayland-server0|libgbm1)$' >/dev/null; then
  echo "headless-edge includes display dependencies" >&2; exit 1
fi
for required in libgbm1 libwayland-server0 mesa-vulkan-drivers; do
  printf '%s\n' "$edge" | grep -Fx "$required" >/dev/null || {
    echo "edge missing compositor runtime: $required" >&2; exit 1;
  }
done

for init_file in "$base_dir"/profiles/*.init; do
  [ -f "$init_file" ] || continue
  name=$(basename "$init_file" .init)
  init=$(tr -d '[:space:]' < "$init_file")
  init_packages=$("$base_dir/scripts/resolve-packages.sh" "$base_dir/profiles/$name.capabilities")
  case "$init" in
    systemd)
      printf '%s\n' "$init_packages" | grep -Fx systemd-sysv >/dev/null || {
        echo "$name: systemd profile without systemd-sysv" >&2; exit 1; }
      ;;
    runit)
      printf '%s\n' "$init_packages" | grep -Fx runit-init >/dev/null || {
        echo "$name: runit profile without runit-init" >&2; exit 1; }
      if printf '%s\n' "$init_packages" | grep -q '^systemd'; then
        echo "$name: runit profile pulls systemd packages" >&2; exit 1
      fi
      ;;
    *) echo "$name: unknown init: $init" >&2; exit 1;;
  esac
done

cat_s22=$("$base_dir/scripts/resolve-packages.sh" "$base_dir/profiles/cat-s22.capabilities")
for required in alsa-ucm-conf bluez dbus iw libqrtr1 openssh-server pipewire qrtr-tools rmtfs wireplumber wireless-regdb wpasupplicant; do
  printf '%s\n' "$cat_s22" | grep -Fx "$required" >/dev/null || {
    echo "cat-s22 missing device package: $required" >&2; exit 1; }
done

service_scripts=
for candidate in "$base_dir"/rootfs-*/etc/sv/*/run; do
  [ -f "$candidate" ] || continue
  service_scripts="$service_scripts $candidate"
done

set -- "$base_dir"/scripts/*.sh "$base_dir"/rootfs/usr/libexec/fungos-*
# Service paths are repository-owned and contain no whitespace.
# shellcheck disable=SC2086
set -- "$@" $service_scripts
inference=$("$base_dir/scripts/resolve-packages.sh" "$base_dir/profiles/inference-node.capabilities")
# NVIDIA driver/CUDA are not apt-capability packages: image/build-disk.sh
# installs exact 580.196.11/CUDA 12.9 pins from the NVIDIA debian12 repo
# and asserts the Pascal ceiling there. Capability set is kernel/boot/tools.
for required in linux-image-amd64 linux-headers-amd64 shim-signed dkms pciutils; do
  printf '%s\n' "$inference" | grep -Fx "$required" >/dev/null || {
    echo "inference-node missing: $required" >&2; exit 1; }
done
for inherited in $headless; do
  printf '%s\n' "$inference" | grep -Fx "$inherited" >/dev/null || {
    echo "inference-node failed to inherit headless-edge package: $inherited" >&2; exit 1; }
done
if printf '%s\n' "$inference" | grep -E '^(mesa-vulkan-drivers|libwayland-server0|weston)$' >/dev/null; then
  echo "inference-node includes display dependencies" >&2; exit 1
fi
# vm-node: virtio guest + seed first boot, no NVIDIA/display.
vmnode=$("$base_dir/scripts/resolve-packages.sh" "$base_dir/profiles/vm-node.capabilities")
for required in linux-image-amd64 qemu-guest-agent python3 cloud-guest-utils shim-signed; do
  printf '%s\n' "$vmnode" | grep -Fx "$required" >/dev/null || {
    echo "vm-node missing: $required" >&2; exit 1; }
done
for inherited in $headless; do
  printf '%s\n' "$vmnode" | grep -Fx "$inherited" >/dev/null || {
    echo "vm-node failed to inherit headless-edge package: $inherited" >&2; exit 1; }
done
if printf '%s\n' "$vmnode" | grep -E '^(nvidia-driver|dkms|linux-headers-amd64|mesa-vulkan-drivers|weston|cloud-init)$' >/dev/null; then
  echo "vm-node includes NVIDIA/display/cloud-init dependencies" >&2; exit 1
fi
# nvdriver variant: same apt package set as inference-node (module swap
# is bundle + boot-entry only), inherited via @inference-node, no fork.
nvdriver=$("$base_dir/scripts/resolve-packages.sh" "$base_dir/profiles/inference-node-nvdriver.capabilities")
[ "$nvdriver" = "$inference" ] || {
  echo "inference-node-nvdriver package set diverges from inference-node" >&2; exit 1; }
if command -v shellcheck >/dev/null; then
  shellcheck "$@"
else
  echo "warning: shellcheck not installed; syntax checks only" >&2
  for script in "$@"; do sh -n "$script"; done
fi
echo "fungOS base declarations validated"
