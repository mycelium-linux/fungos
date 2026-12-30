#!/usr/bin/env python3
"""fungOS genesis adapter (vm-node first boot).

Invoked directly by fungos-init; /usr/lib/fungos/first-contact.d/ is
owned by the mycelium package adapter. Reads env file path
from argv[1]: GENESIS_ID, GENESIS_URL, GENESIS_CLAIM_FILE, TRANSPORT.
Image carries profile refs + this adapter only; claim is injected at
delivery time; secret values are leased after enrollment, recorded
length-only, never written to disk or logs. Python stdlib thin shim; exit path signed Rust adapter behind same
contract (named blocker, prod-genesis receipts).
"""
import hashlib, json, os, sys, urllib.request

STATE = os.environ.get("GENESIS_NODE_STATE",
                       "/var/lib/fungos/genesis-state.json")


def post(url, obj):
    # Explicit UA required: Cloudflare edge 1010-blocks the default
    # Python-urllib UA before Palisade (proven 2026-12-28 prod proof:
    # Python-urllib 403, fungos-genesis/1.0 200 on /healthz). Any
    # production adapter (Rust included) must set a real UA.
    req = urllib.request.Request(
        url, data=json.dumps(obj).encode(),
        headers={"Content-Type": "application/json",
                 "User-Agent": "fungos-genesis/1.0"}, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"{}")
        except Exception:
            return e.code, {}


def inventory():
    macs = []
    for name in sorted(os.listdir("/sys/class/net")):
        if name == "lo":
            continue
        try:
            macs.append(open(f"/sys/class/net/{name}/address")
                        .read().strip())
        except OSError:
            pass
    disks = []
    for name in sorted(os.listdir("/sys/block")):
        if name.startswith(("loop", "ram", "sr")):
            continue
        serial = ""
        for p in (f"/sys/block/{name}/device/serial",
                  f"/sys/block/{name}/serial"):
            try:
                serial = open(p).read().strip()
                break
            except OSError:
                pass
        try:
            size = int(open(f"/sys/block/{name}/size").read()) * 512
        except OSError:
            size = 0
        disks.append({"path": f"/dev/{name}", "serial": serial,
                      "size_bytes": size, "partitions": []})
    return {"macs": macs, "disks": disks}


def identity():
    out = {}
    for key, path in (("machine_id_sha256", "/etc/machine-id"),):
        try:
            out[key] = hashlib.sha256(
                open(path, "rb").read().strip()).hexdigest()
        except OSError:
            pass
    return out


def marker(msg):
    print(msg, flush=True)
    try:
        with open("/dev/console", "w") as f:
            f.write(msg + "\n")
    except OSError:
        pass


def main():
    env = {}
    for line in open(sys.argv[1]):
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            env[k] = v
    gid, base = env["GENESIS_ID"], env["GENESIS_URL"].rstrip("/")
    transport = env.get("TRANSPORT", "usb")
    inv = inventory()

    def phone(phase):
        code, _ = post(base + "/v1/phone-home", {
            "schema": "fungos.genesis.phone-home/1", "genesis_id": gid,
            "phase": phase, "transport": transport, "inventory": inv,
            "identity": identity()})
        marker(f"GENESIS_PHONE_HOME phase={phase} status={code}")
        return code

    if os.path.exists(STATE) and os.path.getsize(STATE) > 0:
        # reboot: identity persists, no re-redeem
        st = json.load(open(STATE))
        phone("reboot-no-media")
        marker(f"GENESIS_REBOOT node={st['node_id']} temp={st['temp']}")
        return 0

    phone("inventory")
    claim = open(env["GENESIS_CLAIM_FILE"]).read().strip()
    code, node = post(base + "/v1/redeem",
                      {"genesis_id": gid, "claim": claim})
    marker(f"GENESIS_REDEEM status={code}")
    if code != 201:
        return 1
    # lease proof: record length only, drop secret immediately
    lease_len = 0
    for profile in node["geode_profiles"]:
        code, lease = post(base + "/v1/geode/lease", {
            "genesis_id": gid, "lease_token": node["lease_token"],
            "profile": profile})
        marker(f"GENESIS_GEODE_LEASE profile={profile} status={code} "
              f"len={lease.get('secret_len', 0)}")
        if code == 200:
            lease_len = lease["secret_len"]
        lease = None
    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump({"node_id": node["node_id"], "temp": node["temp"],
                   "expires_at": node["expires_at"],
                   "geode_lease_len": lease_len,
                   "machine_id_sha256":
                       identity().get("machine_id_sha256")}, f)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, 0o600)
    os.replace(tmp, STATE)
    dfd = os.open(os.path.dirname(STATE), os.O_DIRECTORY)
    os.fsync(dfd)
    os.close(dfd)
    phone("first-boot")
    marker(f"GENESIS_ENROLLED node={node['node_id']} temp={node['temp']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
