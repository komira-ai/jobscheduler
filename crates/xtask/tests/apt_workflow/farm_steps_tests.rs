//! The rules of `super::farm_steps`: every buck2 command that reaches the build farm runs through
//! komira's buck2-farm action at the one komira commit with the watchdog, in the job's order, and
//! every step of farm.yml's job has a time limit of its own under the job's. Each rule is shown to
//! refuse its defect by putting it into the committed workflow and reading the exact problems the
//! lint reports.

use super::farm::{FILE, JOB, problems};
use super::farm_steps::{
    BUCK2_FARM, CI_ARGS, KILL_IF, KILL_RUN, KOMIRA_COMMIT, TOOL_ARGS, TOOL_COLD_MINUTES,
    farm_inputs, programs, run_problems,
};
use super::support::{entry, steps, text_of, workflows};
use super::yaml::{self, Node};

/// The problems of the farm.yml text `text`; a text that is not YAML is its own problem.
fn problems_of(text: &str) -> Vec<String> {
    match yaml::load(text) {
        Ok(doc) => problems(&doc),
        Err(e) => vec![e],
    }
}

/// The committed farm.yml with its one occurrence of `from` replaced by `to`.
fn with(from: &str, to: &str) -> String {
    let text = text_of(FILE);
    assert_eq!(text.matches(from).count(), 1, "{from:?} once in farm.yml");
    text.replace(from, to)
}

/// The problems of the committed farm.yml with `from` replaced by `to`.
fn problems_with(from: &str, to: &str) -> Vec<String> {
    problems_of(&with(from, to))
}

/// The 1-based number of the committed job's step named `name`.
fn number(name: &str) -> usize {
    let doc = yaml::load(&text_of(FILE)).expect("farm.yml is YAML");
    let job = entry(&doc, "jobs")
        .and_then(|jobs| entry(jobs, JOB))
        .expect("the job");
    1 + steps(job)
        .iter()
        .position(|s| entry(s, "name").and_then(Node::as_str) == Some(name))
        .unwrap_or_else(|| panic!("no step {name}"))
}

/// The names of the two buck2-farm steps of the committed file.
const TOOL_STEP: &str = "buck2 build the buildrules command line on the build farm, local 0";
const CI_STEP: &str = "buck2 build //:ci, or test the caller's target, or build the VM files or the Mojo js's archive, on the build farm, local 0";

/// The name of the upload step of the VM files.
const VM_UPLOAD_NAME: &str = "Upload the VM files";

/// The upload step of the VM files, as the committed file writes it: from its name to
/// the line before the stop of buck2's daemon.
fn vm_upload_step() -> String {
    let text = text_of(FILE);
    let start = text
        .find(&format!("      - name: {VM_UPLOAD_NAME}\n"))
        .expect("the upload of the VM files");
    let end = start
        + text[start..]
            .find("      # The Mojo js's archive of the release")
            .expect("the comment after it");
    text[start..end].to_owned()
}

/// The upload step of the Mojo js's archive, as the committed file writes it: from its comment to
/// the line before the stop of buck2's daemon.
fn mojo_upload_step() -> String {
    let text = text_of(FILE);
    let start = text
        .find("      # The Mojo js's archive of the release")
        .expect("the comment before it");
    let end = start
        + text[start..]
            .find("      # No daemon outlives the job")
            .expect("the comment after it");
    text[start..end].to_owned()
}

/// The `uses:` of buck2-farm at the pinned commit, as the committed file writes it.
fn farm_use() -> String {
    format!("uses: {BUCK2_FARM}@{KOMIRA_COMMIT}")
}

#[test]
fn the_committed_workflows_hold_every_farm_rule() {
    // Catches: rules that refuse the files they were written for, and a lint that holds nothing:
    // it does find the one buck2 command of the repository's `run:`s, the stop of the daemon.
    assert_eq!(problems_of(&text_of(FILE)), Vec::<String>::new());
    assert_eq!(run_problems(&workflows()), Vec::<String>::new());
    assert_eq!(programs(KILL_RUN), ["$RUNNER_TEMP/bin/buck2"]);
    let text = text_of(FILE);
    assert_eq!(text.matches(&farm_use()).count(), 2);
    assert!(text.contains(&format!("      KOMIRA_COMMIT: {KOMIRA_COMMIT}\n")));
}

#[test]
fn the_program_of_each_command_is_read_and_an_argument_is_not_one() {
    // Catches: buck2 missed behind a chain, a pipe, a subshell, a variable setting, a wrapper or a
    // quoted path, and buck2 named as an argument (the flag `--buck2` of xtask, its download's
    // `--out`) taken for a run of it.
    for (run, want) in [
        ("./buck2 build //:ci", vec!["./buck2"]),
        ("cd x && buck2 build //:ci", vec!["cd", "buck2"]),
        ("true; buck test //...", vec!["true", "buck"]),
        ("(\"$B/buck2\" build) | tee log", vec!["$B/buck2", "tee"]),
        ("BUCK_CONSOLE=simple buck2 build", vec!["buck2"]),
        ("sudo env ./buck2 kill", vec!["./buck2"]),
        ("echo `buck2 --version`", vec!["echo", "buck2"]),
        (
            "cargo xtask farm-workers --buck2 \"$RUNNER_TEMP/bin/buck2\"",
            vec!["cargo"],
        ),
        (
            "cargo xtask fetch --url \"https://x/buck2\" --out \"$RUNNER_TEMP/bin/buck2\"",
            vec!["cargo"],
        ),
        ("", vec![]),
    ] {
        assert_eq!(programs(run), want, "{run}");
    }
}

#[test]
fn a_buck2_command_outside_the_action_is_refused_in_any_workflow() {
    // Catches: the build of //:ci run by a plain `run:` again (no watchdog: a dead connection to
    // the farm hangs it to its time limit), a buck2 run added to another workflow, and the
    // daemon's stop changed into a build.
    // The plain command names //:ci itself: the step's expression would end the quoted `run:`.
    let plain = "\"$RUNNER_TEMP/bin/buck2\" build //:ci".to_owned();
    let ci_step = format!(
        "        {}\n        timeout-minutes: 120\n        with:\n          args: {CI_ARGS}\n          assert-remote: ${{{{ runner.temp }}}}/bin/assert_remote\n          buck2: ${{{{ runner.temp }}}}/bin/buck2\n",
        farm_use()
    );
    let replaced = with(
        &ci_step,
        &format!("        timeout-minutes: 120\n        run: '{plain}'\n"),
    );
    assert_eq!(
        problems_of(&replaced),
        [format!(
            "job build: exactly two steps must use {BUCK2_FARM}: the build of the buildrules command line, then of //:ci"
        )]
    );
    let mut all = workflows();
    for (file, text) in &mut all {
        if file.as_str() == FILE {
            *text = replaced.clone();
        }
    }
    let outside = |file: &str, job: &str, run: &str| {
        format!(
            "{file}: job {job}: `{run}` runs buck2 outside {BUCK2_FARM}, with no watchdog of its connection to the build farm"
        )
    };
    assert_eq!(run_problems(&all), [outside(FILE, JOB, &plain)]);

    let mut all = workflows();
    let added = "name: other\non: push\njobs:\n  b:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: ./buck2 test //crates/js-types:test\n";
    all.push(("other.yml".to_owned(), added.to_owned()));
    assert_eq!(
        run_problems(&all),
        [outside(
            "other.yml",
            "b",
            "./buck2 test //crates/js-types:test"
        )]
    );

    let mut all = workflows();
    for (file, text) in &mut all {
        if file.as_str() == FILE {
            *text = text.replace(
                &format!("run: '{KILL_RUN}'"),
                "run: '\"$RUNNER_TEMP/bin/buck2\" build //:ci'",
            );
        }
    }
    assert_eq!(
        run_problems(&all),
        [outside(FILE, JOB, "\"$RUNNER_TEMP/bin/buck2\" build //:ci")]
    );
}

#[test]
fn every_komira_action_is_at_the_one_commit_with_the_watchdog() {
    // Catches: a buck2-farm step at a commit without the watchdog (or another than its tool's
    // source and farm-connect's buckconfig), and the variable the source is fetched by moved alone.
    let older = "a26616d62db17ee8aff67ee9c12d411c2fad7609";
    let ci_use = format!("{}\n        timeout-minutes: 120\n", farm_use());
    assert_eq!(
        problems_with(
            &ci_use,
            &format!("uses: {BUCK2_FARM}@{older}\n        timeout-minutes: 120\n")
        ),
        [format!(
            "job build: step {} uses {BUCK2_FARM} at another commit than KOMIRA_COMMIT ({KOMIRA_COMMIT})",
            number(CI_STEP)
        )]
    );
    assert_eq!(
        problems_with(
            &format!("      KOMIRA_COMMIT: {KOMIRA_COMMIT}\n"),
            &format!("      KOMIRA_COMMIT: {older}\n")
        ),
        [format!(
            "job build: env KOMIRA_COMMIT must be {KOMIRA_COMMIT}, the komira commit with the watchdog"
        )]
    );
}

#[test]
fn each_farm_step_takes_exactly_its_inputs_and_there_are_exactly_two() {
    // Catches: the lane's build pointed at another target or deaf to the caller's, the command line built to another
    // path than the table's check reads, the farm step given the checkout's `./buck2` (there is
    // none) instead of the pinned one, and a third buck2 command (one too few is the plain
    // `run:` of the build above).
    let ci_with = |n: usize| {
        format!(
            "job build: step {n}'s `with:` must be exactly {:?}",
            farm_inputs(CI_ARGS)
        )
    };
    assert_eq!(
        problems_with(
            &format!("          args: {CI_ARGS}\n"),
            "          args: build //:lint\n"
        ),
        [ci_with(number(CI_STEP))]
    );
    // The lane's build without the Mojo packages of src/ (`//:mojo`): their tests and README
    // examples would then run in no pull request.
    assert_eq!(
        problems_with(
            &format!("          args: {CI_ARGS}\n"),
            &format!("          args: {}\n", CI_ARGS.replace(" //:mojo", "")),
        ),
        [ci_with(number(CI_STEP))]
    );
    // The lane's build without the documentation site (`//:docs`, `//:docs_check_dist`): a page
    // whose block fails, or a link that names nothing, would then turn no pull request red.
    for site in [" //:docs //:docs_check_dist", " //:docs_check_dist"] {
        assert_eq!(CI_ARGS.matches(site).count(), 1, "{site}");
        assert_eq!(
            problems_with(
                &format!("          args: {CI_ARGS}\n"),
                &format!("          args: {}\n", CI_ARGS.replace(site, "")),
            ),
            [ci_with(number(CI_STEP))]
        );
    }
    // The lane's build that ignores the caller's target: release.yml's gate would build //:ci
    // and never its black-box tests.
    assert_eq!(
        problems_with(
            &format!("          args: {CI_ARGS}\n"),
            "          args: build //:ci\n"
        ),
        [ci_with(number(CI_STEP))]
    );
    // The caller's target built, not tested: a build of a black-box test runs nothing, so the
    // gate would pass on a red test (as it did while the step was `build`).
    assert_eq!(
        problems_with(
            &format!("          args: {CI_ARGS}\n"),
            "          args: build ${{ inputs.target || '//:ci' }}\n"
        ),
        [ci_with(number(CI_STEP))]
    );
    // The caller's tests under the test runner's default time limit (600 s), or under 600 named:
    // the server's `restart` black-box test, 5 to 8.5 minutes on the farm, is then killed with no
    // output of its own whenever the farm is slow, and the release's gate is red.
    for limit in [" -- --timeout 1800", " --timeout 1800"] {
        assert_eq!(CI_ARGS.matches(limit).count(), 1, "{limit}");
        assert_eq!(
            problems_with(
                &format!("          args: {CI_ARGS}\n"),
                &format!("          args: {}\n", CI_ARGS.replace(limit, "")),
            ),
            [ci_with(number(CI_STEP))]
        );
    }
    assert_eq!(
        problems_with(
            &format!("          args: {CI_ARGS}\n"),
            &format!(
                "          args: {}\n",
                CI_ARGS.replace("--timeout 1800", "--timeout 600")
            ),
        ),
        [ci_with(number(CI_STEP))]
    );
    // The caller's tests that pass only two of the three `-c blackbox.js_lease_server_*` keys (the
    // server tests would then be refused by buildrules, or run the pinned server), or the agent's
    // input as the server's.
    for (from, to) in [
        (" -c blackbox.js_lease_server_url={4}", ""),
        (" -c blackbox.js_lease_server_sha256={5}", ""),
        (" -c blackbox.js_lease_server_size={6}", ""),
        ("inputs.js_lease_server_url", "inputs.js_agent_url"),
        ("inputs.js_lease_server_sha256", "inputs.js_agent_sha256"),
        ("inputs.js_lease_server_size", "inputs.js_agent_size"),
    ] {
        assert_eq!(CI_ARGS.matches(from).count(), 1, "{from}");
        assert_eq!(
            problems_with(
                &format!("          args: {CI_ARGS}\n"),
                &format!("          args: {}\n", CI_ARGS.replace(from, to)),
            ),
            [ci_with(number(CI_STEP))],
            "{from}"
        );
    }
    // The caller's tests without the farm's words for a VM, or with another variable's: the VM
    // tests would then never be in the suite (BUCK), or be booked with a worker's properties.
    for (from, to) in [
        (" -c buildrules_re.vm_properties={7}", ""),
        (
            "vars.FARM_VM_PROPERTIES",
            "vars.FARM_LINUX_X86_64_PROPERTIES",
        ),
    ] {
        assert_eq!(CI_ARGS.matches(from).count(), 1, "{from}");
        assert_eq!(
            problems_with(
                &format!("          args: {CI_ARGS}\n"),
                &format!("          args: {}\n", CI_ARGS.replace(from, to)),
            ),
            [ci_with(number(CI_STEP))],
            "{from}"
        );
    }
    // The lane's build that builds the guest image's test in place of the VM files target: the VM
    // files would then be built by no pull request.
    assert_eq!(
        problems_with(
            &format!("          args: {CI_ARGS}\n"),
            &format!(
                "          args: {}\n",
                CI_ARGS.replace("js-agent-vm:files'", "js-agent-vm:test'")
            ),
        ),
        [ci_with(number(CI_STEP))]
    );
    // The release's build of the VM files without `--out` (the upload would find no directory),
    // into another directory than the one the upload takes, and not as a build of the VM files
    // target.
    for (from, to) in [
        (" --out {0}/js-agent-vm-files", ""),
        ("--out {0}/js-agent-vm-files", "--out {0}/vm-files"),
        (
            "build //packaging/js-agent-vm:files --out",
            "build //packaging/js-agent-vm:test --out",
        ),
    ] {
        assert_eq!(CI_ARGS.matches(from).count(), 1, "{from}");
        assert_eq!(
            problems_with(
                &format!("          args: {CI_ARGS}\n"),
                &format!("          args: {}\n", CI_ARGS.replace(from, to)),
            ),
            [ci_with(number(CI_STEP))],
            "{from}"
        );
    }
    // The release's build of the Mojo js's archive without the version (the archive would carry
    // none), without `--out` (the upload would find no file), into another file than the one the
    // upload takes, and not as a build of the release target.
    for (from, to) in [
        (" -c js.release_version={0}", ""),
        (" --out {1}/js-mojo/js-{0}-linux-x86_64.tar.gz", ""),
        (
            "{1}/js-mojo/js-{0}-linux-x86_64.tar.gz",
            "{1}/js-mojo/js-{0}.tar.gz",
        ),
        ("build //src/js_cli:js_release", "build //src/js_cli:js"),
    ] {
        assert_eq!(CI_ARGS.matches(from).count(), 1, "{from}");
        assert_eq!(
            problems_with(
                &format!("          args: {CI_ARGS}\n"),
                &format!("          args: {}\n", CI_ARGS.replace(from, to)),
            ),
            [ci_with(number(CI_STEP))],
            "{from}"
        );
    }
    // Tested on the package each test pins, not the caller's: the release's own bytes untested.
    assert_eq!(
        problems_with(
            &format!("          args: {CI_ARGS}\n"),
            "          args: ${{ inputs.target && format('test {0}', inputs.target) || 'build //:ci' }}\n"
        ),
        [ci_with(number(CI_STEP))]
    );
    assert_eq!(
        problems_with(
            &format!("          args: {TOOL_ARGS}\n"),
            "          args: build buildrules//cli:buildrules --out ${{ runner.temp }}/buildrules\n"
        ),
        [format!(
            "job build: step {}'s `with:` must be exactly {:?}",
            number(TOOL_STEP),
            farm_inputs(TOOL_ARGS)
        )]
    );
    assert_eq!(
        problems_with(
            &format!(
                "          args: {CI_ARGS}\n          assert-remote: ${{{{ runner.temp }}}}/bin/assert_remote\n          buck2: ${{{{ runner.temp }}}}/bin/buck2\n"
            ),
            &format!(
                "          args: {CI_ARGS}\n          assert-remote: ${{{{ runner.temp }}}}/bin/assert_remote\n"
            )
        ),
        [ci_with(number(CI_STEP))]
    );
    let two = format!(
        "job build: exactly two steps must use {BUCK2_FARM}: the build of the buildrules command line, then of //:ci"
    );
    // Five minutes: with the two builds' limits still under the job's, so this is the one problem.
    let third = "      - name: Stop buck2's daemon\n";
    assert_eq!(
        problems_with(
            third,
            &format!(
                "      - {}\n        timeout-minutes: 5\n        with:\n          args: test //:ci\n      - name: Stop buck2's daemon\n",
                farm_use()
            )
        ),
        std::slice::from_ref(&two)
    );
}

#[test]
fn the_steps_come_in_their_order_and_none_is_missing() {
    // Catches: the table checked before its command line is built, the tool built after the farm
    // step that needs it, a check left out, and the daemon's stop moved before a build, left
    // out, or run only when the steps before it passed.
    let workers = "      - name: buildrules has the farm's worker property set\n        timeout-minutes: 10\n        run: cargo xtask farm-workers --buck2 \"$RUNNER_TEMP/bin/buck2\"\n";
    let moved = with(workers, "").replace(
        &format!("      - name: {CI_STEP}\n"),
        &format!("{workers}      - name: {CI_STEP}\n"),
    );
    assert_eq!(
        problems_of(&moved),
        [
            "job build: the build of the buildrules command line does not come after the worker check"
        ]
    );
    assert_eq!(
        problems_with(workers, ""),
        ["job build: no step is the worker check"]
    );
    let build = "      - name: Build assert_remote, the buck2-farm action's tool\n";
    let start = text_of(FILE).find(build).expect("the tool's build");
    let end = start
        + text_of(FILE)[start..]
            .find("      # Only a push to main writes the Cargo cache")
            .expect("the step after it");
    let step = text_of(FILE)[start..end].to_owned();
    let late = with(&step, "").replace(
        &format!("      - name: {CI_STEP}\n"),
        &format!("{step}      - name: {CI_STEP}\n"),
    );
    assert_eq!(
        problems_of(&late),
        ["job build: farm-connect does not come after the build of assert_remote"]
    );
    // The upload of the VM files before the build that writes it, and after the stop of
    // the daemon.
    let upload = vm_upload_step();
    let early = with(&upload, "").replace(
        &format!("      - name: {CI_STEP}\n"),
        &format!("{upload}      - name: {CI_STEP}\n"),
    );
    assert_eq!(
        problems_of(&early),
        ["job build: the upload of the VM files does not come after the build of //:ci"]
    );
    let after_stop = with(&upload, "").replace(
        "      # A stale table's fix, for the contributor",
        &format!("{upload}      # A stale table's fix, for the contributor"),
    );
    assert_eq!(
        problems_of(&after_stop),
        ["job build: the stop of buck2's daemon does not come after the upload of the VM files"]
    );
    // The upload of the Mojo js's archive before the build that writes it, and after the stop of
    // the daemon.
    let upload = mojo_upload_step();
    let early = with(&upload, "").replace(
        &format!("      - name: {CI_STEP}\n"),
        &format!("{upload}      - name: {CI_STEP}\n"),
    );
    assert_eq!(
        problems_of(&early),
        ["job build: the upload of the Mojo js's archive does not come after the build of //:ci"]
    );
    let after_stop = with(&upload, "").replace(
        "      # A stale table's fix, for the contributor",
        &format!("{upload}      # A stale table's fix, for the contributor"),
    );
    assert_eq!(
        problems_of(&after_stop),
        [
            "job build: the stop of buck2's daemon does not come after the upload of the Mojo js's archive"
        ]
    );
    let kill_if = format!("        if: {KILL_IF}\n        continue-on-error: true\n");
    assert_eq!(
        problems_with(&kill_if, "        continue-on-error: true\n"),
        [format!(
            "job build: the stop of buck2's daemon must run under exactly `if: {KILL_IF}`"
        )]
    );
    assert_eq!(
        problems_with(&format!("run: '{KILL_RUN}'"), "run: 'true'"),
        ["job build: no step is the stop of buck2's daemon"]
    );
}

#[test]
fn every_step_has_a_time_limit_of_its_own_under_the_jobs() {
    // Catches: a step with no limit (it would run to the job's 360 minutes, as a hung build did),
    // a limit equal to the job's or above it, a limit that is not a whole number of minutes from
    // 1, and a job with no limit; one minute under the job's is accepted.
    let ci = number(CI_STEP);
    let ci_limit = "        timeout-minutes: 120\n";
    assert_eq!(
        problems_with(ci_limit, ""),
        [format!(
            "job build: step {ci} ({CI_STEP}) has no timeout-minutes of whole minutes from 1, so it may run to the job's 360"
        )]
    );
    for bad in ["0", "ten", "1.5", "-5"] {
        assert_eq!(
            problems_with(ci_limit, &format!("        timeout-minutes: {bad}\n")),
            [format!(
                "job build: step {ci} ({CI_STEP}) has no timeout-minutes of whole minutes from 1, so it may run to the job's 360"
            )],
            "{bad}"
        );
    }
    for (at_or_over, together) in [(360, 230 + 360), (361, 230 + 361)] {
        assert_eq!(
            problems_with(
                ci_limit,
                &format!("        timeout-minutes: {at_or_over}\n")
            ),
            [
                format!(
                    "job build: step {ci} ({CI_STEP}) may run {at_or_over} minutes, not under the job's 360"
                ),
                format!(
                    "job build: its buck2-farm steps may run {together} minutes together, not under the job's 360"
                )
            ],
            "{at_or_over}"
        );
    }
    // A step with no name is named by what it uses.
    let checkout =
        "        timeout-minutes: 10\n        with:\n          persist-credentials: false\n";
    assert_eq!(
        problems_with(
            checkout,
            "        with:\n          persist-credentials: false\n"
        ),
        [
            "job build: step 1 (actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1) has no timeout-minutes of whole minutes from 1, so it may run to the job's 360"
        ]
    );
    // And one with neither, by its command.
    let rustup = "      - run: rustup toolchain install\n        timeout-minutes: 10\n";
    assert_eq!(
        problems_with(rustup, "      - run: rustup toolchain install\n"),
        [
            "job build: step 2 (rustup toolchain install) has no timeout-minutes of whole minutes from 1, so it may run to the job's 360"
        ]
    );
    // One minute under the job's is accepted, of a step that is no build on the farm.
    assert_eq!(
        problems_with(
            rustup,
            "      - run: rustup toolchain install\n        timeout-minutes: 359\n"
        ),
        Vec::<String>::new()
    );
    assert_eq!(
        problems_with("    timeout-minutes: 360\n", ""),
        ["job build: no timeout-minutes of whole minutes from 1"]
    );
}

#[test]
fn the_build_of_the_command_line_has_the_time_it_takes_after_a_buildrules_move() {
    // Catches: the limit of 30 minutes that ended every run after a buildrules move while
    // buildrules' engine tests still ran, and any other limit under the measured time.
    let tool = number(TOOL_STEP);
    let committed = "        timeout-minutes: 230\n";
    for short in [30, TOOL_COLD_MINUTES - 1] {
        assert_eq!(
            problems_with(committed, &format!("        timeout-minutes: {short}\n")),
            [format!(
                "job build: step {tool} ({TOOL_STEP}) may run {short} minutes, under the {TOOL_COLD_MINUTES} it takes after a buildrules move"
            )]
        );
    }
    assert_eq!(
        problems_with(
            committed,
            &format!("        timeout-minutes: {TOOL_COLD_MINUTES}\n")
        ),
        Vec::<String>::new()
    );
}

#[test]
fn the_job_has_time_for_both_builds_on_the_farm() {
    // Catches: a job's limit that ends the build of //:ci because the build of the command line
    // before it was slow: at the sum of the two limits it is refused, one minute above accepted.
    let job = "    timeout-minutes: 360\n    permissions:";
    let sum = 230 + 120;
    assert_eq!(
        problems_with(
            job,
            &format!("    timeout-minutes: {sum}\n    permissions:")
        ),
        [format!(
            "job build: its buck2-farm steps may run {sum} minutes together, not under the job's {sum}"
        )]
    );
    assert_eq!(
        problems_with(
            job,
            &format!("    timeout-minutes: {}\n    permissions:", sum + 1)
        ),
        Vec::<String>::new()
    );
}
