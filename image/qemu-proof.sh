#!/bin/sh
# QEMU proof of exact disk-image bytes: disk-only boot (UEFI + BIOS),
# dummy temp claim injected into a COPY, phone-home to local test
# endpoint, reboot persistence, replay rejected. Disposable copy only;
# the built image is never mutated. GPU cannot be proven here.
set -eu
[ "$#" = 2 ] || { echo 'usage: qemu-proof.sh IMAGE NEW_PROOF_DIRECTORY' >&2; exit 2; }
[ "$(id -u)" = 0 ] || { echo 'root required for loop injection' >&2; exit 1; }
image=$(realpath "$1"); proof=$(realpath -m "$2")
[ -f "$image" ] && [ ! -e "$proof" ] || { echo 'image missing or proof dir exists' >&2; exit 1; }
qemu=${QEMU:-qemu-system-x86_64}
command -v "$qemu" >/dev/null || { echo "qemu not found: $qemu" >&2; exit 1; }
mkdir -m 0700 "$proof"
cp --sparse=always "$image" "$proof/disk.img"
echo "image_sha256=$(sha256sum "$image" | cut -d' ' -f1)" > "$proof/inputs.manifest"
echo "qemu=$($qemu --version | head -1)" >> "$proof/inputs.manifest"

# Phone-home test endpoint on host; guest reaches it via user-net 10.0.2.2.
port=${GENESIS_TEST_PORT:-18099}
python3 - "$proof/phone-home.log" "$port" <<'PY' &
import http.server, sys
log, port = sys.argv[1], int(sys.argv[2])
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        with open(log, 'ab') as f: f.write(body + b'\n')
        self.send_response(200); self.end_headers(); self.wfile.write(b'{}')
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', port), H).serve_forever()
PY
server_pid=$!
trap 'kill $server_pid 2>/dev/null || true' EXIT HUP INT TERM
sleep 1

inject_claim() {
  loop=$(losetup --find --show --partscan "$proof/disk.img")
  mnt="$proof/genesis-mnt"; mkdir -p "$mnt"
  mount "${loop}p5" "$mnt"
  install -m 0600 "$proof/claim.dummy" "$mnt/claim"
  printf 'GENESIS_ENDPOINT=http://10.0.2.2:%s/genesis\n' "$port" > "$mnt/first-contact.env"
  chmod 0600 "$mnt/first-contact.env"
  sync; umount "$mnt"; losetup -d "$loop"
}
head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$proof/claim.dummy"
echo >> "$proof/claim.dummy"; chmod 600 "$proof/claim.dummy"
echo "claim_sha256=$(sha256sum "$proof/claim.dummy" | cut -d' ' -f1)" >> "$proof/inputs.manifest"

boot() { # name firmware
  name=$1; fw=$2
  set --
  if [ "$fw" = uefi ]; then
    ovmf_code=${FUNGOS_OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}
    ovmf_vars=${FUNGOS_OVMF_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}
    [ -f "$ovmf_code" ] && [ -f "$ovmf_vars" ] || { echo 'OVMF missing' >&2; exit 1; }
    [ -f "$proof/OVMF_VARS.fd" ] || cp "$ovmf_vars" "$proof/OVMF_VARS.fd"
    set -- -machine q35 -drive "if=pflash,format=raw,readonly=on,file=$ovmf_code" \
           -drive "if=pflash,format=raw,file=$proof/OVMF_VARS.fd"
  fi
  timeout 300 "$qemu" "$@" -enable-kvm -cpu host -m 2048 -smp 2 \
    -display none -monitor none -no-reboot -boot order=c \
    -drive "file=$proof/disk.img,format=raw,if=none,id=disk0" \
    -device virtio-blk-pci,drive=disk0,serial=FUNGOS_DISPOSABLE \
    -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
    -serial "file:$proof/$name.log" &
  pid=$!
  # Wait for genesis done marker or login, then stop guest.
  i=0
  while [ $i -lt 120 ]; do
    grep -q 'FUNGOS-GENESIS: done' "$proof/$name.log" 2>/dev/null && break
    kill -0 $pid 2>/dev/null || break
    sleep 2; i=$((i+1))
  done
  sleep 3; kill $pid 2>/dev/null || true; wait $pid 2>/dev/null || true
  grep 'FUNGOS-GENESIS:' "$proof/$name.log" || { echo "no genesis markers in $name" >&2; exit 1; }
}

inject_claim
echo '--- boot1 uefi: consume claim'
boot boot1-uefi uefi
grep -q 'CLAIM-CONSUMED' "$proof/boot1-uefi.log"
echo '--- boot2 uefi: persistence'
boot boot2-uefi uefi
grep -q 'identity-present claim-absent' "$proof/boot2-uefi.log"
inject_claim
echo '--- boot3 uefi: replay rejected'
boot boot3-uefi uefi
grep -q 'CLAIM-REJECTED-REPLAY' "$proof/boot3-uefi.log"
echo '--- boot4 bios: disk-only boot'
boot boot4-bios bios
grep -q 'identity-present' "$proof/boot4-bios.log"
grep -q '"phase":"first-boot"' "$proof/phone-home.log"
grep -q '"phase":"reboot-no-media"' "$proof/phone-home.log"
shred -u "$proof/claim.dummy" 2>/dev/null || rm -f "$proof/claim.dummy"
(cd "$proof" && sha256sum inputs.manifest phone-home.log boot*.log) > "$proof/SHA256SUMS"
echo "QEMU PROOF PASS evidence: $proof"
