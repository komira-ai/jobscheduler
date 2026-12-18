//! `release plan` against real git repositories and the real `cargo metadata`: each test
//! is a history a push to main can have, and what the release should do about it.

mod support;

use std::path::PathBuf;
use std::process::Command;

use support::{Repo, field};
use xtask::release::{Error, plan};

/// A repository whose first commit is released as v0.1.0, as this project's was.
fn released(name: &str) -> Repo {
    let repo = Repo::new(name);
    repo.tag("v0.1.0");
    repo
}

/// Catches a first release that is blocked or numbered wrongly: with no tag yet, the
/// workspace version is released as it is, and nothing exists to be re-run.
#[test]
fn with_no_tag_the_first_release_is_the_workspace_version() {
    let repo = Repo::new("first");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "true");
    assert_eq!(field(&said, "version"), "0.1.0");
    assert_eq!(field(&said, "tag"), "v0.1.0");
    assert_eq!(field(&said, "tag_exists"), "false");
    assert_eq!(
        field(&said, "reason"),
        "no release tag yet: the first release"
    );
}

/// Catches an output injection: a shipped file whose name holds a line end and looks like
/// another output (`release=false`) must not become one in the file the workflow reads.
#[test]
fn a_file_name_cannot_add_an_output() {
    let repo = released("injection");
    repo.write("crates/app/src/a\nrelease=false\n.rs", "// code\n");
    repo.commit("a name with line ends");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(said.lines().count(), 5, "{said}");
    assert_eq!(field(&said, "release"), "true");
    assert_eq!(
        field(&said, "reason"),
        "crates/app/src/a?release=false?.rs changed since v0.1.0"
    );
}

/// Catches a release for a change that ships nothing: documentation (root or inside a
/// crate), a workflow, a shipped crate's tests, and the source of a crate no shipped binary
/// depends on (the build, coverage and conformance tooling) must not cut a version.
#[test]
fn changes_that_ship_nothing_are_not_released() {
    let repo = released("nothing");
    repo.write("docs/release.md", "words\n");
    repo.write("README.md", "more words\n");
    repo.write("crates/app/README.md", "about app\n");
    repo.write(".github/workflows/ci.yml", "name: ci\n");
    repo.write("crates/app/tests/cli.rs", "// a test\n");
    repo.write("crates/tools/src/lib.rs", "// tooling\n");
    repo.write("crates/fake/src/lib.rs", "// only tests link this\n");
    repo.commit("things that do not ship");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "false");
    assert_eq!(
        field(&said, "reason"),
        "nothing that ships changed since v0.1.0"
    );
    // The version and tag are still those the next release would have.
    assert_eq!(field(&said, "version"), "0.1.1");
}

/// Catches a shipped change that is not released: the source of the shipped crate, the
/// source of a crate it depends on, its manifest and the root inputs each cut the next
/// patch version, and the reason names the file.
#[test]
fn a_change_to_shipped_code_releases_the_next_patch() {
    for (name, path) in [
        ("app-src", "crates/app/src/lib.rs"),
        ("lib-src", "crates/lib/src/lib.rs"),
        ("app-manifest", "crates/app/Cargo.toml"),
        ("lock", "Cargo.lock"),
    ] {
        let repo = released(name);
        repo.write("docs/release.md", "words\n");
        // A comment is valid in all of them (the manifests must stay readable).
        let before = std::fs::read_to_string(repo.dir.join(path)).expect("file");
        repo.write(path, &format!("{before}\n# changed {name}\n"));
        repo.commit("change");
        let said = plan::run(&repo.plan()).expect("plan");
        assert_eq!(field(&said, "release"), "true", "{path}");
        assert_eq!(field(&said, "version"), "0.1.1", "{path}");
        assert_eq!(field(&said, "tag"), "v0.1.1", "{path}");
        assert_eq!(field(&said, "tag_exists"), "false", "{path}");
        assert_eq!(
            field(&said, "reason"),
            format!("{path} changed since v0.1.0")
        );
    }
}

/// Catches a file compiled into a binary from outside `src/` (an `include_str!` of a
/// sample configuration) or a cargo setting under `.cargo/` that is not released.
#[test]
fn a_compiled_in_file_outside_src_releases() {
    for (name, path) in [
        ("example", "crates/app/example.toml"),
        ("cargo-config", ".cargo/config.toml"),
    ] {
        let repo = released(name);
        repo.write(path, "# changed\n");
        repo.commit("change");
        let said = plan::run(&repo.plan()).expect("plan");
        assert_eq!(field(&said, "release"), "true", "{path}");
        assert_eq!(
            field(&said, "reason"),
            format!("{path} changed since v0.1.0")
        );
    }
}

/// Catches a file that is compiled in (`include_str!`, `include_bytes!`, `include!`) from
/// a place the blanket exclusions cover (`examples/`, markdown, `tests/`) not releasing:
/// what a shipped source includes ships, whatever its location; the same kind of file that
/// nothing includes, and the sources of tests, still do not.
#[test]
fn a_file_a_shipped_source_includes_releases_wherever_it_is() {
    let repo = Repo::new("included");
    repo.write(
        "crates/app/src/lib.rs",
        "pub const A: &str = include_str!(\"../examples/sample.toml\");\n\
         pub const B: &[u8] = include_bytes!(\n    \"../help.md\"\n);\n\
         include!(\"./gen/table.rs\");\n\
         pub const C: &str = include_str!(\"../../lib/tests/data.txt\");\n",
    );
    repo.write("crates/app/src/gen/table.rs", "// table\n");
    repo.write("crates/app/examples/sample.toml", "a = 1\n");
    repo.write("crates/app/examples/unused.toml", "a = 1\n");
    repo.write("crates/app/help.md", "help\n");
    repo.write("crates/lib/tests/data.txt", "data\n");
    // A test may include whatever it likes, in any form: it is not compiled into a binary.
    repo.write(
        "crates/app/tests/t.rs",
        "include_str!(concat!(\"a\", \"b\"));\n",
    );
    repo.commit("includes");
    repo.tag("v0.1.0");
    for path in [
        "crates/app/examples/sample.toml",
        "crates/app/help.md",
        "crates/lib/tests/data.txt",
    ] {
        repo.write(path, "changed\n");
        repo.commit("change an included file");
        let said = plan::run(&repo.plan()).expect("plan");
        assert_eq!(field(&said, "release"), "true", "{path}");
        assert_eq!(
            field(&said, "reason"),
            format!("{path} changed since v0.1.0")
        );
        repo.git(&["tag", "-d", "v0.1.0"]);
        repo.tag("v0.1.0");
    }
    repo.write("crates/app/examples/unused.toml", "changed\n");
    repo.commit("change a file nothing includes");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "false");
}

/// Catches an include that cannot be read as a path being skipped: the plan cannot tell
/// what such a source compiles in, so it fails rather than ship less; and a source it
/// cannot read fails too.
#[test]
fn an_include_that_is_not_a_plain_path_fails_the_plan() {
    let repo = released("include-bad");
    repo.write(
        "crates/app/src/lib.rs",
        "pub const A: &str = include_str!(concat!(env!(\"X\"), \"/a.toml\"));\n",
    );
    repo.commit("computed include");
    let Err(Error::Include { file, line }) = plan::run(&repo.plan()) else {
        panic!("a computed include should fail the plan")
    };
    assert_eq!((file.as_str(), line), ("crates/app/src/lib.rs", 1));

    repo.write("crates/app/src/lib.rs", "");
    repo.write("crates/app/src/extra.rs", "");
    repo.commit("fixed, and a source added");
    std::fs::remove_file(repo.dir.join("crates/app/src/extra.rs")).expect("remove");
    let result = plan::run(&repo.plan());
    assert!(matches!(result, Err(Error::Io { .. })), "{result:?}");
}

/// A repository with the VM files' build ([`Repo::vm_build`]), released as v0.1.0.
fn released_with_vm_build(name: &str) -> Repo {
    let repo = Repo::new(name);
    repo.vm_build();
    repo.tag("v0.1.0");
    repo
}

/// Catches a fix to the VM files of js-agent's package that is never released: a change to
/// the source of the driver crate, of a crate it depends on, of the guest agent's crate or of
/// the image's tool (each named by the VM files' build and depended on by no `--ship` crate),
/// to a manifest of one of them, or to a file of the build itself, cuts the next patch, and
/// the reason names the file.
#[test]
fn a_change_to_what_the_vm_files_are_built_from_releases() {
    for (name, path) in [
        ("vmm-src", "crates/vmm/src/lib.rs"),
        ("vmm-deep-src", "crates/vmm/src/pack/mod.rs"),
        ("vmlib-src", "crates/vmlib/src/lib.rs"),
        ("guest-src", "crates/guest/src/main.rs"),
        ("imagetool-src", "crates/imagetool/src/lib.rs"),
        ("vmm-manifest", "crates/vmm/Cargo.toml"),
        ("vmm-build-script", "crates/vmm/build.rs"),
        ("image-buck", "images/vm-guest/BUCK"),
        ("image-rules", "images/vm-guest/defs.bzl"),
        ("image-input", "images/vm-guest/files/kbf-guest.service"),
        ("image-new-input", "images/vm-guest/fragment.config"),
        ("package-buck", "packaging/js-agent-vm/BUCK"),
    ] {
        let repo = released_with_vm_build(name);
        repo.write("docs/release.md", "words\n");
        let before = std::fs::read_to_string(repo.dir.join(path)).unwrap_or_default();
        // A comment is valid in all of them (the manifests must stay readable).
        repo.write(path, &format!("{before}\n# changed {name}\n"));
        repo.commit("change");
        let said = plan::run(&repo.plan()).expect("plan");
        assert_eq!(field(&said, "release"), "true", "{path}");
        assert_eq!(field(&said, "version"), "0.1.1", "{path}");
        assert_eq!(
            field(&said, "reason"),
            format!("{path} changed since v0.1.0")
        );
    }
}

/// Catches a release for a change to the VM files' sources that ships nothing: their crates'
/// tests, benches, examples, markdown and crate-level lock file, and the README of each
/// directory of the build, are left out as they are for every shipped crate.
#[test]
fn a_vm_crates_tests_and_the_vm_builds_markdown_are_not_released() {
    let repo = released_with_vm_build("vm-nothing");
    for path in [
        "crates/vmm/tests/pack.rs",
        "crates/vmm/benches/pack.rs",
        "crates/vmm/examples/pack.rs",
        "crates/vmm/README.md",
        "crates/vmm/Cargo.lock",
        "crates/vmlib/tests/lib.rs",
        "crates/guest/tests/guest.rs",
        "crates/guest/notes.md",
        "crates/imagetool/tests/image.rs",
        "images/vm-guest/README.md",
        "packaging/js-agent-vm/README.md",
    ] {
        repo.write(path, "// changed\n");
    }
    repo.commit("things that do not ship");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "false");
    assert_eq!(
        field(&said, "reason"),
        "nothing that ships changed since v0.1.0"
    );
}

/// Catches a file compiled into a VM crate from outside its `src/` not releasing: an include
/// in the driver's source ships the file it names, as it does in a `--ship` crate.
#[test]
fn a_file_a_vm_crates_source_includes_releases() {
    let repo = Repo::new("vm-include");
    repo.vm_build();
    repo.write(
        "crates/vmm/src/lib.rs",
        "pub const HELP: &str = include_str!(\"../help.md\");\n",
    );
    repo.write("crates/vmm/help.md", "help\n");
    repo.commit("an include");
    repo.tag("v0.1.0");
    repo.write("crates/vmm/help.md", "changed\n");
    repo.commit("change the included file");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "true");
    assert_eq!(
        field(&said, "reason"),
        "crates/vmm/help.md changed since v0.1.0"
    );
}

/// Catches a deleted file of the VM files' build not releasing: the package changes without
/// it, as it does when a shipped crate loses a file.
#[test]
fn deleting_a_file_of_the_vm_build_releases() {
    let repo = released_with_vm_build("vm-delete");
    std::fs::remove_file(repo.dir.join("images/vm-guest/files/kbf-guest.service")).expect("rm");
    repo.commit("delete an input of the image");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "true");
    assert_eq!(
        field(&said, "reason"),
        "images/vm-guest/files/kbf-guest.service changed since v0.1.0"
    );
}

/// Catches the plan shipping less than the VM files are built from when it cannot read their
/// build: a crate named by something other than a plain string literal fails the plan naming
/// the file and line, a crate that is not a workspace member fails it naming the crate, and a
/// build file it cannot read fails it.
#[test]
fn a_vm_build_crate_the_plan_cannot_resolve_fails_the_plan() {
    let repo = released_with_vm_build("vm-bad");
    repo.write(
        "packaging/js-agent-vm/BUCK",
        "DRIVER = \"vmm\"\nvm_files(driver = release_bin(DRIVER, \"vmm\"))\n",
    );
    repo.commit("a computed crate");
    assert_eq!(
        plan::run(&repo.plan()),
        Err(Error::VmBuildCrate {
            file: "packaging/js-agent-vm/BUCK".to_owned(),
            line: 2,
        })
    );
    repo.write(
        "packaging/js-agent-vm/BUCK",
        "vm_files(driver = release_bin(\"nope\", \"vmm\"))\n",
    );
    repo.commit("a crate that is not a member");
    assert_eq!(
        plan::run(&repo.plan()),
        Err(Error::UnknownCrate("nope".to_owned()))
    );
    // A build file the checkout lost cannot be read: the plan fails rather than skip it.
    std::fs::remove_file(repo.dir.join("packaging/js-agent-vm/BUCK")).expect("remove");
    let result = plan::run(&repo.plan());
    assert!(matches!(result, Err(Error::Io { .. })), "{result:?}");
}

/// Catches a minor or major bump that is ignored (the release would be a patch above the
/// tag), and one that is repeated (after the bump is released, the next push must be a
/// patch above it, not the bumped number again).
#[test]
fn a_workspace_version_above_the_tag_is_released_as_it_is() {
    let repo = released("bump");
    repo.write(
        "Cargo.toml",
        &std::fs::read_to_string(repo.dir.join("Cargo.toml"))
            .expect("manifest")
            .replace("version = \"0.1.0\"", "version = \"0.2.0\""),
    );
    repo.commit("raise the version");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "true");
    assert_eq!(field(&said, "version"), "0.2.0");
    assert_eq!(field(&said, "reason"), "Cargo.toml changed since v0.1.0");

    repo.tag("v0.2.0");
    repo.write("crates/lib/src/lib.rs", "// next\n");
    repo.commit("code");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "version"), "0.2.1");
}

/// Catches parallel releases that share a version: runs started for successive pushes to
/// main, before any of them tags, each take the latest tag's patch raised by their
/// distance from it, so the versions differ and rise along main; one commit after the tag
/// is the next patch, and a commit that ships nothing still counts.
#[test]
fn the_version_counts_the_commits_since_the_tag() {
    let repo = Repo::new("count");
    repo.tag("v0.1.7");
    repo.write("crates/app/src/lib.rs", "// one\n");
    repo.commit("one");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "version"), "0.1.8");
    assert_eq!(field(&said, "tag"), "v0.1.8");
    repo.write("docs/a.md", "words\n");
    repo.commit("two, ships nothing");
    repo.write("crates/app/src/lib.rs", "// three\n");
    repo.commit("three");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "true");
    assert_eq!(field(&said, "version"), "0.1.10");
    assert_eq!(field(&said, "tag"), "v0.1.10");
    assert_eq!(field(&said, "tag_exists"), "false");
}

/// Catches commits of a merged branch counting: only the first-parent line is counted, so
/// a branch of three commits merged with a merge commit is one step, and the version is
/// the same whichever side of the merge a run saw.
#[test]
fn a_merged_branch_counts_as_one_commit() {
    let repo = Repo::new("merged");
    repo.tag("v0.1.0");
    repo.git(&["checkout", "--quiet", "-b", "side"]);
    for n in 1..=3 {
        repo.write("crates/lib/src/lib.rs", &format!("// side {n}\n"));
        repo.commit("side");
    }
    repo.git(&["checkout", "--quiet", "main"]);
    repo.write("crates/app/src/lib.rs", "// main\n");
    repo.commit("main");
    repo.git(&["merge", "--quiet", "--no-ff", "-m", "merge", "side"]);
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "true");
    assert_eq!(field(&said, "version"), "0.1.2");
}

/// Catches a head behind main being numbered from the tip: the run at an older commit counts
/// the commits up to itself, so it gets a lower version than the run at the newer one.
#[test]
fn a_head_behind_main_counts_up_to_itself() {
    let repo = Repo::new("count-behind");
    repo.tag("v0.1.0");
    repo.write("crates/app/src/lib.rs", "// first\n");
    let first = repo.commit("first");
    repo.write("crates/app/src/lib.rs", "// second\n");
    repo.commit("second");
    let newer = plan::run(&repo.plan()).expect("plan");
    repo.git(&["checkout", "--quiet", &first]);
    let older = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&older, "version"), "0.1.1");
    assert_eq!(field(&newer, "version"), "0.1.2");
}

/// Catches a bump that is lost to the count: a workspace version above the tag is the
/// version however many commits follow the tag, and after its tag the count restarts
/// from that tag.
#[test]
fn a_bump_wins_over_the_count() {
    let repo = Repo::new("bump-count");
    repo.tag("v0.1.7");
    repo.write("crates/app/src/lib.rs", "// one\n");
    repo.commit("one");
    repo.write(
        "Cargo.toml",
        &std::fs::read_to_string(repo.dir.join("Cargo.toml"))
            .expect("manifest")
            .replace("version = \"0.1.0\"", "version = \"0.2.0\""),
    );
    repo.commit("raise the version");
    repo.write("crates/app/src/lib.rs", "// two\n");
    repo.commit("two");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "version"), "0.2.0");
    repo.tag("v0.2.0");
    repo.write("crates/app/src/lib.rs", "// three\n");
    repo.commit("three");
    repo.write("crates/app/src/lib.rs", "// four\n");
    repo.commit("four");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "version"), "0.2.2");
}

/// Catches a dry run at a tagged commit renumbering it: the run is a re-run, so it keeps
/// the tag's version and says the tag exists, as the real run would.
#[test]
fn a_dry_run_at_a_tagged_commit_keeps_the_tag() {
    let repo = released("dry-tagged");
    repo.write("crates/app/src/lib.rs", "// code\n");
    repo.commit("code");
    repo.tag("v0.1.1");
    let mut args = repo.plan();
    args.dry_run = true;
    let said = plan::run(&args).expect("plan");
    assert_eq!(field(&said, "release"), "true");
    assert_eq!(field(&said, "version"), "0.1.1");
    assert_eq!(field(&said, "tag_exists"), "true");
}

/// Catches ordering tags as text or by date: v0.1.10 is above v0.1.9, and the range is
/// measured from the highest tag, so a shipped change between two old tags is not released
/// again. Tags that are not releases are ignored.
#[test]
fn the_range_starts_at_the_highest_version_tag() {
    let repo = released("order");
    repo.write("crates/app/src/lib.rs", "// shipped\n");
    repo.commit("code");
    repo.tag("v0.1.9");
    repo.write("docs/a.md", "b\n");
    repo.commit("docs");
    repo.tag("v0.1.10");
    repo.tag("vnext");
    repo.write("docs/a.md", "c\n");
    repo.commit("more docs");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "false");
    assert_eq!(
        field(&said, "reason"),
        "nothing that ships changed since v0.1.10"
    );
    assert_eq!(field(&said, "version"), "0.1.11");
}

/// Catches a release of the same change twice: a push made after code that changed nothing
/// that ships does not release (the code before it was released by its own run), and a
/// docs-only push after an unreleased code push still releases that code.
#[test]
fn unreleased_code_is_released_by_a_later_docs_push() {
    let repo = released("later");
    repo.write("crates/lib/src/lib.rs", "// code\n");
    repo.commit("code that was never released");
    repo.write("docs/a.md", "words\n");
    repo.commit("docs");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "true");
    assert_eq!(
        field(&said, "reason"),
        "crates/lib/src/lib.rs changed since v0.1.0"
    );
}

/// Catches a re-run that makes a second version: when the latest tag already names the
/// commit, the run is that release's, with its version and `tag_exists` so the tag is not
/// made again, even though nothing changed since the tag.
#[test]
fn a_rerun_of_a_started_release_keeps_its_tag() {
    let repo = released("rerun");
    repo.write("crates/lib/src/lib.rs", "// code\n");
    repo.commit("code");
    repo.tag("v0.1.1");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "true");
    assert_eq!(field(&said, "version"), "0.1.1");
    assert_eq!(field(&said, "tag"), "v0.1.1");
    assert_eq!(field(&said, "tag_exists"), "true");
    assert_eq!(
        field(&said, "reason"),
        "v0.1.1 already names this commit: a re-run of its release"
    );
}

/// Catches a re-run of an old release run that publishes an old commit as the newest
/// version: a commit that a later release tag is at or above is not released, whether or
/// not that commit has its own tag. This is the rule that keeps the version monotonic when
/// the runs of several pushes finish out of order.
#[test]
fn a_commit_below_a_later_release_is_not_released() {
    for (name, tag_old) in [("below-untagged", false), ("below-tagged", true)] {
        let repo = released(name);
        repo.write("crates/app/src/lib.rs", "// first\n");
        let old = repo.commit("first");
        if tag_old {
            repo.tag("v0.1.1");
        }
        repo.write("crates/app/src/lib.rs", "// second\n");
        repo.commit("second");
        repo.tag("v0.1.2");
        repo.git(&["checkout", "--quiet", &old]);
        let said = plan::run(&repo.plan()).expect("plan");
        assert_eq!(field(&said, "release"), "false", "{name}");
        assert_eq!(
            field(&said, "reason"),
            format!("v0.1.2 is a release past {old}: a newer release exists"),
            "{name}"
        );
    }
}

/// Catches a release of a commit that main has already moved past with a release: a head
/// that is an ancestor of the latest tag releases nothing, and a head that is behind main
/// but has no tag above it still releases (the run is at that commit, which is what the
/// attestation records), counting the version from the latest tag.
#[test]
fn a_head_behind_main_is_released_unless_a_later_tag_is_past_it() {
    let repo = released("behind");
    repo.write("crates/app/src/lib.rs", "// first\n");
    let first = repo.commit("first");
    repo.write("crates/app/src/lib.rs", "// second\n");
    repo.commit("second");
    repo.git(&["checkout", "--quiet", &first]);
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "true");
    assert_eq!(field(&said, "version"), "0.1.1");
    assert_eq!(field(&said, "tag_exists"), "false");
}

/// Catches the range starting at a tag the commit does not contain: a higher tag on a
/// side branch (or pushed by mistake) is not the latest release of this history, so the
/// version counts from the highest tag merged into the commit.
#[test]
fn a_higher_tag_that_is_not_merged_is_ignored() {
    let repo = released("side-tag");
    repo.git(&["checkout", "--quiet", "-b", "side"]);
    repo.write("crates/lib/src/lib.rs", "// side\n");
    repo.commit("side");
    repo.tag("v0.9.0");
    repo.git(&["checkout", "--quiet", "main"]);
    repo.write("crates/app/src/lib.rs", "// main\n");
    repo.commit("main");
    let said = plan::run(&repo.plan()).expect("plan");
    assert_eq!(field(&said, "release"), "true");
    assert_eq!(field(&said, "version"), "0.1.1");
    assert_eq!(field(&said, "tag_exists"), "false");
    assert_eq!(
        field(&said, "reason"),
        "crates/app/src/lib.rs changed since v0.1.0"
    );
}

/// Catches a file that left a shipped directory going unnoticed: git reports a move as a
/// rename and shows only the new name, so the old name (in a shipped directory) must be
/// listed too. Deleting a shipped file changes the binary as well.
#[test]
fn moving_or_deleting_a_shipped_file_releases() {
    for (name, destination) in [("move-out", Some("docs/helper.txt")), ("delete", None)] {
        let repo = Repo::new(name);
        let text = "// a helper that is long enough\n// to be recognised as the same file\n";
        repo.write("crates/lib/src/helper.rs", text);
        repo.commit("helper");
        repo.tag("v0.1.0");
        repo.git(&["rm", "--quiet", "crates/lib/src/helper.rs"]);
        if let Some(to) = destination {
            repo.write(to, text);
        }
        repo.commit("remove the helper from the crate");
        let said = plan::run(&repo.plan()).expect("plan");
        assert_eq!(field(&said, "release"), "true", "{name}");
        assert_eq!(
            field(&said, "reason"),
            "crates/lib/src/helper.rs changed since v0.1.0",
            "{name}"
        );
    }
}

/// Catches a dry run that is skipped for the very change it is meant to exercise (a pull
/// request that only touches the workflow), or that hides the decision: it says released
/// and still reports what the real run would have done.
#[test]
fn a_dry_run_always_builds_and_says_what_it_decided() {
    let repo = released("dry");
    repo.write(".github/workflows/release.yml", "name: release\n");
    repo.commit("workflow");
    let mut args = repo.plan();
    args.dry_run = true;
    let said = plan::run(&args).expect("plan");
    assert_eq!(field(&said, "release"), "true");
    assert_eq!(field(&said, "tag_exists"), "false");
    assert_eq!(
        field(&said, "reason"),
        "dry run (decided: nothing that ships changed since v0.1.0)"
    );
}

/// Catches a plan about one commit made in a checkout of another.
#[test]
fn the_checkout_must_be_the_head() {
    let repo = Repo::new("wrong");
    let mut args = repo.plan();
    args.head = "1".repeat(40);
    assert_eq!(
        plan::run(&args),
        Err(Error::WrongCheckout {
            expected: "1".repeat(40),
            actual: repo.head()
        })
    );
    assert!(
        Error::WrongCheckout {
            expected: "a".into(),
            actual: "b".into()
        }
        .to_string()
        .contains("not at --head a")
    );
}

/// Catches an output file that is replaced (a workflow step's other outputs would be lost)
/// or not written, and a failure to write it that passes.
#[test]
fn the_lines_are_appended_to_the_output_file() {
    let repo = Repo::new("output");
    let outside =
        js_testkit::dir::TestDir::under(env!("CARGO_TARGET_TMPDIR"), "xtask-release-output");
    let out = outside.join("output.txt");
    std::fs::write(&out, "earlier=1\n").expect("earlier");
    let mut args = repo.plan();
    args.output = Some(out.clone());
    let said = plan::run(&args).expect("plan");
    let written = std::fs::read_to_string(&out).expect("output");
    assert_eq!(written, format!("earlier=1\n{said}\n"));

    args.output = Some(repo.dir.join("no/such/dir/output"));
    assert!(matches!(plan::run(&args), Err(Error::Io { .. })));
}

/// Catches a plan that guesses when its inputs are wrong: a shipped crate that does not
/// exist, a checkout that is not a repository, programs that are not there, and a
/// manifest that is gone or has no version each fail with the reason.
#[test]
fn bad_inputs_fail_with_a_reason() {
    let repo = released("bad");
    repo.write("crates/app/src/lib.rs", "// code\n");
    repo.commit("code");

    let mut args = repo.plan();
    args.ship = vec!["nope".to_owned()];
    assert_eq!(
        plan::run(&args),
        Err(Error::UnknownCrate("nope".to_owned()))
    );

    let mut args = repo.plan();
    args.git = PathBuf::from("/nonexistent/git");
    assert!(matches!(plan::run(&args), Err(Error::Spawn { .. })));

    let mut args = repo.plan();
    args.cargo = PathBuf::from("/nonexistent/cargo");
    assert!(matches!(plan::run(&args), Err(Error::Spawn { .. })));

    let mut args = repo.plan();
    // Not a repository (and not inside one).
    args.repo_dir = PathBuf::from("/");
    assert!(matches!(plan::run(&args), Err(Error::Failed { .. })));

    let mut args = repo.plan();
    args.cargo = PathBuf::from("true");
    assert!(matches!(plan::run(&args), Err(Error::Metadata(_))));

    std::fs::write(repo.dir.join("Cargo.toml"), "[workspace]\n").expect("manifest");
    assert!(matches!(plan::run(&repo.plan()), Err(Error::Manifest(_))));
    std::fs::remove_file(repo.dir.join("Cargo.toml")).expect("remove");
    assert!(matches!(plan::run(&repo.plan()), Err(Error::Io { .. })));
}

/// Catches the verbs not being wired to the command line: the flags, the defaults, the exit
/// status 0 with the lines on stdout, 1 with the reason on stderr, 2 for a bad version.
#[test]
fn the_command_line_runs_plan_and_stamp() {
    let xtask = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_xtask"))
            .args(args)
            .output()
            .expect("xtask")
    };
    let repo = released("cli");
    repo.write("crates/app/src/lib.rs", "// code\n");
    repo.commit("code");
    let dir = repo.dir.to_str().expect("utf-8");
    let head = repo.head();

    let out = xtask(&[
        "release",
        "plan",
        "--head",
        &head,
        "--repo-dir",
        dir,
        "--ship",
        "app",
        "--cargo",
        env!("CARGO"),
        "--dry-run",
    ]);
    assert_eq!(out.status.code(), Some(0), "{out:?}");
    let said = String::from_utf8(out.stdout).expect("utf-8");
    assert_eq!(field(&said, "release"), "true");

    // The tip is not an argument: the run is at the commit it releases.
    let out = xtask(&[
        "release",
        "plan",
        "--head",
        &head,
        "--tip",
        &head,
        "--repo-dir",
        dir,
    ]);
    assert_eq!(out.status.code(), Some(2), "{out:?}");
    assert!(String::from_utf8_lossy(&out.stderr).contains("--tip"));

    // The default shipped crates are this project's, which the fixture does not have.
    let out = xtask(&["release", "plan", "--head", &head, "--repo-dir", dir]);
    assert_eq!(out.status.code(), Some(1), "{out:?}");
    assert!(
        String::from_utf8_lossy(&out.stderr)
            .contains("crate js-lease-server is not a workspace member")
    );

    let out = xtask(&["release", "stamp", "--to", "0.4.2", "--repo-dir", dir]);
    assert_eq!(out.status.code(), Some(0), "{out:?}");
    let manifest = std::fs::read_to_string(repo.dir.join("Cargo.toml")).expect("manifest");
    assert!(manifest.contains("version = \"0.4.2\""), "{manifest}");

    let out = xtask(&["release", "stamp", "--to", "0.4", "--repo-dir", dir]);
    assert_eq!(out.status.code(), Some(2), "{out:?}");
    let out = xtask(&[
        "release",
        "stamp",
        "--to",
        "0.4.3",
        "--repo-dir",
        "/nonexistent",
    ]);
    assert_eq!(out.status.code(), Some(1), "{out:?}");
}

/// Catches a `release next-version` verb the command line does not reach, or one that
/// answers a malformed version with a next one: the binary prints `version=<patch + 1>`
/// and exits 0 for a version, and exits 1, naming it, for one that is not
/// `MAJOR.MINOR.PATCH`.
#[test]
fn the_next_version_verb_names_the_patch_after_a_version_and_refuses_a_malformed_one() {
    let xtask = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_xtask"))
            .args(args)
            .output()
            .expect("xtask")
    };
    let out = xtask(&["release", "next-version", "--version", "0.4.2"]);
    assert_eq!(out.status.code(), Some(0), "{out:?}");
    assert_eq!(String::from_utf8_lossy(&out.stdout), "version=0.4.3\n");

    let out = xtask(&["release", "next-version", "--version", "0.4"]);
    assert_eq!(out.status.code(), Some(1), "{out:?}");
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        "xtask: not a version MAJOR.MINOR.PATCH: \"0.4\"\n"
    );
}
