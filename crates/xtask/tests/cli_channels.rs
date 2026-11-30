//! `cargo xtask channels ...` through the built program: the exit status of each kind of end
//! (a pass, a failure, a usage error), what is printed where, and the verbs that need no program
//! outside. Nothing here reaches a network, a cloud or a signing key: the programs the verbs
//! run are paths of files that are not there.

use std::path::Path;
use std::process::{Command, Output};

use js_testkit::dir::TestDir;

const XTASK: &str = env!("CARGO_BIN_EXE_xtask");

/// A fake bearer for the runner's token request; it must never be printed.
const BEARER: &str = "runner-bearer-for-the-test";

fn scratch(name: &str) -> TestDir {
    TestDir::under(env!("CARGO_TARGET_TMPDIR"), name)
}

/// Runs `xtask channels <args>` with the runner's token variables unset.
fn channels(args: &[&str]) -> Output {
    Command::new(XTASK)
        .arg("channels")
        .args(args)
        .env_remove("ACTIONS_ID_TOKEN_REQUEST_URL")
        .env_remove("ACTIONS_ID_TOKEN_REQUEST_TOKEN")
        .output()
        .expect("run xtask")
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8(bytes.to_vec()).expect("utf-8")
}

fn code(out: &Output) -> Option<i32> {
    out.status.code()
}

#[test]
fn a_gate_with_no_setting_set_is_green_and_says_so_on_stdout() {
    // Catches: an unset repository variable turning the job red, or the notice going to stderr
    // where the runner does not read it; `enabled=false` is the job's output.
    let dir = scratch("gate-none");
    let output = dir.join("output");
    let out = channels(&[
        "gate",
        "--label",
        "testing-apt-read",
        "--setting",
        "APT_BUCKET=",
        "--output",
        output.to_str().expect("path"),
    ]);
    assert_eq!(code(&out), Some(0), "{out:?}");
    assert_eq!(
        text(&out.stdout),
        "::notice title=The testing-apt-read job is off::None of its settings (APT_BUCKET) is set, so it writes nothing and ends green.\n"
    );
    assert_eq!(text(&out.stderr), "");
    assert_eq!(
        std::fs::read_to_string(&output).expect("output"),
        "enabled=false\n"
    );
}

#[test]
fn a_gate_with_some_settings_set_is_a_failure_naming_the_missing_ones() {
    // Catches: a half-made configuration left silently off.
    let out = channels(&[
        "gate",
        "--label",
        "j",
        "--setting",
        "A=set",
        "--setting",
        "B=",
    ]);
    assert_eq!(code(&out), Some(1), "{out:?}");
    assert_eq!(text(&out.stdout), "");
    assert_eq!(
        text(&out.stderr),
        "xtask: j: A set but B not: set all of them or none, so that a channel is never left half on\n"
    );
}

#[test]
fn a_setting_that_is_not_name_value_is_a_usage_error_with_status_2() {
    // Catches: a usage error of a channels verb exiting 1 like a failure.
    let out = channels(&["gate", "--label", "j", "--setting", "no-equals"]);
    assert_eq!(code(&out), Some(2), "{out:?}");
    assert_eq!(
        text(&out.stderr),
        "xtask: --setting \"no-equals\" is not NAME=VALUE\n"
    );
}

#[test]
fn flags_clap_refuses_are_usage_errors_too() {
    // Catches: a write that names a pool and none (or half of one), and a suite that is not one.
    for args in [
        &[
            "apt",
            "write",
            "--bucket",
            "b",
            "--distribution-id",
            "E1",
            "--hostname",
            "h",
            "--next",
            "n",
            "--debs",
            "d",
        ][..],
        &[
            "apt",
            "write",
            "--bucket",
            "b",
            "--distribution-id",
            "E1",
            "--hostname",
            "h",
            "--next",
            "n",
            "--no-pool",
            "--debs",
            "d",
            "--version",
            "1.2.3",
        ][..],
        &[
            "apt", "read", "--suite", "beta", "--bucket", "b", "--out", "o",
        ][..],
    ] {
        let out = channels(args);
        assert_eq!(code(&out), Some(2), "{args:?}: {out:?}");
    }
}

#[test]
fn assume_without_the_runners_token_variables_fails_before_anything_is_written() {
    // Catches: a job without `id-token: write` going on with an empty token.
    let dir = scratch("assume-none");
    let env_file = dir.join("env");
    let out = channels(&[
        "assume",
        "--role-arn",
        "arn:aws:iam::123456789012:role/r",
        "--session-name",
        "jobscheduler-testing-apt-read-1",
        "--region",
        "us-east-1",
        "--env-file",
        env_file.to_str().expect("path"),
    ]);
    assert_eq!(code(&out), Some(1), "{out:?}");
    assert_eq!(text(&out.stdout), "");
    assert_eq!(
        text(&out.stderr),
        "xtask: the runner offers no OIDC token (the job needs `permissions: id-token: write`)\n"
    );
    assert!(!env_file.exists());
}

#[test]
fn assume_masks_the_role_and_the_bearer_and_refuses_a_token_request_over_plain_http() {
    // Catches: the bearer sent in the clear, and a secret printed in the failure.
    let dir = scratch("assume-http");
    let env_file = dir.join("env");
    let out = Command::new(XTASK)
        .args([
            "channels",
            "assume",
            "--role-arn",
            "arn:aws:iam::123456789012:role/r",
            "--session-name",
            "jobscheduler-testing-apt-read-1",
            "--region",
            "us-east-1",
            "--env-file",
        ])
        .arg(&env_file)
        .env("ACTIONS_ID_TOKEN_REQUEST_URL", "http://127.0.0.1:9/token")
        .env("ACTIONS_ID_TOKEN_REQUEST_TOKEN", BEARER)
        .output()
        .expect("run xtask");
    assert_eq!(code(&out), Some(1), "{out:?}");
    assert_eq!(
        text(&out.stdout),
        format!("::add-mask::arn:aws:iam::123456789012:role/r\n::add-mask::{BEARER}\n")
    );
    let err = text(&out.stderr);
    assert!(
        err.starts_with("xtask: the OIDC token request failed: "),
        "{err}"
    );
    assert!(!err.contains(BEARER), "{err}");
    assert!(!env_file.exists());
}

#[test]
fn check_apt_names_the_program_it_could_not_start() {
    // Catches: a missing `dpkg` reported as a pass, or with no program named.
    let dir = scratch("check-spawn");
    let dpkg = dir.join("no-dpkg");
    let out = channels(&[
        "check-apt",
        "--arch",
        "amd64",
        "--version",
        "1.2.3",
        "--root",
        dir.to_str().expect("path"),
        "--dpkg",
        dpkg.to_str().expect("path"),
    ]);
    assert_eq!(code(&out), Some(1), "{out:?}");
    let err = text(&out.stderr);
    assert_eq!(
        err,
        format!(
            "xtask: {}: No such file or directory (os error 2)\n",
            dpkg.display()
        )
    );
}

#[test]
fn install_smoke_with_no_assets_fails_at_its_first_step_and_still_writes_its_status() {
    // Catches: a run whose flags do not reach the verb, a failure that exits 0, or one that leaves
    // the recorder no status file.
    let dir = scratch("install-smoke");
    let assets = dir.join("no-assets");
    let status = dir.join("status/linux-amd64.json");
    let out = channels(&[
        "install-smoke",
        "--platform",
        "linux-amd64",
        "--assets",
        assets.to_str().expect("path"),
        "--work",
        dir.join("work").to_str().expect("path"),
        "--root",
        dir.join("root").to_str().expect("path"),
        "--server-bin",
        dir.join("js-lease-server").to_str().expect("path"),
        "--status",
        status.to_str().expect("path"),
    ]);
    assert_eq!(code(&out), Some(1), "{out:?}");
    let why = format!(
        "read {}: No such file or directory (os error 2)",
        assets.join("SHA256SUMS").display()
    );
    assert_eq!(
        text(&out.stderr),
        format!("xtask: install-smoke assets: {why}\n")
    );
    let written: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&status).expect("status")).expect("json");
    assert_eq!(
        written,
        serde_json::json!({
            "platform": "linux-amd64",
            "version": "",
            "passed": false,
            "exit": 1,
            "step": "assets",
            "detail": why,
        })
    );
}

#[test]
fn install_smoke_on_a_platform_it_does_not_know_is_a_usage_error() {
    // Catches: a matrix entry with a misspelt platform running as some other platform.
    let out = channels(&[
        "install-smoke",
        "--platform",
        "linux-amd",
        "--assets",
        "a",
        "--work",
        "w",
        "--status",
        "s",
    ]);
    assert_eq!(code(&out), Some(2), "{out:?}");
    assert!(
        text(&out.stderr).contains("invalid value 'linux-amd' for '--platform <PLATFORM>'"),
        "{out:?}"
    );
}

#[test]
fn check_apt_with_a_version_out_of_its_form_is_a_usage_error() {
    // Catches: a version with a prefix reaching `apt-get install js-agent=...`.
    let out = channels(&["check-apt", "--arch", "amd64", "--version", "v1.2.3"]);
    assert_eq!(code(&out), Some(2), "{out:?}");
    assert_eq!(
        text(&out.stderr),
        "xtask: --version \"v1.2.3\" is not <major>.<minor>.<patch>\n"
    );
}

#[test]
fn a_failed_sign_removes_the_key_and_the_passphrase_it_was_given() {
    // Catches: a private key left on the runner's disk when the signing fails.
    let dir = scratch("sign-fails");
    let (key, passphrase) = (dir.join("key.asc"), dir.join("passphrase"));
    std::fs::write(&key, "not a key").expect("key");
    std::fs::write(&passphrase, "phrase").expect("passphrase");
    let out = channels(&[
        "apt",
        "sign",
        "--dir",
        dir.join("dists/testing").to_str().expect("path"),
        "--work",
        dir.join("work").to_str().expect("path"),
        "--fingerprint",
        "0123456789ABCDEF0123456789ABCDEF01234567",
        "--key-file",
        key.to_str().expect("path"),
        "--passphrase-file",
        passphrase.to_str().expect("path"),
        "--gpg",
        dir.join("no-gpg").to_str().expect("path"),
    ]);
    assert_eq!(code(&out), Some(1), "{out:?}");
    assert!(text(&out.stderr).starts_with("xtask: "));
    assert!(!key.exists() && !passphrase.exists());
}

#[test]
fn a_failed_sign_by_environment_removes_the_files_it_made_and_never_prints_the_secrets() {
    // Catches: a key written from the environment and left on the runner's disk when the signing
    // fails, and a secret in the message.
    let dir = scratch("sign-env-fails");
    let work = dir.join("work");
    let out = Command::new(XTASK)
        .args(["channels", "apt", "sign", "--dir"])
        .arg(dir.join("dists/testing"))
        .arg("--work")
        .arg(&work)
        .args(["--fingerprint", "0123456789ABCDEF0123456789ABCDEF01234567"])
        .args([
            "--key-env",
            "SIGN_TEST_KEY",
            "--passphrase-env",
            "SIGN_TEST_PASS",
        ])
        .env("SIGN_TEST_KEY", "key-text-of-the-test")
        .env("SIGN_TEST_PASS", "passphrase-text-of-the-test")
        .output()
        .expect("run xtask");
    assert_eq!(code(&out), Some(1), "{out:?}");
    let said = text(&out.stderr);
    assert!(
        said.contains("dists/testing/Release does not exist"),
        "{said}"
    );
    assert!(!said.contains("text-of-the-test"), "{said}");
    assert!(!work.join("apt-key.asc").exists() && !work.join("apt-passphrase").exists());
}

#[test]
fn a_sign_given_both_forms_of_a_secret_or_neither_is_a_usage_error() {
    // Catches: two sources for one secret taken silently for one of them, and a sign with no key.
    let dir = scratch("sign-forms");
    let sign = |extra: &[&str]| {
        let out = channels(
            &[
                &[
                    "apt",
                    "sign",
                    "--dir",
                    "d",
                    "--work",
                    "w",
                    "--fingerprint",
                    "f",
                ][..],
                extra,
            ]
            .concat(),
        );
        (code(&out), text(&out.stderr))
    };
    let (status, said) = sign(&["--key-file", "k", "--key-env", "K", "--passphrase-env", "P"]);
    assert_eq!(status, Some(2), "{said}");
    assert!(
        said.contains("--key-file") && said.contains("--key-env"),
        "{said}"
    );
    let (status, said) = sign(&["--key-env", "K"]);
    assert_eq!(status, Some(2), "{said}");
    assert!(said.contains("--passphrase-file"), "{said}");
    let (status, said) = sign(&[
        "--passphrase-env",
        "P",
        "--passphrase-file",
        "p",
        "--key-env",
        "K",
    ]);
    assert_eq!(status, Some(2), "{said}");
    let (status, said) = sign(&["--passphrase-file", "p"]);
    assert_eq!(status, Some(2), "{said}");
    assert!(said.contains("--key-file"), "{said}");
    assert!(!dir.join("w").exists());
}

#[test]
fn an_apt_read_with_no_aws_program_fails_naming_it_and_writes_nothing() {
    // Catches: a read that reports success with nothing on disk.
    let dir = scratch("read-no-aws");
    let aws = dir.join("no-aws");
    let out_dir = dir.join("read");
    let out = channels(&[
        "apt",
        "read",
        "--suite",
        "testing",
        "--bucket",
        "apt-bucket",
        "--out",
        out_dir.to_str().expect("path"),
        "--aws",
        aws.to_str().expect("path"),
    ]);
    assert_eq!(code(&out), Some(1), "{out:?}");
    assert!(text(&out.stderr).contains(&aws.display().to_string()));
    assert!(!Path::new(&out_dir).join("etags.txt").exists());
}

/// `channels pkg upload` through the built program: a directory without the package fails with
/// status 1 before any `aws` call and names the file it could not read; a version that is not
/// MAJOR.MINOR.PATCH is a usage error, status 2, that names the version. Neither writes the work
/// directory. Catches a `pkg` verb the program does not route to the upload, and a usage error
/// reported as a failure.
#[test]
fn pkg_upload_fails_on_a_missing_package_and_refuses_a_bad_version_as_usage() {
    let dir = scratch("pkg-upload");
    let release = dir.join("release");
    let work = dir.join("work");
    let upload = |version: &str| {
        Command::new(XTASK)
            .args(["channels", "pkg", "upload", "--dir"])
            .arg(&release)
            .args(["--version", version, "--bucket", "apt-bucket", "--work"])
            .arg(&work)
            .arg("--aws")
            .arg(dir.join("no-aws"))
            .output()
            .expect("run xtask")
    };

    let out = upload("1.2.3");
    assert_eq!(code(&out), Some(1), "{out:?}");
    assert_eq!(text(&out.stdout), "");
    assert_eq!(
        text(&out.stderr),
        format!(
            "xtask: read {}: No such file or directory (os error 2)\n",
            release.join("js-agent-1.2.3-macos-arm64.pkg").display()
        )
    );

    let out = upload("1.2");
    assert_eq!(code(&out), Some(2), "{out:?}");
    assert_eq!(text(&out.stdout), "");
    assert_eq!(
        text(&out.stderr),
        "xtask: --version \"1.2\" is not <major>.<minor>.<patch>\n"
    );
    assert!(!work.exists());
}

/// `channels descriptor write` through the built program: flags in their form reach the verb,
/// whose `aws` is the one named (status 1, naming it, after the work directory is made); `--attempts
/// 0` is a usage error (status 2) that writes nothing. Catches a `descriptor` verb the program does
/// not route to the write, and a usage error reported as a failure.
#[test]
fn descriptor_write_runs_its_aws_and_refuses_zero_attempts_as_usage() {
    let dir = scratch("descriptor-write");
    let work = dir.join("work");
    let aws = dir.join("no-aws");
    let write = |attempts: &str| {
        Command::new(XTASK)
            .args(["channels", "descriptor", "write", "--bucket", "apt-bucket"])
            .args(["--attempts", attempts, "--work"])
            .arg(&work)
            .arg("--aws")
            .arg(&aws)
            .output()
            .expect("run xtask")
    };

    let out = write("0");
    assert_eq!(code(&out), Some(2), "{out:?}");
    assert_eq!(text(&out.stdout), "");
    assert_eq!(
        text(&out.stderr),
        "xtask: --attempts is 0; it must be 1 or more\n"
    );
    assert!(!work.exists());

    let out = write("1");
    assert_eq!(code(&out), Some(1), "{out:?}");
    assert_eq!(text(&out.stdout), "");
    assert!(text(&out.stderr).contains(&aws.display().to_string()));
    assert!(work.exists());
}
