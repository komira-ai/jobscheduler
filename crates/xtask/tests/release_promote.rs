//! `cargo xtask release promote`, run as the built binary with a stand-in `gh` (a small shell
//! script in the scratch directory that answers the calls the verb makes from files there and
//! copies each uploaded file under the name it was uploaded as): what reaches the release, name
//! and bytes, what is printed, and the exit statuses (0 when the files are on the release, 1 when
//! they are not, 2 for flags that do not fit). The real `gh` is never started and nothing touches
//! the network.

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Output};
use std::sync::Mutex;

use js_testkit::dir::TestDir;
use sha2::{Digest, Sha256};

/// A script being written is a file open for writing: one test at a time writes and starts its
/// stand-in, or another test's child could hold the descriptor and fail the start ("text file
/// busy").
static SERIAL: Mutex<()> = Mutex::new(());

const DEB: &str = "js-agent_1.2.3_arm64.deb";
const BUNDLE: &str = "js-agent_1.2.3_arm64.deb.sigstore.json";
const DEB_BYTES: &[u8] = b"the arm64 package";
const BUNDLE_BYTES: &[u8] = b"{\"bundle\":\"of this run\"}";

/// The stand-in `gh`: the read of release `v1.2.3` of `o/r` prints `release.json`; an upload
/// to release 7 copies its `--input` to `uploads/<name>`; the download of asset `<id>` prints
/// `assets/<id>`; any other call exits 9. Every call is appended to `calls`.
fn stand_in(dir: &Path) -> String {
    let d = dir.display();
    format!(
        "#!/bin/sh\n\
         printf '%s\\n' \"$*\" >> '{d}/calls'\n\
         case \"$2\" in\n\
         repos/o/r/releases/tags/v1.2.3) cat '{d}/release.json' ;;\n\
         --method) name=\"${{6#https://uploads.github.com/repos/o/r/releases/7/assets?name=}}\"; cp \"$8\" '{d}/uploads/'\"$name\" ;;\n\
         -H) cat '{d}/assets/'\"${{4#repos/o/r/releases/assets/}}\" ;;\n\
         *) exit 9 ;;\n\
         esac\n"
    )
}

/// A scratch directory with `dist` (the package, listed in SHA256SUMS, and its bundle), the
/// stand-in `gh`, and a release that holds `assets` (id, name, bytes).
fn rig(name: &str, assets: &[(u64, &str, &[u8])]) -> TestDir {
    let dir = TestDir::under(env!("CARGO_TARGET_TMPDIR"), name);
    for sub in ["dist", "uploads", "assets"] {
        std::fs::create_dir(dir.join(sub)).expect("dir");
    }
    std::fs::write(dir.join("dist").join(DEB), DEB_BYTES).expect("deb");
    std::fs::write(dir.join("dist").join(BUNDLE), BUNDLE_BYTES).expect("bundle");
    let sums = format!("{}  {DEB}\n", hex::encode(Sha256::digest(DEB_BYTES)));
    std::fs::write(dir.join("dist/SHA256SUMS"), sums).expect("sums");
    let listed: Vec<String> = assets
        .iter()
        .map(|(id, name, bytes)| {
            std::fs::write(dir.join("assets").join(id.to_string()), bytes).expect("asset");
            format!(r#"{{"id":{id},"name":"{name}","state":"uploaded"}}"#)
        })
        .collect();
    let release = format!(r#"{{"id":7,"assets":[{}]}}"#, listed.join(","));
    std::fs::write(dir.join("release.json"), release).expect("release");
    dir
}

/// Runs `release promote` of the package and its bundle in `dir`'s `dist`, with `gh` as the
/// GitHub CLI.
fn promote(dir: &TestDir, gh: &Path) -> Output {
    Command::new(env!("CARGO_BIN_EXE_xtask"))
        .args(["release", "promote", "--repo", "o/r", "--tag", "v1.2.3"])
        .arg("--dir")
        .arg(dir.join("dist"))
        .args(["--asset", DEB, "--asset", BUNDLE])
        .arg("--gh")
        .arg(gh)
        .output()
        .expect("run xtask")
}

/// Writes the stand-in `gh` of `dir` and runs the verb with it.
fn promote_with_stand_in(dir: &TestDir) -> Output {
    let _serial = SERIAL
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let gh = dir.join("gh");
    std::fs::write(&gh, stand_in(dir)).expect("script");
    std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).expect("mode");
    promote(dir, &gh)
}

/// The names and bytes that reached the release, by name.
fn uploads(dir: &TestDir) -> Vec<(String, Vec<u8>)> {
    let mut found: Vec<(String, Vec<u8>)> = std::fs::read_dir(dir.join("uploads"))
        .expect("uploads")
        .map(|entry| {
            let entry = entry.expect("entry");
            let name = entry.file_name().into_string().expect("utf-8");
            (name, std::fs::read(entry.path()).expect("upload"))
        })
        .collect();
    found.sort();
    found
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8(bytes.to_vec()).expect("utf-8")
}

/// Asserts that a release with neither file gets the package and its bundle, each under its
/// own name with the bytes of `dist`, and that the verb exits 0 and says so for each.
#[test]
fn the_package_and_its_bundle_reach_the_release_with_their_bytes() {
    let dir = rig("promote-bin-both", &[]);
    let out = promote_with_stand_in(&dir);
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert_eq!(
        text(&out.stdout),
        format!(
            "{DEB}: uploaded to the release v1.2.3\n{BUNDLE}: uploaded to the release v1.2.3\n"
        )
    );
    assert_eq!(
        uploads(&dir),
        [
            (DEB.to_owned(), DEB_BYTES.to_vec()),
            (BUNDLE.to_owned(), BUNDLE_BYTES.to_vec()),
        ]
    );
}

/// Asserts that a package on the release with the same bytes and a bundle of an earlier run
/// are kept: nothing is uploaded and the verb exits 0.
#[test]
fn files_already_on_the_release_are_kept() {
    let dir = rig(
        "promote-bin-kept",
        &[
            (11, DEB, DEB_BYTES),
            (12, BUNDLE, &b"an earlier bundle"[..]),
        ],
    );
    let out = promote_with_stand_in(&dir);
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert_eq!(
        text(&out.stdout),
        format!(
            "{DEB} is on the release v1.2.3 already, with the same bytes: kept\n{BUNDLE} is on the release v1.2.3 already: kept\n"
        )
    );
    assert_eq!(uploads(&dir), Vec::<(String, Vec<u8>)>::new());
}

/// Asserts that a package on the release with other bytes exits 1 with the refusal on stderr,
/// and that nothing is uploaded.
#[test]
fn a_package_on_the_release_with_other_bytes_exits_1_and_uploads_nothing() {
    let dir = rig("promote-bin-differs", &[(11, DEB, &b"another build"[..])]);
    let out = promote_with_stand_in(&dir);
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(text(&out.stdout), "");
    assert_eq!(
        text(&out.stderr),
        format!(
            "xtask: the release v1.2.3 holds a {DEB} that differs from this run's; a published release is never changed (docs/release.md)\n"
        )
    );
    assert_eq!(uploads(&dir), Vec::<(String, Vec<u8>)>::new());
}

/// Asserts that a `gh` that fails exits 1 naming the call, its status and what it printed, and
/// that a `gh` that cannot be started exits 1 naming it.
#[test]
fn a_gh_that_fails_or_does_not_start_exits_1() {
    let dir = rig("promote-bin-gh-fails", &[]);
    let gh = dir.join("failing-gh");
    {
        let _serial = SERIAL
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        std::fs::write(&gh, "#!/bin/sh\necho 'HTTP 404: Not Found' >&2\nexit 1\n").expect("script");
        std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).expect("mode");
    }
    let out = promote(&dir, &gh);
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(
        text(&out.stderr),
        format!(
            "xtask: {} api repos/o/r/releases/tags/v1.2.3 failed (exit status: 1): HTTP 404: Not Found\n",
            gh.display()
        )
    );

    let missing = dir.join("no-gh");
    let out = promote(&dir, &missing);
    assert_eq!(out.status.code(), Some(1));
    let err = text(&out.stderr);
    assert!(
        err.starts_with(&format!("xtask: cannot run {}: ", missing.display())),
        "{err}"
    );
    assert_eq!(uploads(&dir), Vec::<(String, Vec<u8>)>::new());
}

/// Asserts that the verb without an `--asset` exits 2 and runs nothing.
#[test]
fn without_an_asset_the_verb_exits_2() {
    let out = Command::new(env!("CARGO_BIN_EXE_xtask"))
        .args([
            "release", "promote", "--repo", "o/r", "--tag", "v1.2.3", "--dir", "dist",
        ])
        .output()
        .expect("run xtask");
    assert_eq!(out.status.code(), Some(2));
    assert!(
        text(&out.stderr).contains("--asset"),
        "{}",
        text(&out.stderr)
    );
}
