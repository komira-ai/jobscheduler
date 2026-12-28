//! The rules of `farm.yml` ([`super::farm`]) for the Mojo js's archive: its upload as the artifact
//! `dist-js-mojo`, whose name `sums` takes as a release file, once, under the `if:` that only
//! artifacts.yml's `js-mojo` call satisfies, and the file the build step writes being the file the
//! upload takes. Each rule is shown to refuse its defect by putting it into the committed
//! workflow, as in [`super::farm_tests`].

use super::farm::{MOJO_ARTIFACT, MOJO_UPLOAD_IF, mojo_upload_inputs};
use super::farm_steps::CI_ARGS;
use super::farm_tests::problems_with;

/// The upload step of the Mojo js's archive of the committed file.
const MOJO_UPLOAD_STEP: &str = "      - name: Upload the Mojo js's archive
        if: ${{ inputs.js_release_version != '' }}
        timeout-minutes: 30
        uses: actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7.0.1
        with:
          name: dist-js-mojo
          path: ${{ runner.temp }}/js-mojo/js-${{ inputs.js_release_version }}-linux-x86_64.tar.gz
          if-no-files-found: error
          retention-days: 7
";

#[test]
fn the_mojo_archive_is_uploaded_once_under_a_name_sums_takes_and_only_for_a_release() {
    // Catches: no upload of the archive (`sums` would find no js-<version>-linux-x86_64.tar.gz),
    // two of them, one under a name `sums` does not take (no `dist-` prefix), one by another
    // action; one that runs when no release version is given (a pull request's run would upload a
    // file it never built, and fail), under another condition or always; and one of another file,
    // kept another time, or that fails quietly when the file is missing.
    assert_eq!(
        mojo_upload_inputs().get("name").map(String::as_str),
        Some(MOJO_ARTIFACT)
    );
    assert!(MOJO_ARTIFACT.starts_with("dist-"));
    let none = format!(
        "job build: exactly one step must upload the artifact {MOJO_ARTIFACT} with actions/upload-artifact@<commit>"
    );
    assert_eq!(
        problems_with(MOJO_UPLOAD_STEP, ""),
        std::slice::from_ref(&none)
    );
    assert_eq!(
        problems_with(MOJO_UPLOAD_STEP, &MOJO_UPLOAD_STEP.repeat(2)),
        std::slice::from_ref(&none)
    );
    assert_eq!(
        problems_with("name: dist-js-mojo\n", "name: js-mojo\n"),
        std::slice::from_ref(&none)
    );
    assert_eq!(
        problems_with(
            "        uses: actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7.0.1\n        with:\n          name: dist-js-mojo\n",
            "        uses: actions/cache/save@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0\n        with:\n          name: dist-js-mojo\n"
        ),
        std::slice::from_ref(&none)
    );
    let wrong_if = format!(
        "job build: the upload of {MOJO_ARTIFACT} must run under exactly `if: {MOJO_UPLOAD_IF}`"
    );
    for to in [
        "",
        "        if: ${{ always() }}\n",
        "        if: ${{ failure() }}\n",
        "        if: ${{ inputs.vm_files }}\n",
        "        if: ${{ inputs.js_release_version }}\n",
        "        if: ${{ inputs.js_release_version == '' }}\n",
    ] {
        assert_eq!(
            problems_with("        if: ${{ inputs.js_release_version != '' }}\n", to),
            std::slice::from_ref(&wrong_if),
            "{to:?}"
        );
    }
    let wanted = mojo_upload_inputs();
    let wanted: std::collections::BTreeMap<&str, &str> =
        wanted.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let wrong_with =
        format!("job build: the upload of {MOJO_ARTIFACT}'s `with:` must be exactly {wanted:?}");
    for (from, to) in [
        (
            "linux-x86_64.tar.gz\n          if-no-files-found: error",
            "linux-x86_64.tar.gz\n          if-no-files-found: ignore",
        ),
        (
            "linux-x86_64.tar.gz\n          if-no-files-found: error\n          retention-days: 7",
            "linux-x86_64.tar.gz\n          if-no-files-found: error\n          retention-days: 90",
        ),
        (
            "linux-x86_64.tar.gz\n          if-no-files-found: error\n          retention-days: 7\n",
            "linux-x86_64.tar.gz\n          if-no-files-found: error\n",
        ),
        (
            "          if-no-files-found: error\n          retention-days: 7\n      # No daemon",
            "          retention-days: 7\n      # No daemon",
        ),
        (
            "path: ${{ runner.temp }}/js-mojo/js-${{ inputs.js_release_version }}-linux-x86_64.tar.gz\n",
            "path: ${{ runner.temp }}/js-mojo\n",
        ),
        (
            "path: ${{ runner.temp }}/js-mojo/js-${{ inputs.js_release_version }}-linux-x86_64.tar.gz\n",
            "path: ${{ runner.temp }}/js-mojo/js-${{ inputs.js_release_version }}.tar.gz\n",
        ),
    ] {
        assert_eq!(
            problems_with(from, to),
            std::slice::from_ref(&wrong_with),
            "{to:?}"
        );
    }
}

#[test]
fn the_file_the_build_writes_is_the_file_the_upload_takes() {
    // Catches: the build step writing the archive to one file and the upload taking another, so
    // the upload finds nothing (or an old file) and the release has no Mojo js archive.
    assert!(CI_ARGS.contains("--out {1}/js-mojo/js-{0}-linux-x86_64.tar.gz'"));
    assert_eq!(
        mojo_upload_inputs().get("path").map(String::as_str),
        Some("${{ runner.temp }}/js-mojo/js-${{ inputs.js_release_version }}-linux-x86_64.tar.gz")
    );
}
