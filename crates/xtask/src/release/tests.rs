//! The release decisions that need no git and no cargo: versions, the shipped set, the
//! files a stamp rewrites.

use std::collections::BTreeSet;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use super::stamp::{StampArgs, run as stamp, set_lock_version, set_manifest_version};
use super::*;

fn v(major: u64, minor: u64, patch: u64) -> Version {
    Version {
        major,
        minor,
        patch,
    }
}

fn dirs(list: &[&str]) -> BTreeSet<String> {
    list.iter().map(|d| (*d).to_owned()).collect()
}

fn strings(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| (*s).to_owned()).collect()
}

/// An empty directory of its own for one test.
fn scratch(name: &str) -> PathBuf {
    let dir = std::env::current_exe()
        .expect("test binary")
        .parent()
        .expect("deps")
        .join("xtask-release-unit")
        .join(format!("{name}-{}", std::process::id()));
    // Absent unless a run with this pid left it.
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("scratch");
    dir
}

/// The repository root, two levels above this crate.
fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .expect("repo root")
}

/// Catches a version parser that accepts what is not a release version: a short or long
/// one, a leading zero or plus sign (which would name a tag no release made), a suffix.
#[test]
fn a_version_is_three_plain_decimal_numbers() {
    assert_eq!("1.22.3".parse(), Ok(v(1, 22, 3)));
    for bad in [
        "1.2",
        "1.2.3.4",
        "1.x.3",
        "01.2.3",
        "1.2.+3",
        "1.2.3-rc1",
        "",
    ] {
        assert_eq!(
            bad.parse::<Version>(),
            Err(Error::NotAVersion(bad.to_owned())),
            "{bad:?}"
        );
    }
    assert_eq!(v(1, 22, 3).to_string(), "1.22.3");
    assert_eq!(v(1, 22, 3).tag(), "v1.22.3");
    assert_eq!(
        Error::NotAVersion("x".to_owned()).to_string(),
        "not a version MAJOR.MINOR.PATCH: \"x\""
    );
}

/// Catches reading a tag that is not a release: no `v`, too few parts, a suffix.
#[test]
fn only_v_and_a_version_is_a_release_tag() {
    assert_eq!(Version::parse_tag("v0.1.0"), Some(v(0, 1, 0)));
    assert_eq!(Version::parse_tag("0.1.0"), None);
    assert_eq!(Version::parse_tag("v0.1"), None);
    assert_eq!(Version::parse_tag("v0.1.0-rc1"), None);
    assert_eq!(Version::parse_tag("vnext"), None);
}

/// Catches ordering tags as text, where v0.1.9 would be above v0.1.10 and the next
/// release would repeat a version; and a tag that is not a release counting as one.
#[test]
fn the_latest_tag_is_the_highest_version_not_the_last_text() {
    assert_eq!(latest(["v0.1.9", "v0.1.10", "v0.1.2"]), Some(v(0, 1, 10)));
    assert_eq!(
        latest(["v0.9.0", "v0.10.0", "v1.0.0-rc1", "vnext"]),
        Some(v(0, 10, 0))
    );
    assert_eq!(latest(["nightly", "v1", "stable"]), None);
    assert_eq!(latest([]), None);
}

/// Catches each way the next version can go wrong: no tag must give the workspace version
/// (not 0.0.1 or a patch above it); the workspace version at or below the latest tag must
/// give the tag's patch raised by the distance (so a merged PR never has to touch
/// Cargo.toml, and parallel releases differ); only a workspace version above the tag is
/// used as is (a minor or major bump), and then the next release after it is above it.
#[test]
fn the_next_version_is_the_tag_plus_the_distance_unless_cargo_is_above_it() {
    assert_eq!(next(None, v(0, 1, 0)), v(0, 1, 0));
    assert_eq!(next(Some((v(0, 1, 0), 1)), v(0, 1, 0)), v(0, 1, 1));
    assert_eq!(next(Some((v(0, 1, 7), 1)), v(0, 1, 0)), v(0, 1, 8));
    assert_eq!(next(Some((v(0, 1, 7), 3)), v(0, 1, 0)), v(0, 1, 10));
    assert_eq!(next(Some((v(0, 1, 7), 3)), v(0, 2, 0)), v(0, 2, 0));
    assert_eq!(next(Some((v(0, 1, 7), 3)), v(1, 0, 0)), v(1, 0, 0));
    assert_eq!(next(Some((v(0, 2, 0), 2)), v(0, 2, 0)), v(0, 2, 2));
    assert_eq!(next(Some((v(0, 1, 9), 5)), v(0, 1, 10)), v(0, 1, 10));
}

const METADATA: &str = r#"{
  "workspace_root": "/w",
  "packages": [
    {"name": "app", "manifest_path": "/w/crates/app/Cargo.toml", "dependencies": [
      {"name": "lib", "kind": null, "path": "/w/crates/lib"},
      {"name": "gen", "kind": "build", "path": "/w/crates/gen"},
      {"name": "fake", "kind": "dev", "path": "/w/crates/fake"},
      {"name": "serde", "kind": null, "path": null}
    ]},
    {"name": "lib", "manifest_path": "/w/crates/lib/Cargo.toml", "dependencies": [
      {"name": "app", "kind": null, "path": "/w/crates/app"}
    ]},
    {"name": "gen", "manifest_path": "/w/crates/gen/Cargo.toml", "dependencies": []},
    {"name": "fake", "manifest_path": "/w/crates/fake/Cargo.toml", "dependencies": []},
    {"name": "tools", "manifest_path": "/w/crates/tools/Cargo.toml", "dependencies": [
      {"name": "app", "kind": null, "path": "/w/crates/app"}
    ]},
    {"name": "stray", "manifest_path": "/elsewhere/Cargo.toml", "dependencies": []},
    {"name": "dangling", "manifest_path": "/w/crates/dangling/Cargo.toml", "dependencies": [
      {"name": "ghost", "kind": null, "path": "/w/crates/ghost"}
    ]}
  ]
}"#;

/// Catches a shipped set that is wrong in any direction: a normal or build dependency left
/// out (a change to it would not release), a dev-dependency or a crate that merely depends
/// on a shipped one counted (a test-support change would release), a crate with no path
/// (an external one) treated as a member, and a dependency cycle looping forever.
#[test]
fn the_shipped_crates_are_the_roots_and_their_normal_and_build_dependencies() {
    let metadata = Metadata::parse(METADATA).expect("metadata");
    assert_eq!(
        metadata.shipped_dirs(&strings(&["app"])),
        Ok(dirs(&["crates/app", "crates/gen", "crates/lib"]))
    );
    assert_eq!(
        metadata.shipped_dirs(&strings(&["gen", "fake"])),
        Ok(dirs(&["crates/fake", "crates/gen"]))
    );
}

/// Catches a fail-open graph: a root or path dependency the metadata does not know, and a
/// member outside the workspace root, must refuse rather than be left out of the shipped
/// set (which would silently stop releasing its changes).
#[test]
fn an_unknown_or_foreign_crate_refuses_instead_of_shipping_less() {
    let metadata = Metadata::parse(METADATA).expect("metadata");
    assert_eq!(
        metadata.shipped_dirs(&strings(&["nope"])),
        Err(Error::UnknownCrate("nope".to_owned()))
    );
    assert_eq!(
        metadata.shipped_dirs(&strings(&["dangling"])),
        Err(Error::UnknownCrate("ghost".to_owned()))
    );
    assert_eq!(
        metadata.shipped_dirs(&strings(&["stray"])),
        Err(Error::OutsideWorkspace("stray".to_owned()))
    );
    assert_eq!(
        Error::UnknownCrate("x".to_owned()).to_string(),
        "crate x is not a workspace member"
    );
    assert!(matches!(Metadata::parse("{"), Err(Error::Metadata(_))));
    assert!(matches!(Metadata::parse("{}"), Err(Error::Metadata(_))));
}

/// Catches the decision rule: a docs, markdown, workflow or tests-only change must not
/// ship; source, a manifest or build script of a shipped crate, and the root build inputs
/// must; a crate whose name merely starts with a shipped crate's directory must not.
#[test]
fn only_compiled_files_of_shipped_crates_and_the_root_inputs_ship() {
    let shipped = dirs(&["crates/js-cli", "crates/js-types"]);
    for path in [
        "crates/js-cli/src/main.rs",
        "crates/js-cli/src/deep/mod.rs",
        "crates/js-cli/src/notes.md",
        "crates/js-cli/Cargo.toml",
        "crates/js-types/build.rs",
        "Cargo.toml",
        "Cargo.lock",
        "rust-toolchain.toml",
        "crates/js-cli/example.toml",
        "crates/js-cli/data/table.json",
        "crates/js-cli/srcs/x.rs",
        ".cargo/config.toml",
        ".cargo/config",
        ".cargo/other",
        // The js-lease-server archives carry the host updater's declaration as it is.
        "packaging/js-lease-server/updater.d/js-lease-server.toml",
        // The files the js-agent .deb is made of are compiled into xtask.
        "packaging/js-agent/deb/js-agent-crun.service",
        "packaging/js-agent/deb/js-agent-crun-gpu.service",
        "packaging/js-agent/deb/js-agent-crun-scratch.service",
        "packaging/js-agent/deb/tmpfiles.conf",
        "packaging/js-agent/js-agent.service",
        "packaging/js-agent/tmpfiles.conf",
        "packaging/js-agent/crun_host_setup.sh",
        // The smoke bundle's tree and recipe: the release publishes the bundle.
        "packaging/js-smoke-bundle/bundle.toml",
        "packaging/js-smoke-bundle/tree/bin/smoke",
        // The build of the VM files of js-agent's amd64 package: the guest image's rules and
        // inputs, and the target that lays the files out.
        "images/vm-guest/BUCK",
        "images/vm-guest/debs.bzl",
        "images/vm-guest/defs.bzl",
        "images/vm-guest/files/kbf-guest.service",
        "images/vm-guest/fragment.config",
        "packaging/js-agent-vm/BUCK",
    ] {
        assert!(is_shipped(path, &shipped), "{path} ships");
    }
    for path in [
        "docs/release.md",
        "README.md",
        "crates/js-cli/README.md",
        "crates/js-cli/tests/cli.rs",
        "crates/js-cli/benches/x.rs",
        "crates/js-cli-extra/src/lib.rs",
        "crates/js-cli",
        "crates/js-cli/examples/x.rs",
        "crates/js-cli/tests/data/x.toml",
        "crates/js-cli/docs/x.md",
        "cargo/config.toml",
        "crates/xtask/src/lib.rs",
        "crates/js-conformance/src/lib.rs",
        ".github/workflows/release.yml",
        "coverage-baseline",
        "deny.toml",
        "packaging/js-agent/js-agent-crun.service",
        "packaging/js-agent/tmpfiles-crun.conf",
        "packaging/js-agent/updater.d/js-agent.toml",
        "packaging/js-agent-macos/updater.toml",
        "packaging/js-agent/updater.d/other.toml",
        "packaging/js-lease-server/updater.d/js-agent.toml",
        // Markdown beside the package files is not compiled in; a directory that only starts
        // like theirs is not theirs.
        "packaging/js-agent/deb/README.md",
        "packaging/js-agent/deb-notes/tmpfiles.conf",
        "packaging/js-agent/deb",
        // The smoke bundle's README is in no bundle; a directory that only starts like its
        // directory is not its.
        "packaging/js-smoke-bundle/README.md",
        "packaging/js-smoke-bundle-notes/bundle.toml",
        // The READMEs of the VM files' build are in no package; a directory that only starts
        // like one of its directories is not one.
        "images/vm-guest/README.md",
        "packaging/js-agent-vm/README.md",
        "images/vm-guest-notes/BUCK",
        "packaging/js-agent-vm",
        // The earlier hostkeeper archive package's directories no longer ship.
        "packaging/js-agent/hostkeeper/manifest.toml.in",
        "packaging/js-agent-macos/hostkeeper/units/js-agent.plist",
        "crates/js-cli/Cargo.lock",
    ] {
        assert!(!is_shipped(path, &shipped), "{path} does not ship");
    }
}

/// Catches reporting the wrong path, or one when nothing ships: the first changed path
/// that ships is the reason; a range with only unshipped paths has none.
#[test]
fn the_first_shipped_path_is_named() {
    let shipped = dirs(&["crates/a"]);
    let mixed = strings(&["docs/x.md", "crates/a/src/lib.rs", "Cargo.lock"]);
    let none = BTreeSet::new();
    assert_eq!(
        first_shipped(&mixed, &shipped, &none),
        Some("crates/a/src/lib.rs")
    );
    assert_eq!(
        first_shipped(&strings(&["docs/x.md"]), &shipped, &none),
        None
    );
    assert_eq!(first_shipped(&[], &shipped, &none), None);
    // An included file ships although its place would not.
    let included = dirs(&["crates/a/help.md"]);
    let docs = strings(&["docs/x.md", "crates/a/help.md"]);
    assert_eq!(
        first_shipped(&docs, &shipped, &included),
        Some("crates/a/help.md")
    );
}

/// Catches an include read wrongly: each macro, a path across lines and with `..` and `.`,
/// and the macro named in prose, are read; a path that is not a plain literal is an error
/// naming the line.
#[test]
fn includes_are_read_as_paths_from_the_source() {
    let text = "const A: &str = include_str!(\"../a.toml\");\n\
                const B: &[u8] = include_bytes!(\n  \"./data/b.bin\"\n);\n\
                include!(\"gen/../c.rs\");\n\
                // include_str! reads a file; so does include_bytes! in the docs\n";
    let mut found = include::targets("crates/x/src/deep/lib.rs", text).expect("includes");
    found.sort();
    assert_eq!(
        found,
        [
            "crates/x/src/a.toml",
            "crates/x/src/deep/c.rs",
            "crates/x/src/deep/data/b.bin"
        ]
    );
    assert_eq!(include::targets("a.rs", "fn main() {}"), Ok(vec![]));
    // Exactly `concat!(env!("OUT_DIR"), "<literal>")` is a build script's output, not a
    // repository file: skipped, with a literal include next to it still read.
    assert_eq!(
        include::targets(
            "a.rs",
            "include_bytes!(concat!(env!(\"OUT_DIR\"), \"/x\")); include_str!(\"y\");"
        ),
        Ok(vec!["y".to_owned()])
    );
    assert_eq!(
        include::targets(
            "a.rs",
            "include_str!(\n  concat!( env!( \"OUT_DIR\" ) , \"/x\" )\n);"
        ),
        Ok(vec![])
    );
    // Not a string literal, a raw string and an escape cannot be resolved.
    for (bad, line) in [
        ("\n\ninclude_str!(concat!(\"a\", \"b\"));", 3),
        ("include_bytes!(r\"a\");", 1),
        ("include!(\"a\\\\b\");", 1),
        ("include_str!(", 1),
        ("include_str!(\"unterminated", 1),
        // Every other non-literal include stays an error.
        ("include_bytes!(concat!(env!(\"HOME\"), \"/x\"));", 1),
        ("include_bytes!(concat!(\"a\", \"b\"));", 1),
        ("include_bytes!(env!(\"OUT_DIR\"));", 1),
        ("include_bytes!($path);", 1),
        ("include_bytes!(concat!(env!(\"OUT_DIR\"), some_ident));", 1),
        (
            "include_bytes!(concat!(env!(\"OUT_DIR\"), \"/../src/x.rs\"));",
            1,
        ),
        (
            "include_bytes!(concat!(env!(\"OUT_DIR\"), \"/a\\\\b\"));",
            1,
        ),
        (
            "include_bytes!(concat!(env!(\"OUT_DIR\"), \"/a\", \"/b\"));",
            1,
        ),
    ] {
        assert_eq!(
            include::targets("a.rs", bad),
            Err(Error::Include {
                file: "a.rs".to_owned(),
                line
            }),
            "{bad}"
        );
    }
    assert!(
        Error::Include {
            file: "a.rs".into(),
            line: 2
        }
        .to_string()
        .starts_with("a.rs:2:")
    );
}

const MANIFEST: &str = r#"[workspace]
resolver = "2"

[workspace.package]
version = "0.1.0"
edition = "2024"

[workspace.dependencies]
version = "9.9.9"
"#;

/// Catches reading the workspace version from the wrong place or accepting a manifest
/// without one.
#[test]
fn the_workspace_version_is_read_from_the_manifest() {
    assert_eq!(workspace_version(MANIFEST), Ok(v(0, 1, 0)));
    assert!(matches!(
        workspace_version("[package]\n"),
        Err(Error::Manifest(_))
    ));
    let pre = "[workspace.package]\nversion = \"1.0.0-rc1\"\n";
    assert_eq!(
        workspace_version(pre),
        Err(Error::NotAVersion("1.0.0-rc1".to_owned()))
    );
}

/// Catches a stamp that edits another table's `version` (a dependency named version, a
/// crate's own), loses the lines around it, or silently does nothing when there is no
/// line to set.
#[test]
fn the_stamp_sets_only_the_workspace_package_version() {
    let set = set_manifest_version(MANIFEST, v(0, 2, 5)).expect("set");
    assert_eq!(
        set,
        MANIFEST.replace("version = \"0.1.0\"", "version = \"0.2.5\"")
    );
    let before = "[package]\nversion = \"7.7.7\"\n\n[workspace.package]\nversion.workspace = true\nversion = \"0.1.0\"\n";
    assert_eq!(
        set_manifest_version(before, v(0, 1, 1)),
        Ok("[package]\nversion = \"7.7.7\"\n\n[workspace.package]\nversion.workspace = true\nversion = \"0.1.1\"\n".to_owned())
    );
    assert_eq!(
        set_manifest_version("[workspace.package]\nedition = \"2024\"\n", v(0, 1, 1)),
        Err(Error::NoVersionLine)
    );
    assert_eq!(
        set_manifest_version("[package]\nversion = \"1.0.0\"\n", v(0, 1, 1)),
        Err(Error::NoVersionLine)
    );
    // Only the first version line of the table is set.
    assert_eq!(
        set_manifest_version(
            "[workspace.package]\nversion = \"1.0.0\"\nversion = \"2.0.0\"\n",
            v(0, 1, 1)
        ),
        Ok("[workspace.package]\nversion = \"0.1.1\"\nversion = \"2.0.0\"\n".to_owned())
    );
    // A version line without an equals sign is not one.
    assert_eq!(
        set_manifest_version("[workspace.package]\nversioned = \"1\"\n", v(0, 1, 1)),
        Err(Error::NoVersionLine)
    );
}

const LOCK: &str = r#"# This file is automatically @generated by Cargo.
version = 4

[[package]]
name = "app"
version = "0.1.0"
dependencies = [
 "serde",
]

[[package]]
name = "serde"
version = "0.1.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "abc"

[[package]]
name = "other"
version = "2.0.0"
"#;

/// Catches a lock file the build would reject: a workspace member (no `source`) left at
/// the old version fails `cargo build --locked`; an external crate that happens to have
/// the same number must not be touched, and neither must a member at another version.
#[test]
fn the_stamp_moves_workspace_members_in_the_lock_file_and_nothing_else() {
    let set = set_lock_version(LOCK, v(0, 1, 0), v(0, 1, 4));
    let expected = LOCK.replacen("version = \"0.1.0\"", "version = \"0.1.4\"", 1);
    assert_eq!(set, expected);
    assert_eq!(set_lock_version(LOCK, v(0, 1, 0), v(0, 1, 0)), LOCK);
    // And back again.
    assert_eq!(set_lock_version(&set, v(0, 1, 4), v(0, 1, 0)), LOCK);
}

/// Catches the stamp verb leaving the two files out of step, writing without reading
/// both first, and each failure (a missing file, an unreadable version, a file that
/// cannot be written) going unreported.
#[test]
fn stamp_rewrites_both_files_and_reports_each_failure() {
    let dir = scratch("stamp");
    std::fs::write(dir.join("Cargo.toml"), MANIFEST).expect("manifest");
    std::fs::write(dir.join("Cargo.lock"), LOCK).expect("lock");
    let args = |to, dir: &Path| StampArgs {
        to,
        repo_dir: dir.to_owned(),
    };
    let said = stamp(&args(v(0, 3, 0), &dir)).expect("stamp");
    assert!(said.ends_with(": 0.1.0 -> 0.3.0"), "{said}");
    let manifest = std::fs::read_to_string(dir.join("Cargo.toml")).expect("read");
    assert_eq!(workspace_version(&manifest), Ok(v(0, 3, 0)));
    let lock = std::fs::read_to_string(dir.join("Cargo.lock")).expect("read");
    assert_eq!(lock, set_lock_version(LOCK, v(0, 1, 0), v(0, 3, 0)));

    // No manifest, no lock, an unreadable version, a version line to set but no
    // permission to write either file.
    let empty = scratch("stamp-empty");
    assert!(matches!(
        stamp(&args(v(1, 0, 0), &empty)),
        Err(Error::Io { .. })
    ));
    std::fs::write(empty.join("Cargo.toml"), MANIFEST).expect("manifest");
    assert!(matches!(
        stamp(&args(v(1, 0, 0), &empty)),
        Err(Error::Io { .. })
    ));
    std::fs::write(empty.join("Cargo.lock"), LOCK).expect("lock");
    std::fs::write(
        empty.join("Cargo.toml"),
        "[workspace.package]\nedition = \"2024\"\n",
    )
    .expect("manifest");
    assert!(matches!(
        stamp(&args(v(1, 0, 0), &empty)),
        Err(Error::Manifest(_))
    ));
    std::fs::write(
        empty.join("Cargo.toml"),
        "[workspace.package]\nversion.workspace = true\n",
    )
    .expect("manifest");
    assert!(matches!(
        stamp(&args(v(1, 0, 0), &empty)),
        Err(Error::Manifest(_))
    ));
    // A version only a dotted key sets: read by toml, but there is no line to rewrite.
    std::fs::write(
        empty.join("Cargo.toml"),
        "[workspace]\npackage.version = \"0.1.0\"\n",
    )
    .expect("manifest");
    assert_eq!(stamp(&args(v(1, 0, 0), &empty)), Err(Error::NoVersionLine));
    std::fs::write(empty.join("Cargo.toml"), MANIFEST).expect("manifest");
    let mode = |path: &Path, mode: u32| {
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).expect("permissions");
    };
    mode(&empty.join("Cargo.toml"), 0o444);
    assert!(matches!(
        stamp(&args(v(1, 0, 0), &empty)),
        Err(Error::Io { .. })
    ));
    mode(&empty.join("Cargo.toml"), 0o644);
    mode(&empty.join("Cargo.lock"), 0o444);
    assert!(matches!(
        stamp(&args(v(1, 0, 0), &empty)),
        Err(Error::Io { .. })
    ));
}

/// Catches `release stamp` and the lock file drifting apart in this repository: the stamp
/// moves every package without a source, which is right only while every workspace member
/// has the workspace version. A member with a version of its own would be stamped wrong
/// and `cargo build --locked` would fail in the release build, not here.
#[test]
fn every_workspace_package_in_the_lock_has_the_workspace_version() {
    let root = repo_root();
    let manifest = std::fs::read_to_string(root.join("Cargo.toml")).expect("Cargo.toml");
    let lock = std::fs::read_to_string(root.join("Cargo.lock")).expect("Cargo.lock");
    let version = workspace_version(&manifest).expect("workspace version");
    let members = lock
        .split("[[package]]")
        .skip(1)
        .filter(|package| !package.contains("\nsource = "))
        .count();
    assert!(members > 10, "{members} workspace packages in the lock");
    let at_version = format!("\nversion = \"{version}\"\n");
    for package in lock
        .split("[[package]]")
        .skip(1)
        .filter(|package| !package.contains("\nsource = "))
    {
        assert!(package.contains(&at_version), "{package}");
    }
    // And a stamp leaves no workspace package behind at the old version, and every package
    // from a source as it was: a git dependency that happens to be at the workspace's version
    // (a hostkeeper crate pinned by git) is not the workspace's to stamp.
    let stamped = set_lock_version(&lock, version, v(99, 0, 0));
    let packages = |lock: &str| -> (Vec<String>, Vec<String>) {
        lock.split("[[package]]")
            .skip(1)
            .map(str::to_owned)
            .partition(|package| !package.contains("\nsource = "))
    };
    let (members, sourced) = packages(&stamped);
    assert!(members.len() > 10);
    let at_new = "\nversion = \"99.0.0\"\n";
    for package in &members {
        assert!(package.contains(at_new), "{package}");
        assert!(!package.contains(&at_version), "{package}");
    }
    assert_eq!(sourced, packages(&lock).1);
}

/// Catches the shipped set of this repository being wrong: it must hold the three shipped
/// binaries and what they link, and none of the crates that only test or build the
/// repository, whose changes must not release.
#[test]
fn this_repositorys_shipped_crates() {
    let root = repo_root();
    let out = std::process::Command::new(env!("CARGO"))
        .args(["metadata", "--no-deps", "--format-version", "1"])
        .current_dir(&root)
        .output()
        .expect("cargo metadata");
    assert!(out.status.success());
    let json = String::from_utf8(out.stdout).expect("utf-8");
    let roots = strings(&[
        "js-lease-server",
        "js-cli",
        "js-agent",
        "js-bundle-cli",
        "js-mdm",
    ]);
    let shipped = Metadata::parse(&json)
        .expect("metadata")
        .shipped_dirs(&roots)
        .expect("shipped");
    for member in [
        "js-agent",
        "js-agent-usage",
        "js-agent-wire",
        "js-cli",
        "js-bundle",
        "js-bundle-cli",
        "js-client",
        "js-lease-server",
        "js-mac-provision",
        "js-mac-session",
        "js-mdm",
        "js-mdm-core",
        "js-host-step",
        "js-oci",
        "js-provider",
        "js-registry",
        "js-types",
    ] {
        assert!(
            shipped.contains(&format!("crates/{member}")),
            "{member} ships"
        );
    }
    // The tools, the conformance suites and the fake host pool are not shipped: only tests
    // link them.
    for member in ["xtask", "js-coverage", "js-conformance", "js-pool-fake"] {
        assert!(
            !shipped.contains(&format!("crates/{member}")),
            "{member} does not"
        );
    }
    assert!(is_shipped("crates/js-agent/src/main.rs", &shipped));
    assert!(!is_shipped("crates/js-conformance/src/lib.rs", &shipped));
}

/// Catches an io error that loses the path or the reason.
#[test]
fn an_io_error_names_the_file() {
    let missing = scratch("io").join("absent");
    let Err(error) = read(&missing) else {
        panic!("a missing file is an error")
    };
    let text = error.to_string();
    assert!(text.starts_with(&missing.display().to_string()), "{text}");
    assert!(text.contains("No such file"), "{text}");
    assert!(matches!(
        write(&missing.join("x"), ""),
        Err(Error::Io { .. })
    ));
}

/// The refusal of a binary that is not a build of the version names the binary and the version.
#[test]
fn a_binary_of_another_version_is_refused_by_name() {
    let error = Error::VersionNotInBinary {
        path: "target/release/js-agent".to_owned(),
        version: "1.2.3".to_owned(),
    };
    assert_eq!(
        error.to_string(),
        "target/release/js-agent does not hold the version 1.2.3 and its runtimes line: it is not a build of that version"
    );
}

/// Pins the crates `release plan` treats as shipped binaries by default: the lease server,
/// `js`, the agent, `js-bundle` and `js-mdm`. A binary the release workflow
/// builds but this list omits would never trigger a release when only it changes.
#[test]
fn the_default_ship_roots_are_the_released_binaries_crates() {
    #[derive(clap::Parser)]
    struct Cli {
        #[command(flatten)]
        plan: plan::PlanArgs,
    }
    let cli = <Cli as clap::Parser>::try_parse_from(["xtask", "--head", "abc"]).expect("parses");
    assert_eq!(
        cli.plan.ship,
        [
            "js-lease-server",
            "js-cli",
            "js-agent",
            "js-bundle-cli",
            "js-mdm"
        ]
    );
}

/// Catches a next-version that does not raise the patch by one, or that changes the major or
/// the minor, or that prints something other than the `version=` line the workflow appends to
/// its output.
#[test]
fn next_version_raises_the_patch_by_one_and_prints_the_output_line() {
    use super::next_version::{NextVersionArgs, after, run as next_version};
    assert_eq!(after("0.0.0"), Ok(v(0, 0, 1)));
    assert_eq!(after("1.22.39"), Ok(v(1, 22, 40)));
    assert_eq!(after("1.2.9"), Ok(v(1, 2, 10)));
    let said = next_version(&NextVersionArgs {
        version: "3.4.5".to_owned(),
        output: None,
    });
    assert_eq!(said, Ok("version=3.4.6".to_owned()));
}

/// Catches a next-version that takes a version the release never makes (empty, a leading zero,
/// two or four parts, a non-digit, a space, a sign) and does not name it in the refusal.
#[test]
fn next_version_refuses_each_malformed_version_naming_it() {
    use super::next_version::after;
    for bad in [
        "",
        "1.02.3",
        "01.2.3",
        "1.2.03",
        "1.2",
        "1.2.3.4",
        "1.x.3",
        "1.2.3-rc1",
        " 1.2.3",
        "1.2.3 ",
        "1. 2.3",
        "1.2.+3",
        "v1.2.3",
        "1.2.3\n",
        "-1.2.3",
    ] {
        let refused = after(bad).expect_err(bad);
        assert_eq!(refused, Error::NotAVersion(bad.to_owned()));
        assert!(
            refused.to_string().contains(&format!("{bad:?}")),
            "{refused}"
        );
    }
}

/// Catches a patch of the largest number wrapping to zero (a version below the one given) or
/// a number above `u64` being taken as a version.
#[test]
fn next_version_refuses_a_patch_that_cannot_be_raised() {
    use super::next_version::after;
    let largest = u64::MAX;
    assert_eq!(after(&format!("1.2.{}", largest - 1)), Ok(v(1, 2, largest)));
    let top = format!("1.2.{largest}");
    let refused = after(&top).expect_err("overflow");
    assert_eq!(refused, Error::PatchOverflow(top.clone()));
    assert!(refused.to_string().contains(&top), "{refused}");
    let beyond = format!("1.2.{largest}0");
    assert_eq!(after(&beyond), Err(Error::NotAVersion(beyond)));
}

/// Catches a next-version that overwrites the output file instead of appending to it (the
/// other steps' outputs would be lost), writes it without the line end, or reports a file that
/// cannot be written as success.
#[test]
fn next_version_appends_its_line_to_the_output_file_and_reports_a_file_it_cannot_write() {
    use super::next_version::{NextVersionArgs, run as next_version};
    let dir = scratch("next-version");
    let out = dir.join("output");
    std::fs::write(&out, "other=1\n").expect("earlier output");
    let args = |output: &Path, version: &str| NextVersionArgs {
        version: version.to_owned(),
        output: Some(output.to_owned()),
    };
    assert_eq!(
        next_version(&args(&out, "0.7.0")),
        Ok("version=0.7.1".to_owned())
    );
    assert_eq!(
        std::fs::read_to_string(&out).expect("read"),
        "other=1\nversion=0.7.1\n"
    );
    // A directory cannot be opened for appending; a bad version writes nothing.
    assert!(matches!(
        next_version(&args(&dir, "0.7.0")),
        Err(Error::Io { .. })
    ));
    assert_eq!(
        next_version(&args(&out, "0.7")),
        Err(Error::NotAVersion("0.7".to_owned()))
    );
    assert_eq!(
        std::fs::read_to_string(&out).expect("read"),
        "other=1\nversion=0.7.1\n"
    );
}
