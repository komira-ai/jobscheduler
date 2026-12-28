//! The rules of `farm.yml` ([`super::farm`]) for the VM files of js-agent's amd64 package: their
//! upload as the artifact `js-agent-vm-files`, whose name `sums` does not take as a release file,
//! once, under the `if:` that only artifacts.yml's call satisfies, and the directory the build
//! step writes being the directory the upload takes. Each rule is shown to refuse its
//! defect by putting it into the committed workflow, as in [`super::farm_tests`].

use super::farm::{VM_ARTIFACT, VM_UPLOAD_IF, vm_upload_inputs};
use super::farm_steps::CI_ARGS;
use super::farm_tests::problems_with;

/// The upload step of the VM files of the committed file.
const VM_UPLOAD_STEP: &str = "      - name: Upload the VM files
        if: ${{ inputs.vm_files }}
        timeout-minutes: 30
        uses: actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7.0.1
        with:
          name: js-agent-vm-files
          path: ${{ runner.temp }}/js-agent-vm-files
          if-no-files-found: error
          retention-days: 7
";

#[test]
fn the_vm_files_are_uploaded_once_under_a_name_sums_does_not_take_and_only_for_a_release() {
    // Catches: no upload of the files (artifacts.yml's `deb-amd64` would find no
    // js-agent-vm-files), two of them, one under another artifact name (one that starts with
    // `dist-` would be taken by `sums` as a release file), one by another action; one that runs
    // when the files are not asked for (a pull request's run would upload a directory it never
    // built, and fail), under another condition or always; and one of another directory, kept
    // another time, or that fails quietly when the directory is missing.
    assert_eq!(
        vm_upload_inputs().get("name").map(String::as_str),
        Some(VM_ARTIFACT)
    );
    assert!(!VM_ARTIFACT.starts_with("dist-"));
    let none = format!(
        "job build: exactly one step must upload the artifact {VM_ARTIFACT} with actions/upload-artifact@<commit>"
    );
    assert_eq!(
        problems_with(VM_UPLOAD_STEP, ""),
        std::slice::from_ref(&none)
    );
    assert_eq!(
        problems_with(VM_UPLOAD_STEP, &VM_UPLOAD_STEP.repeat(2)),
        std::slice::from_ref(&none)
    );
    assert_eq!(
        problems_with(
            "name: js-agent-vm-files\n",
            "name: dist-js-agent-vm-files\n"
        ),
        std::slice::from_ref(&none)
    );
    assert_eq!(
        problems_with(
            "        uses: actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7.0.1\n        with:\n          name: js-agent-vm-files\n",
            "        uses: actions/cache/save@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0\n        with:\n          name: js-agent-vm-files\n"
        ),
        std::slice::from_ref(&none)
    );
    let wrong_if = format!(
        "job build: the upload of {VM_ARTIFACT} must run under exactly `if: {VM_UPLOAD_IF}`"
    );
    for to in [
        "",
        "        if: ${{ always() }}\n",
        "        if: ${{ failure() }}\n",
        "        if: ${{ inputs.target }}\n",
        "        if: ${{ !inputs.vm_files }}\n",
    ] {
        assert_eq!(
            problems_with("        if: ${{ inputs.vm_files }}\n", to),
            std::slice::from_ref(&wrong_if),
            "{to:?}"
        );
    }
    let wanted = vm_upload_inputs();
    let wanted: std::collections::BTreeMap<&str, &str> =
        wanted.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let wrong_with =
        format!("job build: the upload of {VM_ARTIFACT}'s `with:` must be exactly {wanted:?}");
    for (from, to) in [
        (
            "path: ${{ runner.temp }}/js-agent-vm-files\n",
            "path: ${{ runner.temp }}/js-agent-vm-files.tar\n",
        ),
        (
            "path: ${{ runner.temp }}/js-agent-vm-files\n",
            "path: ${{ runner.temp }}/vm-files\n",
        ),
        (
            "js-agent-vm-files\n          if-no-files-found: error",
            "js-agent-vm-files\n          if-no-files-found: ignore",
        ),
        (
            "if-no-files-found: error\n          retention-days: 7\n      # The Mojo",
            "if-no-files-found: error\n          retention-days: 90\n      # The Mojo",
        ),
        (
            "          retention-days: 7\n      # The Mojo",
            "      # The Mojo",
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
fn the_directory_the_build_writes_is_the_directory_the_upload_takes() {
    // Catches: the build step writing the VM files to one directory and the upload taking another,
    // so the upload finds nothing (or an old directory) and the amd64 package has no VM files.
    assert!(CI_ARGS.contains("--out {0}/js-agent-vm-files'"));
    assert!(CI_ARGS.contains("', runner.temp)"));
    assert_eq!(
        vm_upload_inputs().get("path").map(String::as_str),
        Some("${{ runner.temp }}/js-agent-vm-files")
    );
}
