//! The reading of the VM files' build: the crates its `release_bin(` calls name, the files it
//! reads, and this repository's build against what the plan ships.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use super::{DIRS, crates, is_build_file};
use crate::release::{Error, Metadata, is_shipped, read};

fn strings(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| (*s).to_owned()).collect()
}

/// The repository root, two levels above this crate.
fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .expect("repo root")
}

/// Catches a `release_bin(` call read wrongly: the crate of each call is read in order,
/// across lines; the definition, a comment line, a longer name ending in `release_bin` and the
/// name in a `load` are not calls; a crate that is not a plain, non-empty string literal is an
/// error naming the file and the line.
#[test]
fn the_vm_builds_release_bin_calls_name_its_crates() {
    let text = "load(\"//:x.bzl\", \"release_bin\")\n\
                # release_bin(crate, name) names a workspace binary\n\
                \x20   # release_bin(\"commented\", \"x\")\n\
                def release_bin(crate, name):\n    return crate\n\
                a = my_release_bin(name) + xrelease_bin(name)\n\
                b = release_bin(\"js-vmm\", \"js-vmm\")\n\
                c = {\"/usr/local/bin/kbf-guest\": (release_bin(\n    \"js-guest\",\n    \"kbf-guest\",\n), \"755\")}\n\
                _TOOL = release_bin( \"js-vm-image\" , \"js-vm-image\")\n\
                d = release_bin(\"js-one-arg\")\n";
    assert_eq!(
        crates("images/vm-guest/BUCK", text),
        Ok(strings(&[
            "js-vmm",
            "js-guest",
            "js-vm-image",
            "js-one-arg"
        ]))
    );
    assert_eq!(crates("a/BUCK", ""), Ok(vec![]));
    // A call at the very start of the file.
    assert_eq!(
        crates("a/BUCK", "release_bin(\"first\", \"x\")"),
        Ok(strings(&["first"]))
    );
    for (text, line) in [
        ("x = release_bin(crate, \"b\")\n", 1),
        ("\n\nx = release_bin(\"\", \"b\")\n", 3),
        ("x = release_bin(\"a\\\"b\", \"c\")\n", 1),
        ("x = release_bin(\"a\\\\\", \"c\")\n", 1),
        ("x = release_bin(\"unterminated\n", 1),
        ("x = release_bin(", 1),
        ("x = 1\nx = release_bin(\"a\" + \"b\", \"c\")\n", 2),
        ("x = release_bin(\"a\".lower(), \"c\")\n", 1),
        ("x = release_bin(\"a\")\ny = release_bin(z, \"c\")\n", 2),
        // A `#` after code is not taken for a comment: what follows is read, and prose fails.
        ("x = 1  # see release_bin(crate)\n", 1),
    ] {
        assert_eq!(
            crates("packaging/js-agent-vm/BUCK", text),
            Err(Error::VmBuildCrate {
                file: "packaging/js-agent-vm/BUCK".to_owned(),
                line,
            }),
            "{text:?}"
        );
    }
    assert_eq!(
        Error::VmBuildCrate {
            file: "images/vm-guest/BUCK".to_owned(),
            line: 7,
        }
        .to_string(),
        "images/vm-guest/BUCK:7: a release_bin( whose crate is not a plain string literal"
    );
}

/// Catches the plan reading the wrong files for the VM files' crates: the `BUCK` and `.bzl`
/// files of the build's directories, at any depth, and nothing else.
#[test]
fn the_vm_builds_build_files_are_its_buck_and_bzl_files() {
    for path in [
        "images/vm-guest/BUCK",
        "images/vm-guest/defs.bzl",
        "images/vm-guest/debs.bzl",
        "images/vm-guest/sub/BUCK",
        "packaging/js-agent-vm/BUCK",
    ] {
        assert!(is_build_file(path), "{path} is a build file");
    }
    for path in [
        "images/vm-guest/README.md",
        "images/vm-guest/fragment.config",
        "images/vm-guest/files/fstab",
        "images/vm-guest/NOTBUCK",
        "images/vm-guest/BUCK.md",
        "BUCK",
        "buildrules.lock.bzl",
        "crates/js-vmm/BUCK",
        "images/vm-guest-notes/BUCK",
        "packaging/js-agent/BUCK",
    ] {
        assert!(!is_build_file(path), "{path} is not");
    }
}

/// Every file under `dir` (relative to `root`), as paths relative to `root`.
fn files_under(root: &Path, dir: &str) -> Vec<String> {
    let mut found = Vec::new();
    let mut pending = vec![root.join(dir)];
    while let Some(at) = pending.pop() {
        for entry in std::fs::read_dir(&at).expect("directory") {
            let path = entry.expect("entry").path();
            if path.is_dir() {
                pending.push(path);
            } else {
                let rel = path.strip_prefix(root).expect("below the root");
                found.push(rel.to_str().expect("utf-8").to_owned());
            }
        }
    }
    found
}

/// The label of js-agent's egress ruleset, which the guest image's test reads, and the file
/// that `crates/js-agent/BUCK` exports under it.
const RULESET: (&str, &str) = (
    "//crates/js-agent:egress_ruleset.nft",
    "src/egress/ruleset.nft",
);

/// Catches the VM files of this repository's js-agent package being built from something the
/// plan does not ship: the build names js-vmm, the guest agent's crate and the image's tool,
/// which ship with their dependencies (source, not tests); every other package its build
/// files name by a `//` label is one of the build's own directories, but for the root's
/// `buildrules.lock.bzl`, which `buildrules sync` writes from the shipped `Cargo.toml` and
/// `Cargo.lock`, and js-agent's [`RULESET`], a file of a released crate's source, which ships as
/// that crate does. A label into another directory fails here until that directory ships.
#[test]
fn this_repositorys_vm_files_are_built_from_what_ships() {
    let root = repo_root();
    let mut named = BTreeSet::new();
    let mut labels = BTreeSet::new();
    for dir in DIRS {
        for file in files_under(&root, dir) {
            if !is_build_file(&file) {
                continue;
            }
            let text = read(&root.join(&file)).expect("build file");
            named.extend(crates(&file, &text).expect("calls"));
            for (at, _) in text.match_indices("\"//") {
                let rest = &text[at + 1..];
                labels.insert(rest[..rest.find('"').expect("closed")].to_owned());
            }
        }
    }
    for crate_name in ["js-guest", "js-vm-image", "js-vmm"] {
        assert!(
            named.contains(crate_name),
            "{crate_name} is named: {named:?}"
        );
    }
    assert!(!labels.is_empty(), "the build files hold labels");
    for label in &labels {
        // `release_bin`'s own template of a crate's label: the crates are `named`.
        if label.contains('{') {
            continue;
        }
        let (package, target) = label.split_once(':').expect("a label has a target");
        let dir = format!("{}/", package.trim_start_matches('/'));
        assert!(
            (package == "//" && target == "buildrules.lock.bzl")
                || label == RULESET.0
                || DIRS.contains(&dir.as_str()),
            "{label} is outside the VM files' build"
        );
    }

    let out = std::process::Command::new(env!("CARGO"))
        .args(["metadata", "--no-deps", "--format-version", "1"])
        .current_dir(&root)
        .output()
        .expect("cargo metadata");
    assert!(out.status.success());
    let json = String::from_utf8(out.stdout).expect("utf-8");
    named.insert("js-agent".to_owned());
    let roots: Vec<String> = named.into_iter().collect();
    let shipped = Metadata::parse(&json)
        .expect("metadata")
        .shipped_dirs(&roots)
        .expect("shipped");
    for member in ["js-guest", "js-vm-image", "js-vmm"] {
        assert!(
            shipped.contains(&format!("crates/{member}")),
            "{member} ships"
        );
    }
    assert!(is_shipped("crates/js-vmm/src/lib.rs", &shipped));
    assert!(is_shipped("crates/js-guest/src/main.rs", &shipped));
    assert!(labels.contains(RULESET.0), "{labels:?}");
    let exports = read(&root.join("crates/js-agent/BUCK")).expect("js-agent's BUCK");
    assert!(exports.contains(&format!("src = \"{}\"", RULESET.1)));
    let ruleset = format!("crates/js-agent/{}", RULESET.1);
    assert!(root.join(&ruleset).is_file(), "{ruleset} exists");
    assert!(is_shipped(&ruleset, &shipped), "{ruleset} ships");
    assert!(!is_shipped(
        "crates/js-vmm/tests/payload_store.rs",
        &shipped
    ));
    assert!(!is_shipped("crates/js-vmm/README.md", &shipped));
    assert!(is_shipped("images/vm-guest/BUCK", &shipped));
    assert!(!is_shipped("images/vm-guest/README.md", &shipped));
}
