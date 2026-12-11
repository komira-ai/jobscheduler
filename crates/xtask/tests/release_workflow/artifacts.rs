//! artifacts.yml, the workflow that builds and signs the release's files: release.yml calls it
//! and nothing else starts it, its `attest` job is the one place anything is signed, and it
//! signs only for a push to main, from files it checks against the sums the build made.

use super::{artifacts_workflow, expected_assets, job, jobs, workflow};

/// The condition of `attest`: `sums` passed, and a push to main. `!cancelled()` because without a
/// status function GitHub skips a job below a skipped one, and one of `build-macos` and
/// `macos-farm` is skipped in every run.
const ATTEST_IF: &str = "    if: ${{ !cancelled() && needs.sums.result == 'success' && github.event_name == 'push' && github.ref == 'refs/heads/main' }}";

/// The condition of `verify`: `attest` passed, and a push to main (as [`ATTEST_IF`]).
const VERIFY_IF: &str = "    if: ${{ !cancelled() && needs.attest.result == 'success' && github.event_name == 'push' && github.ref == 'refs/heads/main' }}";

/// The `if:` that artifacts.yml's `attest` and `verify` had while they skipped in every run.
const SKIPPED_IF: &str =
    "    if: ${{ github.event_name == 'push' && github.ref == 'refs/heads/main' }}";

/// The text between `on:` and the next top-level key.
fn on_block(text: &str) -> &str {
    text.split_once("\non:\n")
        .and_then(|(_, rest)| rest.split_once("\npermissions:"))
        .map(|(on, _)| on)
        .expect("on block")
}

/// The `if:` lines of a job.
fn ifs(lines: &[String]) -> Vec<&str> {
    lines
        .iter()
        .filter(|l| l.starts_with("    if:"))
        .map(String::as_str)
        .collect()
}

/// Asserts that artifacts.yml starts on `workflow_call` alone, with one required string input,
/// the version; and that release.yml's `artifacts` job calls it with the plan's version and
/// grants exactly what `attest` needs. Catches a push or pull request trigger of its own (which
/// would build under a version `plan` did not choose, or sign outside a release) and a call that
/// passes another version or grants a write besides the two the signing needs.
#[test]
fn artifacts_yml_is_started_only_by_the_release_s_call() {
    assert_eq!(
        on_block(&artifacts_workflow()),
        "  workflow_call:\n    inputs:\n      version:\n        description: \"The release version X.Y.Z that release.yml's plan chose: the binaries print it and the files are named by it\"\n        type: string\n        required: true\n"
    );
    let release = workflow();
    let jobs = jobs(&release);
    let call = job(&jobs, "artifacts");
    let body: Vec<&str> = call
        .iter()
        .map(String::as_str)
        .filter(|l| !l.trim_start().starts_with('#') && !l.trim().is_empty())
        .collect();
    assert_eq!(
        body,
        [
            "    needs: [plan]",
            "    if: ${{ !cancelled() && github.event_name == 'push' && github.ref == 'refs/heads/main' && needs.plan.outputs.release == 'true' }}",
            "    permissions:",
            "      contents: read",
            "      id-token: write",
            "      attestations: write",
            "    uses: ./.github/workflows/artifacts.yml",
            "    with:",
            "      version: ${{ needs.plan.outputs.version }}",
        ]
    );
}

/// The condition of the hosted Apple silicon build: the repository variable MACOS_ON_FARM is not
/// `true`.
pub const HOSTED_MACOS_IF: &str = "    if: ${{ vars.MACOS_ON_FARM != 'true' }}";

/// The condition of the call of the farm's build: the variable is `true`. Exactly the negation of
/// [`HOSTED_MACOS_IF`], so one of the two jobs runs and never both.
pub const FARM_MACOS_IF: &str = "    if: ${{ vars.MACOS_ON_FARM == 'true' }}";

/// The condition of `sums`: the Linux legs built, the VM payload package was built on the farm, and
/// one of the two Apple silicon builds did.
const SUMS_IF: &str = "    if: ${{ !cancelled() && needs.build.result == 'success' && needs.vm-payload.result == 'success' && (needs.build-macos.result == 'success' || needs.macos-farm.result == 'success') }}";

/// The `needs:` of `sums`: every job that makes a file it lists.
const SUMS_NEEDS: &str = "    needs: [build, build-macos, macos-farm, vm-payload]";

/// The name of the VM payload package, `$VERSION` as the shell spells it with braces.
const VM_PAYLOAD_DEB: &str = "js-vm-payload_${VERSION}_amd64.deb";

/// The call of `vm-payload` without its comments, line by line: it grants the token that
/// farm.yml's job holds for the farm's network and nothing else, calls farm.yml, and asks for the
/// release version; it passes no secret.
const VM_PAYLOAD_CALL: [&str; 6] = [
    "    permissions:",
    "      contents: read",
    "      id-token: write",
    "    uses: ./.github/workflows/farm.yml",
    "    with:",
    "      vm_payload_version: ${{ inputs.version }}",
];

/// The step of `attest` that makes the provenance of the VM payload package.
const VM_PAYLOAD_SUBJECT: &str =
    "          subject-path: dist/js-vm-payload_${{ inputs.version }}_amd64.deb\n";

/// The step that names the bundle of that provenance beside the package.
const VM_PAYLOAD_COPY: &str =
    "run: cp \"$BUNDLE\" \"dist/js-vm-payload_${VERSION}_amd64.deb.sigstore.json\"";

/// What `attest` reads the bundle's path from.
const VM_PAYLOAD_BUNDLE: &str =
    "BUNDLE: ${{ steps.provenance-deb-vm-payload.outputs.bundle-path }}";

/// The problems of the VM payload package's way into the release in artifacts.yml's text: the call
/// `vm-payload` is not exactly [`VM_PAYLOAD_CALL`], `sums` does not wait for it with
/// [`SUMS_NEEDS`] and [`SUMS_IF`], does not expect the package, or `attest` does not attest it
/// and name its bundle.
fn vm_payload_problems(text: &str) -> Vec<String> {
    let all = jobs(text);
    let mut problems = Vec::new();
    let call: Vec<&str> = all
        .iter()
        .find(|(name, _)| name == "vm-payload")
        .map(|(_, lines)| lines.as_slice())
        .unwrap_or_default()
        .iter()
        .map(String::as_str)
        .filter(|l| !l.trim_start().starts_with('#') && !l.trim().is_empty())
        .collect();
    if call != VM_PAYLOAD_CALL {
        problems.push(format!("vm-payload is {call:?}"));
    }
    let sums = job(&all, "sums");
    if !sums.iter().any(|l| l == SUMS_NEEDS) {
        problems.push("sums does not wait for vm-payload".to_owned());
    }
    if ifs(sums) != [SUMS_IF] {
        problems.push("sums does not require vm-payload to succeed".to_owned());
    }
    if !expected_assets(sums).iter().any(|a| a == VM_PAYLOAD_DEB) {
        problems.push("sums does not expect the VM payload package".to_owned());
    }
    let attest = job(&all, "attest").join("\n");
    for (what, needle) in [
        ("subject", VM_PAYLOAD_SUBJECT),
        ("name of the bundle", VM_PAYLOAD_COPY),
        ("path of the bundle", VM_PAYLOAD_BUNDLE),
        (
            "id of the attestation",
            "      - id: provenance-deb-vm-payload\n",
        ),
    ] {
        if attest.matches(needle).count() != 1 {
            problems.push(format!("attest has not one {what}"));
        }
    }
    problems
}

/// Asserts that artifacts.yml carries the VM payload package: the call `vm-payload` of farm.yml
/// (exactly [`VM_PAYLOAD_CALL`]), `sums` waiting for it and expecting the package, and `attest`
/// attesting it and naming its bundle; and that each change below is named. Catches a package the
/// release builds but does not wait for, a call that grants a write or passes secrets (a called
/// workflow gets none that it is not given, and farm.yml names none), a call of another workflow
/// or with another version, a `sums` that runs without the package, and a package that is listed
/// but never signed.
#[test]
fn the_release_builds_the_vm_payload_package_on_the_farm_and_signs_it() {
    let text = artifacts_workflow();
    assert_eq!(vm_payload_problems(&text), Vec::<String>::new());
    for (name, from, to) in [
        ("vm-payload", "      id-token: write\n", ""),
        (
            "vm-payload",
            "      id-token: write\n",
            "      id-token: write\n      contents: write\n",
        ),
        (
            "vm-payload",
            "    uses: ./.github/workflows/farm.yml\n",
            "    uses: ./.github/workflows/macos-farm.yml\n",
        ),
        (
            "vm-payload",
            "    uses: ./.github/workflows/farm.yml\n",
            "    uses: ./.github/workflows/farm.yml\n    secrets: inherit\n",
        ),
        (
            "vm-payload",
            "      vm_payload_version: ${{ inputs.version }}\n",
            "      vm_payload_version: 0.0.0\n",
        ),
        (
            "vm-payload",
            "      vm_payload_version: ${{ inputs.version }}\n",
            "      vm_payload_version: ${{ inputs.version }}\n      target: //:blackbox\n",
        ),
        (
            "sums",
            "    needs: [build, build-macos, macos-farm, vm-payload]\n",
            "    needs: [build, build-macos, macos-farm]\n",
        ),
        ("sums", " && needs.vm-payload.result == 'success'", ""),
        ("sums", " js-vm-payload_${VERSION}_amd64.deb\"", "\""),
        (
            "attest",
            "      - id: provenance-deb-vm-payload\n",
            "      - id: provenance-deb-other\n",
        ),
        (
            "attest",
            "          subject-path: dist/js-vm-payload_${{ inputs.version }}_amd64.deb\n",
            "          subject-path: dist/js-agent_${{ inputs.version }}_amd64.deb\n",
        ),
        (
            "attest",
            "dist/js-vm-payload_${VERSION}_amd64.deb.sigstore.json",
            "dist/js-vm-payload_${VERSION}_amd64.deb.json",
        ),
    ] {
        let altered = super::fast_lane::alter(&text, name, from, to);
        assert_ne!(
            vm_payload_problems(&altered),
            Vec::<String>::new(),
            "{name}: {from:?} -> {to:?} was not refused"
        );
    }
}

/// Asserts that the call `vm-payload` runs without a condition of its own and names no secret:
/// the release's call of artifacts.yml is what a pull request's dry run and a branch never start
/// (`artifacts_yml_is_started_only_by_the_release_s_call`), and the file's other jobs do not hold
/// back the farm. Catches a condition that skips the build of the package (and so `sums`, which
/// waits for its success).
#[test]
fn the_vm_payload_call_has_no_condition_and_passes_no_secrets() {
    let text = artifacts_workflow();
    let all = jobs(&text);
    let call = job(&all, "vm-payload");
    assert!(ifs(call).is_empty(), "{call:?}");
    assert!(!call.iter().any(|l| l.contains("secrets")), "{call:?}");
    assert!(
        needs(call).is_empty(),
        "the call waits for no other job: {call:?}"
    );
}

/// Asserts that `attest` and `verify` each run only for a push to main and only after the job
/// before them passed (one `if:`, [`ATTEST_IF`] and [`VERIFY_IF`]), in that order after `sums`,
/// and that `build` has no condition of its own (the release's call runs it for a push alone)
/// and `sums` only the one that takes whichever of `build-macos` and `macos-farm` ran. Catches a
/// signing job that a pull request would run, a signing job that GitHub skips because the Apple
/// silicon build it does not use was skipped (no `bundles` artifact, so release.yml's `publish`
/// fails), a signing job that runs after `sums` failed, a build that skips itself, and a `sums`
/// that runs after a failed Linux leg, a failed build of the VM payload package or with neither
/// Apple silicon build.
#[test]
fn attest_and_verify_run_only_for_a_push_to_main() {
    let text = artifacts_workflow();
    let jobs = jobs(&text);
    for (name, needs, condition) in [
        ("attest", "[sums]", ATTEST_IF),
        ("verify", "[attest]", VERIFY_IF),
    ] {
        let lines = job(&jobs, name);
        assert_eq!(ifs(lines), [condition], "{name}");
        assert!(
            lines.iter().any(|l| *l == format!("    needs: {needs}")),
            "{name}"
        );
    }
    assert!(ifs(job(&jobs, "build")).is_empty());
    assert_eq!(ifs(job(&jobs, "sums")), [SUMS_IF]);
    assert!(job(&jobs, "sums").iter().any(|l| l == SUMS_NEEDS));
}

/// Asserts that the Apple silicon archives come from exactly one of two jobs: `build-macos`
/// under [`HOSTED_MACOS_IF`] and the call `macos-farm` under [`FARM_MACOS_IF`], which are each
/// other's negation. The call asks for the release version and `what: release`, grants
/// `contents: read` and `id-token: write` (the most its jobs can hold) and nothing else, and has
/// no steps of its own. Catches both jobs running (a duplicate `dist-aarch64-apple-darwin`
/// artifact), neither running, and a call that grants a write besides the token.
#[test]
fn the_apple_silicon_archives_come_from_one_of_the_hosted_build_and_the_farm() {
    let text = artifacts_workflow();
    let jobs = jobs(&text);
    assert_eq!(ifs(job(&jobs, "build-macos")), [HOSTED_MACOS_IF]);
    assert_eq!(ifs(job(&jobs, "macos-farm")), [FARM_MACOS_IF]);
    assert_eq!(
        HOSTED_MACOS_IF.replace(" != ", " == "),
        FARM_MACOS_IF,
        "the two conditions are each other's negation"
    );
    let body: Vec<&str> = job(&jobs, "macos-farm")
        .iter()
        .map(String::as_str)
        .filter(|l| !l.trim_start().starts_with('#') && !l.trim().is_empty())
        .collect();
    assert_eq!(
        body,
        [
            FARM_MACOS_IF,
            "    permissions:",
            "      contents: read",
            "      id-token: write",
            "    uses: ./.github/workflows/macos-farm.yml",
            "    with:",
            "      version: ${{ inputs.version }}",
            "      what: release",
        ]
    );
    let hosted = job(&jobs, "build-macos")
        .iter()
        .filter(|l| !l.trim_start().starts_with('#'))
        .cloned()
        .collect::<Vec<_>>()
        .join("\n");
    assert!(
        hosted.contains("    permissions:\n      contents: read\n    env:"),
        "{hosted}"
    );
    assert!(!hosted.contains("id-token"), "{hosted}");
    // Both upload the one artifact `sums` downloads with the other legs' (`dist-*`).
    assert!(
        hosted
            .contains("          name: dist-aarch64-apple-darwin\n          path: dist/*.tar.gz\n"),
        "{hosted}"
    );
}

/// Asserts that `attest`, which holds `id-token: write`, checks out nothing, builds nothing and
/// runs no `cargo` or `rustup`; that before its first signing step it refuses a SHA256SUMS whose
/// SHA-256 is not the one `sums` wrote as its output (from the step that wrote the sums), and then
/// any listed file that differs from the sums. Catches a signing job that runs repository code
/// beside the token, and one that signs whatever reached the artifact store.
#[test]
fn attest_runs_no_repository_code_and_signs_only_the_files_the_build_summed() {
    let text = artifacts_workflow();
    let jobs = jobs(&text);
    let attest = job(&jobs, "attest").join("\n");
    for banned in ["actions/checkout", "cargo ", "rustup"] {
        assert!(!attest.contains(banned), "{banned}: {attest}");
    }
    let refuse_sums = attest
        .find("SUMS_SHA256: ${{ needs.sums.outputs.sha256 }}\n        run: /usr/bin/sha256sum --check --strict <<< \"$SUMS_SHA256  dist/SHA256SUMS\"")
        .expect("the check of the sums' digest");
    let refuse_files = attest
        .find(
            "working-directory: dist\n        run: /usr/bin/sha256sum --check --strict SHA256SUMS",
        )
        .expect("the check of the files");
    let first_signing = attest
        .find("actions/attest-build-provenance@")
        .expect("a signing step");
    assert!(
        refuse_sums < refuse_files && refuse_files < first_signing,
        "{attest}"
    );
    // The digest is the sums job's output, written by the step that wrote SHA256SUMS.
    let sums = job(&jobs, "sums").join("\n");
    assert!(
        sums.contains("    outputs:\n      sha256: ${{ steps.sums.outputs.sha256 }}"),
        "{sums}"
    );
    let write = sums
        .find("      - name: Write and check SHA256SUMS\n        id: sums\n")
        .expect("the sums step");
    let written = sums
        .find("sha256sum -- *.tar.gz *.deb *.oci.tar > SHA256SUMS")
        .expect("the sums");
    let output = sums
        .find("          sha256=\"$(sha256sum SHA256SUMS | cut -d ' ' -f 1)\"\n          echo \"sha256=$sha256\" >> \"$GITHUB_OUTPUT\"\n")
        .expect("the digest output");
    assert!(write < written && written < output, "{sums}");
}

/// Each `<file>/<job>` of `workflows` (file name and text) with a step that signs: one of
/// GitHub's attestation actions, or a `cosign sign` or `cosign attest` command.
fn signing_jobs(workflows: &[(&str, String)]) -> Vec<String> {
    let mut found = Vec::new();
    for (file, text) in workflows {
        for (name, lines) in jobs(text) {
            if lines.iter().any(|l| {
                let l = l.trim_start();
                !l.starts_with('#')
                    && (l.contains("actions/attest-build-provenance@")
                        || l.contains("actions/attest-sbom@")
                        || l.contains("actions/attest@")
                        || l.contains("cosign sign")
                        || l.contains("cosign attest"))
            }) {
                found.push(format!("{file}/{name}"));
            }
        }
    }
    found
}

/// Asserts that artifacts.yml's `attest` is the one job of the two files that signs, with six
/// provenance steps (the sums, the two .debs of js-agent, the VM payload .deb and the two images), and that no file names release.yml as a
/// signer. And, on release.yml with an attestation step put back into `publish`, that the same
/// check finds it. Catches a signing step left in or added to release.yml, whose attestations no
/// farm host trusts.
#[test]
fn only_artifacts_yml_signs() {
    let release = workflow();
    let artifacts = artifacts_workflow();
    let both = [
        ("release.yml", release.clone()),
        ("artifacts.yml", artifacts.clone()),
    ];
    assert_eq!(signing_jobs(&both), ["artifacts.yml/attest"]);
    assert_eq!(
        artifacts
            .matches("uses: actions/attest-build-provenance@4d101475d8b20a2381f78447822ac1eab6504dd8 # v4.2.2")
            .count(),
        6
    );
    for (file, text) in &both {
        assert!(
            !text.contains("--signer-workflow \"$REPO/.github/workflows/release.yml\""),
            "{file}"
        );
    }
    // The same check on release.yml with a signing step in `publish`.
    let at = "      - name: Draft the release, add the files it lacks, publish it\n";
    assert_eq!(release.matches(at).count(), 1);
    let signed = release.replace(
        at,
        &format!(
            "      - uses: actions/attest-build-provenance@4d101475d8b20a2381f78447822ac1eab6504dd8 # v4.2.2\n        with:\n          subject-checksums: dist/SHA256SUMS\n{at}"
        ),
    );
    assert_eq!(
        signing_jobs(&[("release.yml", signed), ("artifacts.yml", artifacts)]),
        ["release.yml/publish", "artifacts.yml/attest"]
    );
}

/// The jobs `needs:` names of a job, from the flow form `[a, b]` or a single name. Panics on the
/// block form (`needs:` with the names on the lines below), which it does not read.
fn needs(lines: &[String]) -> Vec<String> {
    assert!(
        !lines.iter().any(|l| l.trim_end() == "    needs:"),
        "a block-form needs: {lines:?}"
    );
    lines
        .iter()
        .find_map(|l| l.strip_prefix("    needs: "))
        .map(|list| {
            list.trim_start_matches('[')
                .trim_end_matches(']')
                .split(',')
                .map(|n| n.trim().to_string())
                .filter(|n| !n.is_empty())
                .collect()
        })
        .unwrap_or_default()
}

/// The jobs of a workflow that sit below a job gated on MACOS_ON_FARM (one of each gated pair is
/// skipped in every run) and whose `if:` does not open with `!cancelled()` or checks no need's
/// result, in file order. GitHub skips such a job whenever a job anywhere above it was skipped,
/// so it never runs; and `!cancelled()` without a result check would run it after a failed need.
fn unguarded_below_the_farm_gate(text: &str) -> Vec<String> {
    let jobs = jobs(text);
    let mut below: Vec<&str> = jobs
        .iter()
        .filter(|(_, lines)| ifs(lines).iter().any(|l| l.contains("vars.MACOS_ON_FARM")))
        .map(|(name, _)| name.as_str())
        .collect();
    loop {
        let more: Vec<&str> = jobs
            .iter()
            .map(|(name, _)| name.as_str())
            .filter(|name| !below.contains(name))
            .filter(|name| {
                needs(job(&jobs, name))
                    .iter()
                    .any(|n| below.contains(&n.as_str()))
            })
            .collect();
        if more.is_empty() {
            break;
        }
        below.extend(more);
    }
    jobs.iter()
        .filter(|(name, lines)| {
            let gated = ifs(lines).iter().any(|l| l.contains("vars.MACOS_ON_FARM"));
            let guarded = ifs(lines).iter().any(|l| {
                l.starts_with("    if: ${{ !cancelled() && ")
                    && needs(lines)
                        .iter()
                        .any(|n| l.contains(&format!("needs.{n}.result == 'success'")))
            });
            below.contains(&name.as_str()) && !gated && !guarded
        })
        .map(|(name, _)| name.clone())
        .collect()
}

/// Asserts that every job below the MACOS_ON_FARM gate, in artifacts.yml and in
/// js-agent-macos-pkg.yml, opens its `if:` with `!cancelled()` and checks a need's result; and
/// that the check names each of these defects: `attest` and `verify` with the `if:` they had
/// before (each alone and both), `!cancelled()` with no result check, a result check with no
/// `!cancelled()`, and no `if:` at all. Catches a job below the gate
/// that GitHub skips in every run, as `attest` and `verify` were, which leaves release.yml's
/// `publish` without the `bundles` artifact.
#[test]
fn every_job_below_the_farm_gate_runs_when_one_side_of_it_is_skipped() {
    let text = artifacts_workflow();
    assert_eq!(unguarded_below_the_farm_gate(&text), Vec::<String>::new());
    assert_eq!(
        unguarded_below_the_farm_gate(&super::read_workflow("js-agent-macos-pkg.yml")),
        Vec::<String>::new()
    );
    let with = |pairs: &[(&str, &str)]| {
        pairs.iter().fold(text.clone(), |t, (from, to)| {
            assert_eq!(t.matches(from).count(), 1, "{from}");
            t.replace(from, to)
        })
    };
    assert_eq!(
        unguarded_below_the_farm_gate(&with(&[(ATTEST_IF, SKIPPED_IF)])),
        ["attest"]
    );
    assert_eq!(
        unguarded_below_the_farm_gate(&with(&[(VERIFY_IF, SKIPPED_IF)])),
        ["verify"]
    );
    assert_eq!(
        unguarded_below_the_farm_gate(&with(&[(ATTEST_IF, SKIPPED_IF), (VERIFY_IF, SKIPPED_IF)])),
        ["attest", "verify"]
    );
    let no_result = "    if: ${{ !cancelled() && github.event_name == 'push' && github.ref == 'refs/heads/main' }}";
    assert_eq!(
        unguarded_below_the_farm_gate(&with(&[(VERIFY_IF, no_result)])),
        ["verify"]
    );
    let no_status = "    if: ${{ needs.attest.result == 'success' && github.event_name == 'push' && github.ref == 'refs/heads/main' }}";
    assert_eq!(
        unguarded_below_the_farm_gate(&with(&[(VERIFY_IF, no_status)])),
        ["verify"]
    );
    assert_eq!(
        unguarded_below_the_farm_gate(&with(&[(&format!("{VERIFY_IF}\n"), "")])),
        ["verify"]
    );
}
