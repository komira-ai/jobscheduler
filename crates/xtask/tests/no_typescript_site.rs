//! No TypeScript site is left in the repository, and no npm is in the path of the site: the
//! documentation site is the root BUCK's `docs_site` `docs`, built from `docs/docs.toml` by
//! buildrules' docs tools, and nothing of the TypeScript site it replaced remains.
//!
//! [`remains`] walks a tree and names each file of a TypeScript or npm site: every file under
//! [`OLD_SITE`], every file whose name ends in one of [`TYPESCRIPT`], and every file whose name is
//! one of [`NPM_FILES`] or is a `tsconfig` file (`tsconfig.json`, `tsconfig.<name>.json`). The one
//! place such a file may be is [`ALLOWED`]: the shared browser scripts of docs-browser-scripts. The
//! walk does not enter the directories of [`OUTPUTS`], where builds and the version control keep
//! what is not source.
//!
//! The test runs the check on a small tree made here that has each kind of file, which it must
//! name, and then on the repository, which must have none.

use std::path::Path;

use js_testkit::dir::TestDir;

/// The repository root.
const ROOT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../..");

/// The directory the TypeScript site was in, from the repository root: no file may be under it.
const OLD_SITE: &str = "site/";

/// The ends of the names of TypeScript sources.
const TYPESCRIPT: &[&str] = &[".cts", ".mts", ".ts", ".tsx"];

/// The names of the files npm and Node read: a package, its lock, npm's settings and the
/// pinned Node version.
const NPM_FILES: &[&str] = &[
    ".node-version",
    ".npmrc",
    ".nvmrc",
    "npm-shrinkwrap.json",
    "package-lock.json",
    "package.json",
];

/// Where a file of a TypeScript or npm site may be, from the repository root, and why: the
/// shared browser scripts of docs-browser-scripts, which buildrules keeps at this path and pins
/// as a release asset.
const ALLOWED: (&str, &str) = (
    "tools/docs/browser/",
    "the shared browser scripts of docs-browser-scripts (buildrules' tools/docs/browser, pinned as a release asset)",
);

/// Directory names the walk does not enter, wherever they are, each with its reason.
const OUTPUTS: &[(&str, &str)] = &[
    (".git", "the version control's store"),
    ("buck-out", "Buck2's build outputs"),
    ("target", "cargo's build outputs"),
];

/// The files under `root` that belong to a TypeScript or npm site, from `root` with `/` between
/// the parts, in name order.
fn remains(root: &Path) -> Vec<String> {
    let mut found = Vec::new();
    walk(root, "", &mut found);
    found.sort();
    found
}

/// Adds to `found` each file of a TypeScript or npm site below `dir`, which is `prefix` from the
/// root.
fn walk(dir: &Path, prefix: &str, found: &mut Vec<String>) {
    let entries = std::fs::read_dir(dir).expect("a directory of the tree");
    for entry in entries {
        let entry = entry.expect("an entry of the directory");
        let name = entry.file_name().to_string_lossy().into_owned();
        let path = format!("{prefix}{name}");
        let kind = entry.file_type().expect("the entry's type");
        if kind.is_dir() && !OUTPUTS.iter().any(|(output, _)| *output == name) {
            walk(&entry.path(), &format!("{path}/"), found);
        }
        if kind.is_file() && !path.starts_with(ALLOWED.0) && of_a_site(&path, &name) {
            found.push(path);
        }
    }
}

/// Whether the file at `path` (from the root), named `name`, belongs to a TypeScript or npm site.
fn of_a_site(path: &str, name: &str) -> bool {
    let tsconfig = name == "tsconfig.json"
        || (name.starts_with("tsconfig.") && name.ends_with(".json"));
    path.starts_with(OLD_SITE)
        || TYPESCRIPT.iter().any(|end| name.ends_with(end))
        || NPM_FILES.contains(&name)
        || tsconfig
}

/// A scratch directory under the target directory, removed when the test ends.
fn scratch(name: &str) -> TestDir {
    TestDir::under(
        Path::new(env!("CARGO_TARGET_TMPDIR")).join("no-typescript-site"),
        name,
    )
}

/// Writes an empty file at `path` under `root`, making its directories.
fn put(root: &Path, path: &str) {
    let file = root.join(path);
    std::fs::create_dir_all(file.parent().expect("a parent")).expect("the directories");
    std::fs::write(file, "").expect("the file");
}

/// Asserts that no file of a TypeScript or npm site is in the repository. On a tree made here,
/// the check names a `.ts` file under the old site directory, any other file there, a source of
/// each TypeScript kind elsewhere, each npm and Node file and both spellings of a `tsconfig`
/// file; it passes over the same kinds of file under the shared browser scripts' directory and in
/// a build output directory at the top or below, and over files that only look alike (a name
/// with `.ts` inside it, a `site` directory below the root, a directory that starts with `site`,
/// a `.json` file that is not npm's), but not over a directory whose name only starts with the
/// shared scripts' directory's. It fails when such a file is in the tree.
#[test]
fn no_typescript_site_files_remain() {
    let dir = scratch("remains");
    let fixture = dir.path();
    for file in [
        // Named: the old site directory, whatever the file.
        "site/src/copy.ts",
        "site/content/index.html",
        // Named: TypeScript sources anywhere else.
        "crates/x/web/a.ts",
        "crates/x/web/b.tsx",
        "crates/x/web/c.mts",
        "crates/x/web/d.cts",
        "crates/x/web/types.d.ts",
        // Named: npm's and Node's files, and the TypeScript compiler's settings.
        ".node-version",
        ".npmrc",
        ".nvmrc",
        "npm-shrinkwrap.json",
        "package-lock.json",
        "package.json",
        "docs/tsconfig.json",
        "docs/tsconfig.build.json",
        // Passed over: the shared browser scripts.
        "tools/docs/browser/package.json",
        "tools/docs/browser/src/copy.ts",
        "tools/docs/browser/tsconfig.json",
        // Passed over: build outputs, at the top and below.
        "target/x.ts",
        "buck-out/v2/package.json",
        "crates/x/target/y.ts",
        ".git/z.ts",
        // Passed over: files that only look alike.
        "crates/x/src/lib.rs",
        "crates/x/tests/fixtures/a.ts.json",
        "crates/x/tests/fixtures/package.json.md",
        "crates/x/tests/fixtures/tsconfig",
        "crates/x/site/page.md",
        "sitemap/index.md",
        "docs/index.md",
        // Named: a directory whose name only starts with the shared scripts' is not theirs.
        "tools/docs/browserish/x.ts",
    ] {
        put(fixture, file);
    }
    assert_eq!(
        remains(fixture),
        [
            ".node-version",
            ".npmrc",
            ".nvmrc",
            "crates/x/web/a.ts",
            "crates/x/web/b.tsx",
            "crates/x/web/c.mts",
            "crates/x/web/d.cts",
            "crates/x/web/types.d.ts",
            "docs/tsconfig.build.json",
            "docs/tsconfig.json",
            "npm-shrinkwrap.json",
            "package-lock.json",
            "package.json",
            "site/content/index.html",
            "site/src/copy.ts",
            "tools/docs/browserish/x.ts",
        ]
    );
    assert_eq!(
        remains(Path::new(ROOT)),
        Vec::<String>::new(),
        "files of a TypeScript or npm site; the one place one may be is {} ({})",
        ALLOWED.0,
        ALLOWED.1
    );
}
