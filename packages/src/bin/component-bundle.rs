//! Validate owner-built Debian components before an image may include them.
//! This assembles inputs; it never builds or signs somebody else's package.
use std::{collections::BTreeSet, env, fs, path::Path, process::Command};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

#[derive(Debug)]
struct Component<'a> {
    name: &'a str,
    version: &'a str,
    arch: &'a str,
    digest: &'a str,
    file: &'a str,
    source: &'a str,
    revision: &'a str,
    license: &'a str,
}

fn hex(value: &str, length: usize) -> bool {
    value.len() == length
        && value
            .bytes()
            .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
}

/// Explicitly requested component set. Narrow modes never weaken a wider
/// mode: each mode requires its exact set, and a bundle prepared for one
/// mode is rejected by every mode whose set differs. `Vm` deliberately
/// shares the `Inference` set (same enrollment/daemon + Geode broker, no
/// Unibus/nvdriver); the distinct verb names the VM profile intent at the
/// call site, so a VM bundle also satisfies the inference set by design.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Mode {
    /// Headless-edge release set.
    Full,
    /// Mycelium alone, for package qualification only.
    MyceliumQualification,
    /// Inference-node set: enrollment/daemon plus the Geode broker.
    /// Unibus is excluded until its license payload is resolved.
    Inference,
    /// Geode client alone, partial: proves the geode-client owner package
    /// through the gate before a fresh Mycelium owner build exists. This is
    /// not an operational inference-node bundle (no enrollment/daemon).
    InferenceQualification,
    /// Inference-node-nvdriver set: inference set plus the owner-built
    /// nvdriver kernel modules (prebuilt .ko per kernel + gp10x.fw
    /// firmware pack extracted from stock 580.178.04). Stock 580
    /// userspace stays; only the kernel module is swapped per boot entry.
    InferenceNvdriver,
    /// nvdriver-modules alone, partial: proves the owner package through
    /// the gate before a full inference bundle exists. Not operational.
    InferenceNvdriverQualification,
    /// VM set: enrollment/daemon plus the Geode broker, same exact set as
    /// `Inference`. The mycelium package must carry `./usr/bin/iroh-tun`
    /// (required of mycelium in every mode; see `required_paths`), which
    /// the VM profile uses for its tunnel networking.
    Vm,
}

impl Mode {
    fn required(self) -> BTreeSet<&'static str> {
        match self {
            Mode::Full => BTreeSet::from(["mycelium", "unibus-core"]),
            Mode::MyceliumQualification => BTreeSet::from(["mycelium"]),
            Mode::Inference => BTreeSet::from(["mycelium", "geode-client"]),
            Mode::InferenceQualification => BTreeSet::from(["geode-client"]),
            Mode::InferenceNvdriver => {
                BTreeSet::from(["mycelium", "geode-client", "nvdriver-modules"])
            }
            Mode::InferenceNvdriverQualification => BTreeSet::from(["nvdriver-modules"]),
            Mode::Vm => BTreeSet::from(["mycelium", "geode-client"]),
        }
    }
}

#[cfg(test)]
fn parse(input: &str) -> Result<Vec<Component<'_>>> {
    parse_for(input, Mode::Full)
}

fn parse_for(input: &str, mode: Mode) -> Result<Vec<Component<'_>>> {
    let mut components = Vec::new();
    let mut names = BTreeSet::new();
    let mut files = BTreeSet::new();
    for line in input
        .lines()
        .filter(|l| !l.starts_with('#') && !l.is_empty())
    {
        let fields: Vec<_> = line.split('\t').collect();
        if fields.len() != 9 || fields.iter().any(|f| f.is_empty()) {
            return Err("component manifest requires nine nonempty tab-separated fields".into());
        }
        let c = Component {
            name: fields[0],
            version: fields[1],
            arch: fields[2],
            digest: fields[3],
            file: fields[4],
            source: fields[5],
            revision: fields[6],
            license: fields[7],
        };
        if !matches!(c.name, "mycelium" | "unibus-core" | "geode-client" | "nvdriver-modules") || fields[8] != "apt" {
            return Err(
                "component bundle requires owner-built mycelium/unibus-core/geode-client/nvdriver-modules, exclusively APT-managed"
                    .into(),
            );
        }
        if !matches!(c.arch, "amd64" | "arm64") || !hex(c.digest, 64) || !hex(c.revision, 40) {
            return Err("invalid component architecture, SHA-256 or full source commit".into());
        }
        if !c.file.ends_with(".deb")
            || c.file.starts_with('.')
            || !c
                .file
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._+-".contains(&b))
        {
            return Err("package filename must be a plain .deb basename".into());
        }
        if !c.source.starts_with("https://")
            || c.source.contains([' ', '\r'])
            || c.license.contains('\r')
        {
            return Err(
                "source must be HTTPS and provenance must not contain control characters".into(),
            );
        }
        if !names.insert(c.name) || !files.insert(c.file) {
            return Err("duplicate component or filename".into());
        }
        components.push(c);
    }
    if names != mode.required() {
        return Err("bundle does not match the explicitly requested component set".into());
    }
    if components.iter().any(|c| c.arch != components[0].arch) {
        return Err("component architectures disagree".into());
    }
    Ok(components)
}

fn run(program: &str, arguments: &[&str]) -> Result<String> {
    let output = Command::new(program).args(arguments).output()?;
    if !output.status.success() {
        return Err(format!(
            "{program} failed: {}",
            String::from_utf8_lossy(&output.stderr)
        )
        .into());
    }
    Ok(String::from_utf8(output.stdout)?)
}

/// Identity/credential state must never ship in a component package:
/// credentials are leased or generated post-enrollment, never baked in.
/// Matching is by package path (contents are not scanned); patterns cover
/// private keys/certificates, claim material, credential files, SSH host
/// and user keys, dotenv files, and per-daemon secret state directories.
fn is_secret_path(entry: &str) -> bool {
    let path = entry.strip_prefix("./").unwrap_or(entry).to_ascii_lowercase();
    let base = path.rsplit('/').next().unwrap_or(&path);
    path.contains("/.mycelium/")
        || path.contains("/.geode/")
        || path.contains("/.ssh/")
        || path.starts_with(".mycelium/")
        || path.starts_with(".geode/")
        || path.starts_with(".ssh/")
        || base.starts_with("ssh_host_")
        || base.starts_with("id_ed25519")
        || base.starts_with("id_rsa")
        || base.starts_with("id_ecdsa")
        || base.starts_with("id_dsa")
        || base.contains("claim")
        || base.contains("credentials")
        || base == ".env"
        || base.starts_with(".env.")
        || base.ends_with(".env")
        || base.ends_with(".pem")
        || base.ends_with(".key")
        || base.ends_with(".p12")
        || base.ends_with(".pfx")
        || base == "store.db"
}

fn required_paths(name: &str) -> Result<&'static [&'static str]> {
    Ok(match name {
        // The daemon spawns iroh-tun as a sibling of its own executable;
        // a mycelium package without the helper cannot run its overlay,
        // so the gate requires it in the same .deb.
        "mycelium" => &[
            "./usr/bin/mycelium",
            "./usr/bin/iroh-tun",
            "./usr/lib/systemd/system/mycelium.service",
            "./usr/share/doc/mycelium/copyright",
        ],
        "unibus-core" => &[
            "./usr/bin/unibus-router",
            "./usr/bin/unibusctl",
            "./etc/unibus/hub.json",
            "./usr/lib/systemd/system/unibus-router.service",
            "./usr/share/doc/unibus-core/copyright",
        ],
        // Dedicated geode system user (sysusers.d), never DynamicUser:
        // geoded's socket is 0600 + same-UID (SO_PEERCRED), so clients
        // must run as the stable geode user to lease.
        "geode-client" => &[
            "./usr/bin/geoded",
            "./usr/lib/systemd/system/geode-client.service",
            "./usr/lib/sysusers.d/geode-client.conf",
            "./usr/share/doc/geode-client/copyright",
        ],
        // Kernel-versioned paths cannot be exact-matched here; the
        // nvidia_rs.ko + gp10x.fw presence contract is checked below,
        // and image/build-disk.sh asserts both again in the rootfs.
        "nvdriver-modules" => &["./usr/share/doc/nvdriver-modules/copyright"],
        _ => return Err(format!("no required-path contract for {name}").into()),
    })
}

fn verify(manifest: &str, directory: &Path, mode: Mode) -> Result<()> {
    if !fs::symlink_metadata(directory)?.file_type().is_dir() {
        return Err("component bundle must be a real directory".into());
    }
    for c in parse_for(manifest, mode)? {
        let path = directory.join(c.file);
        if !fs::symlink_metadata(&path)?.file_type().is_file() {
            return Err("package must be a regular file, not a symlink".into());
        }
        let path = path.to_str().ok_or("non-UTF8 package path")?;
        if run("sha256sum", &[path])?.split_whitespace().next() != Some(c.digest) {
            return Err(format!("{} checksum mismatch", c.name).into());
        }
        for (field, expected) in [
            ("Package", c.name),
            ("Version", c.version),
            ("Architecture", c.arch),
        ] {
            if run("dpkg-deb", &["--field", path, field])?.trim() != expected {
                return Err(format!("{} {field} mismatch", c.name).into());
            }
        }
        // Reject operational credentials and automatic maintainer-script execution.
        // Authenticated source provenance remains the release owner's responsibility.
        let control = run("dpkg-deb", &["--info", path])?;
        for script in ["preinst", "postinst", "prerm", "postrm"] {
            if control
                .lines()
                .any(|line| line.split_whitespace().last() == Some(script))
            {
                return Err(
                    "component maintainer scripts require deliberate lifecycle review".into(),
                );
            }
        }
        let listing = run("dpkg-deb", &["--contents", path])?;
        for line in listing.lines() {
            if let Some(entry) = line.split_whitespace().last() {
                if is_secret_path(entry) {
                    return Err("identity or credential state in component package".into());
                }
            }
        }
        let required = required_paths(c.name)?;
        for entry in required {
            if !listing
                .lines()
                .any(|l| l.split_whitespace().last() == Some(entry))
            {
                return Err(format!("{} missing {entry}", c.name).into());
            }
        }
        if c.name == "nvdriver-modules" {
            // Prebuilt module + Pascal firmware pack, any kernel-versioned
            // path. No maintainer scripts (rejected above): the image
            // builder runs depmod and owns all load gating, so this
            // package must never autoload itself.
            for needle in ["nvidia_rs.ko", "gp10x.fw"] {
                if !listing.contains(needle) {
                    return Err(format!("nvdriver-modules missing {needle}").into());
                }
            }
        }
    }
    Ok(())
}

fn checksums(contents: &str, directory: &Path, mode: Mode) -> Result<String> {
    let mut sums = String::new();
    for file in parse_for(contents, mode)?
        .into_iter()
        .map(|c| c.file)
        .chain(std::iter::once("components.tsv"))
    {
        let path = directory.join(file);
        let digest = run("sha256sum", &[path.to_str().ok_or("non-UTF8 output path")?])?;
        sums.push_str(&format!(
            "{}  {file}\n",
            digest.split_whitespace().next().ok_or("missing SHA-256")?
        ));
    }
    Ok(sums)
}

fn mode_for(verb: &str) -> Option<(bool, Mode)> {
    // (is_prepare, mode)
    Some(match verb {
        "prepare" => (true, Mode::Full),
        "verify" => (false, Mode::Full),
        "prepare-mycelium-qualification" => (true, Mode::MyceliumQualification),
        "verify-mycelium-qualification" => (false, Mode::MyceliumQualification),
        "prepare-inference" => (true, Mode::Inference),
        "verify-inference" => (false, Mode::Inference),
        "prepare-inference-qualification" => (true, Mode::InferenceQualification),
        "verify-inference-qualification" => (false, Mode::InferenceQualification),
        "prepare-inference-nvdriver" => (true, Mode::InferenceNvdriver),
        "verify-inference-nvdriver" => (false, Mode::InferenceNvdriver),
        "prepare-inference-nvdriver-qualification" => {
            (true, Mode::InferenceNvdriverQualification)
        }
        "verify-inference-nvdriver-qualification" => {
            (false, Mode::InferenceNvdriverQualification)
        }
        "prepare-vm" => (true, Mode::Vm),
        "verify-vm" => (false, Mode::Vm),
        _ => return None,
    })
}

fn main() -> Result<()> {
    let args: Vec<_> = env::args().skip(1).collect();
    match args.as_slice() {
        [verb, bundle] if matches!(mode_for(verb), Some((false, _))) => {
            let (_, mode) = mode_for(verb).unwrap();
            let directory = Path::new(bundle);
            let manifest = fs::read_to_string(directory.join("components.tsv"))?;
            verify(&manifest, directory, mode)?;
            if fs::read_to_string(directory.join("SHA256SUMS"))? != checksums(&manifest, directory, mode)?
            {
                return Err("component bundle checksum inventory mismatch".into());
            }
        }
        [verb, manifest, output] if matches!(mode_for(verb), Some((true, _))) => {
            let (_, mode) = mode_for(verb).unwrap();
            let input = Path::new(manifest);
            let mut contents = fs::read_to_string(input)?;
            if !contents.ends_with('\n') {
                contents.push('\n');
            }
            let source = input.parent().ok_or("manifest has no parent")?;
            verify(&contents, source, mode)?;
            let destination = Path::new(output);
            fs::create_dir(destination)?; // Never overwrite an existing generation.
            for component in parse_for(&contents, mode)? {
                fs::copy(
                    source.join(component.file),
                    destination.join(component.file),
                )?;
            }
            fs::write(destination.join("components.tsv"), &contents)?;
            verify(&contents, destination, mode)?;
            fs::write(
                destination.join("SHA256SUMS"),
                checksums(&contents, destination, mode)?,
            )?;
        }
        _ => {
            return Err(
                "usage: component-bundle prepare[-mycelium-qualification|-inference|-inference-qualification|-inference-nvdriver|-inference-nvdriver-qualification|-vm] INPUT.tsv NEW_DIRECTORY | verify[-mycelium-qualification|-inference|-inference-qualification|-inference-nvdriver|-inference-nvdriver-qualification|-vm] BUNDLE_DIRECTORY"
                    .into(),
            )
        }
    }
    println!("verified explicitly selected owner-built components (APT ownership)");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn manifest() -> String {
        ["mycelium", "unibus-core"].map(|name| format!("{name}\t0.1.0\tamd64\t{}\t{name}.deb\thttps://github.com/owner/{name}\t{}\tMIT OR Apache-2.0\tapt", "a".repeat(64), "b".repeat(40))).join("\n")
    }
    #[test]
    fn accepts_required_inputs() {
        let input = manifest();
        let parsed = parse(&input).unwrap();
        assert_eq!(parsed.len(), 2);
        assert_eq!(parsed[0].license, "MIT OR Apache-2.0");
        assert!(parsed[0].source.starts_with("https://"));
    }
    #[test]
    fn rejects_missing_component() {
        assert!(parse(manifest().lines().next().unwrap()).is_err());
    }
    #[test]
    fn qualification_requires_exactly_mycelium_without_weakening_full_bundle() {
        let input = manifest();
        let one = input.lines().next().unwrap();
        assert_eq!(parse_for(one, Mode::MyceliumQualification).unwrap().len(), 1);
        assert!(parse(one).is_err());
        assert!(parse_for(&input, Mode::MyceliumQualification).is_err());
        assert!(parse_for(input.lines().nth(1).unwrap(), Mode::MyceliumQualification).is_err());
        assert!(parse_for("", Mode::MyceliumQualification).is_err());
    }
    #[test]
    fn rejects_dual_ownership() {
        assert!(parse(&manifest().replace("\tapt", "\tnative")).is_err());
    }
    #[test]
    fn rejects_path_escape() {
        assert!(parse(&manifest().replace("mycelium.deb", "../mycelium.deb")).is_err());
    }
    #[test]
    fn rejects_cross_architecture() {
        assert!(parse(&manifest().replacen("\tamd64", "\tarm64", 1)).is_err());
    }
    #[test]
    fn rejects_unpinned_source() {
        assert!(parse(&manifest().replace(&"b".repeat(40), "master")).is_err());
    }
    #[test]
    fn rejects_invalid_digest() {
        assert!(parse(&manifest().replace(&"a".repeat(64), &"a".repeat(63))).is_err());
        assert!(parse(&manifest().replace(&"a".repeat(64), &"A".repeat(64))).is_err());
    }
    #[test]
    fn rejects_missing_provenance() {
        assert!(parse(&manifest().replace("MIT OR Apache-2.0", "")).is_err());
        assert!(parse(&manifest().replace("https://", "file://")).is_err());
    }
    #[test]
    fn rejects_duplicate_component() {
        let input = manifest();
        assert!(parse(&format!("{input}\n{}", input.lines().next().unwrap())).is_err());
    }

    fn row(name: &str) -> String {
        format!("{name}\t0.1.0\tamd64\t{}\t{name}.deb\thttps://github.com/owner/{name}\t{}\tMIT OR Apache-2.0\tapt", "a".repeat(64), "b".repeat(40))
    }
    #[test]
    fn inference_requires_exactly_mycelium_and_geode_client() {
        let input = format!("{}\n{}", row("mycelium"), row("geode-client"));
        assert_eq!(parse_for(&input, Mode::Inference).unwrap().len(), 2);
        assert!(parse_for(&input, Mode::Full).is_err());
        assert!(parse_for(&input, Mode::MyceliumQualification).is_err());
        assert!(parse_for(&input, Mode::InferenceQualification).is_err());
        assert!(parse_for(&row("mycelium"), Mode::Inference).is_err());
        assert!(parse_for(&row("geode-client"), Mode::Inference).is_err());
        let swapped = format!("{}\n{}", row("unibus-core"), row("geode-client"));
        assert!(parse_for(&swapped, Mode::Inference).is_err());
    }
    #[test]
    fn inference_qualification_is_geode_client_alone_and_partial() {
        let one = row("geode-client");
        assert_eq!(parse_for(&one, Mode::InferenceQualification).unwrap().len(), 1);
        assert!(parse(&one).is_err());
        assert!(parse_for(&one, Mode::Inference).is_err());
        assert!(parse_for(&row("mycelium"), Mode::InferenceQualification).is_err());
        assert!(parse_for("", Mode::InferenceQualification).is_err());
    }
    #[test]
    fn rejects_unlisted_component_names() {
        for name in ["llama-cpp", "umie", "fungos-vfs", "geode", "canvas-linux"] {
            assert!(parse_for(&row(name), Mode::Inference).is_err(), "{name}");
            assert!(parse_for(&row(name), Mode::InferenceQualification).is_err(), "{name}");
        }
    }
    #[test]
    fn inference_nvdriver_requires_exactly_inference_set_plus_modules() {
        let input = format!(
            "{}\n{}\n{}",
            row("mycelium"),
            row("geode-client"),
            row("nvdriver-modules")
        );
        assert_eq!(parse_for(&input, Mode::InferenceNvdriver).unwrap().len(), 3);
        // The nvdriver set must not pass any narrower/wider mode, and the
        // plain inference set must not pass as nvdriver (no silent swap).
        assert!(parse_for(&input, Mode::Inference).is_err());
        assert!(parse_for(&input, Mode::Full).is_err());
        assert!(parse_for(&input, Mode::InferenceNvdriverQualification).is_err());
        let plain = format!("{}\n{}", row("mycelium"), row("geode-client"));
        assert!(parse_for(&plain, Mode::InferenceNvdriver).is_err());
        let swapped = format!(
            "{}\n{}\n{}",
            row("mycelium"),
            row("unibus-core"),
            row("nvdriver-modules")
        );
        assert!(parse_for(&swapped, Mode::InferenceNvdriver).is_err());
    }
    #[test]
    fn inference_nvdriver_qualification_is_modules_alone_and_partial() {
        let one = row("nvdriver-modules");
        assert_eq!(
            parse_for(&one, Mode::InferenceNvdriverQualification)
                .unwrap()
                .len(),
            1
        );
        assert!(parse(&one).is_err());
        assert!(parse_for(&one, Mode::Inference).is_err());
        assert!(parse_for(&one, Mode::InferenceNvdriver).is_err());
        assert!(parse_for("", Mode::InferenceNvdriverQualification).is_err());
    }
    #[test]
    fn mycelium_package_must_ship_iroh_tun_sibling() {
        let required = required_paths("mycelium").unwrap();
        assert!(required.contains(&"./usr/bin/mycelium"));
        assert!(required.contains(&"./usr/bin/iroh-tun"));
        assert!(!is_secret_path("./usr/bin/iroh-tun"));
        assert!(required_paths("iroh-tun").is_err(), "helper is not a component");
    }
    #[test]
    fn vm_requires_exactly_mycelium_and_geode_client() {
        let input = format!("{}
{}", row("mycelium"), row("geode-client"));
        assert_eq!(parse_for(&input, Mode::Vm).unwrap().len(), 2);
        assert!(parse_for(&row("mycelium"), Mode::Vm).is_err());
        assert!(parse_for(&row("geode-client"), Mode::Vm).is_err());
        assert!(parse_for("", Mode::Vm).is_err());
        let swapped = format!("{}
{}", row("mycelium"), row("unibus-core"));
        assert!(parse_for(&swapped, Mode::Vm).is_err());
    }
    #[test]
    fn vm_verbs_map_to_vm_mode() {
        assert!(matches!(mode_for("prepare-vm"), Some((true, Mode::Vm))));
        assert!(matches!(mode_for("verify-vm"), Some((false, Mode::Vm))));
    }
    #[test]
    fn secret_paths_rejected() {
        for entry in [
            "./etc/geode-client/server.pem",
            "./etc/geode-client/TLS.PEM",
            "./var/lib/geode/store.key",
            "./var/lib/geode/store.db",
            "./etc/fungos/claim.json",
            "./etc/fungos/claim",
            "./etc/fungos/first-contact.env",
            "./etc/fungos/first-contact-claim.json",
            "./etc/app/credentials.json",
            "./etc/app/credentials.env",
            "./etc/app/.env",
            "./etc/app/.env.local",
            "./etc/app/prod.env",
            "./etc/ssh/ssh_host_ed25519_key",
            "./home/user/.ssh/id_ed25519",
            "./root/.mycelium/identity",
            "./home/user/.geode/store.db",
            "./etc/app/bundle.p12",
            "./etc/app/cert.pfx",
        ] {
            assert!(is_secret_path(entry), "{entry}");
        }
        for entry in [
            "./usr/bin/geoded",
            "./usr/bin/mycelium",
            "./usr/bin/iroh-tun",
            "./usr/lib/systemd/system/geode-client.service",
            "./usr/lib/sysusers.d/geode-client.conf",
            "./usr/share/doc/geode-client/copyright",
            "./usr/share/doc/geode-client/README.Debian",
            "./etc/unibus/hub.json",
            "./usr/bin/unibusctl",
        ] {
            assert!(!is_secret_path(entry), "{entry}");
        }
    }
}
