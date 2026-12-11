//! [`js_job_surface::write`]: the files it writes into an output directory, what it
//! cannot write, and the source tree it refuses to write into, each under a scratch
//! directory that stands for the repository.

use std::path::{Path, PathBuf};

use js_job_surface::{
    CLI_FILE, CLIENT_FILE, GenError, MOJO_CALLS_FILE, MOJO_COMMANDS_FILE, PAGE, PAGE_FILE,
    generate, write,
};
use js_testkit::dir::TestDir;

/// A scratch directory under the target directory, removed when the test ends.
fn scratch(name: &str) -> TestDir {
    TestDir::under(
        Path::new(env!("CARGO_TARGET_TMPDIR")).join("job-surface-outputs"),
        name,
    )
}

/// The files `write` writes into `out`, in its order.
fn files(out: &Path) -> Vec<PathBuf> {
    [
        CLIENT_FILE,
        CLI_FILE,
        MOJO_CALLS_FILE,
        MOJO_COMMANDS_FILE,
        PAGE_FILE,
    ]
    .into_iter()
    .map(|name| out.join(name))
    .collect()
}

/// What `write` says for the job service, `out` and `root`: the paths, or the error's text.
fn written(out: &Path, root: &Path) -> Result<Vec<PathBuf>, String> {
    write(js_proto::FILE_DESCRIPTOR_SET, out, root).map_err(|error| error.to_string())
}

/// Asserts that the generator refuses an output directory inside the source tree, by its
/// text and writing nothing there: the root itself, a source directory below it (where
/// js-cli's table was checked in), one named `target` that is not at the top, and one spelled
/// through the root's `target` with `..`. It writes below the root's `target` and `buck-out`
/// and outside the root. It fails when a generator writes into the source tree.
#[test]
fn generator_refuses_source_tree_output() {
    let dir = scratch("tree");
    let root = dir.path().join("repo");
    std::fs::create_dir_all(root.join("crates/js-cli/src/jobs")).expect("the source tree");
    for out in [
        root.clone(),
        root.join("crates/js-cli/src/jobs"),
        root.join("crates/js-cli/target"),
        root.join("target/../docs"),
    ] {
        assert_eq!(
            written(&out, &root),
            Err(format!(
                "{} is inside the source tree {}: generated files go to a build's output directory",
                out.display(),
                root.display()
            ))
        );
        assert!(
            files(&out).iter().all(|file| !file.exists()),
            "{}",
            out.display()
        );
    }
    assert!(!root.join("docs").exists());
    assert!(!root.join("crates/js-cli/target").exists());
    for out in [
        root.join("target/debug/build/js-cli/out"),
        root.join("buck-out/v2/gen/js-cli"),
        dir.path().join("elsewhere"),
    ] {
        assert_eq!(written(&out, &root), Ok(files(&out)));
    }
}

/// Asserts that `write` makes the output directory and writes the client's methods, the
/// command table and the two Mojo tables as `generate` renders them from the descriptor set,
/// and the page, and returns their paths in that order.
#[test]
fn write_puts_the_files_into_the_output_directory() {
    let dir = scratch("write");
    let out = dir.path().join("out").join("nested");
    assert_eq!(written(&out, &dir.path().join("repo")), Ok(files(&out)));
    let want = generate(js_proto::FILE_DESCRIPTOR_SET).expect("the job service renders");
    let read = |name: &str| std::fs::read_to_string(out.join(name)).expect("a written file");
    assert_eq!(
        (
            read(CLIENT_FILE),
            read(CLI_FILE),
            read(MOJO_CALLS_FILE),
            read(MOJO_COMMANDS_FILE),
            read(PAGE_FILE)
        ),
        (
            want.client,
            want.cli,
            want.mojo_calls,
            want.mojo_commands,
            PAGE.to_owned()
        )
    );
}

/// Asserts what `write` cannot do, by its text: a descriptor set that does not decode writes
/// nothing (the directory is not made); an output directory that is a file, and a file of
/// the output that is a directory, are named.
#[test]
fn write_names_what_it_cannot_write() {
    let dir = scratch("refused");
    let root = dir.path().join("repo");
    let out = dir.path().join("out");
    let refused = write(&[0xff], &out, &root);
    assert!(matches!(refused, Err(GenError::Decode(_))), "{refused:?}");
    assert!(!out.exists());
    let not_a_dir = dir.path().join("not-a-dir");
    std::fs::write(&not_a_dir, b"").expect("the file");
    let said = written(&not_a_dir, &root).err().unwrap_or_default();
    assert!(
        said.starts_with(&format!("cannot write {}: ", not_a_dir.display())),
        "{said}"
    );
    std::fs::create_dir_all(out.join(CLIENT_FILE)).expect("a directory where a file goes");
    let said = written(&out, &root).err().unwrap_or_default();
    assert!(
        said.starts_with(&format!(
            "cannot write {}: ",
            out.join(CLIENT_FILE).display()
        )),
        "{said}"
    );
}
