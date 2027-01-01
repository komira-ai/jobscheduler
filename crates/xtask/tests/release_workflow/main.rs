//! The rules the release workflow keeps (the comments at the top of
//! `.github/workflows/release.yml` and of `.github/workflows/artifacts.yml`, which it calls to
//! build and sign the files), read from the files as text: actions pinned to commit SHAs, no
//! permission at the top, hosted runners, a push to main as the only trigger that releases, no
//! wait for `ci` before the release (`plan` needs nothing and no job waits for `ci`)
//! and no concurrency group, `id-token: write` and `contents: write`
//! only where they are meant, every attestation signed by artifacts.yml, the apt jobs'
//! permissions, and the gamma step's shape. The fast lane's jobs (`queue-run`, `unit-tests`, `turn`,
//! `desired`, `deployed`, `release-red`, `release-green`) are held by `fast_lane`; the gate
//! before the farm (`blackbox`, and `blackbox-package`, which reads the package it tests) by
//! `blackbox`; what GitHub does with the needs graph and the job
//! conditions, run over release scenarios, by `skip_rule`; the shape of each apt job by
//! `tests/apt_workflow`.

use std::path::Path;

mod apt;
mod arm64;
mod artifacts;
mod blackbox;
mod calls;
mod debs;
mod fast_lane;
mod images;
mod js_mojo;
mod macos_farm;
mod secrets;
mod skip_rule;
mod smoke;
mod vm_files;

use calls::{ARTIFACTS_CALLS, CALLERS, calls};

/// The text of `.github/workflows/<file>`.
fn read_workflow(file: &str) -> String {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../.github/workflows")
        .join(file);
    std::fs::read_to_string(path).unwrap_or_else(|e| panic!("read {file}: {e}"))
}

/// The release workflow's text.
fn workflow() -> String {
    read_workflow("release.yml")
}

/// The text of the workflow that builds and signs the files, which the release calls.
fn artifacts_workflow() -> String {
    read_workflow("artifacts.yml")
}

/// The jobs: name and the lines of its block (the lines under `jobs:` split at the
/// two-space keys).
fn jobs(text: &str) -> Vec<(String, Vec<String>)> {
    let mut jobs: Vec<(String, Vec<String>)> = Vec::new();
    let mut in_jobs = false;
    for line in text.lines() {
        if line == "jobs:" {
            in_jobs = true;
        } else if in_jobs {
            let key = line
                .strip_prefix("  ")
                .filter(|rest| !rest.starts_with([' ', '#']))
                .and_then(|rest| rest.strip_suffix(':'));
            if let Some(name) = key {
                jobs.push((name.to_owned(), Vec::new()));
            } else if let Some((_, lines)) = jobs.last_mut() {
                lines.push(line.to_owned());
            }
        }
    }
    jobs
}

fn job<'a>(jobs: &'a [(String, Vec<String>)], name: &str) -> &'a [String] {
    &jobs
        .iter()
        .find(|(n, _)| n == name)
        .unwrap_or_else(|| panic!("no job {name}"))
        .1
}

/// Asserts, in the three files, that every action and called workflow `uses:` names a full
/// 40-digit commit SHA with its version in a comment (the local calls of the release's jobs,
/// [`CALLERS`], and of artifacts.yml's, [`ARTIFACTS_CALLS`], excepted), that the top level grants
/// nothing, and that every job runs on a GitHub-hosted runner image of a pinned version, or is
/// one of the calls: `ubuntu-24.04` or the matrix's runner, and in artifacts.yml the one job
/// `build-macos`, `macos-15`. macos-farm.yml calls nothing and runs on `ubuntu-24.04` alone.
#[test]
fn actions_are_pinned_and_the_top_grants_nothing() {
    for (file, text, least) in [
        ("release.yml", workflow(), 7),
        ("artifacts.yml", artifacts_workflow(), 9),
        ("macos-farm.yml", read_workflow("macos-farm.yml"), 7),
    ] {
        let mut uses = 0;
        for line in text.lines().filter(|l| {
            l.trim_start().starts_with("- uses:") || l.trim_start().starts_with("uses:")
        }) {
            if line.trim().starts_with("uses: ./.github/workflows/") {
                let calls: &[(&str, &str)] = match file {
                    "release.yml" => &CALLERS,
                    "artifacts.yml" => ARTIFACTS_CALLS,
                    _ => &[],
                };
                assert!(
                    calls
                        .iter()
                        .any(|(_, called)| line.trim() == format!("uses: {called}")),
                    "{file}: {line}"
                );
                continue;
            }
            uses += 1;
            let (_, rest) = line.split_once('@').unwrap_or_else(|| panic!("{line}"));
            let (sha, comment) = rest.split_once(' ').unwrap_or_else(|| panic!("{line}"));
            assert!(
                sha.len() == 40 && sha.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')),
                "{line}"
            );
            assert!(comment.starts_with("# v"), "{line}");
        }
        assert!(uses >= least, "{file}: {uses} uses: lines");
        assert!(text.lines().any(|l| l == "permissions: {}"), "{file}");
        for (name, lines) in jobs(&text) {
            let runs_on: Vec<&String> = lines
                .iter()
                .filter(|l| l.trim_start().starts_with("runs-on:"))
                .collect();
            if let Some(called) = calls(&lines) {
                let calls: &[(&str, &str)] = match file {
                    "release.yml" => &CALLERS,
                    "artifacts.yml" => ARTIFACTS_CALLS,
                    _ => &[],
                };
                assert!(calls.contains(&(name.as_str(), called)), "{name}: {called}");
                assert!(runs_on.is_empty(), "{name}");
                continue;
            }
            assert_eq!(runs_on.len(), 1, "{file}: {name}");
            if (file, name.as_str()) == ("artifacts.yml", "build-macos") {
                assert_eq!(runs_on[0].trim(), "runs-on: macos-15", "{file}: {name}");
                continue;
            }
            assert!(
                runs_on[0].contains("ubuntu-24.04") || runs_on[0].contains("matrix.runner"),
                "{file}: {name}: {}",
                runs_on[0]
            );
        }
    }
}

/// Asserts that a push to main is the only trigger that releases (the other is a pull
/// request, whose dry run is `plan` alone and builds nothing), that the run's commit is its own
/// `github.sha`, and that every job that publishes, deploys or reports, and the wait, the plan
/// and the unit tests, tests for a push to main of its own condition; the call of artifacts.yml follows `plan`'s output (its jobs that attest test for
/// a push to main themselves: `artifacts::attest_and_verify_run_only_for_a_push_to_main`).
#[test]
fn a_push_to_main_is_the_only_releasing_trigger() {
    let text = workflow();
    // The whole trigger block: nothing else starts a run.
    let on = text
        .split_once("\non:\n")
        .and_then(|(_, rest)| rest.split_once("\npermissions:"))
        .map(|(on, _)| on)
        .expect("on block");
    assert_eq!(
        on,
        "  push:\n    branches: [main]\n  pull_request:\n    paths: ['.github/workflows/release.yml']\n"
    );
    assert!(text.contains("\n  COMMIT: ${{ github.sha }}\n"));
    assert!(!text.contains("workflow_run."));
    // The dry run builds nothing: the call of artifacts.yml (its build matrix names arm64 and
    // macOS runners, which no pull request starts) runs for a push, on the plan's word.
    let all = jobs(&text);
    let ifs: Vec<&String> = job(&all, "artifacts")
        .iter()
        .filter(|l| l.starts_with("    if:"))
        .collect();
    assert_eq!(ifs.len(), 1);
    assert_eq!(
        ifs[0].as_str(),
        "    if: ${{ !cancelled() && github.event_name == 'push' && github.ref == 'refs/heads/main' && needs.plan.outputs.release == 'true' }}"
    );
    let push = "github.event_name == 'push' && github.ref == 'refs/heads/main'";
    let jobs = jobs(&text);
    let mut gated: Vec<String> = [
        "plan",
        "queue-run",
        "unit-tests",
        "turn",
        "desired",
        "deployed",
        "release-red",
        "release-green",
        "publish",
        "deploy-tool",
        "gamma",
        "cp-deploy-digest",
        "cp-deploy",
        "beta-macos",
        "beta-macos-pkg",
        "beta-macos-first-install",
        "beta-macos-probe",
        "beta-macos-isolation",
        "promote-macos",
        "beta-linux-arm64",
        "promote-arm64",
        "pkg-upload",
        "blackbox-package",
        "blackbox",
        "smoke-bundle-pack",
        "smoke-bundle-push",
        "smoke-bundle-check",
    ]
    .map(str::to_owned)
    .to_vec();
    gated.extend(apt::apt_jobs(&text));
    for name in &gated {
        let ifs: Vec<&String> = job(&jobs, name)
            .iter()
            .filter(|l| l.starts_with("    if:"))
            .collect();
        assert_eq!(ifs.len(), 1, "{name}");
        assert!(ifs[0].contains(push), "{name}: {}", ifs[0]);
    }
    // The dry run: `plan` runs for a pull request too (`fast_lane` holds its condition).
    let plan = job(&jobs, "plan").join("\n");
    assert!(plan.contains("github.event_name == 'pull_request'"));
    assert!(!plan.contains("--tip"));
}

/// Asserts that publish, deploy-tool, gamma and the control-plane deploy run only on the plan's
/// word that a release is made, and never with `always()`; that publish, deploy-tool and gamma
/// have no status function that would run them after a failed or skipped job, while the two
/// control-plane deploy jobs, which sit below the apt jobs' retry slots (skipped on a release with
/// no apt conflict), start with `!cancelled() && !failure()` and name the results they wait for
/// (`tests/apt_workflow`'s `cp_deploy` holds their whole condition, `skip_rule` what GitHub does
/// with it); and that publish needs the call of artifacts.yml (so a failed attest or verify there
/// stops it), the unit tests and the turn (`fast_lane`).
#[test]
fn the_release_jobs_need_the_plans_release_and_no_status_function() {
    let text = workflow();
    let all = jobs(&text);
    assert!(
        job(&all, "publish")
            .iter()
            .any(|l| l == "    needs: [plan, artifacts, unit-tests, turn]")
    );
    for name in [
        "publish",
        "deploy-tool",
        "gamma",
        "cp-deploy-digest",
        "cp-deploy",
    ] {
        let ifs: Vec<&String> = job(&all, name)
            .iter()
            .filter(|l| l.starts_with("    if:"))
            .collect();
        assert_eq!(ifs.len(), 1, "{name}");
        assert!(
            ifs[0].contains("needs.plan.outputs.release == 'true'"),
            "{name}: {}",
            ifs[0]
        );
        assert!(!ifs[0].contains("always()"), "{name}: {}", ifs[0]);
        if name.starts_with("cp-deploy") {
            assert!(
                ifs[0].starts_with("    if: ${{ !cancelled() && !failure() && "),
                "{name}: {}",
                ifs[0]
            );
        } else {
            assert!(!ifs[0].contains("!cancelled()"), "{name}: {}", ifs[0]);
        }
    }
}

/// Asserts that only `publish`, `promote-arm64` and `promote-macos` hold `contents: write`, and
/// that `publish` checks the latest release tag is a proper ancestor of the commit before the
/// publishing call.
#[test]
fn only_publish_and_the_two_promotions_hold_contents_write_and_publish_checks_the_tag_order() {
    let text = workflow();
    let holders: Vec<String> = jobs(&text)
        .into_iter()
        .filter(|(_, lines)| lines.iter().any(|l| l.trim() == "contents: write"))
        .map(|(name, _)| name)
        .collect();
    assert_eq!(holders, ["publish", "promote-macos", "promote-arm64"]);
    let jobs = jobs(&text);
    let publish = job(&jobs, "publish").join("\n");
    let compare = publish
        .find(r#"gh api "$api/compare/$latest_sha...$COMMIT" --jq .status"#)
        .expect("compare");
    let patch = publish.find("--method PATCH").expect("publishing call");
    assert!(compare < patch);
    assert!(publish.contains(r#"[ "$relation" != ahead ]"#));
}

/// The jobs of `text` that hold `permission` (a `name: write` line).
fn holders(text: &str, permission: &str) -> Vec<String> {
    jobs(text)
        .into_iter()
        .filter(|(_, lines)| lines.iter().any(|l| l.trim() == permission))
        .map(|(name, _)| name)
        .collect()
}

/// Asserts the gamma step's shape: after `publish` and the tool's build, no more permission
/// than `id-token: write`, no checkout and no build (the job that holds the token runs the
/// built client, not the repository's code), the coordinator's address from a repository
/// variable, the version from the plan's output, and the service js-server alone (js-agent's
/// desired version is hostkeeper's, set by hostkeeper-desired.yml).
#[test]
fn gamma_is_off_by_variable_and_sets_the_lease_server_alone() {
    let text = workflow();
    let jobs = jobs(&text);
    let gamma = job(&jobs, "gamma").join("\n");
    assert!(
        gamma.contains("needs: [plan, publish, deploy-tool]"),
        "{gamma}"
    );
    assert!(
        gamma.contains("    permissions:\n      id-token: write\n    steps:"),
        "{gamma}"
    );
    assert!(
        !gamma.contains("actions/checkout") && !gamma.contains("cargo "),
        "{gamma}"
    );
    assert!(gamma.contains("COORDINATOR_URL: ${{ vars.JS_COORDINATOR_URL }}"));
    assert!(gamma.contains("COORDINATOR_CA: ${{ vars.JS_COORDINATOR_CA }}"));
    assert!(gamma.contains("VERSION: ${{ needs.plan.outputs.version }}"));
    assert!(gamma.contains(r#"--version "$VERSION" --service js-server"#));
    assert!(!gamma.contains("--service js-agent"), "{gamma}");
    assert_eq!(gamma.matches("--service ").count(), 1, "{gamma}");
    assert!(gamma.contains("if: ${{ vars.TS_CLIENT_ID != '' && vars.JS_COORDINATOR_URL != '' }}"));
    // The build is in a job that holds nothing but a read of the repository.
    let tool = job(&jobs, "deploy-tool").join("\n");
    assert!(
        tool.contains("    permissions:\n      contents: read\n    steps:"),
        "{tool}"
    );
    assert!(tool.contains("cargo build -p xtask --locked --release"));
}

/// The three binaries of the Apple silicon build, as `package:binary`, in the order the builds
/// list them: `js`, `js-agent` and `js-bundle` only, the lease server and js-mdm being
/// Linux-only and the Mac package carrying no program but `js-agent`.
const MACOS_BUILDS: &str = "js-cli:js js-agent:js-agent js-bundle-cli:js-bundle";

/// Asserts that the Apple-silicon archives are built by the job `build-macos` (a `macos-15`
/// runner building [`MACOS_BUILDS`] only, with `cargo xtask release macos-leg`) and no longer by
/// the `build` matrix, and that its archives are made with GNU tar, which a Mac has as `gtar`:
/// the archive options are GNU's, and the reproducibility of the files depends on them.
#[test]
fn the_macos_leg_builds_the_client_agent_bundle_and_mac_tools_and_packs_with_gnu_tar() {
    let text = artifacts_workflow();
    let jobs = jobs(&text);
    let build = job(&jobs, "build").join("\n");
    assert!(!build.contains("apple-darwin"), "{build}");
    assert!(!build.contains("gtar"), "{build}");
    let mac = job(&jobs, "build-macos").join("\n");
    assert!(mac.contains("    runs-on: macos-15\n"), "{mac}");
    assert!(
        mac.contains(&format!("      BUILDS: {MACOS_BUILDS}\n")),
        "{mac}"
    );
    assert!(
        mac.contains("      TARGET: aarch64-apple-darwin\n"),
        "{mac}"
    );
    assert!(
        mac.contains("command -v gtar > /dev/null || brew install gnu-tar"),
        "{mac}"
    );
    assert!(
        mac.contains(r#"gtar -C "stage-$bin" --sort=name --mtime="@$mtime""#),
        "{mac}"
    );
}

/// Asserts that the files of every archive are laid down by `cargo xtask release stage`, the one
/// list of what an archive holds (the Linux js-lease-server archive carries the updater's
/// declaration), and not copied by the step itself, so an archive cannot drift from what the tests read.
#[test]
fn the_archives_are_staged_by_the_xtask_list_and_nothing_else() {
    let text = artifacts_workflow();
    let jobs = jobs(&text);
    let build = job(&jobs, "build").join("\n");
    assert!(
        build.contains(
            r#"cargo xtask release stage --bin "$bin" --target "$TARGET" --version "$VERSION" --out "stage-$bin""#
        ),
        "{build}"
    );
    assert_eq!(build.matches("release stage").count(), 1, "{build}");
    for copy in ["cp \"target/", "mkdir \"stage-", "LICENSE \"stage-"] {
        assert!(!build.contains(copy), "{copy} in {build}");
    }
}

/// Asserts that the `sums` job expects the `js-bundle` archive of every target (the Mac and both
/// Linux architectures), so a build that stops making one fails before anything is attested,
/// and that both Linux legs of the matrix and the Mac build (`build-macos`, and the farm's, which
/// has its own test) build it. No archive of the retired Mac programs `js-mac-session` and
/// `js-mac-provision` is expected.
#[test]
fn the_js_bundle_archive_is_built_and_expected_for_both_targets() {
    let text = artifacts_workflow();
    let jobs = jobs(&text);
    let sums = job(&jobs, "sums").join("\n");
    for target in [
        "aarch64-apple-darwin",
        "x86_64-unknown-linux-musl",
        "aarch64-unknown-linux-musl",
    ] {
        let asset = format!("js-bundle-$VERSION-{target}.tar.gz");
        assert!(sums.contains(&asset), "{asset} is not expected: {sums}");
    }
    for retired in ["js-mac-session", "js-mac-provision"] {
        assert!(
            !sums.contains(retired),
            "an archive of the retired {retired} is expected: {sums}"
        );
    }
    let build = job(&jobs, "build").join("\n");
    assert_eq!(
        build.matches("js-bundle-cli:js-bundle").count(),
        2,
        "{build}"
    );
    let mac = job(&jobs, "build-macos").join("\n");
    assert_eq!(mac.matches("js-bundle-cli:js-bundle").count(), 1, "{mac}");
}

/// Asserts that `js-mdm` is built for the two Linux targets only, by the same `build` entry as
/// `js-agent` (package and binary named `js-mdm`), and that the `sums` job expects exactly its
/// two Linux archives, so a build that stops making one fails before anything is attested.
/// There is no darwin archive.
#[test]
fn the_js_mdm_archive_is_built_and_expected_for_linux_only() {
    let text = artifacts_workflow();
    let jobs = jobs(&text);
    let build = job(&jobs, "build").join("\n");
    let linux: Vec<&str> = build
        .lines()
        .filter(|line| {
            line.trim_start().starts_with("builds: ") && line.contains("js-lease-server")
        })
        .collect();
    assert_eq!(linux.len(), 2, "{build}");
    for line in linux {
        assert!(line.contains(" js-mdm:js-mdm"), "{line}");
    }
    assert_eq!(build.matches("js-mdm:js-mdm").count(), 2, "{build}");
    let sums = job(&jobs, "sums").join("\n");
    for target in ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"] {
        let asset = format!("js-mdm-$VERSION-{target}.tar.gz");
        assert!(sums.contains(&asset), "{asset} is not expected: {sums}");
    }
    assert_eq!(sums.matches("js-mdm-$VERSION").count(), 2, "{sums}");
    assert!(
        !sums.contains("js-mdm-$VERSION-aarch64-apple-darwin"),
        "{sums}"
    );
}

/// Asserts that the Apple-silicon build pins the deployment target to 11.0 (in the job's
/// environment, so every command of the job sees it) and gives `release macos-leg` the same
/// floor to hold each binary's minimum macOS against, which that verb reads from `otool` and
/// fails above it (tests/release_macos_leg.rs), so a newer runner image's SDK cannot silently
/// raise what the binaries need.
#[test]
fn the_macos_leg_pins_the_deployment_target_and_checks_each_binary() {
    let text = artifacts_workflow();
    let jobs = jobs(&text);
    let mac = job(&jobs, "build-macos").join("\n");
    assert!(
        mac.contains("      MACOSX_DEPLOYMENT_TARGET: \"11.0\"\n"),
        "{mac}"
    );
    assert!(
        mac.contains(r#"run: cargo xtask release macos-leg --target "$TARGET" --builds "$BUILDS" --min-macos 11.0 --out target/macos-leg"#),
        "{mac}"
    );
    let build = job(&jobs, "build").join("\n");
    assert!(!build.contains("MACOSX_DEPLOYMENT_TARGET"), "{build}");
}

/// One leg of the `build` matrix: its target, its runner and its `package:binary` entries.
#[derive(Debug, PartialEq, Eq)]
struct Leg {
    target: String,
    runner: String,
    builds: Vec<String>,
    /// The platform of the .deb the leg makes (`linux-x86_64`).
    deb: String,
    /// The architecture in that .deb's file name (`amd64`).
    deb_arch: String,
}

/// The legs of the `build` job's matrix, in their order, read from its `- target:`, `runner:`,
/// `builds:`, `deb:` and `deb_arch:` lines.
fn legs(build: &[String]) -> Vec<Leg> {
    let mut legs: Vec<Leg> = Vec::new();
    for line in build {
        let line = line.trim_start();
        if let Some(target) = line.strip_prefix("- target: ") {
            legs.push(Leg {
                target: target.to_owned(),
                runner: String::new(),
                builds: Vec::new(),
                deb: String::new(),
                deb_arch: String::new(),
            });
        } else if let Some(leg) = legs.last_mut() {
            if let Some(runner) = line.strip_prefix("runner: ") {
                runner.clone_into(&mut leg.runner);
            } else if let Some(builds) = line.strip_prefix("builds: ") {
                leg.builds = builds.split_whitespace().map(str::to_owned).collect();
            } else if let Some(deb) = line.strip_prefix("deb: ") {
                deb.trim_matches('\'').clone_into(&mut leg.deb);
            } else if let Some(arch) = line.strip_prefix("deb_arch: ") {
                arch.trim_matches('\'').clone_into(&mut leg.deb_arch);
            }
        }
    }
    legs
}

/// The lines of the step named `name` in a job: from its `- name:` line to the next step.
fn step<'a>(job: &'a [String], name: &str) -> &'a [String] {
    let start = job
        .iter()
        .position(|l| l.trim_start() == format!("- name: {name}"))
        .unwrap_or_else(|| panic!("no step {name}"));
    let indent = job[start].len() - job[start].trim_start().len();
    let end = job[start + 1..]
        .iter()
        .position(|l| {
            let rest = l.trim_start();
            l.len() - rest.len() == indent && rest.starts_with("- ")
        })
        .map_or(job.len(), |n| start + 1 + n);
    &job[start..end]
}

/// The five Linux binaries, as `package:binary`, in the order the legs list them.
const LINUX_BUILDS: [&str; 5] = [
    "js-lease-server:js-lease-server",
    "js-cli:js",
    "js-agent:js-agent",
    "js-bundle-cli:js-bundle",
    "js-mdm:js-mdm",
];

/// Asserts that the `build` matrix has an arm64 Linux leg, `aarch64-unknown-linux-musl` on the
/// GitHub-hosted arm64 runner `ubuntu-24.04-arm` (a native build: the job runs on
/// `matrix.runner`), that builds entry for entry what the x86_64 leg builds, the five Linux
/// binaries. Catches a missing leg, a leg on another runner (an x86_64 one would cross-compile
/// and could not run the binaries) and a binary dropped from it.
#[test]
fn the_linux_arm64_leg_builds_the_five_linux_binaries_on_a_hosted_arm_runner() {
    let text = artifacts_workflow();
    let jobs = jobs(&text);
    let build = job(&jobs, "build");
    assert!(
        build
            .iter()
            .any(|l| l.trim() == "runs-on: ${{ matrix.runner }}"),
        "{build:?}"
    );
    let legs = legs(build);
    let arm: Vec<&Leg> = legs
        .iter()
        .filter(|leg| leg.target == "aarch64-unknown-linux-musl")
        .collect();
    assert_eq!(arm.len(), 1, "{legs:?}");
    assert_eq!(arm[0].runner, "ubuntu-24.04-arm", "{legs:?}");
    let x86 = legs
        .iter()
        .find(|leg| leg.target == "x86_64-unknown-linux-musl")
        .expect("the x86_64 leg");
    assert_eq!(arm[0].builds, x86.builds);
    assert_eq!(arm[0].builds, LINUX_BUILDS);
    assert_eq!(
        legs.iter()
            .map(|leg| leg.target.as_str())
            .collect::<Vec<_>>(),
        ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"]
    );
}

/// The archive names `sums` expects, `$VERSION` as the workflow spells it.
fn expected_assets(sums: &[String]) -> Vec<String> {
    let line = sums
        .iter()
        .find_map(|l| l.trim_start().strip_prefix("expected=\""))
        .and_then(|rest| rest.strip_suffix('"'))
        .expect("the expected= line");
    line.split_whitespace().map(str::to_owned).collect()
}

/// Asserts that `sums` expects exactly the archives (each of `js-lease-server`, `js`,
/// `js-agent`, `js-bundle` and `js-mdm` for both Linux targets, `js`, `js-agent` and `js-bundle`
/// for darwin, which is also what the matrix builds), the Mojo js's archive
/// (`js-<version>-linux-x86_64.tar.gz`, built on the farm), the two .debs
/// of js-agent (`js-agent_<version>_amd64.deb` and `js-agent_<version>_arm64.deb`) and the two
/// images of js-lease-server (`js-lease-server-<version>-<target>.oci.tar`); and that the
/// list is in `LC_ALL=C` order once `$VERSION` is a version, as `ls | LC_ALL=C sort` prints the
/// files. Catches a missing or extra name (a build that stops making an asset must fail here,
/// before attest) and an unsorted list, which would never equal the listing and would fail every
/// real release.
#[test]
fn the_sums_job_expects_every_linux_binary_for_both_architectures_and_the_list_is_sorted() {
    let text = artifacts_workflow();
    let jobs = jobs(&text);
    let expected = expected_assets(job(&jobs, "sums"));
    let mut wanted: Vec<String> = Vec::new();
    for target in ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"] {
        for bin in ["js-lease-server", "js", "js-agent", "js-bundle", "js-mdm"] {
            wanted.push(format!("{bin}-$VERSION-{target}.tar.gz"));
        }
    }
    for bin in ["js", "js-agent", "js-bundle"] {
        wanted.push(format!("{bin}-$VERSION-aarch64-apple-darwin.tar.gz"));
    }
    let archives = wanted.clone();
    // The Mojo js's archive is built on the farm, not by `build` or `build-macos`, so it is not
    // among the archives the matrix builds.
    wanted.push("js-$VERSION-linux-x86_64.tar.gz".to_owned());
    // The two .debs, whose names the shell spells with braces (`$VERSION_amd64` would be another
    // variable).
    for arch in ["amd64", "arm64"] {
        wanted.push(format!("js-agent_${{VERSION}}_{arch}.deb"));
    }
    // The two images of js-lease-server, one per Linux target.
    for target in ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"] {
        wanted.push(format!("js-lease-server-$VERSION-{target}.oci.tar"));
    }
    let mut have = expected.clone();
    have.sort();
    wanted.sort();
    assert_eq!(have, wanted);
    let mut wanted = archives;
    wanted.sort();
    // What the matrix and the Apple silicon build build is what `sums` expects.
    let mut built: Vec<String> = legs(job(&jobs, "build"))
        .iter()
        .flat_map(|leg| {
            leg.builds.iter().map(|entry| {
                let (_, bin) = entry.split_once(':').expect("package:binary");
                format!("{bin}-$VERSION-{}.tar.gz", leg.target)
            })
        })
        .collect();
    built.extend(MACOS_BUILDS.split_whitespace().map(|entry| {
        let (_, bin) = entry.split_once(':').expect("package:binary");
        format!("{bin}-$VERSION-aarch64-apple-darwin.tar.gz")
    }));
    built.sort();
    assert_eq!(built, wanted);
    // `ls | LC_ALL=C sort` orders the files by their bytes, with the version in the names.
    for version in ["0.1.0", "1.2.3", "10.20.30"] {
        let listed: Vec<String> = expected
            .iter()
            .map(|name| {
                name.replace("${VERSION}", version)
                    .replace("$VERSION", version)
            })
            .collect();
        let mut sorted = listed.clone();
        sorted.sort_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
        assert_eq!(listed, sorted, "version {version}");
    }
}

/// The value of a GitHub Actions condition made of `||`-joined `matrix.target == '<t>'` and
/// `endsWith(matrix.target, '<suffix>')` terms, for `target`. Any other form is refused, so the
/// test cannot pass on a condition it does not understand.
fn target_condition(condition: &str, target: &str) -> bool {
    let inner = condition
        .strip_prefix("${{ ")
        .and_then(|c| c.strip_suffix(" }}"))
        .unwrap_or_else(|| panic!("not an expression: {condition}"));
    // Each term is checked whole before anything is evaluated: a literal is a plain target word
    // (no quote, space or operator), so `&&`, `!`, a nested call or a second comparison hidden
    // inside what looks like one term is refused, not read as part of a literal.
    let literal = |text: &str| -> String {
        assert!(
            !text.is_empty()
                && text
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.')),
            "a literal this test does not read: {text:?} in {condition}"
        );
        text.to_owned()
    };
    let terms: Vec<(bool, String)> = inner
        .split(" || ")
        .map(|term| {
            if let Some(value) = term
                .strip_prefix("matrix.target == '")
                .and_then(|t| t.strip_suffix('\''))
            {
                (true, literal(value))
            } else if let Some(suffix) = term
                .strip_prefix("endsWith(matrix.target, '")
                .and_then(|t| t.strip_suffix("')"))
            {
                (false, literal(suffix))
            } else {
                panic!("a term this test does not read: {term}")
            }
        })
        .collect();
    terms.iter().any(|(equal, value)| {
        if *equal {
            target == value
        } else {
            target.ends_with(value.as_str())
        }
    })
}

/// The reader above, on the forms it takes and the one it refuses.
#[test]
fn the_condition_reader_reads_equality_suffix_and_or() {
    let cond = "${{ matrix.target == 'a-b' || endsWith(matrix.target, '-c') }}";
    assert!(target_condition(cond, "a-b"));
    assert!(target_condition(cond, "x-c"));
    assert!(!target_condition(cond, "a-bc"));
    assert!(!target_condition(cond, "x-d"));
    // Forms it does not read are refused, whatever the target, so a condition GitHub reads
    // differently cannot pass: another function, an `&&` hidden between the quotes of one
    // equality (GitHub reads this one as true on the Mac too), a negation, a stray quote, an
    // empty literal.
    for refused in [
        "${{ contains(matrix.target, 'x') }}",
        "${{ matrix.target == 'aarch64-apple-darwin' && matrix.target == 'aarch64-apple-darwin' || endsWith(matrix.target, '-linux-musl') }}",
        "${{ !endsWith(matrix.target, '-linux-musl') }}",
        "${{ matrix.target == 'a'b' }}",
        "${{ endsWith(matrix.target, '') }}",
        "matrix.target == 'x'",
    ] {
        for target in ["aarch64-apple-darwin", "x86_64-unknown-linux-musl"] {
            let read = std::panic::catch_unwind(|| target_condition(refused, target));
            assert!(read.is_err(), "{refused} was read for {target}");
        }
    }
}

/// Asserts that the "Install musl tools" step installs the pinned `musl-tools` packages the
/// steps before it restored or fetched, and that its condition and theirs are true for both
/// musl targets and false for the Mac target, evaluated for each, and that on the
/// arm64 leg only a link gives that package's `musl-gcc` the name the cc crate looks for there,
/// `aarch64-linux-musl-gcc`, with no compiler set through the environment. Catches an arm64 leg
/// that builds without `musl-tools` or without a C compiler the cc crate finds (ring needs one
/// for musl), and a Mac leg that would run `apt-get`.
#[test]
fn the_musl_tools_are_installed_for_both_musl_legs() {
    let text = artifacts_workflow();
    let jobs = jobs(&text);
    let build = job(&jobs, "build");
    let install = step(build, "Install musl tools");
    assert!(
        install
            .iter()
            .any(|l| l.trim() == "run: sudo dpkg --install \"$RUNNER_TEMP\"/debs/musl-tools/*.deb"),
        "{install:?}"
    );
    for name in [
        "Restore the musl-tools packages",
        "Fetch the pinned musl-tools packages",
        "Install musl tools",
    ] {
        let condition = step(build, name)
            .iter()
            .find_map(|l| l.trim_start().strip_prefix("if: "))
            .expect("the step's condition");
        for (target, installs) in [
            ("x86_64-unknown-linux-musl", true),
            ("aarch64-unknown-linux-musl", true),
            ("aarch64-apple-darwin", false),
        ] {
            assert_eq!(
                target_condition(condition, target),
                installs,
                "{name}, {target}: {condition}"
            );
        }
    }
    let link = step(build, "Name musl-gcc as the arm64 musl compiler");
    let link_condition = link
        .iter()
        .find_map(|l| l.trim_start().strip_prefix("if: "))
        .expect("the link step's condition");
    for (target, links) in [
        ("x86_64-unknown-linux-musl", false),
        ("aarch64-unknown-linux-musl", true),
        ("aarch64-apple-darwin", false),
    ] {
        assert_eq!(
            target_condition(link_condition, target),
            links,
            "{target}: {link_condition}"
        );
    }
    assert!(
        link.iter().any(|l| l.trim()
            == "run: sudo ln -s /usr/bin/musl-gcc /usr/local/bin/aarch64-linux-musl-gcc"),
        "{link:?}"
    );
    // The link comes after the package that installs musl-gcc, and nothing sets a compiler
    // through the environment.
    let names: Vec<&str> = build
        .iter()
        .filter_map(|l| l.trim_start().strip_prefix("- name: "))
        .collect();
    let at = |name: &str| names.iter().position(|n| *n == name).expect(name);
    assert!(at("Install musl tools") < at("Name musl-gcc as the arm64 musl compiler"));
    assert!(
        !text.contains("CC_"),
        "a compiler set through the environment"
    );
    // Every leg is one of those three.
    for leg in legs(build) {
        assert!(
            [
                "x86_64-unknown-linux-musl",
                "aarch64-unknown-linux-musl",
                "aarch64-apple-darwin"
            ]
            .contains(&leg.target.as_str()),
            "{leg:?}"
        );
    }
}

/// Asserts that "Check the binaries" is the static check for every leg of the matrix (both are
/// Linux musl targets now, so it has no `case` on the target): every binary of `$BUILDS` is read
/// with `readelf -d` and one with a `NEEDED` entry fails the job, and the version check after it
/// runs every binary. Catches a check put back under a pattern narrowed to the x86_64 name, which
/// would let a dynamically linked arm64 binary through, and a version check made conditional.
#[test]
fn the_static_check_covers_the_arm64_linux_leg() {
    let text = artifacts_workflow();
    let jobs = jobs(&text);
    let check = step(job(&jobs, "build"), "Check the binaries");
    let body = check.join("\n");
    assert!(!body.contains("case \"$TARGET\" in"), "{body}");
    assert!(body.contains("for entry in $BUILDS; do"), "{body}");
    assert!(
        body.contains(r#"if readelf -d "target/$TARGET/release/$bin" | grep -q NEEDED; then"#),
        "{body}"
    );
    assert!(
        body.contains("echo \"::error::$bin links shared libraries\"\n              exit 1"),
        "{body}"
    );
    // The version check after it runs every binary on every leg.
    let readelf = body.find("readelf").expect("readelf");
    assert!(
        body[readelf..].contains(r#"printed="$("target/$TARGET/release/$bin" --version)""#),
        "{body}"
    );
}

/// The GitHub-hosted runner labels a job may run on (no self-hosted, no larger or paid runner).
const HOSTED_RUNNERS: [&str; 3] = ["ubuntu-24.04", "ubuntu-24.04-arm", "macos-15"];

/// Asserts that every job's `runs-on:` is one of the hosted labels above, or `matrix.runner`
/// with every leg's `runner:` one of them, and that no `self-hosted` label appears anywhere.
/// Catches a self-hosted or larger-runner label, in a job or in a matrix leg.
#[test]
fn no_self_hosted_or_paid_runner_labels() {
    for text in [workflow(), artifacts_workflow()] {
        no_self_hosted_or_paid_runner_label_in(&text);
    }
}

/// The check above, on one workflow's text; a job that calls a workflow has no runner of its own.
fn no_self_hosted_or_paid_runner_label_in(text: &str) {
    // `gh attestation verify --deny-self-hosted-runners` refuses such a runner; it is no label.
    assert!(
        !text
            .replace("--deny-self-hosted-runners", "")
            .contains("self-hosted")
    );
    for (name, lines) in jobs(text) {
        if calls(&lines).is_some() {
            continue;
        }
        let runs_on = lines
            .iter()
            .find_map(|l| l.trim_start().strip_prefix("runs-on: "))
            .unwrap_or_else(|| panic!("{name} has no runs-on"));
        if runs_on == "${{ matrix.runner }}" {
            let runners: Vec<&str> = lines
                .iter()
                .filter_map(|l| l.trim_start().strip_prefix("runner: "))
                .collect();
            assert!(!runners.is_empty(), "{name}");
            for runner in runners {
                assert!(HOSTED_RUNNERS.contains(&runner), "{name}: {runner}");
            }
        } else {
            assert!(HOSTED_RUNNERS.contains(&runs_on), "{name}: {runs_on}");
        }
    }
}
