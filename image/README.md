# fungOS preinstalled disk image (inference-node)

Bootable-installed variant: write image to NVMe/USB, power on, boots
straight into fungOS, genesis first-boot consumes the temp claim injected
at write time, phones home inventory. No installer interaction. The
installer ISO remains the public/interactive path; genesis PXE/USB remains
the other delivery transport. One profile, no fork.

## Build (bob/boat Linux host, root)

```sh
sudo sh image/build-disk.sh out/fungos-inference-node-amd64.img
# optional verified component bundle (Mycelium/Unibus/Geode/UMIE owner debs):
sudo sh image/build-disk.sh out/fungos-inference-node-amd64.img /path/to/bundle
```

Profile: `base/profiles/inference-node.capabilities` (headless-edge +
inference-runtime). NVIDIA/CUDA Pascal ceiling enforced by apt pin +
builder assertion (driver ≤580 branch, CUDA <13; pinned snapshot
currently resolves 550/12.4). Secure Boot off by default (shim present,
unproven; NVIDIA DKMS + SB needs MOK flow — Avery posture call).

Image guarantees: no claim, no secret values, no identity (machine-id
empty, SSH host keys absent, genesis partition empty). Geode profile
refs only; creds leased post-enrollment. Baseline without component
bundle is labelled `runtime_components=absent` in the manifest and must
not ship to the 1080 as a fleet node.

Partitions (GPT): bios_grub, ESP (UEFI removable + shim), root,
VFS-cache (grows on first boot), genesis (claim injection target).

## Write (triple-gated, dry-run default)

```sh
sh image/write-disk.sh out/fungos-inference-node-amd64.img   # dry-run
# Real write requires Avery go + approved serial; see script gates.
```

## nvdriver variant (inference-node-nvdriver)

```sh
PROFILE=inference-node-nvdriver sudo sh image/build-disk.sh \
  out/fungos-inference-node-nvdriver-amd64.img /path/to/bundle verify-inference-nvdriver
```

Same stock NVIDIA 580.196.11 + CUDA 12.9 userspace; the gated
`nvdriver-modules` bundle component adds `nvidia_rs.ko` + `gp10x.fw`
(firmware extracted from stock 580.178.04 — mixed-version risk labelled
in the manifest, unproven on GP104). GRUB: stock 580 entry default
(blacklists `nvidia_rs`), nvdriver entry one-shot opt-in via
`grub-reboot 1` (blacklists the stock stack, `fungos.gpu=nvdriver`,
`modules-load=nvidia_rs`; `next_entry` is consumed before the kernel
loads, so hang/power-cycle returns to stock — never `grub-set-default`
it), recovery entry unchanged. Auto-tune stays disabled. Building the
variant without an `nvdriver-modules` bundle fails; the stock profile
rejects one. QEMU proof for the variant must additionally show the
stock entry boots with `nvidia_rs` blacklisted and the nvdriver entry
fails clean (typed, phone-home unaffected) with no GPU present.

## QEMU proof

```sh
sudo sh image/qemu-proof.sh out/fungos-inference-node-amd64.img ./proof
```

Boots exact image bytes disk-only (UEFI + BIOS), dummy claim injected
into a copy, phone-home to a local test endpoint, reboot persistence,
replay rejected. GPU/NVIDIA cannot be proven in QEMU — driver presence
is verified by package inspection in the manifest/installed.tsv.

## Hardware bring-up (1080, with mini-KVM)

1. Avery: NVMe in, ethernet, mini-KVM USB into 1080, UGREEN loop-out
   capture (when arrived) HDMI 1080→capture→monitor, capture USB→Pi
   host; webcam on monitor until capture arrives. Power on.
2. Probe first (DHCP/MAC/WoL/PXE read-only). BIOS only if probe fails:
   KVM sends keys, capture/webcam/photo checkpoints read screens —
   never blind-toggle. KVM driver enrollment/trust bundle pending:
   until it lands the KVM accepts nobody and Avery is the keyboard.
3. Write image (gated writer, approved serial, old OS disk disconnected
   first run), inject temp claim, boot, phone-home receipt, approve
   temp→permanent upgrade, Geode lease, UMIE node registration.

## vm-node image

Cloud-init-style seed VM image (qcow2+raw, NoCloud/ConfigDrive): see `image/VM.md`.
