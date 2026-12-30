//! The gate before the farm: release.yml's job `blackbox`, which the two jobs that tell the farm
//! about a release need, and the job `blackbox-package` that reads the package and the server
//! tarball it runs the black-box tests on, read from the file as text. [`blackbox_problems`] names every way the gate
//! differs from this, [`package_problems`] every way `blackbox-package` does, [`gate_problems`]
//! every way the jobs around the gate do, and [`suite_problems`] every way the root BUCK file's
//! target does:
//!
//! - `blackbox` needs `plan`, `publish`, `blackbox-package` and the black-box tests that are
//!   release jobs today ([`TESTS`]), and nothing else; its `if:` is [`BLACKBOX_IF`] alone: not
//!   cancelled, nothing up the chain failed, a push to main on the plan's release, and each job it
//!   needs succeeded, by name, so it runs only when every job it needs passed (a test that failed
//!   or was skipped holds it back). The results are named, not left to GitHub's implied
//!   `success()`, which is false when any job up the chain was skipped: the apt jobs' retry slots
//!   under `check-apt` are skipped on every release with no apt conflict (`skip_rule` runs the
//!   scenarios).
//! - It calls farm.yml ([`FARM`]) with exactly [`WITH`]: the input `target` = [`TARGET`], the Buck2
//!   target of the black-box tests, which farm.yml's last step runs `buck2 test` of on the build
//!   farm in place of `buck2 build //:ci` (`tests/apt_workflow`'s `farm_steps` holds that step),
//!   the three outputs of `blackbox-package` that name the package the tests run on, and the three
//!   that name the js-lease-server tarball they run on. [`TARGET`] is
//!   named nowhere else in release.yml but its comments. It grants `contents: read` and
//!   `id-token: write` (farm.yml's job joins the build farm's network with the token) and passes
//!   no secret.
//! - `blackbox-package` is exactly [`PACKAGE_JOB`]: after `plan`, `publish` and `deploy-tool`, on
//!   each one's success by name, it holds no permission, downloads the `xtask` `deploy-tool` built
//!   and the files `publish` uploaded, and runs `release blackbox-package` on them, whose lines
//!   (the package's and the server tarball's address, SHA-256 and size) are its outputs.
//! - `desired` and `cp-deploy-digest` ([`GATED`]) need `blackbox`; `desired`, whose `if:` has
//!   `!cancelled()`, also requires `needs.blackbox.result == 'success'`, and so does
//!   `cp-deploy-digest`'s, which starts `!cancelled() && !failure()` and has no `always()`.
//! - `release-red` and `release-green` need `blackbox`, so its result is reported, and
//!   `release-green` runs only when it passed: a run whose black-box tests were skipped deployed
//!   nothing, and closes no RELEASE-RED issue.
//! - The root BUCK file defines [`TARGET`] as a `test_suite` whose `tests` and `test_deps` are both
//!   the list [`BOOKED`], which is exactly [`BOOKED_LINE`]: [`SUITE_LIST`], and [`VM_LIST`] where
//!   the farm books VMs. [`SUITE_LIST`] is every `blackbox_test` of the repository's BUCK files
//!   that books no VM, and [`VM_LIST`] every one that does (`vm_image`), but for the tests
//!   [`HELD_LIST`] holds out while the released server fails them (run by name through
//!   [`HELD_TARGET`]), each one label to a line in sorted order with no repeat. `buck2 test` runs the targets a suite's `tests` names and
//!   nothing for `test_deps` alone, so a black-box test missing from the lists would never gate a
//!   release; and a VM test in [`SUITE_LIST`] would make the suite incompatible on a farm that
//!   books no VM, so no release would pass the gate.

use std::collections::BTreeSet;
use std::path::Path;

use super::calls::calls;
use super::fast_lane::{code, ifs, needs, permissions, refused};
use super::{job, jobs, workflow};

/// The gate's job.
const GATE: &str = "blackbox";

/// The job that reads the package the gate's tests run on.
const PACKAGE: &str = "blackbox-package";

/// The black-box tests the gate needs as release jobs: the install of the release's .debs from the
/// suite `testing`, and the first install of its macOS package.
const TESTS: [&str; 2] = ["check-apt", "beta-macos-first-install"];

/// The jobs that tell the farm about the release: the agent's desired version, and the image
/// digest the control-plane deploy of js-server is given.
const GATED: [&str; 2] = ["desired", "cp-deploy-digest"];

/// The `if:` of `blackbox`.
const BLACKBOX_IF: &str = "    if: ${{ !cancelled() && !failure() && github.event_name == 'push' && github.ref == 'refs/heads/main' && needs.plan.result == 'success' && needs.plan.outputs.release == 'true' && needs.publish.result == 'success' && needs.blackbox-package.result == 'success' && needs.check-apt.result == 'success' && needs.beta-macos-first-install.result == 'success' }}";

/// The workflow `blackbox` calls: the build farm lane, which tests the target it is given.
const FARM: &str = "./.github/workflows/farm.yml";

/// The Buck2 target of the black-box tests.
const TARGET: &str = "//:blackbox";

/// The `with:` of `blackbox`, line by line: the target, and the package and the server tarball
/// from `blackbox-package`.
const WITH: [&str; 7] = [
    "      target: //:blackbox",
    "      js_agent_url: ${{ needs.blackbox-package.outputs.url }}",
    "      js_agent_sha256: ${{ needs.blackbox-package.outputs.sha256 }}",
    "      js_agent_size: ${{ needs.blackbox-package.outputs.size }}",
    "      js_lease_server_url: ${{ needs.blackbox-package.outputs.lease_server_url }}",
    "      js_lease_server_sha256: ${{ needs.blackbox-package.outputs.lease_server_sha256 }}",
    "      js_lease_server_size: ${{ needs.blackbox-package.outputs.lease_server_size }}",
];

/// The job `blackbox-package`, but for its comments.
const PACKAGE_JOB: &str = r#"    if: ${{ !cancelled() && !failure() && github.event_name == 'push' && github.ref == 'refs/heads/main' && needs.plan.result == 'success' && needs.plan.outputs.release == 'true' && needs.publish.result == 'success' && needs.deploy-tool.result == 'success' }}
    needs: [plan, publish, deploy-tool]
    runs-on: ubuntu-24.04
    timeout-minutes: 15
    permissions: {}
    outputs:
      url: ${{ steps.package.outputs.url }}
      sha256: ${{ steps.package.outputs.sha256 }}
      size: ${{ steps.package.outputs.size }}
      lease_server_url: ${{ steps.package.outputs.lease_server_url }}
      lease_server_sha256: ${{ steps.package.outputs.lease_server_sha256 }}
      lease_server_size: ${{ steps.package.outputs.lease_server_size }}
    steps:
      - uses: actions/download-artifact@3e5f45b2cfb9172054b4087a40e8e0b5a5461e7c # v8.0.1
        with:
          name: deploy-tool
          path: tool
      - uses: actions/download-artifact@3e5f45b2cfb9172054b4087a40e8e0b5a5461e7c # v8.0.1
        with:
          name: release-assets
          path: dist
      - run: chmod +x tool/xtask
      - name: The release's js-agent package and js-lease-server tarball, their addresses, SHA-256 and sizes
        id: package
        env:
          VERSION: ${{ needs.plan.outputs.version }}
        run: tool/xtask release blackbox-package --dist dist --repo "$GITHUB_REPOSITORY" --version "$VERSION" --output "$GITHUB_OUTPUT"
"#;

/// The name of the root BUCK file's list of the black-box tests that book no VM.
const SUITE_LIST: &str = "BLACKBOX_TESTS";

/// The name of its list of the black-box tests that book a VM of their own (`vm_image`).
const VM_LIST: &str = "BLACKBOX_VM_TESTS";

/// The name of its list of the black-box tests held out of the suite while the released server
/// fails them, each run by name through [`HELD_TARGET`].
const HELD_LIST: &str = "BLACKBOX_HELD_TESTS";

/// The suite of the held-out tests, which no release job runs.
const HELD_TARGET: &str = "//:blackbox_held";

/// The name of the suite's list.
const BOOKED: &str = "BLACKBOX_BOOKED";

/// The suite's list: the VM tests only where the farm books VMs, where they are compatible.
const BOOKED_LINE: &str =
    "BLACKBOX_BOOKED = BLACKBOX_TESTS + (BLACKBOX_VM_TESTS if vm_booking_configured() else [])";

/// What is wrong with the job `blackbox` of `text`.
fn blackbox_problems(text: &str) -> Vec<String> {
    let all = jobs(text);
    let Some((_, lines)) = all.iter().find(|(n, _)| n == GATE) else {
        return vec![format!("there is no job {GATE}")];
    };
    let mut problems = Vec::new();
    let mut want: Vec<String> = ["plan", "publish", PACKAGE]
        .into_iter()
        .chain(TESTS)
        .map(str::to_owned)
        .collect();
    want.sort();
    let mut have = needs(lines);
    have.sort();
    if have != want {
        problems.push(format!("{GATE} needs {have:?}, not {want:?}"));
    }
    if ifs(lines) != [BLACKBOX_IF] {
        problems.push(format!("{GATE} if {:?}", ifs(lines)));
    }
    if permissions(lines)
        != Some(vec![
            "contents: read".to_owned(),
            "id-token: write".to_owned(),
        ])
    {
        problems.push(format!(
            "{GATE} does not grant contents: read and id-token: write alone"
        ));
    }
    if calls(lines) != Some(FARM) {
        problems.push(format!("{GATE} does not call {FARM}"));
    }
    let body = code(lines);
    let with: Vec<&str> = body
        .lines()
        .skip_while(|l| *l != "    with:")
        .skip(1)
        .take_while(|l| l.starts_with("      "))
        .collect();
    if with != WITH {
        problems.push(format!(
            "{GATE} with {with:?}, not the target, the package and the server tarball of {PACKAGE} alone"
        ));
    }
    if body.contains("secrets") {
        problems.push(format!("{GATE} passes a secret"));
    }
    let named = text
        .lines()
        .filter(|l| !l.trim_start().starts_with('#') && l.contains(TARGET))
        .count();
    if named != 1 {
        problems.push(format!(
            "{TARGET} is named {named} times outside comments, not once"
        ));
    }
    problems
}

/// What is wrong with the job `blackbox-package` of `text`: anything but [`PACKAGE_JOB`].
fn package_problems(text: &str) -> Vec<String> {
    let all = jobs(text);
    let Some((_, lines)) = all.iter().find(|(n, _)| n == PACKAGE) else {
        return vec![format!("there is no job {PACKAGE}")];
    };
    let body = code(lines);
    if body.trim_end() == PACKAGE_JOB.trim_end() {
        Vec::new()
    } else {
        vec![format!("{PACKAGE} is not the job this test names:\n{body}")]
    }
}

/// What is wrong with the jobs around `blackbox`: the two that tell the farm, and the reports.
fn gate_problems(text: &str) -> Vec<String> {
    let all = jobs(text);
    let mut problems = Vec::new();
    for name in GATED.into_iter().chain(["release-red", "release-green"]) {
        if !needs(job(&all, name)).iter().any(|n| n == GATE) {
            problems.push(format!("{name} does not need {GATE}"));
        }
    }
    let desired = ifs(job(&all, "desired"));
    if desired.len() != 1 || !desired[0].contains("needs.blackbox.result == 'success'") {
        problems.push("desired runs without blackbox's success".to_owned());
    }
    let green = ifs(job(&all, "release-green"));
    if green.len() != 1 || !green[0].contains("needs.blackbox.result == 'success'") {
        problems.push("release-green closes issues of a run whose gate did not pass".to_owned());
    }
    let digest = ifs(job(&all, "cp-deploy-digest"));
    if digest.len() != 1
        || !digest[0].starts_with("    if: ${{ !cancelled() && !failure() && ")
        || digest[0].contains("always()")
        || !digest[0].contains(" && needs.blackbox.result == 'success'")
    {
        problems.push("cp-deploy-digest runs without blackbox's success".to_owned());
    }
    problems
}

/// The repository's root.
fn root() -> &'static Path {
    Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../.."))
}

/// The root BUCK file's text.
fn root_buck() -> String {
    let path = root().join("BUCK");
    std::fs::read_to_string(path).unwrap_or_else(|e| panic!("read BUCK: {e}"))
}

/// Every BUCK file of the repository below the root (not the root's own), by its directory
/// relative to the root, `/`-separated; hidden directories, `buck-out`, `node_modules`, `target`
/// and `third_party` are not walked.
fn package_bucks() -> Vec<(String, String)> {
    let mut found = Vec::new();
    let mut dirs = vec![root().to_path_buf()];
    while let Some(dir) = dirs.pop() {
        let entries = std::fs::read_dir(&dir).unwrap_or_else(|e| panic!("{}: {e}", dir.display()));
        for entry in entries {
            let entry = entry.unwrap_or_else(|e| panic!("{}: {e}", dir.display()));
            let path = entry.path();
            let name = entry.file_name().to_string_lossy().into_owned();
            let kind = entry
                .file_type()
                .unwrap_or_else(|e| panic!("{}: {e}", path.display()));
            if kind.is_dir() {
                if !name.starts_with('.')
                    && !["buck-out", "node_modules", "target", "third_party"]
                        .contains(&name.as_str())
                {
                    dirs.push(path);
                }
            } else if name == "BUCK" && dir != root() {
                let package = dir
                    .strip_prefix(root())
                    .unwrap_or_else(|e| panic!("{}: {e}", dir.display()))
                    .to_string_lossy()
                    .replace('\\', "/");
                let text = std::fs::read_to_string(&path)
                    .unwrap_or_else(|e| panic!("{}: {e}", path.display()));
                found.push((package, text));
            }
        }
    }
    found.sort();
    found
}

/// The labels `//<package>:<name>` of the `blackbox_test` calls of the BUCK files `bucks`
/// (package and text): a line `blackbox_test(` at the start of a line, and the `name = "..."` that
/// is its first argument; each with whether the call books a VM, a line `    vm_image = ` before
/// the `)` that ends it.
fn blackbox_tests(bucks: &[(String, String)]) -> Vec<(String, bool)> {
    let mut labels = Vec::new();
    for (package, text) in bucks {
        let mut lines = text.lines();
        while let Some(line) = lines.next() {
            if line == "blackbox_test(" {
                let name = lines
                    .next()
                    .and_then(|l| l.strip_prefix("    name = \""))
                    .and_then(|l| l.strip_suffix("\","))
                    .unwrap_or("?");
                let vm = lines
                    .by_ref()
                    .take_while(|l| *l != ")")
                    .any(|l| l.starts_with("    vm_image = "));
                labels.push((format!("//{package}:{name}"), vm));
            }
        }
    }
    labels.sort();
    labels
}

/// The labels of the root BUCK file's list `list`, in the file's order (comment lines skipped), or
/// `None` when there is no such list or one of its lines is not `    "<label>",`.
fn suite_list(text: &str, list: &str) -> Option<Vec<String>> {
    let start = format!("\n{list} = [\n");
    let at = text.find(&start)? + start.len();
    let body = &text[at..at + text[at..].find("\n]\n")?];
    body.lines()
        .filter(|l| !l.trim_start().starts_with('#'))
        .map(|l| {
            l.strip_prefix("    \"")
                .and_then(|l| l.strip_suffix("\","))
                .map(str::to_owned)
        })
        .collect()
}

/// What is wrong with the root BUCK file (`text`) given the repository's other BUCK files
/// (`bucks`): [`TARGET`] is not a `test_suite` whose `tests` and `test_deps` are the list
/// [`BOOKED`], [`BOOKED`] is not [`BOOKED_LINE`], [`HELD_TARGET`] is not a `test_suite` of
/// [`HELD_LIST`], [`HELD_LIST`] is not sorted or names what is no `blackbox_test`, or
/// [`SUITE_LIST`] and [`VM_LIST`] are not every `blackbox_test` of `bucks` that books no VM and
/// every one that does, those held out aside, one to a line, sorted.
fn suite_problems(text: &str, bucks: &[(String, String)]) -> Vec<String> {
    let name = TARGET.trim_start_matches("//:");
    let suite = format!(
        "\ntest_suite(\n    name = \"{name}\",\n    test_deps = {BOOKED},\n    tests = {BOOKED},\n)\n"
    );
    let mut problems = Vec::new();
    if !text.contains(&suite) {
        problems.push(format!(
            "BUCK defines no test_suite {TARGET} whose test_deps and tests are {BOOKED} alone"
        ));
    }
    if !text.lines().any(|l| l == BOOKED_LINE) {
        problems.push(format!(
            "BUCK does not define {BOOKED} as {SUITE_LIST} and, where the farm books VMs, {VM_LIST}: `{BOOKED_LINE}`"
        ));
    }
    let tests = blackbox_tests(bucks);
    let held_name = HELD_TARGET.trim_start_matches("//:");
    let held_suite = format!(
        "\ntest_suite(\n    name = \"{held_name}\",\n    test_deps = {HELD_LIST},\n    tests = {HELD_LIST},\n)\n"
    );
    if !text.contains(&held_suite) {
        problems.push(format!(
            "BUCK defines no test_suite {HELD_TARGET} whose test_deps and tests are {HELD_LIST} alone"
        ));
    }
    let held = suite_list(text, HELD_LIST).unwrap_or_else(|| {
        problems.push(format!(
            "BUCK has no list {HELD_LIST} of one quoted label to a line"
        ));
        Vec::new()
    });
    let mut sorted = held.clone();
    sorted.sort();
    sorted.dedup();
    if held != sorted {
        problems.push(format!(
            "{HELD_LIST} is not sorted without a repeat: {held:?}"
        ));
    }
    for label in &held {
        if !tests.iter().any(|(test, _)| test == label) {
            problems.push(format!(
                "{HELD_LIST} names {label}, which is no blackbox_test"
            ));
        }
    }
    for (list, vm, other) in [(SUITE_LIST, false, VM_LIST), (VM_LIST, true, SUITE_LIST)] {
        let Some(listed) = suite_list(text, list) else {
            problems.push(format!(
                "BUCK has no list {list} of one quoted label to a line"
            ));
            continue;
        };
        let mut sorted = listed.clone();
        sorted.sort();
        sorted.dedup();
        if listed != sorted {
            problems.push(format!("{list} is not sorted without a repeat: {listed:?}"));
        }
        let have: BTreeSet<&String> = listed.iter().collect();
        let want: BTreeSet<&String> = tests
            .iter()
            .filter(|(label, books)| *books == vm && !held.contains(label))
            .map(|(label, _)| label)
            .collect();
        for missing in want.difference(&have) {
            problems.push(format!("{list} misses the blackbox_test {missing}"));
        }
        for extra in have.difference(&want) {
            if held.contains(extra) {
                problems.push(format!(
                    "{list} names {extra}, which {HELD_LIST} holds out of the suite"
                ));
            } else if tests.iter().any(|(label, _)| label == *extra) {
                let books = if vm { "books no VM" } else { "books a VM" };
                problems.push(format!(
                    "{list} names {extra}, a blackbox_test that {books}: it belongs in {other}"
                ));
            } else {
                problems.push(format!("{list} names {extra}, which is no blackbox_test"));
            }
        }
    }
    problems
}

/// Asserts the shape of `blackbox`: it needs `publish`, `blackbox-package` and the black-box test
/// jobs, runs only when all of them passed (each named by its result, after `!cancelled() &&
/// !failure()`), and calls farm.yml with the one target named here alone and the package and the
/// server tarball of `blackbox-package`; each change below is refused, among them a server
/// tarball half given (one or two of its three values dropped), pinned to a literal, taken from
/// another output, or given the agent's address.
#[test]
fn blackbox_tests_the_black_box_target_on_the_farm_after_every_test_job_passed() {
    let text = workflow();
    let needs = "needs: [plan, publish, blackbox-package, check-apt, beta-macos-first-install]";
    for (from, to) in [
        (
            needs,
            "needs: [plan, publish, check-apt, beta-macos-first-install]",
        ),
        (needs, "needs: [plan, publish, blackbox-package, check-apt]"),
        (
            needs,
            "needs: [plan, publish, blackbox-package, beta-macos-first-install]",
        ),
        (
            needs,
            "needs: [plan, blackbox-package, check-apt, beta-macos-first-install]",
        ),
        (
            needs,
            "needs: [plan, publish, blackbox-package, check-apt, beta-macos-first-install, beta-macos]",
        ),
        // Left to the implied `success()`, which a skipped retry slot up the chain makes false.
        ("if: ${{ !cancelled() && !failure() && ", "if: ${{ "),
        (
            "if: ${{ !cancelled() && !failure() && ",
            "if: ${{ !cancelled() && ",
        ),
        (
            "if: ${{ !cancelled() && !failure() && ",
            "if: ${{ always() && ",
        ),
        (
            " && needs.check-apt.result == 'success'",
            " && needs.check-apt.result != 'failure'",
        ),
        (" && needs.check-apt.result == 'success'", ""),
        (" && needs.publish.result == 'success'", ""),
        (" && needs.blackbox-package.result == 'success'", ""),
        (" && needs.plan.result == 'success'", ""),
        (" && needs.beta-macos-first-install.result == 'success'", ""),
        (
            "github.event_name == 'push' && github.ref == 'refs/heads/main' && ",
            "",
        ),
        ("      id-token: write\n", ""),
        (
            "      id-token: write\n",
            "      id-token: write\n      actions: write\n",
        ),
        (
            "    uses: ./.github/workflows/farm.yml\n",
            "    uses: ./.github/workflows/beta.yml\n",
        ),
        ("      target: //:blackbox\n", "      target: //:ci\n"),
        (
            "      js_agent_size: ${{ needs.blackbox-package.outputs.size }}\n",
            "      js_agent_size: ${{ needs.blackbox-package.outputs.size }}\n      other: x\n",
        ),
        // A package that is not the release's: dropped, pinned, or another output.
        (
            "      js_agent_url: ${{ needs.blackbox-package.outputs.url }}\n",
            "",
        ),
        (
            "      js_agent_sha256: ${{ needs.blackbox-package.outputs.sha256 }}\n",
            "      js_agent_sha256: 0af7a9fefaf4b997b1deced469caf0518b775c4efeab375975d19b61697674dc\n",
        ),
        (
            "      js_agent_size: ${{ needs.blackbox-package.outputs.size }}\n",
            "      js_agent_size: ${{ needs.blackbox-package.outputs.sha256 }}\n",
        ),
        // A server tarball that is not the release's: a half set, pinned, or another output.
        (
            "      js_lease_server_url: ${{ needs.blackbox-package.outputs.lease_server_url }}\n",
            "",
        ),
        (
            "      js_lease_server_sha256: ${{ needs.blackbox-package.outputs.lease_server_sha256 }}\n",
            "",
        ),
        (
            "      js_lease_server_size: ${{ needs.blackbox-package.outputs.lease_server_size }}\n",
            "",
        ),
        (
            "      js_lease_server_url: ${{ needs.blackbox-package.outputs.lease_server_url }}\n      js_lease_server_sha256: ${{ needs.blackbox-package.outputs.lease_server_sha256 }}\n",
            "",
        ),
        (
            "      js_lease_server_sha256: ${{ needs.blackbox-package.outputs.lease_server_sha256 }}\n      js_lease_server_size: ${{ needs.blackbox-package.outputs.lease_server_size }}\n",
            "",
        ),
        (
            "      js_lease_server_sha256: ${{ needs.blackbox-package.outputs.lease_server_sha256 }}\n",
            "      js_lease_server_sha256: 0af7a9fefaf4b997b1deced469caf0518b775c4efeab375975d19b61697674dc\n",
        ),
        (
            "      js_lease_server_size: ${{ needs.blackbox-package.outputs.lease_server_size }}\n",
            "      js_lease_server_size: ${{ needs.blackbox-package.outputs.lease_server_sha256 }}\n",
        ),
        (
            "      js_lease_server_url: ${{ needs.blackbox-package.outputs.lease_server_url }}\n",
            "      js_lease_server_url: ${{ needs.blackbox-package.outputs.url }}\n",
        ),
        (
            "    uses: ./.github/workflows/farm.yml\n",
            "    uses: ./.github/workflows/farm.yml\n    secrets: inherit\n",
        ),
    ] {
        refused(blackbox_problems, &text, GATE, from, to);
    }
    assert_eq!(
        blackbox_problems(&text.replace("\n  blackbox:\n", "\n  gate:\n")),
        ["there is no job blackbox"]
    );
}

/// Asserts that `blackbox-package` is the job this test names, and refuses each change below:
/// another need or a need dropped, a result not named, a permission, another tool, files other
/// than the published ones, another package or output, a server tarball output dropped or pinned
/// to a literal, and a job that is not there.
#[test]
fn the_package_is_read_from_the_published_files_with_no_permission() {
    let text = workflow();
    for (from, to) in [
        (
            "needs: [plan, publish, deploy-tool]",
            "needs: [plan, deploy-tool]",
        ),
        (
            "needs: [plan, publish, deploy-tool]",
            "needs: [plan, publish, deploy-tool, check-apt]",
        ),
        (" && needs.publish.result == 'success'", ""),
        ("if: ${{ !cancelled() && !failure() && ", "if: ${{ "),
        (
            "    permissions: {}\n",
            "    permissions:\n      contents: read\n",
        ),
        (
            "          name: release-assets\n",
            "          name: bundles\n",
        ),
        (
            "          name: deploy-tool\n",
            "          name: other-tool\n",
        ),
        (
            "release blackbox-package --dist dist",
            "release blackbox-package --dist other",
        ),
        (
            "      size: ${{ steps.package.outputs.size }}\n",
            "      size: 7232390\n",
        ),
        (
            "      lease_server_url: ${{ steps.package.outputs.lease_server_url }}\n",
            "",
        ),
        (
            "      lease_server_sha256: ${{ steps.package.outputs.lease_server_sha256 }}\n",
            "",
        ),
        (
            "      lease_server_size: ${{ steps.package.outputs.lease_server_size }}\n",
            "      lease_server_size: 7232390\n",
        ),
        (
            "      - run: chmod +x tool/xtask\n",
            "      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n      - run: chmod +x tool/xtask\n",
        ),
    ] {
        refused(package_problems, &text, PACKAGE, from, to);
    }
    assert_eq!(
        package_problems(&text.replace("\n  blackbox-package:\n", "\n  package:\n")),
        ["there is no job blackbox-package"]
    );
}

/// Asserts that the target is named in one place: a second mention outside the comments (another
/// job that would build or name the suite) is refused.
#[test]
fn the_black_box_target_is_named_in_one_place() {
    let text = workflow();
    let twice = text.replacen(
        "      js_lease_server_size: ${{ needs.blackbox-package.outputs.lease_server_size }}\n",
        "      js_lease_server_size: ${{ needs.blackbox-package.outputs.lease_server_size }}\n\n  other:\n    runs-on: ubuntu-24.04\n    env:\n      SUITE: //:blackbox\n    steps:\n      - run: echo \"$SUITE\"\n",
        1,
    );
    assert_ne!(twice, text);
    assert_eq!(
        blackbox_problems(&twice),
        ["//:blackbox is named 2 times outside comments, not once"]
    );
}

/// Asserts that the two jobs that tell the farm need `blackbox` and run only when it passed, and
/// that the reports need it; each change below is refused.
#[test]
fn the_farm_is_told_only_after_blackbox_passed() {
    let text = workflow();
    for (name, from, to) in [
        (
            "desired",
            "needs: [plan, turn, pkg-upload, blackbox,",
            "needs: [plan, turn, pkg-upload,",
        ),
        ("desired", " && needs.blackbox.result == 'success'", ""),
        (
            "desired",
            " && needs.blackbox.result == 'success'",
            " && needs.blackbox.result != 'cancelled'",
        ),
        (
            "cp-deploy-digest",
            "needs: [plan, publish, deploy-tool, blackbox]",
            "needs: [plan, publish, deploy-tool]",
        ),
        (
            "cp-deploy-digest",
            "if: ${{ !cancelled() && !failure() && ",
            "if: ${{ ",
        ),
        (
            "cp-deploy-digest",
            "if: ${{ !cancelled() && !failure() && ",
            "if: ${{ always() && !cancelled() && !failure() && ",
        ),
        (
            "cp-deploy-digest",
            " && needs.blackbox.result == 'success'",
            "",
        ),
        ("release-red", "promote-macos, blackbox,", "promote-macos,"),
        (
            "release-green",
            "promote-macos, blackbox,",
            "promote-macos,",
        ),
        (
            "release-green",
            " && needs.blackbox.result == 'success' }}",
            " }}",
        ),
    ] {
        refused(gate_problems, &text, name, from, to);
    }
}

/// Asserts that the root BUCK file's suite is every `blackbox_test` of the repository: its
/// `tests` and `test_deps` are the booked list, the VM tests only where the farm books VMs, and
/// the two sorted lists name each test once, in the list of its kind; and that each change below
/// is refused: the suite renamed, a test left out of its list (as the suite held one test before
/// this one), the list not the suite's `tests` (so `buck2 test` would run nothing), the VM tests
/// booked on every farm, a VM test in the list of the others (so a farm that books no VM could
/// pass no release), the VM list gone, a list out of order or with a repeat, a label that is no
/// `blackbox_test`, and a new `blackbox_test` of either kind in a package that no list names.
#[test]
fn the_black_box_suite_is_every_black_box_test_of_the_repository() {
    let buck = root_buck();
    let bucks = package_bucks();
    assert_eq!(suite_problems(&buck, &bucks), Vec::<String>::new());
    let tests = blackbox_tests(&bucks);
    for (label, vm) in [
        ("//blackbox/js-agent-prepare:test", false),
        ("//crates/js-blackbox:released_blackbox", false),
        ("//crates/js-blackbox:slice_containment", true),
    ] {
        assert!(tests.contains(&(label.to_owned(), vm)), "{tests:?}");
    }
    let changed = |from: &str, to: &str| {
        assert!(buck.contains(from), "{from:?}");
        buck.replacen(from, to, 1)
    };
    let suite_line = format!(
        "BUCK defines no test_suite //:blackbox whose test_deps and tests are {BOOKED} alone"
    );
    assert_eq!(
        suite_problems(
            &changed("    name = \"blackbox\",\n", "    name = \"black-box\",\n"),
            &bucks
        ),
        std::slice::from_ref(&suite_line)
    );
    assert_eq!(
        suite_problems(&changed("    tests = BLACKBOX_BOOKED,\n", ""), &bucks),
        std::slice::from_ref(&suite_line)
    );
    assert_eq!(
        suite_problems(
            &changed(
                "    tests = BLACKBOX_BOOKED,\n",
                "    tests = [\"//blackbox/js-agent-prepare:test\"],\n"
            ),
            &bucks
        ),
        [suite_line]
    );
    assert_eq!(
        suite_problems(
            &changed("    \"//crates/js-blackbox:released_blackbox\",\n", ""),
            &bucks
        ),
        [format!(
            "{SUITE_LIST} misses the blackbox_test //crates/js-blackbox:released_blackbox"
        )]
    );
    let out_of_order = changed("    \"//blackbox/js-agent-prepare:test\",\n", "").replacen(
        "    \"//crates/js-blackbox:update_hook\",\n",
        "    \"//crates/js-blackbox:update_hook\",\n    \"//blackbox/js-agent-prepare:test\",\n",
        1,
    );
    // The list as read, with the prepare test moved to just after the update hook's.
    let mut moved = suite_list(&buck, SUITE_LIST).unwrap_or_default();
    moved.retain(|t| t != "//blackbox/js-agent-prepare:test");
    let after = moved
        .iter()
        .position(|t| t == "//crates/js-blackbox:update_hook")
        .map_or(moved.len(), |i| i + 1);
    moved.insert(after, "//blackbox/js-agent-prepare:test".to_owned());
    assert_eq!(
        suite_problems(&out_of_order, &bucks),
        [format!(
            "{SUITE_LIST} is not sorted without a repeat: {moved:?}"
        )]
    );
    let twice = changed(
        "    \"//crates/js-blackbox:update_hook\",\n",
        "    \"//crates/js-blackbox:update_hook\",\n    \"//crates/js-blackbox:update_hook\",\n",
    );
    assert_eq!(suite_problems(&twice, &bucks).len(), 1);
    assert_eq!(
        suite_problems(
            &changed(
                "    \"//crates/js-blackbox:released_blackbox\",\n",
                "    \"//crates/js-blackbox:released_blackbox\",\n    \"//crates/js-blackbox:released_driver\",\n"
            ),
            &bucks
        ),
        [format!(
            "{SUITE_LIST} names //crates/js-blackbox:released_driver, which is no blackbox_test"
        )]
    );
    assert_eq!(
        suite_problems(
            &changed(
                "    \"//crates/js-blackbox:update_hook\",\n",
                "    //crates/js-blackbox:update_hook,\n"
            ),
            &bucks
        ),
        [format!(
            "BUCK has no list {SUITE_LIST} of one quoted label to a line"
        )]
    );
    let mut more = bucks.clone();
    more.push((
        "blackbox/js-server-restart".to_owned(),
        "blackbox_test(\n    name = \"test\",\n    image = UBUNTU,\n)\n".to_owned(),
    ));
    more.push((
        "blackbox/js-agent-vm".to_owned(),
        "blackbox_test(\n    name = \"test\",\n    driver = \":driver\",\n    vm_image = \":guest\",\n    cpus = 2,\n)\n".to_owned(),
    ));
    assert_eq!(
        suite_problems(&buck, &more),
        [
            format!("{SUITE_LIST} misses the blackbox_test //blackbox/js-server-restart:test"),
            format!("{VM_LIST} misses the blackbox_test //blackbox/js-agent-vm:test"),
        ]
    );
}

/// Asserts that the VM tests gate a release only where the farm books VMs, and in their own list:
/// the booked list that names them on every farm, a VM test moved into the list of the others,
/// a test that books no VM moved into the VM list, and the VM list gone, are each refused.
#[test]
fn the_vm_tests_are_booked_only_where_the_farm_books_vms() {
    let buck = root_buck();
    let bucks = package_bucks();
    let changed = |from: &str, to: &str| {
        assert!(buck.contains(from), "{from:?}");
        buck.replacen(from, to, 1)
    };
    assert_eq!(
        suite_problems(
            &changed(
                BOOKED_LINE,
                "BLACKBOX_BOOKED = BLACKBOX_TESTS + BLACKBOX_VM_TESTS"
            ),
            &bucks
        ),
        [format!(
            "BUCK does not define {BOOKED} as {SUITE_LIST} and, where the farm books VMs, {VM_LIST}: `{BOOKED_LINE}`"
        )]
    );
    let vm_test = "    \"//crates/js-blackbox:slice_containment\",\n";
    let moved = changed(vm_test, "").replacen(
        "    \"//crates/js-blackbox:released_blackbox\",\n",
        &format!("    \"//crates/js-blackbox:released_blackbox\",\n{vm_test}"),
        1,
    );
    assert_eq!(
        suite_problems(&moved, &bucks),
        [
            format!(
                "{SUITE_LIST} names //crates/js-blackbox:slice_containment, a blackbox_test that books a VM: it belongs in {VM_LIST}"
            ),
            format!("{VM_LIST} misses the blackbox_test //crates/js-blackbox:slice_containment"),
        ]
    );
    let other = "    \"//crates/js-blackbox:released_blackbox\",\n";
    let moved = changed(other, "").replacen(
        "    \"//crates/js-blackbox:memory_reading\",\n",
        &format!("    \"//crates/js-blackbox:memory_reading\",\n{other}"),
        1,
    );
    assert_eq!(
        suite_problems(&moved, &bucks),
        [
            format!("{SUITE_LIST} misses the blackbox_test //crates/js-blackbox:released_blackbox"),
            format!(
                "{VM_LIST} names //crates/js-blackbox:released_blackbox, a blackbox_test that books no VM: it belongs in {SUITE_LIST}"
            ),
        ]
    );
    assert_eq!(
        suite_problems(
            &changed("\nBLACKBOX_VM_TESTS = [\n", "\nBLACKBOX_GUEST_TESTS = [\n"),
            &bucks
        ),
        [format!(
            "BUCK has no list {VM_LIST} of one quoted label to a line"
        )]
    );
}

/// Asserts that a black-box test the released server fails is held out of the suite in its own
/// list, run by name through its own suite: the repository's held-out test passes; and that each
/// change below is refused: a held-out test named in the suite's list too (so the release gate
/// would wait on it), a held-out test dropped from its list (then it belongs in the suite), the
/// held-out list out of order, naming a test twice or naming what is no `blackbox_test`, the list
/// gone, and its suite gone.
#[test]
fn a_held_out_test_runs_by_name_and_no_release_waits_for_it() {
    let buck = root_buck();
    let bucks = package_bucks();
    assert_eq!(
        suite_list(&buck, HELD_LIST),
        Some(vec!["//crates/js-server-blackbox:recorded".to_owned()])
    );
    let changed = |from: &str, to: &str| {
        assert!(buck.contains(from), "{from:?}");
        buck.replacen(from, to, 1)
    };
    let recorded = "    \"//crates/js-server-blackbox:recorded\",\n";
    let restart = "    \"//crates/js-server-blackbox:restart\",\n";
    assert_eq!(
        suite_problems(&changed(restart, &format!("{recorded}{restart}")), &bucks),
        [format!(
            "{SUITE_LIST} names //crates/js-server-blackbox:recorded, which {HELD_LIST} holds out of the suite"
        )]
    );
    assert_eq!(
        suite_problems(&changed(recorded, ""), &bucks),
        [format!(
            "{SUITE_LIST} misses the blackbox_test //crates/js-server-blackbox:recorded"
        )]
    );
    let placer = "    \"//crates/js-server-blackbox:placer\",\n";
    assert_eq!(
        suite_problems(&changed(recorded, &format!("{recorded}{placer}")), &bucks),
        [
            format!(
                "{HELD_LIST} is not sorted without a repeat: [\"//crates/js-server-blackbox:recorded\", \"//crates/js-server-blackbox:placer\"]"
            ),
            format!(
                "{SUITE_LIST} names //crates/js-server-blackbox:placer, which {HELD_LIST} holds out of the suite"
            ),
        ]
    );
    assert_eq!(
        suite_problems(&changed(recorded, &format!("{recorded}{recorded}")), &bucks),
        [format!(
            "{HELD_LIST} is not sorted without a repeat: [\"//crates/js-server-blackbox:recorded\", \"//crates/js-server-blackbox:recorded\"]"
        )]
    );
    assert_eq!(
        suite_problems(
            &changed(
                recorded,
                &format!("{recorded}    \"//crates/js-server-blackbox:recorded_driver\",\n")
            ),
            &bucks
        ),
        [format!(
            "{HELD_LIST} names //crates/js-server-blackbox:recorded_driver, which is no blackbox_test"
        )]
    );
    assert_eq!(
        suite_problems(
            &changed("BLACKBOX_HELD_TESTS = [\n", "BLACKBOX_HELD = [\n"),
            &bucks
        ),
        [
            format!("BUCK has no list {HELD_LIST} of one quoted label to a line"),
            format!("{SUITE_LIST} misses the blackbox_test //crates/js-server-blackbox:recorded"),
        ]
    );
    assert_eq!(
        suite_problems(
            &changed("    name = \"blackbox_held\",\n", "    name = \"held\",\n"),
            &bucks
        ),
        [format!(
            "BUCK defines no test_suite {HELD_TARGET} whose test_deps and tests are {HELD_LIST} alone"
        )]
    );
}
