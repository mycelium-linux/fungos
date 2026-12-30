# fungOS vm-node image — boot into the fleet, cloud-init style

A proper VM image (qcow2 compressed primary, raw alongside) that boots
into the Mycelium fleet from a per-instance seed, the way boat.dev
sandboxes boot from a template + instance config. Reuses
`image/build-disk.sh` (profile `vm-node`), the q10 component bundle
(mycelium + iroh-tun + geode-client, gate `verify-vm`), prod genesis
GEN1, and publish-on-redeem access grants. No forked builder.

## Why fungos-init, not cloud-init

The seed format is cloud-init's (NoCloud `cidata` ISO, ConfigDrive
`config-2`), so standard tooling can produce/attach it. The reader is
`fungos-init` (in-image, python3 stdlib) instead of cloud-init itself:
the enrollment contract — one-time GEN1 genesis claim + MYC1 peer
claim, single-use, shred-on-consume, instance-id binding, locked
cert-only SSH user — is fungOS-specific and would need a custom
cloud-init module anyway; cloud-init adds datasource probing delays,
password-user semantics we forbid, and a large dependency tree.
`fungos-init` parses the seed subset `make-seed.sh` emits (nested
maps, scalars, inline/`-` lists); it is not a general YAML parser.

## Build (bob/boat Linux host, root)

```sh
sudo sh image/build-vm.sh out/fungos-vm-node-amd64.qcow2 /path/to/bundle-q10
# bundle gate: component-bundle verify-vm (exact {mycelium, geode-client},
# mycelium must ship ./usr/bin/iroh-tun). Without a bundle the image is
# labelled runtime_components=absent and must not join the fleet.
```

Image guarantees: no claim, no secret values, no identity —
machine-id empty, SSH host keys absent, mycelium identity absent;
all generated per instance on first boot. Clone-safe from the
pristine image only: cloning an enrolled disk copies its identity,
and `fungos-init` refuses a different instance-id on such a clone
(`identity-mismatch`) — sysprep (wipe `/var/lib/mycelium`,
`/var/lib/fungos/vm-instance.json`, machine-id, host keys) or use a
fresh clone.

## Seed (per instance, credential until consumed)

```sh
sh image/make-seed.sh --out seed-vm1.iso --hostname vm1 --desktop fpl \
  --role worker --node-type edge --ttl 7d \
  --genesis-claim-file genesis-claim.txt \
  --mycelium-claim-file mycelium-claim.txt \
  --geode-ref geode://fungos/vm/vm1 \
  --ssh-ca-pubkey-file fleet-ca.pub --ssh-user ajmwagar \
  --ssh-principal network-admin
# --configdrive for config-2 layout; --static A/P --gateway G --dns D
# for static networking (DHCP is the default).
```

Seed contents: `meta-data` (instance-id, local-hostname),
`user-data` `#cloud-config` with a `fungos:` block (desktop, role,
node_type core|edge, ttl, genesis_url, genesis_claim GEN1,
mycelium_claim MYC1, geode_refs only, ssh_ca_pubkey, ssh_user,
ssh_principals), `network-config` (netplan-v2 subset). Claims exist
only in the seed (0600) and tmpfs staging; shredded after use.
GEN1 and MYC1 are distinct claims: GEN1 redeems temp genesis
enrollment + geode lease proof; MYC1 is the mycelium peer claim
(`mycelium pair --kind peer` on a fleet host). Genesis minting a
MYC1 directly is the named MYC1-custody blocker — until it lands,
mint both and seed both. Either claim may be omitted; that leg is
labelled absent in the receipt, never faked.

## Run (QEMU / boat nested)

```sh
qemu-img create -f qcow2 -b fungos-vm-node-amd64.qcow2 -F qcow2 vm1.qcow2 20G
qemu-system-x86_64 -enable-kvm -m 4096 -smp 2 \
  -drive file=vm1.qcow2,if=virtio,format=qcow2 \
  -drive file=seed-vm1.iso,if=virtio,format=raw,readonly=on \
  -netdev user,id=n0,hostfwd=tcp::2222-:22 \
  -device virtio-net-pci,netdev=n0 \
  -serial mon:stdio -display none
# UEFI: add -bios /usr/share/OVMF/OVMF_CODE.fd (removable-media ESP
# boots without NVRAM entries). BIOS/SeaBIOS also works (bios_grub).
# Inside a boat.dev sandbox the same command runs under nested KVM
# when /dev/kvm is present; without it, drop -enable-kvm (TCG, slow,
# labelled — boot proof only, not performance).
```

First boot: seed → hostname/network → genesis phone-home/redeem
(temp enrollment) → geode lease proof (length-only) → mycelium
setup + iroh-tun overlay → SSH cert trust (seed CA + principals,
locked user) → receipt `/var/lib/fungos/vm-receipt.json`, serial
marker `FUNGOS-INIT: enrolled …`. Seed absent = inert boot, no
enrollment, labelled. Reboot with same seed = persistence, no
re-redeem. Same seed on a pristine clone = claim single-use rejects
server-side (`replay-rejected`). Detach and shred the seed ISO after
first boot.

Cloud upload: qcow2 for OpenStack/Proxmox/libvirt; raw for
GCE/AWS import (convert per provider docs; GPT+UEFI removable ESP,
virtio drivers in initrd, qemu-guest-agent installed, DHCP default).

## Teardown (TTL / revoke)

1. Revoke access grants for the node (`mycelium access revoke`),
   genesis temp enrollment (`POST /v1/admin/revoke`), and remove the
   peer from the catalog; verify `access list` converged, orphans=[].
2. Stop the VM, shred its disk overlay + seed ISO. The pristine
   image is reusable; instance identity dies with the overlay.
