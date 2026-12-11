//! The rules of `farm.yml` ([`super::farm`]) for the VM payload package: its upload as the artifact
//! `dist-js-vm-payload`, once, under the `if:` that only artifacts.yml's call satisfies, and the
//! file the build step writes being the file the upload takes. Each rule is shown to refuse its
//! defect by putting it into the committed workflow, as in [`super::farm_tests`].

use super::farm::{VM_ARTIFACT, VM_UPLOAD_IF, vm_upload_inputs};
use super::farm_steps::CI_ARGS;
use super::farm_tests::problems_with;

/// The upload step of the VM payload package of the committed file.
const VM_UPLOAD_STEP: &str = "      - name: Upload the VM payload package
        if: ${{ inputs.vm_payload_version }}
        timeout-minutes: 30
        uses: actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7.0.1
        with:
          name: dist-js-vm-payload
          path: ${{ runner.temp }}/js-vm-payload_${{ inputs.vm_payload_version }}_amd64.deb
          if-no-files-found: error
          retention-days: 7
";

#[test]
fn the_vm_payload_package_is_uploaded_once_under_its_name_and_only_for_a_release() {
    // Catches: no upload of the package (artifacts.yml's `sums` would find no dist-js-vm-payload),
    // two of them, one under another artifact name, one by another action; one that runs with no
    // version given (a pull request's run would upload a file it never built, and fail), under
    // another condition or always; and one of another file, kept another time, or that fails
    // quietly when the file is missing.
    assert_eq!(
        vm_upload_inputs().get("name").map(String::as_str),
        Some(VM_ARTIFACT)
    );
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
        problems_with("name: dist-js-vm-payload\n", "name: dist-vm\n"),
        std::slice::from_ref(&none)
    );
    assert_eq!(
        problems_with(
            "        uses: actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7.0.1\n        with:\n          name: dist-js-vm-payload\n",
            "        uses: actions/cache/save@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0\n        with:\n          name: dist-js-vm-payload\n"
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
        "        if: ${{ !inputs.vm_payload_version }}\n",
    ] {
        assert_eq!(
            problems_with("        if: ${{ inputs.vm_payload_version }}\n", to),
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
            "_${{ inputs.vm_payload_version }}_amd64.deb\n",
            "_${{ inputs.vm_payload_version }}.deb\n",
        ),
        (
            "path: ${{ runner.temp }}/js-vm-payload_",
            "path: ${{ runner.temp }}/js-vm_",
        ),
        ("if-no-files-found: error", "if-no-files-found: ignore"),
        ("retention-days: 7", "retention-days: 90"),
        ("          retention-days: 7\n", ""),
    ] {
        assert_eq!(
            problems_with(from, to),
            std::slice::from_ref(&wrong_with),
            "{to:?}"
        );
    }
}

#[test]
fn the_package_the_build_writes_is_the_file_the_upload_takes() {
    // Catches: the build step writing the package to one file and the upload taking another, so
    // the upload finds nothing (or an old file) and the release has no VM payload package.
    assert!(CI_ARGS.contains("--out {1}/js-vm-payload_{0}_amd64.deb"));
    assert!(CI_ARGS.contains("inputs.vm_payload_version, runner.temp)"));
    assert_eq!(
        vm_upload_inputs().get("path").map(String::as_str),
        Some("${{ runner.temp }}/js-vm-payload_${{ inputs.vm_payload_version }}_amd64.deb")
    );
}
