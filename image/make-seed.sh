#!/bin/sh
# Per-instance seed generator for fungOS vm-node images.
# Emits a cloud-init NoCloud ISO (label cidata) or ConfigDrive ISO
# (label config-2). Claims are read from files, never echoed, and the
# seed is written 0600: it is a credential until first boot consumes
# it. The image itself never contains claims or identity.
set -eu
usage() {
  cat >&2 <<'EOF'
usage: make-seed.sh --out SEED.iso --hostname NAME --desktop DESKTOP
  [--instance-id ID] [--role ROLE] [--node-type core|edge] [--ttl TTL]
  [--genesis-url URL] [--genesis-claim-file F] [--mycelium-claim-file F]
  [--geode-ref REF]... [--ssh-ca-pubkey-file F] [--ssh-user USER]
  [--ssh-principal P]... [--configdrive]
  [--static ADDR/PREFIX --gateway GW --dns DNS]
EOF
  exit 2
}
out="" hostname="" desktop="" instance_id="" role=vm-node node_type=edge
ttl="" genesis_url=https://genesis.fpl.dev genesis_claim_file=""
mycelium_claim_file="" geode_refs="" ssh_ca_file="" ssh_user=""
principals="" configdrive=0 static_addr="" gateway="" dns=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --out) out=$2; shift 2 ;;
    --hostname) hostname=$2; shift 2 ;;
    --desktop) desktop=$2; shift 2 ;;
    --instance-id) instance_id=$2; shift 2 ;;
    --role) role=$2; shift 2 ;;
    --node-type) node_type=$2; shift 2 ;;
    --ttl) ttl=$2; shift 2 ;;
    --genesis-url) genesis_url=$2; shift 2 ;;
    --genesis-claim-file) genesis_claim_file=$2; shift 2 ;;
    --mycelium-claim-file) mycelium_claim_file=$2; shift 2 ;;
    --geode-ref) geode_refs="$geode_refs $2"; shift 2 ;;
    --ssh-ca-pubkey-file) ssh_ca_file=$2; shift 2 ;;
    --ssh-user) ssh_user=$2; shift 2 ;;
    --ssh-principal) principals="$principals $2"; shift 2 ;;
    --configdrive) configdrive=1; shift ;;
    --static) static_addr=$2; shift 2 ;;
    --gateway) gateway=$2; shift 2 ;;
    --dns) dns=$2; shift 2 ;;
    *) usage ;;
  esac
done
[ -n "$out" ] && [ -n "$hostname" ] && [ -n "$desktop" ] || usage
case "$node_type" in core|edge) ;; *) echo "node-type must be core|edge" >&2; exit 2 ;; esac
[ ! -e "$out" ] || { echo "output exists: $out" >&2; exit 1; }
for v in "$hostname" "$desktop" "$role"; do
  case "$v" in *[!A-Za-z0-9._-]*|'') echo "invalid identifier: $v" >&2; exit 2 ;; esac
done
[ -n "$instance_id" ] || instance_id="vm-$(cat /proc/sys/kernel/random/uuid 2>/dev/null || date +%s)-$hostname"
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT HUP INT TERM

genesis_claim=""; mycelium_claim=""; ssh_ca=""
[ -n "$genesis_claim_file" ] && genesis_claim=$(tr -d '\n' < "$genesis_claim_file")
[ -n "$mycelium_claim_file" ] && mycelium_claim=$(tr -d '\n' < "$mycelium_claim_file")
[ -n "$ssh_ca_file" ] && ssh_ca=$(tr -d '\n' < "$ssh_ca_file")

{
  echo '#cloud-config'
  echo 'fungos:'
  echo "  desktop: $desktop"
  echo "  role: $role"
  echo "  node_type: $node_type"
  [ -n "$ttl" ] && echo "  ttl: $ttl"
  echo "  genesis_url: $genesis_url"
  [ -n "$genesis_claim" ] && echo "  genesis_claim: $genesis_claim"
  [ -n "$mycelium_claim" ] && echo "  mycelium_claim: $mycelium_claim"
  if [ -n "$geode_refs" ]; then
    printf '  geode_refs: ['
    sep=""; for r in $geode_refs; do printf '%s%s' "$sep" "$r"; sep=", "; done
    echo ']'
  fi
  [ -n "$ssh_ca" ] && echo "  ssh_ca_pubkey: $ssh_ca"
  [ -n "$ssh_user" ] && echo "  ssh_user: $ssh_user"
  if [ -n "$principals" ]; then
    echo '  ssh_principals:'
    for p in $principals; do echo "    - $p"; done
  fi
} > "$work/user-data"

if [ "$configdrive" = 1 ]; then
  mkdir -p "$work/seed/openstack/latest"
  printf '{"uuid": "%s", "hostname": "%s"}\n' "$instance_id" "$hostname" \
    > "$work/seed/openstack/latest/meta_data.json"
  cp "$work/user-data" "$work/seed/openstack/latest/user_data"
  label=config-2
else
  mkdir -p "$work/seed"
  printf 'instance-id: %s\nlocal-hostname: %s\n' "$instance_id" "$hostname" \
    > "$work/seed/meta-data"
  cp "$work/user-data" "$work/seed/user-data"
  if [ -n "$static_addr" ]; then
    {
      echo 'version: 2'
      echo 'ethernets:'
      echo '  id0:'
      echo "    addresses: [$static_addr]"
      [ -n "$gateway" ] && echo "    gateway4: $gateway"
      [ -n "$dns" ] && printf '    nameservers:\n      addresses: [%s]\n' "$dns"
    } > "$work/seed/network-config"
  else
    printf 'version: 2\nethernets:\n  id0:\n    dhcp4: true\n' \
      > "$work/seed/network-config"
  fi
  label=cidata
fi
find "$work/seed" -type f -exec chmod 0600 {} +

if command -v xorriso >/dev/null; then
  xorriso -as mkisofs -quiet -output "$out" -volid "$label" \
    -joliet -rock "$work/seed"
elif command -v genisoimage >/dev/null; then
  genisoimage -quiet -output "$out" -volid "$label" -joliet -rock "$work/seed"
elif command -v mkisofs >/dev/null; then
  mkisofs -quiet -output "$out" -volid "$label" -joliet -rock "$work/seed"
else
  echo 'need xorriso, genisoimage, or mkisofs' >&2; exit 1
fi
chmod 0600 "$out"
echo "seed written: $out label=$label instance-id=$instance_id hostname=$hostname (0600, credential until consumed; shred after first boot)"
