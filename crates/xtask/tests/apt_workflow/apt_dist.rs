//! The checks of `dist` in the apt jobs that use it (every index job and the testing write
//! jobs), read by [`super::apt`]: the two downloads, the sums, and one verification from its bundle
//! for each `.deb` (js-agent for amd64 and arm64, then the VM payload), all before the verb.

use super::apt::{Job, SIGN, verb};
use super::support::{at, text};
use super::yaml::Node;

/// The index of the first of `after` that satisfies `wanted`.
fn first(after: &[Node], wanted: impl Fn(&Node) -> bool) -> Option<usize> {
    after.iter().position(wanted)
}

/// The `.deb` files the jobs verify, each from its own bundle: what the messages call it, the
/// package, and the architecture in its file name.
const DEBS: &[(&str, &str, &str)] = &[
    ("amd64", "js-agent", "amd64"),
    ("arm64", "js-agent", "arm64"),
    ("VM payload", "js-vm-payload", "amd64"),
];

/// The command that verifies the `.deb` of `package` for `arch` from its bundle, up to the flags: a
/// command of its own for each file.
fn verify_start(package: &str, arch: &str) -> String {
    format!(
        "gh attestation verify \"dist/{package}_${{VERSION}}_{arch}.deb\" --bundle \"dist/{package}_${{VERSION}}_{arch}.deb.sigstore.json\" "
    )
}

/// The flags every `gh attestation verify` of a `.deb` is given: the signer, ref and commit
/// artifacts.yml signed it at, from a hosted runner.
const VERIFY_FLAGS: [&str; 5] = [
    "--repo \"$REPO\" ",
    "--signer-workflow \"$REPO/.github/workflows/artifacts.yml\" ",
    "--source-ref refs/heads/main ",
    "--source-digest \"$COMMIT\" ",
    "--deny-self-hosted-runners",
];

/// The jobs that use `dist` hold it to the checks before the verb: the assets and the bundles are
/// downloaded into `dist`, then `sha256sum --check --strict SHA256SUMS` runs there, then the `.deb`
/// of each architecture is verified from its bundle (a step each), and only then the verb runs.
pub fn dist_problems(want: &Job, after: &[Node]) -> Vec<String> {
    let name = want.name;
    let mut problems = Vec::new();
    for artifact in ["release-assets", "bundles"] {
        let downloaded = first(after, |s| {
            text(s, "uses").starts_with("actions/download-artifact@")
                && at(s, &["with", "name"]) == Some(artifact)
                && at(s, &["with", "path"]) == Some("dist")
        });
        if downloaded.is_none() {
            problems.push(format!(
                "{name}: the artifact {artifact} is not downloaded into dist"
            ));
        }
    }
    let sums = first(after, |s| {
        text(s, "run") == "sha256sum --check --strict SHA256SUMS"
            && at(s, &["working-directory"]) == Some("dist")
    });
    let verifies: Vec<usize> = after
        .iter()
        .enumerate()
        .filter(|(_, s)| text(s, "run").contains("gh attestation verify "))
        .map(|(i, _)| i)
        .collect();
    let use_of = first(after, |s| {
        let run = text(s, "run");
        run.contains(verb(want.kind, want.suite)) || run.contains(SIGN)
    });
    for (label, package, arch) in DEBS {
        let start = verify_start(package, arch);
        let Some(at_step) = verifies
            .iter()
            .copied()
            .find(|&i| text(&after[i], "run").starts_with(&start))
        else {
            problems.push(format!(
                "{name}: no step verifies the {label} .deb from its bundle with `{}...`",
                start.trim_end()
            ));
            continue;
        };
        let run = text(&after[at_step], "run");
        for flag in VERIFY_FLAGS {
            if !run.contains(flag) {
                problems.push(format!(
                    "{name}: the verification of the {label} .deb lacks {flag}"
                ));
            }
        }
        for (var, want) in [
            ("GH_TOKEN", "${{ github.token }}"),
            ("REPO", "${{ github.repository }}"),
        ] {
            if at(&after[at_step], &["env", var]) != Some(want) {
                problems.push(format!(
                    "{name}: the verification of the {label} .deb does not read {var} from {want}"
                ));
            }
        }
    }
    match (sums, verifies.first(), verifies.last()) {
        (Some(sums), Some(&first_verify), Some(&last_verify)) => {
            if sums > first_verify {
                problems.push(format!(
                    "{name}: the .debs are verified before the files are checked against SHA256SUMS"
                ));
            }
            if use_of.is_some_and(|u| u < last_verify) {
                problems.push(format!(
                    "{name}: the verb runs before the .debs are verified from their bundles"
                ));
            }
        }
        (None, _, _) => problems.push(format!(
            "{name}: no step checks dist with `sha256sum --check --strict SHA256SUMS`"
        )),
        (_, _, _) => problems.push(format!(
            "{name}: no step verifies each .deb from its bundle with gh attestation verify"
        )),
    }
    problems
}
