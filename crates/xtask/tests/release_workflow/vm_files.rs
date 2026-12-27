//! The VM files of js-agent's amd64 package in the release: artifacts.yml's `vm-files` is a call
//! of farm.yml that builds them on the build farm, and `deb-amd64` puts them into js-agent's
//! amd64 package beside the released binary, which `sums` waits for, lists and `attest` signs
//! with the arm64 package. The separate package that once carried them is retired, and no file
//! of the release names it.

use super::artifacts::{SUMS_IF, SUMS_NEEDS, ifs, needs};
use super::fast_lane::alter;
use super::{artifacts_workflow, expected_assets, job, jobs, legs, read_workflow, workflow};

/// The call of `vm-files` without its comments, line by line: it grants the token that farm.yml's
/// job holds for the farm's network and nothing else, calls farm.yml, and asks for the VM files;
/// it has no condition, waits for no job and passes no secret.
const VM_FILES_CALL: [&str; 6] = [
    "    permissions:",
    "      contents: read",
    "      id-token: write",
    "    uses: ./.github/workflows/farm.yml",
    "    with:",
    "      vm_files: true",
];

/// The step that unpacks the released x86_64 archive of js-agent, and its command.
const UNPACK: (&str, &str) = (
    "Unpack the x86_64 js-agent archive",
    r#"tar -xzf "release/js-agent-${VERSION}-x86_64-unknown-linux-musl.tar.gz""#,
);

/// The step that makes the package, and its command: the binary of the released archive, the
/// release version, the x86_64 platform and the directory the farm built.
const PACKAGE: (&str, &str) = (
    "Package js-agent as a .deb with the VM files",
    r#"cargo xtask release deb --binary "js-agent-${VERSION}-x86_64-unknown-linux-musl/js-agent" --version "$VERSION" --platform linux-x86_64 --vm vm --out dist"#,
);

/// The steps that show the package, and their commands.
const SHOWN: [(&str, &str); 2] = [
    (
        "Show the control file of the .deb",
        r#"dpkg-deb --info "dist/js-agent_${VERSION}_amd64.deb""#,
    ),
    (
        "List the files of the .deb",
        r#"dpkg-deb --contents "dist/js-agent_${VERSION}_amd64.deb""#,
    ),
];

/// The lines of a job without its comments and blank lines.
fn body(lines: &[String]) -> Vec<&str> {
    lines
        .iter()
        .map(String::as_str)
        .filter(|l| !l.trim_start().starts_with('#') && !l.trim().is_empty())
        .collect()
}

/// The `run:` commands of the step named `name` of a job's body, if the step is there.
fn runs<'a>(lines: &[&'a str], name: &str) -> Option<Vec<&'a str>> {
    let header = format!("      - name: {name}");
    let start = lines.iter().position(|l| *l == header)?;
    Some(
        lines[start + 1..]
            .iter()
            .take_while(|l| !l.starts_with("      - "))
            .filter_map(|l| l.trim_start().strip_prefix("run: "))
            .collect(),
    )
}

/// The problems of the call `vm-files` in artifacts.yml's text: it is not exactly
/// [`VM_FILES_CALL`], or it has a condition or a `needs:` of its own.
fn call_problems(text: &str) -> Vec<String> {
    let all = jobs(text);
    let call = job(&all, "vm-files");
    let mut problems = Vec::new();
    if body(call) != VM_FILES_CALL {
        problems.push(format!("vm-files is {:?}", body(call)));
    }
    if !ifs(call).is_empty() {
        problems.push("vm-files has a condition".to_owned());
    }
    if !needs(call).is_empty() {
        problems.push("vm-files waits for another job".to_owned());
    }
    problems
}

/// The problems of the job `deb-amd64` in artifacts.yml's text: what it waits for, where it runs
/// and what it may do, the artifacts it downloads, the commands of its steps, and the artifact it
/// uploads.
fn deb_problems(text: &str) -> Vec<String> {
    let all = jobs(text);
    let lines = job(&all, "deb-amd64");
    let steps = body(lines);
    let joined = steps.join("\n");
    let mut problems = Vec::new();
    // The steps in the order they depend on each other: both downloads, the unpacking, the
    // package and its upload.
    let at = |needle: &str| joined.find(needle);
    let order = [
        at("name: dist-x86_64-unknown-linux-musl"),
        at("name: js-agent-vm-files"),
        at(UNPACK.0),
        at(PACKAGE.0),
        at("name: dist-deb-amd64"),
    ];
    if order.iter().any(Option::is_none) || !order.is_sorted() {
        problems.push(
            "deb-amd64 does not download, unpack, package and upload in that order".to_owned(),
        );
    }
    if needs(lines) != ["build", "vm-files"] {
        problems.push(format!("deb-amd64 needs {:?}", needs(lines)));
    }
    if !ifs(lines).is_empty() {
        problems.push("deb-amd64 has a condition".to_owned());
    }
    for (what, needle) in [
        ("run on ubuntu-24.04", "    runs-on: ubuntu-24.04\n"),
        (
            "hold contents: read and nothing else",
            "    permissions:\n      contents: read\n    env:\n      VERSION: ${{ inputs.version }}\n",
        ),
        (
            "check out the release's commit without credentials",
            "          ref: ${{ env.COMMIT }}\n          persist-credentials: false\n",
        ),
        (
            "download the x86_64 release files",
            "          name: dist-x86_64-unknown-linux-musl\n          path: release\n",
        ),
        (
            "download the VM files",
            "          name: js-agent-vm-files\n          path: vm\n",
        ),
        (
            "upload the package as dist-deb-amd64",
            "          name: dist-deb-amd64\n          path: dist/js-agent_${{ inputs.version }}_amd64.deb\n",
        ),
    ] {
        if !has_lines(&steps, needle) {
            problems.push(format!("deb-amd64 does not {what}"));
        }
    }
    for (name, command) in [UNPACK, PACKAGE].into_iter().chain(SHOWN) {
        if runs(&steps, name) != Some(vec![command]) {
            problems.push(format!("the step {name} does not run exactly {command}"));
        }
    }
    if joined.matches("cargo xtask release deb").count() != 1 {
        problems.push("deb-amd64 does not run `release deb` once".to_owned());
    }
    problems
}

/// Whether the lines of a job's body hold the lines of `needle` one after the other.
fn has_lines(lines: &[&str], needle: &str) -> bool {
    let needle: Vec<&str> = needle.trim_end().split('\n').collect();
    lines.windows(needle.len()).any(|w| w == needle.as_slice())
}

/// The problems of the build matrix and the jobs around it in artifacts.yml's text: the x86_64
/// leg makes a .deb (the amd64 package waits for the farm, which a leg of a matrix cannot do),
/// the arm64 leg does not make its own, or `build` waits for another job (the arm64 leg and the
/// archives must not wait for the farm).
fn matrix_problems(text: &str) -> Vec<String> {
    let all = jobs(text);
    let build = job(&all, "build");
    let mut problems = Vec::new();
    for leg in legs(build) {
        let wanted = if leg.target.starts_with("aarch64-") {
            ("linux-arm64", "arm64")
        } else {
            ("", "")
        };
        if (leg.deb.as_str(), leg.deb_arch.as_str()) != wanted {
            problems.push(format!(
                "the leg {} makes the .deb {:?}",
                leg.target, leg.deb
            ));
        }
    }
    if !needs(build).is_empty() {
        problems.push("build waits for another job".to_owned());
    }
    if !ifs(build).is_empty() {
        problems.push("build has a condition".to_owned());
    }
    problems
}

/// The problems of `sums` in artifacts.yml's text: it does not wait for `deb-amd64` with
/// [`SUMS_NEEDS`] and [`SUMS_IF`], does not expect the amd64 package, or takes the directory of
/// the VM files as a release file.
fn sums_problems(text: &str) -> Vec<String> {
    let all = jobs(text);
    let sums = job(&all, "sums");
    let mut problems = Vec::new();
    if !sums.iter().any(|l| l == SUMS_NEEDS) {
        problems.push("sums does not wait for deb-amd64".to_owned());
    }
    if ifs(sums) != [SUMS_IF] {
        problems.push("sums does not require deb-amd64 to succeed".to_owned());
    }
    if !expected_assets(sums)
        .iter()
        .any(|a| a == "js-agent_${VERSION}_amd64.deb")
    {
        problems.push("sums does not expect the amd64 package".to_owned());
    }
    if !sums.iter().any(|l| l == "          pattern: dist-*") {
        problems.push("sums does not take the dist-* artifacts".to_owned());
    }
    if sums.iter().any(|l| l.contains("js-agent-vm-files")) {
        problems.push("sums names the VM files".to_owned());
    }
    problems
}

/// The names of the retired package that the given files (name and text) still carry.
fn retired_names(files: &[(&str, String)]) -> Vec<String> {
    let mut found = Vec::new();
    for (file, text) in files {
        for name in ["js-vm-payload", "vm_payload", "vm-payload"] {
            if text.contains(name) {
                found.push(format!("{file} names {name}"));
            }
        }
    }
    found
}

/// Asserts that the amd64 package is made by `deb-amd64`: it needs `build` and `vm-files`, has no
/// condition, holds `contents: read` alone, downloads the x86_64 release files and the VM files,
/// unpacks the released archive, runs exactly `release deb` on the archive's `js-agent` with
/// `--vm vm`, shows and lists the package, and uploads it as `dist-deb-amd64`. Catches a package
/// made without the VM files, a job that does not wait for the farm's files or for the archive,
/// a package made from a binary that is not the released one, a package made for another
/// platform, an upload `sums` would not take, and a job that a condition can skip.
#[test]
fn the_amd64_deb_is_made_by_deb_amd64_from_the_released_binary_and_the_vm_files() {
    let text = artifacts_workflow();
    assert_eq!(deb_problems(&text), Vec::<String>::new());
    for (from, to) in [
        (" --vm vm --out dist", " --out dist"),
        (" --vm vm ", " --vm other "),
        ("    needs: [build, vm-files]\n", "    needs: [build]\n"),
        ("    needs: [build, vm-files]\n", "    needs: [vm-files]\n"),
        (
            "    runs-on: ubuntu-24.04\n    needs: [build, vm-files]\n",
            "    runs-on: ubuntu-24.04\n    needs: [build, vm-files]\n    if: ${{ github.event_name == 'push' }}\n",
        ),
        (
            "      contents: read\n    env:\n      VERSION",
            "      contents: read\n      id-token: write\n    env:\n      VERSION",
        ),
        (
            "--binary \"js-agent-${VERSION}-x86_64-unknown-linux-musl/js-agent\"",
            "--binary \"target/x86_64-unknown-linux-musl/release/js-agent\"",
        ),
        ("--platform linux-x86_64", "--platform linux-arm64"),
        (
            "tar -xzf \"release/js-agent-${VERSION}-x86_64-unknown-linux-musl.tar.gz\"",
            "tar -xzf \"release/js-agent-${VERSION}-aarch64-unknown-linux-musl.tar.gz\"",
        ),
        (
            "          name: dist-x86_64-unknown-linux-musl\n          path: release\n",
            "          name: dist-aarch64-unknown-linux-musl\n          path: release\n",
        ),
        (
            "          name: js-agent-vm-files\n          path: vm\n",
            "          name: js-agent-vm-files\n          path: files\n",
        ),
        (
            "          name: dist-deb-amd64\n",
            "          name: js-agent-deb-amd64\n",
        ),
        (
            "          path: dist/js-agent_${{ inputs.version }}_amd64.deb\n",
            "          path: dist/*.deb\n",
        ),
        (
            "dpkg-deb --info \"dist/js-agent_${VERSION}_amd64.deb\"",
            "dpkg-deb --info \"dist/js-agent_${VERSION}_arm64.deb\"",
        ),
        (
            "          ref: ${{ env.COMMIT }}\n          persist-credentials: false\n",
            "          ref: ${{ env.COMMIT }}\n",
        ),
    ] {
        let altered = alter(&text, "deb-amd64", from, to);
        assert_ne!(
            deb_problems(&altered),
            Vec::<String>::new(),
            "{from:?} -> {to:?} was not refused"
        );
    }
}

/// Asserts that `vm-files` is a call of farm.yml that asks for the VM files and holds
/// `contents: read` and `id-token: write` alone, with no condition of its own, no wait for
/// another job and no secret. Catches a call of another workflow, a call that grants a write or
/// passes secrets (a called workflow gets none it is not given, and farm.yml names none), a call
/// that does not ask for the VM files or names a target, and a condition that skips the build of
/// the files (and so `deb-amd64` and `sums`, which wait for its success).
#[test]
fn vm_files_is_a_call_of_farm_that_asks_for_the_vm_files_and_holds_only_the_farm_token() {
    let text = artifacts_workflow();
    assert_eq!(call_problems(&text), Vec::<String>::new());
    for (from, to) in [
        ("      id-token: write\n", ""),
        (
            "      id-token: write\n",
            "      id-token: write\n      contents: write\n",
        ),
        (
            "    uses: ./.github/workflows/farm.yml\n",
            "    uses: ./.github/workflows/macos-farm.yml\n",
        ),
        (
            "    uses: ./.github/workflows/farm.yml\n",
            "    uses: ./.github/workflows/farm.yml\n    secrets: inherit\n",
        ),
        ("      vm_files: true\n", "      vm_files: false\n"),
        (
            "      vm_files: true\n",
            "      vm_files: true\n      target: //:blackbox\n",
        ),
        (
            "    permissions:\n      contents: read\n      id-token: write\n    uses: ./.github/workflows/farm.yml\n",
            "    if: ${{ github.event_name == 'push' }}\n    permissions:\n      contents: read\n      id-token: write\n    uses: ./.github/workflows/farm.yml\n",
        ),
        (
            "    permissions:\n      contents: read\n      id-token: write\n    uses: ./.github/workflows/farm.yml\n",
            "    needs: [build]\n    permissions:\n      contents: read\n      id-token: write\n    uses: ./.github/workflows/farm.yml\n",
        ),
    ] {
        let altered = alter(&text, "vm-files", from, to);
        assert_ne!(
            call_problems(&altered),
            Vec::<String>::new(),
            "{from:?} -> {to:?} was not refused"
        );
    }
}

/// Asserts that the `build` matrix makes a .deb on the arm64 leg alone and that `build` has no
/// `needs:` and no condition. Catches an x86_64 leg that makes the amd64 package without the VM
/// files, an arm64 leg that makes none, and a `build` that waits for the farm, which would hold
/// the archives and the arm64 package back with it.
#[test]
fn the_build_matrix_makes_only_the_arm64_deb_and_build_waits_for_nothing() {
    let text = artifacts_workflow();
    assert_eq!(matrix_problems(&text), Vec::<String>::new());
    let x86_builds = "            builds: js-lease-server:js-lease-server js-cli:js js-agent:js-agent js-bundle-cli:js-bundle js-mdm:js-mdm\n";
    let x86_with_deb =
        format!("{x86_builds}            deb: linux-x86_64\n            deb_arch: amd64\n");
    for (from, to) in [
        (x86_builds, x86_with_deb.as_str()),
        (
            "            deb: linux-arm64\n            deb_arch: arm64\n",
            "",
        ),
        (
            "    runs-on: ${{ matrix.runner }}\n",
            "    runs-on: ${{ matrix.runner }}\n    needs: [vm-files]\n",
        ),
        (
            "    runs-on: ${{ matrix.runner }}\n",
            "    runs-on: ${{ matrix.runner }}\n    if: ${{ always() }}\n",
        ),
    ] {
        let altered = alter(&text, "build", from, to);
        assert_ne!(
            matrix_problems(&altered),
            Vec::<String>::new(),
            "{from:?} -> {to:?} was not refused"
        );
    }
}

/// Asserts that `sums` waits for `deb-amd64` (its `needs:` and its `if:`, which requires the job's
/// success), expects `js-agent_<version>_amd64.deb` and takes only the `dist-*` artifacts, so the
/// directory of the VM files, `js-agent-vm-files`, is not a release file. Catches a `sums` that
/// runs without the amd64 package or after its failure, and one that lists a package nothing
/// makes.
#[test]
fn sums_waits_for_the_amd64_deb_and_does_not_take_the_vm_files() {
    let text = artifacts_workflow();
    assert_eq!(sums_problems(&text), Vec::<String>::new());
    for (from, to) in [
        (
            "    needs: [build, build-macos, macos-farm, deb-amd64, js-mojo]\n",
            "    needs: [build, build-macos, macos-farm, js-mojo]\n",
        ),
        (
            "    needs: [build, build-macos, macos-farm, deb-amd64, js-mojo]\n",
            "    needs: [build, build-macos, macos-farm, vm-files, js-mojo]\n",
        ),
        (" && needs.deb-amd64.result == 'success'", ""),
        (" js-agent_${VERSION}_amd64.deb", ""),
        ("          pattern: dist-*\n", "          pattern: '*'\n"),
        (
            "          pattern: dist-*\n",
            "          pattern: dist-*\n          name: js-agent-vm-files\n",
        ),
    ] {
        let altered = alter(&text, "sums", from, to);
        assert_ne!(
            sums_problems(&altered),
            Vec::<String>::new(),
            "{from:?} -> {to:?} was not refused"
        );
    }
}

/// Asserts that release.yml, artifacts.yml and farm.yml name the retired VM payload package
/// nowhere: not `js-vm-payload`, `vm_payload` or `vm-payload`. Catches a job, an input, an
/// artifact, a verify step or a comment that is left over from the separate package.
#[test]
fn no_workflow_of_the_release_names_the_retired_vm_payload_package() {
    let files = [
        ("release.yml", workflow()),
        ("artifacts.yml", artifacts_workflow()),
        ("farm.yml", read_workflow("farm.yml")),
    ];
    assert_eq!(retired_names(&files), Vec::<String>::new());
    for (put_back, found) in [
        ("vm_payload_version", &["vm_payload"][..]),
        ("vm-payload", &["vm-payload"]),
        (
            "js-vm-payload_1.2.3_amd64.deb",
            &["js-vm-payload", "vm-payload"],
        ),
    ] {
        for at in 0..files.len() {
            let mut altered = files.to_vec();
            altered[at].1.push_str(put_back);
            let wanted: Vec<String> = found
                .iter()
                .map(|name| format!("{} names {name}", files[at].0))
                .collect();
            assert_eq!(retired_names(&altered), wanted, "{put_back}");
        }
    }
}
