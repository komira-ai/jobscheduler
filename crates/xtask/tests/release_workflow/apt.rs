//! The apt jobs of release.yml as the text of the file shows them: which jobs there are, that each
//! waits for the plan and runs only on its release, that the promotion waits for the install
//! check, and which of them hold `id-token: write`. The shape of each job is `tests/apt_workflow`.

use super::{artifacts_workflow, holders, job, jobs, read_workflow, workflow};

/// The jobs of the apt repository in `text`, in file order: the read, index and write jobs of both
/// suites in every attempt, and `check-apt`.
pub fn apt_jobs(text: &str) -> Vec<String> {
    jobs(text)
        .into_iter()
        .map(|(name, _)| name)
        .filter(|name| name.contains("-apt-") || name == "check-apt")
        .collect()
}

/// Asserts that the apt repository has its eighteen jobs of the two suites and `check-apt`, each
/// after the plan and gated on the plan's release, and that `check-apt` and the promotion wait
/// for the install check: the first attempt's stable jobs need `check-apt` and run only when it
/// succeeded, and `check-apt` waits for every attempt of the testing write and nothing of the
/// testing suite waits for it.
#[test]
fn the_apt_jobs_are_gated_on_the_release_and_the_promotion_on_the_install_check() {
    let text = workflow();
    let apt = apt_jobs(&text);
    assert_eq!(apt.len(), 19, "{apt:?}");
    let all = jobs(&text);
    for name in &apt {
        let lines = job(&all, name);
        assert!(
            lines.iter().any(|l| l.starts_with("    needs: [plan")),
            "{name}"
        );
        let condition = lines
            .iter()
            .find(|l| l.starts_with("    if:"))
            .unwrap_or_else(|| panic!("{name} has no if"));
        assert!(
            condition.contains("needs.plan.outputs.release == 'true'"),
            "{name}: {condition}"
        );
    }
    for name in ["stable-apt-read", "stable-apt-index", "stable-apt-write"] {
        let lines = job(&all, name);
        assert!(
            lines
                .iter()
                .any(|l| l.starts_with("    needs: [plan, check-apt,")),
            "{name}"
        );
        assert!(
            lines
                .iter()
                .any(|l| l.contains("needs.check-apt.result == 'success'")),
            "{name}"
        );
    }
    let check = job(&all, "check-apt").join("\n");
    assert!(
        check
            .contains("needs: [plan, testing-apt-write, testing-apt-write-2, testing-apt-write-3]"),
        "{check}"
    );
    for name in apt.iter().filter(|n| n.starts_with("testing-")) {
        let code: Vec<&String> = job(&all, name)
            .iter()
            .filter(|l| !l.trim_start().starts_with('#'))
            .collect();
        assert!(!code.iter().any(|l| l.contains("check-apt")), "{name}");
    }
}

/// Asserts that in release.yml `id-token: write` is held by `artifacts` (the call, whose grant
/// is the most its jobs can hold), `beta-macos-pkg` (the call whose called workflow calls the
/// farm's, which holds it for the farm's network), `pkg-upload` (the macOS package's upload, in file order after
/// `artifacts`), `gamma`, `cp-deploy` (the call of docker-swarm-updater's
/// deploy workflow) and the apt jobs that read and write (never the index jobs, which hold the
/// signing key, nor `check-apt`), and `attestations: write` by `artifacts` alone; that in
/// artifacts.yml both are held by `attest` and by no other job but that `id-token: write` is also
/// held by the calls of macos-farm.yml, `macos-farm`, and of farm.yml, `vm-payload`, whose jobs'
/// tokens name those files and cannot sign as artifacts.yml; and that in js-agent-macos-pkg.yml the call `farm` alone holds it, and
/// in macos-farm.yml the three jobs that join the farm's network.
#[test]
fn only_attest_pkg_upload_gamma_cp_deploy_and_the_apt_read_and_write_jobs_hold_id_token() {
    let release = workflow();
    let mut want = vec![
        "artifacts".to_owned(),
        "beta-macos-pkg".to_owned(),
        "pkg-upload".to_owned(),
        "gamma".to_owned(),
        "cp-deploy".to_owned(),
    ];
    want.extend(
        apt_jobs(&release)
            .into_iter()
            .filter(|name| name.contains("-apt-read") || name.contains("-apt-write")),
    );
    // The call of farm.yml, whose job joins the build farm's network with the token.
    want.push("blackbox".to_owned());
    assert_eq!(want.len(), 18, "{want:?}");
    assert_eq!(holders(&release, "id-token: write"), want);
    assert_eq!(holders(&release, "attestations: write"), ["artifacts"]);
    let artifacts = artifacts_workflow();
    assert_eq!(
        holders(&artifacts, "id-token: write"),
        ["macos-farm", "vm-payload", "attest"]
    );
    assert_eq!(holders(&artifacts, "attestations: write"), ["attest"]);
    assert!(holders(&artifacts, "contents: write").is_empty());
    let package = read_workflow("js-agent-macos-pkg.yml");
    assert_eq!(holders(&package, "id-token: write"), ["farm"]);
    assert!(holders(&package, "contents: write").is_empty());
    let farm = read_workflow("macos-farm.yml");
    assert_eq!(
        holders(&farm, "id-token: write"),
        ["release", "pkg", "pkg-update"]
    );
    assert!(holders(&farm, "contents: write").is_empty());
}

/// The step of an apt job that verifies the VM payload .deb from its bundle, as release.yml spells
/// its name.
const VM_PAYLOAD_VERIFY_NAME: &str = "      - name: The VM payload .deb is the one artifacts.yml attested, from main at this commit (from its bundle)";

/// The command of that step: the same verification as the one of each js-agent .deb, of this file
/// and its bundle.
const VM_PAYLOAD_VERIFY_RUN: &str = r#"        run: gh attestation verify "dist/js-vm-payload_${VERSION}_amd64.deb" --bundle "dist/js-vm-payload_${VERSION}_amd64.deb.sigstore.json" --repo "$REPO" --signer-workflow "$REPO/.github/workflows/artifacts.yml" --source-ref refs/heads/main --source-digest "$COMMIT" --deny-self-hosted-runners"#;

/// The apt jobs of `text` that verify a js-agent .deb from its bundle but do not verify the VM
/// payload .deb right after the one of the arm64 package with the step of
/// [`VM_PAYLOAD_VERIFY_NAME`] and [`VM_PAYLOAD_VERIFY_RUN`], as `job: reason` lines.
fn vm_payload_verify_problems(text: &str) -> Vec<String> {
    let mut problems = Vec::new();
    for (name, lines) in jobs(text) {
        let Some(arm64) = lines.iter().position(|l| {
            l.contains("gh attestation verify \"dist/js-agent_${VERSION}_arm64.deb\"")
        }) else {
            continue;
        };
        let next = lines.get(arm64 + 1).map(String::as_str);
        if next != Some(VM_PAYLOAD_VERIFY_NAME) {
            problems.push(format!(
                "{name}: the step after the arm64 .deb's is not the VM payload .deb's"
            ));
        }
        let runs: Vec<&String> = lines
            .iter()
            .filter(|l| l.contains("dist/js-vm-payload_"))
            .collect();
        if runs != [VM_PAYLOAD_VERIFY_RUN] {
            problems.push(format!("{name}: the VM payload .deb is not verified once"));
        }
    }
    problems
}

/// Asserts that every apt job that verifies the js-agent .debs from their bundles verifies the VM
/// payload .deb the same way right after them, and that a job without the step, with it changed,
/// or with it twice is named. Catches a package that is put in the apt repository without the
/// check that artifacts.yml signed it.
#[test]
fn every_apt_job_that_verifies_the_debs_verifies_the_vm_payload_deb_too() {
    let text = workflow();
    assert_eq!(vm_payload_verify_problems(&text), Vec::<String>::new());
    let step = format!(
        "{VM_PAYLOAD_VERIFY_NAME}\n        if: ${{{{ steps.gate.outputs.enabled == 'true' }}}}\n        env:\n          GH_TOKEN: ${{{{ github.token }}}}\n          REPO: ${{{{ github.repository }}}}\n{VM_PAYLOAD_VERIFY_RUN}\n"
    );
    let first = text.find(&step).expect("the step in a job");
    let without = format!("{}{}", &text[..first], &text[first + step.len()..]);
    let twice = format!("{}{step}{}", &text[..first], &text[first..]);
    let other_file = text.replacen(
        VM_PAYLOAD_VERIFY_RUN,
        &VM_PAYLOAD_VERIFY_RUN.replace("amd64.deb\"", "arm64.deb\""),
        1,
    );
    for (altered, want) in [
        (without, "the step after the arm64"),
        (twice, "once"),
        (other_file, "once"),
    ] {
        let problems = vm_payload_verify_problems(&altered);
        assert!(
            problems.iter().any(|p| p.contains(want)),
            "{want}: {problems:?}"
        );
    }
}
