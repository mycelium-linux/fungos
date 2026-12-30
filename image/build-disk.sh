#!/bin/sh
# Preinstalled fungOS disk image builder (bootable-installed, no installer
# interaction). Shell tooling consistent with installer/; runs on bob/boat
# Linux build hosts only. Image contains NO claim, NO secret values, NO
# identity: machine-id empty, SSH host keys absent, genesis partition empty.
# Temp MYC1 claim is injected at write time (write-disk.sh) or PXE-bind.
set -eu
image_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
base_dir="$image_dir/../base"
# shellcheck source=/dev/null
. "$base_dir/config/release.env"
profile=${PROFILE:-inference-node}
case "$profile" in
  inference-node) nvdriver=0; vm=0 ;;
  inference-node-nvdriver) nvdriver=1; vm=0 ;;
  vm-node) nvdriver=0; vm=1 ;;
  *) echo "only inference-node[-nvdriver]|vm-node profiles supported" >&2; exit 2 ;;
esac
# Overlay is profile-owned: inference carries NVIDIA/UMIE config,
# vm-node carries fungos-init seed handling. Shared base overlay first.
if [ "$vm" = 1 ]; then overlay_dir="$image_dir/rootfs-vm"; else overlay_dir="$image_dir/rootfs"; fi
[ "$#" -ge 1 ] && [ "$#" -le 3 ] || { echo 'usage: build-disk.sh NEW_OUTPUT.img [COMPONENT_BUNDLE [VERIFY_MODE]]' >&2; exit 2; }
[ "$(id -u)" = 0 ] || { echo 'root required (mmdebstrap, loop mounts)' >&2; exit 1; }
for tool in mmdebstrap sfdisk mkfs.ext4 mkfs.vfat losetup grub-install sha256sum; do
  command -v "$tool" >/dev/null || { echo "required tool missing: $tool" >&2; exit 1; }
done
output=$(realpath -m "$1")
[ ! -e "$output" ] || { echo "output exists: $output" >&2; exit 1; }
mkdir -p "$(dirname "$output")"
work=$(mktemp -d)
loop=""
cleanup() {
  for m in "$work/mnt/esp" "$work/mnt/genesis" "$work/mnt/vfs" "$work/mnt/root"; do
    mountpoint -q "$m" 2>/dev/null && umount "$m" || true
  done
  [ -n "$loop" ] && losetup -d "$loop" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT HUP INT TERM

# Secret/identity rejection, same guard list as installer/build.sh.
if find "$overlay_dir" \( -name 'ssh_host_*' -o -name '.mycelium' \
     -o -name 'credentials.env' -o -name '.env' -o -name 'claim' \
     -o -name 'first-contact.env' -o -name 'vm-instance.json' \) | grep -q .; then
  echo 'host identity or credential state found in image overlay' >&2; exit 1
fi

runtime_components=absent
if [ "$#" -ge 2 ]; then
  component_tool=${FUNGOS_COMPONENT_TOOL:-"$image_dir/../packages/target/release/component-bundle"}
  [ -x "$component_tool" ] || { echo 'build the Rust component-bundle verifier first' >&2; exit 1; }
  if [ "$vm" = 1 ]; then verify_mode=${3:-verify-vm}; else verify_mode=${3:-verify}; fi
  "$component_tool" "$verify_mode" "$2"
  (cd "$2" && sha256sum -c SHA256SUMS)
  bundle_dir=$(realpath "$2")
  # Label from actual component set, never assumed. Partial bundles are
  # labelled partial; mycelium absent => no fleet runtime claim.
  names=$(cut -f1 "$bundle_dir/components.tsv" | grep -v '^#' | sort | paste -sd, -)
  case "$names" in
    geode-client) runtime_components=geode-client-only-partial ;;
    geode-client,mycelium)
      if [ "$vm" = 1 ]; then runtime_components=vm-mycelium-geode;
      else runtime_components=inference-mycelium-geode; fi ;;
    geode-client,mycelium,nvdriver-modules) runtime_components=inference-mycelium-geode-nvdriver ;;
    nvdriver-modules) runtime_components=nvdriver-modules-only-partial ;;
    mycelium,unibus-core) runtime_components=owner-debs ;;
    *) runtime_components="partial:$names" ;;
  esac
fi
# nvdriver variant is meaningless (and its opt-in entry unbootable as
# labelled) without the gated modules; stock profile must never carry
# them. Fail before building rather than ship a mislabelled image.
if [ "$nvdriver" = 1 ]; then
  case ",${names:-}," in
    *,nvdriver-modules,*) ;;
    *) echo 'PROFILE=inference-node-nvdriver requires a component bundle containing nvdriver-modules (verify-inference-nvdriver[-qualification])' >&2; exit 1 ;;
  esac
else
  case ",${names:-}," in
    *,nvdriver-modules,*) echo 'nvdriver-modules bundle requires PROFILE=inference-node-nvdriver' >&2; exit 1 ;;
  esac
fi

"$base_dir/scripts/resolve-packages.sh" "$base_dir/profiles/$profile.capabilities" > "$work/packages"
packages=$(paste -sd, "$work/packages")
# Inference profile needs contrib/non-free/non-free-firmware (NVIDIA).
# vm-node is main-only (virtio kernel drivers, qemu-guest-agent).
if [ "$vm" = 1 ]; then components='main';
else components='main contrib non-free non-free-firmware'; fi
mirror="deb [check-valid-until=no] https://snapshot.debian.org/archive/debian/$DEBIAN_SNAPSHOT $DEBIAN_SUITE $components"
updates="deb [check-valid-until=no] https://snapshot.debian.org/archive/debian/$DEBIAN_SNAPSHOT $DEBIAN_SUITE-updates $components"
security="deb [check-valid-until=no] https://snapshot.debian.org/archive/debian-security/$DEBIAN_SNAPSHOT $DEBIAN_SUITE-security $components"
rootfs="$work/rootfs"
mmdebstrap --skip=cleanup/apt/lists --variant=minbase \
  --keyring=/usr/share/keyrings/debian-archive-keyring.gpg \
  --architectures=amd64 --include="$packages" \
  --aptopt='Acquire::Languages "none"' \
  --aptopt='APT::Install-Recommends "false"' \
  --aptopt='APT::Install-Suggests "false"' \
  --dpkgopt='path-exclude=/usr/share/doc/*' \
  --dpkgopt='path-include=/usr/share/doc/*/copyright' \
  --dpkgopt='path-exclude=/usr/share/man/*' \
  --dpkgopt='path-exclude=/usr/share/locale/*' \
  "$DEBIAN_SUITE" "$rootfs" "$mirror" "$updates" "$security"

if [ "$vm" = 0 ]; then
# NVIDIA 580 + CUDA 12.9 from NVIDIA debian12 repo (only 580 source;
# debian13 repo starts at 590 which drops Pascal). Exact version pins +
# keyring sha256; apt pin file in overlay forbids >580 / CUDA13.
# SHA1-signed repo: trixie apt rejects SHA1 by default, so allow-insecure
# scoped to this source only + exact pins + builder ceiling assertion.
# Residual risk recorded in nvidia580 receipts; do not widen.
nv_keyring_sha=e7f219eab6fe4819cdb5c15b98233dc3420302d9c00883219cd3d896857cf48d
curl -fsSL https://developer.download.nvidia.com/compute/cuda/repos/debian12/x86_64/cuda-keyring_1.1-1_all.deb -o "$work/cuda-keyring.deb"
echo "$nv_keyring_sha  $work/cuda-keyring.deb" | sha256sum -c -
dpkg-deb -x "$work/cuda-keyring.deb" "$work/keyring"
install -m0644 "$work/keyring/usr/share/keyrings/cuda-archive-keyring.gpg" "$rootfs/usr/share/keyrings/cuda-archive-keyring.gpg"
mkdir -p "$rootfs/etc/apt/sources.list.d" "$rootfs/etc/apt/preferences.d"
cp "$image_dir/rootfs/etc/apt/preferences.d/fungos-inference-pin" "$rootfs/etc/apt/preferences.d/fungos-inference-pin"
echo 'deb [signed-by=/usr/share/keyrings/cuda-archive-keyring.gpg allow-insecure=yes] https://developer.download.nvidia.com/compute/cuda/repos/debian12/x86_64/ /' > "$rootfs/etc/apt/sources.list.d/cuda-debian12.list"
# Debian snapshot sources for deps during stage2 (removed lists after).
cat > "$rootfs/etc/apt/sources.list" <<EOF2
$mirror
$updates
$security
EOF2
rm -f "$rootfs/etc/resolv.conf"; cp /etc/resolv.conf "$rootfs/etc/resolv.conf" 2>/dev/null || echo 'nameserver 1.1.1.1' > "$rootfs/etc/resolv.conf"
chroot "$rootfs" apt-get update -o Acquire::AllowInsecureRepositories=true
DEBIAN_FRONTEND=noninteractive chroot "$rootfs" apt-get install -y --no-install-recommends --allow-unauthenticated \
  nvidia-driver-pinning-580=580-5 \
  cuda-drivers-580=580.196.11-1 \
  cuda-cudart-12-9=12.9.79-1 \
  cuda-nvrtc-12-9=12.9.86-1 \
  cuda-nvcc-12-9=12.9.86-1 \
  libcublas-12-9=12.9.2.10-1
chroot "$rootfs" apt-get clean
# DKMS MOK private key must never ship in distributable image (SB-off).
rm -f "$rootfs/var/lib/dkms/mok.key" "$rootfs/var/lib/dkms/mok.pub"
rm -f "$rootfs/etc/apt/sources.list"
fi

if [ -n "${bundle_dir:-}" ]; then
  # Actually install verified bundle .debs into rootfs (not just verify).
  while IFS="$(printf '\t')" read -r name version architecture digest file source revision license ownership; do
    case "$name" in ''|'#'*) continue ;; esac
    [ "$architecture" = amd64 ] || { echo "bundle component $name not amd64" >&2; exit 1; }
    dpkg --root="$rootfs" --force-depends -i "$bundle_dir/$file"
  done < "$bundle_dir/components.tsv"
  chroot "$rootfs" systemd-sysusers 2>/dev/null || true
  # Enable units shipped by bundle components.
  for unit in geode-client mycelium unibus-core; do
    if [ -f "$rootfs/usr/lib/systemd/system/$unit.service" ]; then
      mkdir -p "$rootfs/etc/systemd/system/multi-user.target.wants"
      ln -sfn "/usr/lib/systemd/system/$unit.service" \
        "$rootfs/etc/systemd/system/multi-user.target.wants/$unit.service"
    fi
  done
  mkdir -p "$rootfs/usr/share/fungos"
  cp "$bundle_dir/components.tsv" "$rootfs/usr/share/fungos/components.tsv"
fi
if [ "$nvdriver" = 1 ]; then
  # Gate contract re-asserted in the assembled rootfs: prebuilt module +
  # Pascal firmware pack present, auto-tune never enabled (upstream
  # AUTO_TUNE=0 posture; marginal-card panic/reset warning in audit).
  find "$rootfs/usr/lib/modules" -name 'nvidia_rs.ko*' 2>/dev/null | grep -q . \
    || { echo 'nvidia_rs.ko absent from rootfs' >&2; exit 1; }
  find "$rootfs" -name 'gp10x.fw' | grep -q . \
    || { echo 'gp10x.fw firmware pack absent from rootfs' >&2; exit 1; }
  if find "$rootfs/etc/systemd/system" \( -name '*auto*tune*' -o -name '*autotune*' \) | grep -q .; then
    echo 'nvdriver auto-tune unit enabled; forbidden in fungOS profile' >&2; exit 1
  fi
  # Bundle .debs ship no maintainer scripts (gate), so depmod is ours.
  command -v depmod >/dev/null || { echo 'required tool missing: depmod' >&2; exit 1; }
  rootfs_kver=$(ls "$rootfs/boot" | sed -n 's/^vmlinuz-//p' | head -1)
  [ -n "$rootfs_kver" ] || { echo 'kernel image absent from rootfs' >&2; exit 1; }
  depmod -b "$rootfs" "$rootfs_kver"
  # Load gating is per-boot-entry kernel cmdline only (see grub.cfg):
  # a global modprobe blacklist here would break the other entry.
  # No module options line: upstream auto-tune param name unconfirmed,
  # and an unknown option can fail module load; disabled by not
  # enabling any auto-tune service instead.
  mkdir -p "$rootfs/etc/modprobe.d"
  cat > "$rootfs/etc/modprobe.d/fungos-nvdriver.conf" <<'NVCONF'
# nvdriver (nvidia_rs) load gating is per GRUB entry via kernel cmdline:
# stock entry blacklists nvidia_rs; nvdriver entry blacklists the stock
# nvidia stack and loads nvidia_rs via modules-load=. Nothing here may
# blacklist either stack globally. Auto-tune stays disabled.
NVCONF
fi
chroot "$rootfs" dpkg-query -W -f='${binary:Package}\t${Version}\t${source:Package}\t${source:Version}\t${Architecture}\n' \
  | LC_ALL=C sort > "$output.installed.tsv"
[ -s "$output.installed.tsv" ] || { echo 'installed inventory empty' >&2; exit 1; }
driver_version=$(awk -F'\t' '$1=="nvidia-driver"{print $2}' "$output.installed.tsv")
cuda_version=$(awk -F'\t' '$1=="cuda-cudart-12-9"{print $2}' "$output.installed.tsv")
kernel_version=$(awk -F'\t' '$1=="linux-image-amd64"{print $2}' "$output.installed.tsv")
if [ "$vm" = 1 ]; then
  [ -z "$driver_version" ] || { echo 'vm-node must not carry NVIDIA driver' >&2; exit 1; }
  for b in qemu-ga python3; do [ -x "$rootfs/usr/bin/$b" ] || [ -x "$rootfs/usr/sbin/$b" ] || { echo "$b absent" >&2; exit 1; }; done
else
[ -n "$driver_version" ] || { echo 'nvidia-driver absent from image' >&2; exit 1; }
case "$driver_version" in 580.*) ;; *) echo "driver $driver_version is not pinned 580 branch" >&2; exit 1;; esac
case "$cuda_version" in 12.9.*) ;; *) echo "CUDA $cuda_version is not pinned 12.9" >&2; exit 1;; esac
if awk -F'\t' '$2 ~ /^(58[1-9]|59[0-9]|6[0-9][0-9])\./ && $1 ~ /^(nvidia|libcuda|libnvidia)/{f=1} END{exit !f}' "$output.installed.tsv"; then
  echo 'installed set crosses Pascal driver ceiling' >&2; exit 1; fi
for b in nvidia-smi; do [ -x "$rootfs/usr/bin/$b" ] || { echo "$b absent" >&2; exit 1; }; done
ls "$rootfs"/usr/lib/x86_64-linux-gnu/libcuda.so* >/dev/null 2>&1 || ls "$rootfs"/usr/local/cuda-12.9/lib64/libcudart.so* >/dev/null 2>&1 || { echo 'libcuda/libcudart absent' >&2; exit 1; }
fi

# Overlays: shared base rootfs first, then image overlay.
sh "$base_dir/scripts/apply-overlay.sh" "$base_dir/rootfs" "$rootfs"
sh "$base_dir/scripts/apply-overlay.sh" "$overlay_dir" "$rootfs"
chmod 0755 "$rootfs/usr/libexec/fungos-first-contact" \
  "$rootfs/usr/libexec/fungos-verify-update"
if [ "$vm" = 1 ]; then
  chmod 0755 "$rootfs/usr/libexec/fungos-init" "$rootfs/usr/lib/fungos/genesis-adapter.py"
  # virtio drivers must be in initrd for virtio-blk root on cloud/QEMU.
  chroot "$rootfs" update-initramfs -u >/dev/null 2>&1 || { echo 'update-initramfs failed' >&2; exit 1; }
else
  chmod 0755 "$rootfs/usr/libexec/fungos-genesis-firstboot"
fi
# Overlay files ship 0660 in repo; daemons run as non-root users
# (systemd-network) must read their config. Normalize config trees.
find "$rootfs/etc/fungos" "$rootfs/etc/apt/preferences.d" "$rootfs/etc/modprobe.d" \
  "$rootfs/etc/sysctl.d" "$rootfs/etc/systemd" "$rootfs/etc/ssh/sshd_config.d" \
  "$rootfs/usr/lib/systemd/system" -type f -exec chmod 0644 {} + 2>/dev/null || true
find "$rootfs/etc/systemd" -type d -exec chmod 0755 {} + 2>/dev/null || true
mkdir -p "$rootfs/var/log/journal"
mkdir -p "$rootfs/etc/systemd/system/multi-user.target.wants" \
  "$rootfs/etc/systemd/system/network-online.target.wants" \
  "$rootfs/usr/lib/fungos/first-contact.d" \
  "$rootfs/var/cache/fungos-vfs" "$rootfs/boot/efi"
ln -sfn /run/systemd/resolve/stub-resolv.conf "$rootfs/etc/resolv.conf"
if [ "$vm" = 1 ]; then units="systemd-networkd systemd-resolved ssh fungos-first-contact fungos-init qemu-guest-agent";
else units="systemd-networkd systemd-resolved ssh fungos-first-contact fungos-genesis-firstboot fungos-umie"; fi
for unit in $units; do
  ln -sfn "/usr/lib/systemd/system/$unit.service" \
    "$rootfs/etc/systemd/system/multi-user.target.wants/$unit.service"
done
ln -sfn /usr/lib/systemd/system/systemd-networkd-wait-online.service \
  "$rootfs/etc/systemd/system/network-online.target.wants/systemd-networkd-wait-online.service"
echo fungos-node > "$rootfs/etc/hostname"
cat > "$rootfs/etc/fstab" <<'EOF'
LABEL=FUNGOS_ROOT / ext4 defaults,noatime 0 1
LABEL=FUNGOS_ESP /boot/efi vfat umask=0077 0 2
LABEL=FUNGOS_VFS /var/cache/fungos-vfs ext4 defaults,noatime 0 2
EOF
# Identity absent: generated first boot.
find "$rootfs/etc/ssh" -maxdepth 1 -name 'ssh_host_*' -delete
find "$rootfs/var/log" -type f -exec truncate -s 0 {} + 2>/dev/null || true
find "$rootfs/var/lib/apt/lists" -mindepth 1 -delete
: > "$rootfs/etc/machine-id"
rm -f "$rootfs/var/lib/dbus/machine-id"
if find "$rootfs" \( -name 'ssh_host_*_key' -o -name 'claim' -o -name 'credentials.env' -o -name 'mok.key' \) | grep -q .; then
  echo 'secret/identity material in built rootfs' >&2; exit 1
fi
[ ! -s "$rootfs/etc/machine-id" ] || { echo 'machine-id baked in' >&2; exit 1; }

# GPT: bios_grub 1M, ESP 512M, root (10G inference 580+CUDA12.9 /
# 6G vm-node), VFS 2G (grows first boot), genesis 64M.
if [ "$vm" = 1 ]; then
  truncate -s 8960M "$output"
  root_sectors=12582912; vfs_start=13635584; genesis_start=17829888
else
  truncate -s 13056M "$output"
  root_sectors=20971520; vfs_start=22024192; genesis_start=26218496
fi
sfdisk "$output" <<EOF
label: gpt
unit: sectors
start=2048, size=2048, type=21686148-6449-6E6F-744E-656564454649, name="bios_grub"
start=4096, size=1048576, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="esp"
start=1052672, size=$root_sectors, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="root"
start=$vfs_start, size=4194304, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="vfs-cache"
start=$genesis_start, size=131072, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="genesis"
EOF
loop=$(losetup --find --show --partscan "$output")
partprobe "$loop" 2>/dev/null || true
udevadm settle 2>/dev/null || true
i=0; while [ ! -b "${loop}p5" ] && [ $i -lt 20 ]; do sleep 0.5; i=$((i+1)); done
[ -b "${loop}p5" ] || { echo "loop partitions did not appear for $loop" >&2; exit 1; }
mkfs.vfat -F 32 -n FUNGOS_ESP "${loop}p2" >/dev/null
mkfs.ext4 -q -L FUNGOS_ROOT "${loop}p3"
mkfs.ext4 -q -L FUNGOS_VFS "${loop}p4"
mkfs.ext4 -q -L FUNGOS_GENESIS "${loop}p5"
mkdir -p "$work/mnt/root" "$work/mnt/esp" "$work/mnt/vfs" "$work/mnt/genesis"
mount "${loop}p3" "$work/mnt/root"
mount "${loop}p2" "$work/mnt/esp"
mount "${loop}p4" "$work/mnt/vfs"
mount "${loop}p5" "$work/mnt/genesis"
cp -a "$rootfs/." "$work/mnt/root/"
mkdir -p "$work/mnt/root/boot/efi"
# Genesis partition ships empty except a non-secret README.
cat > "$work/mnt/genesis/README.txt" <<'EOF'
Claim + first-contact.env are injected at write/PXE-bind time only.
This partition is empty in the distributable image by design.
EOF
chmod 0644 "$work/mnt/genesis/README.txt"

kver=$(ls "$work/mnt/root/boot" | sed -n 's/^vmlinuz-//p' | head -1)
[ -n "$kver" ] || { echo 'kernel image absent' >&2; exit 1; }
mkdir -p "$work/mnt/root/boot/grub"
if [ "$nvdriver" = 1 ]; then
  # Dual entry, stock default. nvdriver is one-shot: grub-reboot sets
  # next_entry in grubenv; it is consumed and cleared below before any
  # kernel loads, so a hang or power cycle returns to the stock entry.
  # Never grub-set-default the nvdriver entry.
  command -v grub-editenv >/dev/null || { echo 'required tool missing: grub-editenv' >&2; exit 1; }
  grub-editenv "$work/mnt/root/boot/grub/grubenv" create
  cat > "$work/mnt/root/boot/grub/grub.cfg" <<EOF
set timeout=5
set default=0
set fallback=0
insmod part_gpt
insmod ext2
search --no-floppy --label FUNGOS_ROOT --set=root
load_env
if [ -n "\$next_entry" ]; then
  set default="\$next_entry"
  set next_entry=
  save_env next_entry
fi
menuentry "fungOS inference-node (stock NVIDIA 580, default)" {
  linux /boot/vmlinuz-$kver root=LABEL=FUNGOS_ROOT ro console=tty0 console=ttyS0,115200n8 modprobe.blacklist=nouveau,nvidia_rs systemd.show_status=1
  initrd /boot/initrd.img-$kver
}
menuentry "fungOS inference-node (nvdriver opt-in, one-shot)" {
  linux /boot/vmlinuz-$kver root=LABEL=FUNGOS_ROOT ro console=tty0 console=ttyS0,115200n8 modprobe.blacklist=nouveau,nvidia,nvidia_modeset,nvidia_drm,nvidia_uvm fungos.gpu=nvdriver modules-load=nvidia_rs systemd.show_status=1
  initrd /boot/initrd.img-$kver
}
menuentry "fungOS inference-node (recovery serial)" {
  linux /boot/vmlinuz-$kver root=LABEL=FUNGOS_ROOT ro console=ttyS0,115200n8 modprobe.blacklist=nouveau systemd.unit=rescue.target
  initrd /boot/initrd.img-$kver
}
EOF
else
cat > "$work/mnt/root/boot/grub/grub.cfg" <<EOF
set timeout=2
set default=0
insmod part_gpt
insmod ext2
search --no-floppy --label FUNGOS_ROOT --set=root
menuentry "fungOS $profile" {
  linux /boot/vmlinuz-$kver root=LABEL=FUNGOS_ROOT ro console=tty0 console=ttyS0,115200n8 systemd.show_status=1
  initrd /boot/initrd.img-$kver
}
menuentry "fungOS $profile (recovery serial)" {
  linux /boot/vmlinuz-$kver root=LABEL=FUNGOS_ROOT ro console=ttyS0,115200n8 systemd.unit=rescue.target
  initrd /boot/initrd.img-$kver
}
EOF
fi
# UEFI removable-media boot (SB-off default; shim copied when present).
grub-install --target=x86_64-efi --efi-directory="$work/mnt/esp" \
  --boot-directory="$work/mnt/root/boot" --removable --no-nvram \
  --modules="part_gpt ext2 fat search" >/dev/null
if [ -f "$work/mnt/root/usr/lib/shim/shimx64.efi.signed" ]; then
  cp "$work/mnt/root/usr/lib/shim/shimx64.efi.signed" "$work/mnt/esp/EFI/BOOT/BOOTX64.EFI"
  cp "$work/mnt/root/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed" \
     "$work/mnt/esp/EFI/BOOT/grubx64.efi" 2>/dev/null || true
fi
# Signed Debian grub reads EFI/debian/grub.cfg (and /boot/grub on ESP),
# not only EFI/BOOT/grub.cfg — install the search stub in all three.
for d in "$work/mnt/esp/EFI/debian" "$work/mnt/esp/boot/grub"; do
  mkdir -p "$d"
  cat > "$d/grub.cfg" <<'STUB'
search --no-floppy --label FUNGOS_ROOT --set=root
set prefix=($root)/boot/grub
configfile $prefix/grub.cfg
STUB
done
cp "$work/mnt/esp/EFI/debian/grub.cfg" "$work/mnt/esp/EFI/BOOT/grub.cfg"
# BIOS boot via bios_grub partition.
grub-install --target=i386-pc --boot-directory="$work/mnt/root/boot" \
  --modules="part_gpt ext2 biosdisk search" "$loop" >/dev/null
sync
umount "$work/mnt/genesis" "$work/mnt/vfs" "$work/mnt/esp" "$work/mnt/root"
losetup -d "$loop"; loop=""

source_commit=${SOURCE_COMMIT:-$(git -C "$image_dir" rev-parse HEAD 2>/dev/null || echo unknown)}
{
  echo "profile=$profile"
  echo "runtime_components=$runtime_components"
  echo "debian_suite=$DEBIAN_SUITE"
  echo "debian_snapshot=$DEBIAN_SNAPSHOT"
  echo "snapshot_note=pinned; refresh+requalify owed before production"
  echo "kernel=$kver"
  if [ "$vm" = 1 ]; then
    echo "seed=nocloud-cidata+configdrive-config-2 fungos-init"
    echo "formats=raw+qcow2-compressed-via-build-vm.sh"
    echo "clone_safe=machine-id+ssh-host-keys+mycelium-identity-absent-per-instance-seed"
  else
    echo "nvidia_driver=$driver_version"
    echo "cuda_runtime=$cuda_version"
    echo "pascal_ceiling=driver<=580 cuda<13"
    echo "nvidia_repo=debian12-pinned-580.196.11-cuda12.9-keyring-sha256-e7f219ea"
  fi
  echo "secure_boot=off-default shim-present-unproven"
  echo "identity=absent-generated-first-boot"
  echo "claim=absent-injected-at-write-time"
  echo "source_commit=$source_commit"
  echo "artifact=$(basename "$output")"
  echo "artifact_sha256=$(sha256sum "$output" | cut -d' ' -f1)"
  echo "installed_sha256=$(sha256sum "$output.installed.tsv" | cut -d' ' -f1)"
  if [ "$nvdriver" = 1 ]; then
    echo "gpu_default=stock-nvidia-580.196.11-blacklist-nvidia_rs"
    echo "gpu_optin=nvdriver-nvidia_rs-blacklist-stock-stack-fungos.gpu=nvdriver-modules-load=nvidia_rs"
    echo "gpu_optin_semantics=one-shot-grubenv-next_entry-consumed-before-kernel-load-hang-or-power-cycle-returns-to-stock"
    echo "nvdriver_firmware=gp10x.fw-extracted-from-stock-580.178.04"
    echo "mixed_userspace_risk=userspace-580.196.11+firmware-580.178.04-unproven-on-GP104-field-evidence-other-cards-only"
    echo "nvdriver_auto_tune=disabled-no-service-enabled"
  fi
} > "$output.manifest"
sha256sum "$output" > "$output.sha256"
echo "built $output profile=$profile driver=${driver_version:-none} cuda=${cuda_version:-none} kernel=$kver"
