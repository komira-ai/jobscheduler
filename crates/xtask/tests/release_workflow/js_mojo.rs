//! The Mojo js in the release: artifacts.yml's `js-mojo` is a call of farm.yml that builds komira's
//! bundle of the program on the build farm and uploads it as `dist-js-mojo`, which `sums` takes
//! with the other release files and lists as `js-<version>-linux-x86_64.tar.gz`. The Rust
//! binaries keep the static check of `build`; the Mojo program links its libraries dynamically
//! and ships them, so no step of `build` names it and no line of the file exempts a binary from
//! the check.

use super::artifacts::{SUMS_IF, SUMS_NEEDS, ifs, needs};
use super::fast_lane::alter;
use super::{artifacts_workflow, expected_assets, job, jobs};

/// The call of `js-mojo` without its comments, line by line: it grants the token that farm.yml's
/// job holds for the farm's network and nothing else, calls farm.yml, and gives it the release
/// version; it has no condition, waits for no job and passes no secret.
const JS_MOJO_CALL: [&str; 6] = [
    "    permissions:",
    "      contents: read",
    "      id-token: write",
    "    uses: ./.github/workflows/farm.yml",
    "    with:",
    "      js_release_version: ${{ inputs.version }}",
];

/// The archive's name in `sums`'s list, as the shell spells it.
const ARCHIVE: &str = "js-$VERSION-linux-x86_64.tar.gz";

/// The lines of a job without its comments and blank lines.
fn body(lines: &[String]) -> Vec<&str> {
    lines
        .iter()
        .map(String::as_str)
        .filter(|l| !l.trim_start().starts_with('#') && !l.trim().is_empty())
        .collect()
}

/// The problems of the call `js-mojo` in artifacts.yml's text: it is not exactly [`JS_MOJO_CALL`],
/// or it has a condition or a `needs:` of its own.
fn call_problems(text: &str) -> Vec<String> {
    let all = jobs(text);
    let call = job(&all, "js-mojo");
    let mut problems = Vec::new();
    if body(call) != JS_MOJO_CALL {
        problems.push(format!("js-mojo is {:?}", body(call)));
    }
    if !ifs(call).is_empty() {
        problems.push("js-mojo has a condition".to_owned());
    }
    if !needs(call).is_empty() {
        problems.push("js-mojo waits for another job".to_owned());
    }
    problems
}

/// The problems of `sums` in artifacts.yml's text about the Mojo archive: it does not wait for
/// `js-mojo` with [`SUMS_NEEDS`] and [`SUMS_IF`], or does not expect the archive.
fn sums_problems(text: &str) -> Vec<String> {
    let all = jobs(text);
    let sums = job(&all, "sums");
    let mut problems = Vec::new();
    if !sums.iter().any(|l| l == SUMS_NEEDS) || !needs(sums).iter().any(|n| n == "js-mojo") {
        problems.push("sums does not wait for js-mojo".to_owned());
    }
    if ifs(sums) != [SUMS_IF] || !SUMS_IF.contains(" && needs.js-mojo.result == 'success'") {
        problems.push("sums does not require js-mojo to succeed".to_owned());
    }
    if !expected_assets(sums).iter().any(|a| a == ARCHIVE) {
        problems.push("sums does not expect the Mojo js's archive".to_owned());
    }
    problems
}

/// Asserts that `js-mojo` is a call of farm.yml that gives it the release version and holds
/// `contents: read` and `id-token: write` alone, with no condition of its own, no wait for another
/// job and no secret. Catches a call of another workflow, a call that grants a write or passes
/// secrets, a call that passes another version or names a target, a call without the token the
/// farm's network needs, a missing job, and a condition that skips the build of the archive (and
/// so `sums`, which waits for its success).
#[test]
fn js_mojo_is_a_call_of_farm_that_gives_it_the_release_version_and_holds_only_the_farm_token() {
    let text = artifacts_workflow();
    assert_eq!(call_problems(&text), Vec::<String>::new());
    for (from, to) in [
        ("      id-token: write\n", ""),
        (
            "      id-token: write\n",
            "      id-token: write\n      contents: write\n",
        ),
        (
            "    uses: ./.github/workflows/farm.yml\n",
            "    uses: ./.github/workflows/macos-farm.yml\n",
        ),
        (
            "    uses: ./.github/workflows/farm.yml\n",
            "    uses: ./.github/workflows/farm.yml\n    secrets: inherit\n",
        ),
        (
            "      js_release_version: ${{ inputs.version }}\n",
            "      js_release_version: 0.0.0\n",
        ),
        (
            "      js_release_version: ${{ inputs.version }}\n",
            "      js_release_version: ${{ inputs.version }}\n      vm_files: true\n",
        ),
        (
            "      js_release_version: ${{ inputs.version }}\n",
            "      js_release_version: ${{ inputs.version }}\n      target: //:blackbox\n",
        ),
        (
            "    permissions:\n      contents: read\n      id-token: write\n    uses: ./.github/workflows/farm.yml\n    with:\n      js_release_version",
            "    if: ${{ github.event_name == 'push' }}\n    permissions:\n      contents: read\n      id-token: write\n    uses: ./.github/workflows/farm.yml\n    with:\n      js_release_version",
        ),
        (
            "    permissions:\n      contents: read\n      id-token: write\n    uses: ./.github/workflows/farm.yml\n    with:\n      js_release_version",
            "    needs: [build]\n    permissions:\n      contents: read\n      id-token: write\n    uses: ./.github/workflows/farm.yml\n    with:\n      js_release_version",
        ),
    ] {
        let altered = alter(&text, "js-mojo", from, to);
        assert_ne!(
            call_problems(&altered),
            Vec::<String>::new(),
            "{from:?} -> {to:?} was not refused"
        );
    }
}

/// Asserts that a workflow without the job `js-mojo` is refused: the lint panics naming the job
/// that is missing rather than passing on the other calls. Catches the job renamed or removed
/// while `sums` still waits for it.
#[test]
#[should_panic(expected = "no job js-mojo")]
fn a_workflow_without_the_js_mojo_job_is_refused() {
    let text = artifacts_workflow();
    let renamed = text.replacen("\n  js-mojo:\n", "\n  js-mojo-call:\n", 1);
    assert_ne!(renamed, text);
    call_problems(&renamed);
}

/// Asserts that `sums` waits for `js-mojo` (its `needs:` and its `if:`, which requires the job's
/// success) and expects `js-<version>-linux-x86_64.tar.gz`. Catches a `sums` that runs without the
/// archive or after the farm's failure, and one that does not list the file `dist-js-mojo` brings.
#[test]
fn sums_waits_for_the_mojo_archive_and_expects_it() {
    let text = artifacts_workflow();
    assert_eq!(sums_problems(&text), Vec::<String>::new());
    for (from, to) in [
        (
            "    needs: [build, build-macos, macos-farm, deb-amd64, js-mojo]\n",
            "    needs: [build, build-macos, macos-farm, deb-amd64]\n",
        ),
        (" && needs.js-mojo.result == 'success'", ""),
        (" js-$VERSION-linux-x86_64.tar.gz", ""),
    ] {
        let altered = alter(&text, "sums", from, to);
        assert_ne!(
            sums_problems(&altered),
            Vec::<String>::new(),
            "{from:?} -> {to:?} was not refused"
        );
    }
}

/// Asserts that the static check stays what it was for the Rust binaries: the `NEEDED` check
/// appears once, in `build`, and `build` names neither the Mojo program nor its job, and no line of
/// the file lets a binary skip the check. Catches the Mojo program (which ships its libraries)
/// being built by the matrix, or an exemption added to the check to let a dynamic binary pass.
#[test]
fn the_static_check_of_build_is_not_loosened_for_the_mojo_program() {
    let text = artifacts_workflow();
    let check = r#"if readelf -d "target/$TARGET/release/$bin" | grep -q NEEDED; then"#;
    assert_eq!(text.matches(check).count(), 1);
    assert_eq!(text.matches("readelf").count(), 1);
    let all = jobs(&text);
    let build = job(&all, "build").join("\n");
    assert!(build.contains(check));
    assert!(!build.contains("js-mojo"));
    assert!(!build.contains("js_cli"));
    assert_eq!(text.matches("NEEDED").count(), 1);
}
