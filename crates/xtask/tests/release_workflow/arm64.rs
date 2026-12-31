//! The gate of js-agent's arm64 package: its native arm64 tests (`beta-linux-arm64`, release.yml's
//! call of `linux-arm64-tests.yml`) run the Linux tests of every crate the package is built from
//! on a hosted arm64 runner, `publish` leaves the package out of the release, and `promote-arm64`
//! adds it only after those tests passed. What GitHub then does when they fail (the package is
//! not promoted and the apt repository is not written) is run as a scenario by `skip_rule`.
//!
//! The crates are read with `cargo metadata --locked`, not written here: every workspace crate in js-agent's
//! normal and build dependencies for `aarch64-unknown-linux-musl` (the target of artifacts.yml's
//! arm64 leg, which builds the one program the package holds), and the two crates the agent's own
//! tests run it against, [`PEERS`].

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::process::Command;

use super::{job, jobs, read_workflow, workflow};

/// The target the arm64 package's program is built for (artifacts.yml's arm64 leg).
const TARGET: &str = "aarch64-unknown-linux-musl";

/// The crates js-agent's tests start the agent against: the lease server and the registry that
/// admits the host. They are dev-dependencies of js-agent, so the shipped closure leaves them out.
const PEERS: [&str; 2] = ["js-lease-server", "js-registry"];

/// The run line of the arm64 tests, up to the first `-p`.
const RUN: &str = "        run: cargo test --locked --no-fail-fast ";

/// The workspace's crates, and those of them the arm64 job must test: js-agent's closure for
/// [`TARGET`] (normal and build edges) and [`PEERS`], each of which must be a dev-dependency of
/// js-agent.
fn workspace_and_required() -> (BTreeSet<String>, BTreeSet<String>) {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let out = Command::new(env!("CARGO"))
        .args([
            "metadata",
            "--format-version",
            "1",
            "--locked",
            "--filter-platform",
            TARGET,
        ])
        .current_dir(root)
        .output()
        .expect("run cargo metadata");
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let meta: serde_json::Value = serde_json::from_slice(&out.stdout).expect("metadata JSON");
    let name_of: BTreeMap<&str, &str> = meta["packages"]
        .as_array()
        .expect("packages")
        .iter()
        .map(|p| {
            (
                p["id"].as_str().expect("id"),
                p["name"].as_str().expect("name"),
            )
        })
        .collect();
    let members: BTreeSet<&str> = meta["workspace_members"]
        .as_array()
        .expect("workspace_members")
        .iter()
        .map(|m| m.as_str().expect("member"))
        .collect();
    let nodes: BTreeMap<&str, &serde_json::Value> = meta["resolve"]["nodes"]
        .as_array()
        .expect("resolve")
        .iter()
        .map(|n| (n["id"].as_str().expect("node id"), n))
        .collect();
    let agent = *members
        .iter()
        .find(|id| name_of[*id] == "js-agent")
        .expect("js-agent is a workspace member");
    let mut seen: BTreeSet<&str> = BTreeSet::from([agent]);
    let mut todo = vec![agent];
    while let Some(id) = todo.pop() {
        for dep in edges(&nodes, id, &[None, Some("build")]) {
            if seen.insert(dep) {
                todo.push(dep);
            }
        }
    }
    let dev: BTreeSet<&str> = edges(&nodes, agent, &[Some("dev")])
        .into_iter()
        .map(|id| name_of[id])
        .collect();
    for peer in PEERS {
        assert!(dev.contains(peer), "{peer} is a dev-dependency of js-agent");
    }
    let workspace: BTreeSet<String> = members.iter().map(|id| name_of[*id].to_owned()).collect();
    let required = seen
        .into_iter()
        .filter(|id| members.contains(id))
        .map(|id| name_of[id].to_owned())
        .chain(PEERS.map(str::to_owned))
        .collect();
    (workspace, required)
}

/// The packages `id` depends on in `nodes` (the resolve graph of `cargo metadata`) by an edge of
/// one of `kinds` (`None` is a normal dependency, `Some("build")` and `Some("dev")` the others).
fn edges<'m>(
    nodes: &BTreeMap<&str, &'m serde_json::Value>,
    id: &str,
    kinds: &[Option<&str>],
) -> Vec<&'m str> {
    let node: &'m serde_json::Value = nodes[id];
    node["deps"]
        .as_array()
        .expect("deps")
        .iter()
        .filter(|d| {
            d["dep_kinds"]
                .as_array()
                .expect("dep_kinds")
                .iter()
                .any(|k| kinds.iter().any(|want| k["kind"].as_str() == *want))
        })
        .map(|d| d["pkg"].as_str().expect("pkg"))
        .collect()
}

/// What is wrong with the arm64 tests' job in `text` (linux-arm64-tests.yml): its runner, a run
/// line that is not `cargo test` of named crates, a crate of `required` it does not test, a name
/// that is no crate of `workspace`.
fn crate_problems(
    text: &str,
    workspace: &BTreeSet<String>,
    required: &BTreeSet<String>,
) -> Vec<String> {
    let all = jobs(text);
    let tests = job(&all, "tests");
    let mut problems = Vec::new();
    if !tests.iter().any(|l| l == "    runs-on: ubuntu-24.04-arm") {
        problems.push("tests does not run on ubuntu-24.04-arm".to_owned());
    }
    let runs: Vec<&String> = tests.iter().filter(|l| l.starts_with(RUN)).collect();
    let [run] = runs[..] else {
        problems.push(format!("tests has {} run lines of {RUN:?}", runs.len()));
        return problems;
    };
    let words: Vec<&str> = run[RUN.len()..].split(' ').collect();
    let mut tested = BTreeSet::new();
    for pair in words.chunks(2) {
        match pair {
            ["-p", name] => {
                if !workspace.contains(*name) {
                    problems.push(format!("tests names {name}, which is no workspace crate"));
                }
                tested.insert((*name).to_owned());
            }
            other => problems.push(format!("tests passes {other:?}, not `-p <crate>`")),
        }
    }
    for missing in required.difference(&tested) {
        problems.push(format!("tests does not test {missing}"));
    }
    problems
}

/// Asserts that the arm64 job tests every crate the arm64 package is built from and the agent's
/// peers, on the hosted arm64 runner, within an hour; that the list read with `cargo metadata` holds the
/// crates the package cannot ship without; and that dropping any one crate from the run line, or
/// naming one that does not exist, is refused by name.
#[test]
fn the_arm64_job_tests_every_crate_of_the_arm64_package() {
    let (workspace, required) = workspace_and_required();
    for name in [
        "js-agent",
        "js-contain",
        "js-lease-server",
        "js-registry",
        "js-types",
    ] {
        assert!(required.contains(name), "{name} in {required:?}");
    }
    // The macOS-only and server-only crates are not in it.
    for name in ["js-host-step", "js-state", "js-sim-cell"] {
        assert!(!required.contains(name), "{name} in {required:?}");
    }
    let text = read_workflow("linux-arm64-tests.yml");
    assert_eq!(
        crate_problems(&text, &workspace, &required),
        Vec::<String>::new()
    );
    let all = jobs(&text);
    assert!(
        job(&all, "tests")
            .iter()
            .any(|l| l == "    timeout-minutes: 60"),
        "the job's time limit"
    );
    for name in &required {
        // The crate's two words, followed by the next `-p` or by the end of the line.
        let dropped = text.replacen(&format!(" -p {name} "), " ", 1).replacen(
            &format!(" -p {name}\n"),
            "\n",
            1,
        );
        assert_ne!(dropped, text, "{name}");
        assert_eq!(
            crate_problems(&dropped, &workspace, &required),
            [format!("tests does not test {name}")]
        );
    }
    let unknown = text.replacen(" -p js-agent ", " -p js-agent -p js-agnet ", 1);
    assert_eq!(
        crate_problems(&unknown, &workspace, &required),
        ["tests names js-agnet, which is no workspace crate"]
    );
    let workspace_wide = text.replacen(RUN, &format!("{RUN}--workspace "), 1);
    assert_eq!(
        crate_problems(&workspace_wide, &workspace, &required)[0],
        "tests passes [\"--workspace\", \"-p\"], not `-p <crate>`"
    );
    let on_x86 = text.replacen(
        "    runs-on: ubuntu-24.04-arm\n",
        "    runs-on: ubuntu-24.04\n",
        1,
    );
    assert_eq!(
        crate_problems(&on_x86, &workspace, &required),
        ["tests does not run on ubuntu-24.04-arm"]
    );
}

/// What is wrong with the arm64 package's path to the release in `text` (release.yml): the call of
/// the tests, `publish` uploading the package itself, and `promote-arm64` not waiting for the
/// tests or not uploading the package and its bundle.
fn release_problems(text: &str) -> Vec<String> {
    let all = jobs(text);
    let mut problems = Vec::new();
    let call = job(&all, "beta-linux-arm64");
    for line in [
        "    needs: [plan]",
        "    if: ${{ github.event_name == 'push' && github.ref == 'refs/heads/main' && needs.plan.outputs.release == 'true' }}",
        "      contents: read",
        "    uses: ./.github/workflows/linux-arm64-tests.yml",
    ] {
        if !call.iter().any(|l| l == line) {
            problems.push(format!("beta-linux-arm64 lacks {line:?}"));
        }
    }
    let publish = job(&all, "publish").join("\n");
    let skip =
        "              js-agent_*_arm64.deb | js-agent_*_arm64.deb.sigstore.json) continue ;;";
    if !publish.contains(skip) {
        problems.push("publish uploads the arm64 package itself".to_owned());
    }
    let promote = job(&all, "promote-arm64");
    if !promote
        .iter()
        .any(|l| l == "    needs: [plan, deploy-tool, publish, beta-linux-arm64]")
    {
        problems.push("promote-arm64 does not wait for the arm64 tests".to_owned());
    }
    let uploads = "        run: tool/xtask release promote --repo \"$REPO\" --tag \"$TAG\" --dir dist --asset \"js-agent_${VERSION}_arm64.deb\" --asset \"js-agent_${VERSION}_arm64.deb.sigstore.json\"";
    if !promote.iter().any(|l| l == uploads) {
        problems.push("promote-arm64 does not upload the package and its bundle".to_owned());
    }
    problems
}

/// Asserts that the release calls the arm64 tests after `plan` for a push to main, that `publish`
/// leaves the arm64 package and its bundle to `promote-arm64`, which waits for the tests; and that
/// each of these undone is refused.
#[test]
fn the_arm64_package_reaches_the_release_only_through_its_tests() {
    let text = workflow();
    assert_eq!(release_problems(&text), Vec::<String>::new());
    for (from, to, problem) in [
        (
            "              js-agent_*_arm64.deb | js-agent_*_arm64.deb.sigstore.json) continue ;;\n",
            "",
            "publish uploads the arm64 package itself",
        ),
        (
            "    needs: [plan, deploy-tool, publish, beta-linux-arm64]\n",
            "    needs: [plan, deploy-tool, publish]\n",
            "promote-arm64 does not wait for the arm64 tests",
        ),
        (
            " --asset \"js-agent_${VERSION}_arm64.deb.sigstore.json\"",
            "",
            "promote-arm64 does not upload the package and its bundle",
        ),
        (
            "    uses: ./.github/workflows/linux-arm64-tests.yml\n",
            "    uses: ./.github/workflows/beta.yml\n",
            "beta-linux-arm64 lacks \"    uses: ./.github/workflows/linux-arm64-tests.yml\"",
        ),
    ] {
        assert_eq!(text.matches(from).count(), 1, "{from}");
        assert_eq!(
            release_problems(&text.replacen(from, to, 1)),
            [problem],
            "{from}"
        );
    }
}
