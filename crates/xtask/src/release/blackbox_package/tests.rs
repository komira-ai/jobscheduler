//! `release blackbox-package`: the address, digest and size of a release's linux-amd64 package
//! and of its server tarball whose files are as published, and each refusal, by its full message.

use std::path::Path;

use js_testkit::dir::TestDir;

use super::*;

const VERSION: Version = Version {
    major: 1,
    minor: 2,
    patch: 3,
};

const PACKAGE: &str = "js-agent_1.2.3_amd64.deb";
const URL: &str =
    "https://github.com/komira-ai/jobscheduler/releases/download/v1.2.3/js-agent_1.2.3_amd64.deb";

const TARBALL: &str = "js-lease-server-1.2.3-x86_64-unknown-linux-musl.tar.gz";
const TARBALL_URL: &str = "https://github.com/komira-ai/jobscheduler/releases/download/v1.2.3/js-lease-server-1.2.3-x86_64-unknown-linux-musl.tar.gz";

/// The package's bytes in these tests.
const BYTES: &[u8] = b"!<arch>\ndebian-binary...";

/// The server tarball's bytes in these tests.
const TARBALL_BYTES: &[u8] = b"\x1f\x8bserver tarball bytes";

/// A scratch directory of its own for one test.
fn scratch(name: &str) -> TestDir {
    TestDir::under(std::env::temp_dir(), name)
}

/// `dir` laid out as `publish` leaves `dist`: the amd64 and the arm64 package, the server tarball
/// and a `SHA256SUMS` over all three (the amd64 package and the tarball in binary mode), as
/// `sha256sum` writes it.
fn lay_out(dir: &Path) {
    let other = "js-agent_1.2.3_arm64.deb";
    std::fs::write(dir.join(PACKAGE), BYTES).expect("package");
    std::fs::write(dir.join(other), b"arm64").expect("other package");
    std::fs::write(dir.join(TARBALL), TARBALL_BYTES).expect("tarball");
    let sums = format!(
        "{}  {other}\n{} *{PACKAGE}\n{} *{TARBALL}\n",
        sha256_hex(b"arm64"),
        sha256_hex(BYTES),
        sha256_hex(TARBALL_BYTES)
    );
    std::fs::write(dir.join(SUMS), sums).expect("sums");
}

fn args(dir: &Path, output: Option<PathBuf>) -> PackageArgs {
    PackageArgs {
        dist: dir.to_path_buf(),
        repo: "komira-ai/jobscheduler".to_owned(),
        version: VERSION,
        output,
    }
}

/// Asserts that a release laid out as published gives the release's address of its amd64
/// package and of its server tarball under the tag `v1.2.3`, each one's SHA-256 and its size in
/// bytes (not the arm64 package's), and appends exactly those six lines to `--output` after what
/// it held.
#[test]
fn a_published_release_gives_the_amd64_package_address_digest_and_size() {
    let dir = scratch("blackbox-package-ok");
    lay_out(&dir);
    let output = dir.join("github-output");
    std::fs::write(&output, "earlier=kept\n").expect("output");
    let lines = run(&args(&dir, Some(output.clone()))).expect("the package");
    let want = format!(
        "url={URL}\nsha256={}\nsize={}\nlease_server_url={TARBALL_URL}\nlease_server_sha256={}\nlease_server_size={}",
        sha256_hex(BYTES),
        BYTES.len(),
        sha256_hex(TARBALL_BYTES),
        TARBALL_BYTES.len()
    );
    assert_eq!(lines, want);
    assert_eq!(
        std::fs::read_to_string(&output).expect("output"),
        format!("earlier=kept\n{want}\n")
    );
}

/// Asserts that without `--output` the lines are returned and no file is written.
#[test]
fn without_output_nothing_is_written() {
    let dir = scratch("blackbox-package-no-output");
    lay_out(&dir);
    let before = std::fs::read_dir(&*dir).expect("dir").count();
    assert!(run(&args(&dir, None)).is_ok());
    assert_eq!(std::fs::read_dir(&*dir).expect("dir").count(), before);
}

/// Asserts that a repository that is not `<owner>/<name>` of plain names is refused before
/// anything is read (the directory does not exist, and the error is not about it).
#[test]
fn a_repository_that_is_not_two_plain_names_is_refused_first() {
    let dir = scratch("blackbox-package-repo");
    for repo in [
        "jobscheduler",
        "komira-ai/job scheduler",
        "komira-ai/job?x=1",
    ] {
        let mut a = args(&dir.join("missing"), None);
        a.repo = repo.to_owned();
        assert_eq!(
            run(&a).expect_err(repo).to_string(),
            format!(
                "--repo {repo:?} is not <owner>/<name> of ASCII letters, digits, `.`, `_` and `-`, each starting with a letter or digit"
            )
        );
    }
}

/// One change to a laid-out release directory.
type Change = Box<dyn Fn(&Path)>;

/// Asserts the refusals of the files around the package: no `SHA256SUMS`, a line of it that is
/// not `<sha256>  <name>`, the package listed no time or twice, a package that is not the listed
/// file, and no package; and that a refusal appends nothing to `--output`.
#[test]
fn the_package_is_held_to_the_sums() {
    let cases: Vec<(&str, Change, String)> = vec![
        (
            "no-sums",
            Box::new(|d: &Path| std::fs::remove_file(d.join(SUMS)).expect("rm")),
            "SHA256SUMS: No such file or directory (os error 2)".to_owned(),
        ),
        (
            "bad-line",
            Box::new(|d: &Path| {
                let sums = std::fs::read_to_string(d.join(SUMS)).expect("sums");
                std::fs::write(d.join(SUMS), format!("{sums}not a sum\n")).expect("sums");
            }),
            "SHA256SUMS line 4 is not `<sha256>  <name>`: \"not a sum\"".to_owned(),
        ),
        (
            "unlisted",
            Box::new(|d: &Path| {
                let sums = format!("{}  js-agent_1.2.3_arm64.deb\n", sha256_hex(b"arm64"));
                std::fs::write(d.join(SUMS), sums).expect("sums");
            }),
            format!("SHA256SUMS lists {PACKAGE} 0 times, not once"),
        ),
        (
            "twice",
            Box::new(|d: &Path| {
                let sums = std::fs::read_to_string(d.join(SUMS)).expect("sums");
                std::fs::write(d.join(SUMS), format!("{sums}{sums}")).expect("sums");
            }),
            format!("SHA256SUMS lists {PACKAGE} 2 times, not once"),
        ),
        (
            "other-bytes",
            Box::new(|d: &Path| std::fs::write(d.join(PACKAGE), b"other").expect("package")),
            format!(
                "{PACKAGE} has sha256 {}, not the {} SHA256SUMS lists",
                sha256_hex(b"other"),
                sha256_hex(BYTES)
            ),
        ),
        (
            "no-package",
            Box::new(|d: &Path| std::fs::remove_file(d.join(PACKAGE)).expect("rm")),
            format!("{PACKAGE}: No such file or directory (os error 2)"),
        ),
    ];
    for (name, change, says) in cases {
        let dir = scratch(&format!("blackbox-package-{name}"));
        lay_out(&dir);
        change(&dir);
        let output = dir.join("github-output");
        let e = run(&args(&dir, Some(output.clone()))).expect_err(name);
        // An I/O error names the full path; the rest of the message is compared whole.
        let shown = e.to_string().replace(&format!("{}/", dir.display()), "");
        assert_eq!(shown, says, "{name}");
        assert!(!output.exists(), "{name}");
    }
}

/// Asserts that an output file that cannot be opened for appending is an I/O error naming it.
#[test]
fn an_output_that_cannot_be_written_is_an_error() {
    let dir = scratch("blackbox-package-output-dir");
    lay_out(&dir);
    let e = run(&args(&dir, Some(dir.to_path_buf()))).expect_err("a directory");
    assert!(
        matches!(&e, Error::Release(crate::release::Error::Io { path, .. }) if *path == dir.display().to_string()),
        "{e}"
    );
}

/// Asserts that a release whose server tarball is not as published (unlisted, listed twice, other
/// bytes than the listed ones, or missing) is refused by the full message and that nothing is
/// appended: the package alone, with no server, never reaches `--output`.
#[test]
fn a_release_whose_server_tarball_is_not_as_published_writes_neither_value() {
    let cases: Vec<(&str, Change, String)> = vec![
        (
            "tarball-unlisted",
            Box::new(|d: &Path| {
                let sums = format!("{} *{PACKAGE}\n", sha256_hex(BYTES));
                std::fs::write(d.join(SUMS), sums).expect("sums");
            }),
            format!("SHA256SUMS lists {TARBALL} 0 times, not once"),
        ),
        (
            "tarball-twice",
            Box::new(|d: &Path| {
                let sums = std::fs::read_to_string(d.join(SUMS)).expect("sums");
                let line = format!("{} *{TARBALL}\n", sha256_hex(TARBALL_BYTES));
                std::fs::write(d.join(SUMS), format!("{sums}{line}")).expect("sums");
            }),
            format!("SHA256SUMS lists {TARBALL} 2 times, not once"),
        ),
        (
            "tarball-other-bytes",
            Box::new(|d: &Path| std::fs::write(d.join(TARBALL), b"other").expect("tarball")),
            format!(
                "{TARBALL} has sha256 {}, not the {} SHA256SUMS lists",
                sha256_hex(b"other"),
                sha256_hex(TARBALL_BYTES)
            ),
        ),
        (
            "tarball-missing",
            Box::new(|d: &Path| std::fs::remove_file(d.join(TARBALL)).expect("rm")),
            format!("{TARBALL}: No such file or directory (os error 2)"),
        ),
    ];
    for (name, change, says) in cases {
        let dir = scratch(&format!("blackbox-package-{name}"));
        lay_out(&dir);
        change(&dir);
        let output = dir.join("github-output");
        let e = run(&args(&dir, Some(output.clone()))).expect_err(name);
        let shown = e.to_string().replace(&format!("{}/", dir.display()), "");
        assert_eq!(shown, says, "{name}");
        assert!(!output.exists(), "{name}");
    }
}
