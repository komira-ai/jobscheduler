//! `release promote` against a stand-in GitHub: a release kept in memory that answers the calls
//! of `gh` the verb makes and records what is uploaded to it, name and bytes. No program is
//! started and no network is used.

use js_testkit::dir::TestDir;
use sha2::{Digest, Sha256};

use super::*;

const DEB: &str = "js-agent_1.2.3_arm64.deb";
const BUNDLE: &str = "js-agent_1.2.3_arm64.deb.sigstore.json";
const TAG: &str = "v1.2.3";
const TAGS_PATH: &str = "repos/o/r/releases/tags/v1.2.3";

/// The bytes of the package and of its bundle in `dist`.
const DEB_BYTES: &[u8] = b"the arm64 package";
const BUNDLE_BYTES: &[u8] = b"{\"bundle\":\"of this run\"}";

/// One asset of the stand-in release: its id, name, upload state and bytes.
struct Asset {
    id: u64,
    name: &'static str,
    state: &'static str,
    bytes: Vec<u8>,
}

fn asset(id: u64, name: &'static str, bytes: &[u8]) -> Asset {
    Asset {
        id,
        name,
        state: "uploaded",
        bytes: bytes.to_vec(),
    }
}

/// The release with id 7 the stand-in `gh` answers for, and what reached it.
struct Github {
    /// The answer to the read of the release, when not the release's own.
    answer: Option<Vec<u8>>,
    assets: Vec<Asset>,
    /// The arguments of every call, in order.
    calls: Vec<Vec<String>>,
    /// The name and bytes of every upload, in order.
    uploads: Vec<(String, Vec<u8>)>,
    /// The call (by its first differing argument) that fails, as a `gh` that exits 1.
    failing: Option<&'static str>,
}

impl Github {
    fn with(assets: Vec<Asset>) -> Github {
        Github {
            answer: None,
            assets,
            calls: Vec::new(),
            uploads: Vec::new(),
            failing: None,
        }
    }

    fn release_json(&self) -> Vec<u8> {
        let assets: Vec<Value> = self
            .assets
            .iter()
            .map(|a| serde_json::json!({"id": a.id, "name": a.name, "state": a.state}))
            .collect();
        serde_json::json!({"id": 7, "tag_name": TAG, "assets": assets})
            .to_string()
            .into_bytes()
    }

    /// Answers one call of `gh`, as GitHub would.
    fn call(&mut self, args: &[String]) -> Result<Vec<u8>, crate::release::Error> {
        self.calls.push(args.to_vec());
        let args: Vec<&str> = args.iter().map(String::as_str).collect();
        if let Some(failing) = self.failing.filter(|f| args.contains(f)) {
            return Err(crate::release::Error::Failed {
                command: format!("gh {}", args.join(" ")),
                status: "exit status: 1".to_owned(),
                stderr: format!("HTTP 502 at {failing}"),
            });
        }
        match args.as_slice() {
            ["api", TAGS_PATH] => Ok(self.answer.clone().unwrap_or_else(|| self.release_json())),
            [
                "api",
                "--method",
                "POST",
                "-H",
                "Content-Type: application/octet-stream",
                url,
                "--input",
                file,
                "--silent",
            ] => {
                let name = url
                    .strip_prefix("https://uploads.github.com/repos/o/r/releases/7/assets?name=")
                    .unwrap_or_else(|| panic!("an upload to {url}"));
                let bytes = std::fs::read(file).expect("the uploaded file");
                self.uploads.push((name.to_owned(), bytes));
                Ok(Vec::new())
            }
            ["api", "-H", "Accept: application/octet-stream", path] => {
                let id = path
                    .strip_prefix("repos/o/r/releases/assets/")
                    .and_then(|id| id.parse::<u64>().ok())
                    .unwrap_or_else(|| panic!("a download of {path}"));
                let asset = self.assets.iter().find(|a| a.id == id).expect("an asset");
                Ok(asset.bytes.clone())
            }
            other => panic!("gh {other:?} is no call of the verb"),
        }
    }
}

/// `dist` as `promote-arm64` downloads it: the package (which SHA256SUMS lists), its bundle
/// (which it does not), and another file SHA256SUMS lists.
fn dist(name: &str) -> TestDir {
    let dir = TestDir::under(std::env::temp_dir(), name);
    std::fs::write(dir.join(DEB), DEB_BYTES).expect("deb");
    std::fs::write(dir.join(BUNDLE), BUNDLE_BYTES).expect("bundle");
    std::fs::write(dir.join("js-1.2.3-linux-x86_64.tar.gz"), b"archive").expect("archive");
    write_sums(
        &dir,
        &format!(
            "{}  js-1.2.3-linux-x86_64.tar.gz\n{}  {DEB}\n",
            hex::encode(Sha256::digest(b"archive")),
            hex::encode(Sha256::digest(DEB_BYTES)),
        ),
    );
    dir
}

fn write_sums(dir: &TestDir, text: &str) {
    std::fs::write(dir.join(SUMS), text).expect("sums");
}

fn args(dir: &TestDir, assets: &[&str]) -> PromoteArgs {
    PromoteArgs {
        repo: "o/r".to_owned(),
        tag: TAG.to_owned(),
        dir: dir.to_path_buf(),
        assets: assets.iter().map(|a| (*a).to_owned()).collect(),
        gh: "gh".to_owned(),
    }
}

/// Runs the verb for the package and its bundle against `github`.
fn promote_both(dir: &TestDir, github: &mut Github) -> Result<Vec<String>, Error> {
    promote(&args(dir, &[DEB, BUNDLE]), &mut |a: &[String]| {
        github.call(a)
    })
}

fn owned(list: &[(&str, &[u8])]) -> Vec<(String, Vec<u8>)> {
    list.iter()
        .map(|(name, bytes)| ((*name).to_owned(), bytes.to_vec()))
        .collect()
}

fn upload_call(dir: &TestDir, name: &str) -> Vec<String> {
    let url = format!("https://uploads.github.com/repos/o/r/releases/7/assets?name={name}");
    let input = dir.join(name).display().to_string();
    strings(&[
        "api",
        "--method",
        "POST",
        "-H",
        "Content-Type: application/octet-stream",
        url.as_str(),
        "--input",
        input.as_str(),
        "--silent",
    ])
}

fn download_call(id: u64) -> Vec<String> {
    let path = format!("repos/o/r/releases/assets/{id}");
    strings(&[
        "api",
        "-H",
        "Accept: application/octet-stream",
        path.as_str(),
    ])
}

/// Asserts that a release that has neither file gets the package and then its bundle uploaded,
/// each under its own name with the bytes of `dist`, after one read of the release, and that
/// the verb says so for each.
#[test]
fn a_release_without_the_files_gets_both_uploaded_with_their_bytes() {
    let dir = dist("promote-both");
    let mut github = Github::with(vec![asset(1, "SHA256SUMS", b"sums")]);
    let done = promote_both(&dir, &mut github).expect("promoted");
    assert_eq!(
        done,
        [
            format!("{DEB}: uploaded to the release {TAG}"),
            format!("{BUNDLE}: uploaded to the release {TAG}"),
        ]
    );
    assert_eq!(
        github.uploads,
        owned(&[(DEB, DEB_BYTES), (BUNDLE, BUNDLE_BYTES)])
    );
    assert_eq!(
        github.calls,
        [
            strings(&["api", TAGS_PATH]),
            upload_call(&dir, DEB),
            upload_call(&dir, BUNDLE),
        ]
    );
}

/// Asserts that a run after one that uploaded the package (with the same bytes) and a bundle
/// of its own uploads nothing: the package is downloaded and compared, the bundle, which
/// SHA256SUMS does not list, is kept without a read.
#[test]
fn files_already_on_the_release_are_compared_or_kept_and_not_uploaded_again() {
    let dir = dist("promote-kept");
    let mut github = Github::with(vec![
        asset(11, DEB, DEB_BYTES),
        asset(12, BUNDLE, b"{\"bundle\":\"of an earlier run\"}"),
    ]);
    let done = promote_both(&dir, &mut github).expect("promoted");
    assert_eq!(
        done,
        [
            format!("{DEB} is on the release {TAG} already, with the same bytes: kept"),
            format!("{BUNDLE} is on the release {TAG} already: kept"),
        ]
    );
    assert_eq!(github.uploads, owned(&[]));
    assert_eq!(
        github.calls,
        [strings(&["api", TAGS_PATH]), download_call(11)]
    );
}

/// Asserts that a run after one that failed between the two uploads uploads the bundle alone.
#[test]
fn a_run_after_a_partial_one_uploads_only_what_is_missing() {
    let dir = dist("promote-partial");
    let mut github = Github::with(vec![asset(11, DEB, DEB_BYTES)]);
    promote_both(&dir, &mut github).expect("promoted");
    assert_eq!(github.uploads, owned(&[(BUNDLE, BUNDLE_BYTES)]));
}

/// Asserts that an asset whose upload did not end (its state is not `uploaded`) is not taken
/// as on the release: the package is uploaded.
#[test]
fn an_asset_whose_upload_did_not_end_is_not_on_the_release() {
    let dir = dist("promote-starter");
    let mut started = asset(11, DEB, b"half");
    started.state = "starter";
    let mut github = Github::with(vec![started, asset(12, BUNDLE, BUNDLE_BYTES)]);
    promote_both(&dir, &mut github).expect("promoted");
    assert_eq!(github.uploads, owned(&[(DEB, DEB_BYTES)]));
}

/// Asserts that a package on the release with other bytes is refused by name, and that nothing
/// is uploaded, not even the bundle after it.
#[test]
fn a_package_on_the_release_with_other_bytes_is_refused_and_nothing_is_uploaded() {
    let dir = dist("promote-differs");
    let mut github = Github::with(vec![asset(11, DEB, b"another build")]);
    let refused = promote_both(&dir, &mut github).expect_err("refused");
    assert_eq!(
        refused.to_string(),
        format!(
            "the release {TAG} holds a {DEB} that differs from this run's; a published release is never changed (docs/release.md)"
        )
    );
    assert_eq!(github.uploads, owned(&[]));
}

/// Asserts that an `--asset` that is not a plain file name (empty, a path, hidden, with a
/// space) is refused by name before `SHA256SUMS` is read or `gh` is run.
#[test]
fn an_asset_that_is_not_a_file_name_is_refused_before_anything_runs() {
    let dir = dist("promote-names");
    std::fs::remove_file(dir.join(SUMS)).expect("rm");
    for bad in ["", "../x.deb", "a/b.deb", ".hidden", "a b.deb", "-flag"] {
        let mut github = Github::with(Vec::new());
        let refused =
            promote(&args(&dir, &[DEB, bad]), &mut |a: &[String]| github.call(a)).expect_err(bad);
        assert_eq!(refused, Error::BadAsset(bad.to_owned()), "{bad:?}");
        assert!(github.calls.is_empty(), "{bad:?}");
    }
    assert!(is_file_name("js-agent_1.2.3+b1_arm64.deb"));
}

/// Asserts that a file to promote that `SHA256SUMS` does not list, and that is not a bundle, is
/// refused by name before `gh` runs, whether or not the release has it: it would be uploaded
/// unchecked, or kept without a comparison.
#[test]
fn a_package_that_sha256sums_does_not_list_is_refused_before_gh_runs() {
    for on_release in [false, true] {
        let dir = dist("promote-unlisted");
        std::fs::write(dir.join("js-agent_1.2.3_riscv64.deb"), b"unlisted").expect("deb");
        let assets = if on_release {
            vec![asset(13, "js-agent_1.2.3_riscv64.deb", b"other")]
        } else {
            Vec::new()
        };
        let mut github = Github::with(assets);
        let refused = promote(
            &args(&dir, &[DEB, "js-agent_1.2.3_riscv64.deb", BUNDLE]),
            &mut |a: &[String]| github.call(a),
        )
        .expect_err("unlisted");
        assert_eq!(
            refused.to_string(),
            "--asset js-agent_1.2.3_riscv64.deb is not listed in SHA256SUMS, and only a bundle (.sigstore.json) may be unlisted"
        );
        assert!(github.calls.is_empty(), "{on_release}");
    }
}

/// Asserts that each way `SHA256SUMS` can fail its check is refused, naming the line or the
/// file, before `gh` is run: a line that is not `<sha256>  <name>` (no two spaces, a short or
/// uppercase sum, a path or no name), a file whose SHA-256 differs, a listed file that is
/// missing, a missing or empty `SHA256SUMS`.
#[test]
fn sums_that_fail_their_check_refuse_the_promotion_before_gh_runs() {
    let sum = hex::encode(Sha256::digest(DEB_BYTES));
    let other = hex::encode(Sha256::digest(b"other"));
    let line_refused = |text: &str| Error::SumsLine {
        line: 1,
        text: text.to_owned(),
    };
    let cases = [
        (
            format!("{sum} {DEB}"),
            line_refused(&format!("{sum} {DEB}")),
        ),
        (
            format!("{}  {DEB}", &sum[1..]),
            line_refused(&format!("{}  {DEB}", &sum[1..])),
        ),
        (
            format!("{}  {DEB}", sum.to_uppercase()),
            line_refused(&format!("{}  {DEB}", sum.to_uppercase())),
        ),
        (
            format!("{sum}  ./{DEB}"),
            line_refused(&format!("{sum}  ./{DEB}")),
        ),
        (format!("{sum}  "), line_refused(&format!("{sum}  "))),
        (
            format!("{other}  {DEB}"),
            Error::SumsMismatch {
                name: DEB.to_owned(),
                got: sum.clone(),
                want: other.clone(),
            },
        ),
        (String::new(), Error::NoSums),
    ];
    for (text, want) in cases {
        let dir = dist("promote-sums");
        write_sums(&dir, &text);
        let mut github = Github::with(Vec::new());
        let refused = promote_both(&dir, &mut github).expect_err(&text);
        assert_eq!(refused, want, "{text:?}");
        assert!(github.calls.is_empty(), "{text:?}");
    }

    let dir = dist("promote-sums-missing-file");
    write_sums(&dir, &format!("{sum}  {DEB}\n{sum}  gone.deb\n"));
    let refused = promote_both(&dir, &mut Github::with(Vec::new())).expect_err("missing");
    assert!(
        matches!(&refused, Error::Release(crate::release::Error::Io { path, .. }) if path.ends_with("/gone.deb")),
        "{refused:?}"
    );

    let dir = dist("promote-no-sums");
    std::fs::remove_file(dir.join(SUMS)).expect("rm");
    let refused = promote_both(&dir, &mut Github::with(Vec::new())).expect_err("no sums");
    assert!(
        matches!(&refused, Error::Release(crate::release::Error::Io { path, .. }) if path.ends_with("/SHA256SUMS")),
        "{refused:?}"
    );
}

/// Asserts that a file to promote that `dist` does not hold is refused, naming it, before it is
/// uploaded.
#[test]
fn a_file_missing_from_dist_is_refused_before_its_upload() {
    let dir = dist("promote-missing");
    std::fs::remove_file(dir.join(BUNDLE)).expect("rm");
    let mut github = Github::with(Vec::new());
    let refused = promote_both(&dir, &mut github).expect_err("missing");
    assert!(
        matches!(&refused, Error::Release(crate::release::Error::Io { path, .. }) if path.ends_with(BUNDLE)),
        "{refused:?}"
    );
    assert_eq!(github.uploads, owned(&[(DEB, DEB_BYTES)]));
}

/// Asserts that an answer for the release that is not JSON, or lacks the release id, the list
/// of assets, or an uploaded asset's name or id, is refused with what was missing, and that
/// nothing is uploaded.
#[test]
fn an_answer_that_is_not_the_release_is_refused_and_nothing_is_uploaded() {
    let dir = dist("promote-not-json");
    let mut github = Github::with(Vec::new());
    github.answer = Some(b"not json".to_vec());
    let refused = promote_both(&dir, &mut github).expect_err("not json");
    assert!(
        matches!(&refused, Error::Answer(why) if why.starts_with(&format!("gh api {TAGS_PATH} did not print JSON: "))),
        "{refused:?}"
    );
    let cases = [
        (
            r#"{"assets":[]}"#,
            format!("gh api {TAGS_PATH} gave no release id"),
        ),
        (
            r#"{"id":7}"#,
            format!("gh api {TAGS_PATH} gave no list of assets"),
        ),
        (
            r#"{"id":7,"assets":[{"id":1,"state":"uploaded"}]}"#,
            format!(
                r#"gh api {TAGS_PATH} gave an asset with no name or id: {{"id":1,"state":"uploaded"}}"#
            ),
        ),
        (
            r#"{"id":7,"assets":[{"name":"x","state":"uploaded"}]}"#,
            format!(
                r#"gh api {TAGS_PATH} gave an asset with no name or id: {{"name":"x","state":"uploaded"}}"#
            ),
        ),
    ];
    for (answer, want) in cases {
        let dir = dist("promote-answer");
        let mut github = Github::with(Vec::new());
        github.answer = Some(answer.as_bytes().to_vec());
        let refused = promote_both(&dir, &mut github).expect_err(answer);
        assert_eq!(refused, Error::Answer(want), "{answer}");
        assert_eq!(github.uploads, owned(&[]), "{answer}");
    }
}

/// Asserts that a `gh` that fails, reading the release, uploading or downloading, fails the
/// verb with its error, and that nothing after it is uploaded.
#[test]
fn a_failing_gh_fails_the_promotion() {
    for (failing, present) in [
        (TAGS_PATH, false),
        ("--method", false),
        ("Accept: application/octet-stream", true),
    ] {
        let dir = dist("promote-gh-fails");
        let assets = if present {
            vec![asset(11, DEB, DEB_BYTES)]
        } else {
            Vec::new()
        };
        let mut github = Github::with(assets);
        github.failing = Some(failing);
        let refused = promote_both(&dir, &mut github).expect_err(failing);
        assert!(
            matches!(&refused, Error::Release(crate::release::Error::Failed { stderr, .. }) if stderr == &format!("HTTP 502 at {failing}")),
            "{refused:?}"
        );
        assert_eq!(github.uploads, owned(&[]), "{failing}");
    }
}
