use std::os::unix::fs::symlink;

use js_agent_wire::Propagation;
use js_mac_pool::seatbelt::{
    Caps, MountGrant, Net, Policy, PolicyError, Profile, ReadModel, SlotLayout,
};
use js_testkit::dir::TestDir;

use super::*;

fn mount(source: MountSource, mode: MountMode) -> JobMount {
    JobMount {
        source,
        target: "/work/.kbf-tree".to_owned(),
        mode,
        sub_path: None,
        no_exec: true,
        propagation: Propagation::Private,
    }
}

fn provider() -> MountSource {
    MountSource::Provider {
        provider: "tierstore".to_owned(),
        reference: "cas/l/00".to_owned(),
    }
}

fn not_allowed(why: String) -> Result<TreeRules, NativeRefusal> {
    Err(NativeRefusal {
        code: refusal::INPUT_NOT_ALLOWED,
        why,
    })
}

/// Asserts that a provider's mount is admitted read-only and refused read-write and
/// copy-on-write, `input-not-allowed` with the exact detail, and that a host path's mount
/// is not this rule's in any mode. Catches a job that writes a tree every job of the Mac
/// that names it shares.
#[test]
fn a_providers_tree_is_admitted_read_only_only() {
    assert_eq!(
        check_provider_mode(&mount(provider(), MountMode::ReadOnly)),
        Ok(())
    );
    for mode in [MountMode::ReadWrite, MountMode::CopyOnWrite] {
        assert_eq!(
            check_provider_mode(&mount(provider(), mode)),
            Err(NativeRefusal {
                code: refusal::INPUT_NOT_ALLOWED,
                why: "/work/.kbf-tree: a provider's tree is shared by every native job \
                      that names it, so a native job mounts it read-only only"
                    .to_owned(),
            }),
            "{mode:?}"
        );
    }
    let host = MountSource::HostPath {
        path: "/srv/out".to_owned(),
    };
    for mode in [
        MountMode::ReadOnly,
        MountMode::ReadWrite,
        MountMode::CopyOnWrite,
    ] {
        assert_eq!(check_provider_mode(&mount(host.clone(), mode)), Ok(()));
    }
}

/// A directory with a read-only root `trees`, a writable root `put`, a root `both` given
/// under both flags, and a directory `loose` that is no root; their canonical paths.
struct Roots {
    _dir: TestDir,
    roots: MountRoots,
    trees: PathBuf,
    put: PathBuf,
    both: PathBuf,
    loose: PathBuf,
}

fn roots(name: &str) -> Roots {
    let dir = TestDir::under(std::env::temp_dir(), name);
    let made = |name: &str| {
        let path = dir.path().join(name);
        fs::create_dir(&path).unwrap();
        fs::canonicalize(path).unwrap()
    };
    let (trees, put, both, loose) = (made("trees"), made("put"), made("both"), made("loose"));
    let named = |name: &str, path: &Path| (name.to_owned(), path.to_path_buf());
    let roots = MountRoots::with_read_only(
        &[named("put", &put), named("both-rw", &both)],
        &[named("trees", &trees), named("both-ro", &both)],
    )
    .unwrap();
    Roots {
        _dir: dir,
        roots,
        trees,
        put,
        both,
        loose,
    }
}

/// Asserts that `--native-trees-root` is taken only as an absolute path, with a
/// `--mount-provider`, that resolves to a `--mount-root-ro` no `--mount-root` also names; the
/// path taken is the canonical one (through a link), and no flag is no trees root. Each
/// refusal names the flag, by exact equality: a relative path, no provider, a path whose
/// parent is not there, a file, a directory that is no root (one not there yet included), a
/// writable root, and a path that is both. Catches
/// an agent that treats a writable root, or a directory outside every root, as the trees
/// root whose reads it opens to every run's trees.
#[test]
fn the_trees_root_is_one_read_only_mount_root_beside_a_provider() {
    let r = roots("native-fs-trees-root");
    let check = |given: &Path, providers| trees_root(Some(given), &r.roots, providers);
    assert_eq!(trees_root(None, &r.roots, false), Ok(None));
    assert_eq!(check(&r.trees, true), Ok(Some(r.trees.clone())));
    let link = r.loose.join("link");
    symlink(&r.trees, &link).unwrap();
    assert_eq!(check(&link, true), Ok(Some(r.trees.clone())));

    assert_eq!(
        check(Path::new("trees"), true),
        Err("--native-trees-root: trees is not an absolute path".to_owned())
    );
    assert_eq!(
        check(&r.trees, false),
        Err(
            "--native-trees-root: needs --mount-provider: the trees root is where a \
             provider serves its trees"
                .to_owned()
        )
    );
    let gone = r.loose.join("gone/deeper");
    assert_eq!(
        check(&gone, true),
        Err(format!(
            "--native-trees-root: {}: No such file or directory (os error 2)",
            gone.display()
        ))
    );
    let file = r.loose.join("file");
    fs::write(&file, b"").unwrap();
    assert_eq!(
        check(&file, true),
        Err(format!(
            "--native-trees-root: {}: not a directory",
            file.display()
        ))
    );
    // Not there yet, beneath a directory that is: taken where it will be, and then refused
    // as no root of the agent's.
    let missing = r.loose.join("missing");
    assert_eq!(
        check(&missing, true),
        Err(format!(
            "--native-trees-root: {} is no --mount-root-ro",
            missing.display()
        ))
    );
    assert_eq!(
        check(&r.loose, true),
        Err(format!(
            "--native-trees-root: {} is no --mount-root-ro",
            r.loose.display()
        ))
    );
    for writable in [&r.put, &r.both] {
        assert_eq!(
            check(writable, true),
            Err(format!(
                "--native-trees-root: {} is a --mount-root, which jobs may write: the trees \
                 root is a --mount-root-ro only",
                writable.display()
            ))
        );
    }
}

/// Asserts that a `--mount-root-ro` and a `--native-trees-root` that are not there yet (the
/// provider makes its mount point, and may not have) are taken where they will be, where the
/// runtime looks roots up per start: the canonical path of the parent, which is there, and the
/// last name; that where the runtime opens every root at start the same root is refused; and
/// that the trees root's name is that root's. Each other case is refused as before, by exact equality: a
/// `--mount-root` that is not there, a `--mount-root-ro` whose parent is not there or is a
/// file, one that is a dangling link, and one whose path ends in `..`. Catches an agent that exits at start,
/// and is restarted in a loop, because another daemon has not made its mount point yet.
#[test]
fn a_read_only_root_not_there_yet_is_taken_where_it_will_be() {
    let dir = TestDir::under(std::env::temp_dir(), "native-fs-trees-missing");
    let base = fs::canonicalize(dir.path()).unwrap();
    let link = base.join("via");
    symlink(&base, &link).unwrap();
    let named = |name: &str, path: &Path| (name.to_owned(), path.to_path_buf());
    let roots = MountRoots::of_flags(&[], &[named("trees", &link.join("fs"))], true).unwrap();
    assert_eq!(
        MountRoots::with_read_only(&[], &[named("trees", &link.join("fs"))]).unwrap_err(),
        "--mount-root-ro trees: not an existing directory",
        "not waited for where the runtime opens every root at start"
    );
    let trees = base.join("fs");
    assert_eq!(
        roots.named().collect::<Vec<_>>(),
        [("trees", trees.as_path())]
    );
    assert_eq!(
        trees_root(Some(&link.join("fs")), &roots, true),
        Ok(Some(trees.clone()))
    );
    assert_eq!(trees_name(&roots, &trees), Some("trees".to_owned()));
    assert_eq!(trees_name(&roots, &base), None);

    let refused = |rw: &[(String, PathBuf)], ro: &[(String, PathBuf)]| {
        MountRoots::of_flags(rw, ro, true).unwrap_err()
    };
    assert_eq!(
        refused(&[named("data", &base.join("data"))], &[]),
        "--mount-root data: not an existing directory"
    );
    assert_eq!(
        refused(&[], &[named("t", &base.join("no/fs"))]),
        "--mount-root-ro t: not an existing directory"
    );
    let dangling = base.join("dangling");
    symlink(base.join("nowhere"), &dangling).unwrap();
    assert_eq!(
        refused(&[], &[named("t", &dangling)]),
        "--mount-root-ro t: not an existing directory"
    );
    assert_eq!(
        refused(&[], &[named("t", &base.join("no/.."))]),
        "--mount-root-ro t: not an existing directory"
    );
    fs::write(base.join("file"), b"").unwrap();
    assert_eq!(
        refused(&[], &[named("t", &base.join("file/fs"))]),
        "--mount-root-ro t: not an existing directory"
    );
}

/// Asserts what the table of mounts says of the trees root, by exact equality: nothing while a
/// file system is mounted on it; that it is not mounted while none is (with mounts above and
/// below it listed); and that the table could not be read, with the system's reason. Catches
/// a trees root taken as mounted because a mount lies beneath or above it, and a table that
/// cannot be read taken as a mount.
#[test]
fn the_trees_root_serves_only_while_a_file_system_is_mounted_on_it() {
    let root = Path::new("/private/var/tierstore/fs");
    let table = |points: &[&str]| -> io::Result<Vec<PathBuf>> {
        Ok(points.iter().map(|point| PathBuf::from(*point)).collect())
    };
    assert_eq!(
        trees_unmounted(root, table(&["/", "/private/var/tierstore/fs"])),
        None
    );
    assert_eq!(
        trees_unmounted(
            root,
            table(&["/", "/private/var/tierstore", "/private/var/tierstore/fs/x"])
        ),
        Some("/private/var/tierstore/fs is not mounted".to_owned())
    );
    assert_eq!(
        trees_unmounted(root, Err(io::Error::other("denied"))),
        Some(
            "the table of mounts, which says whether /private/var/tierstore/fs is mounted, \
             cannot be read: denied"
                .to_owned()
        )
    );
}

/// Asserts that a trees root with another mount root above it, or one below it, is refused
/// naming both paths by exact equality, and that a root beside it is not. Catches a root
/// whose read deny, rendered after the trees' grants, would hide every tree.
#[test]
fn the_trees_root_holds_no_other_root_and_lies_below_none() {
    let dir = TestDir::under(std::env::temp_dir(), "native-fs-trees-nested");
    let base = fs::canonicalize(dir.path()).unwrap();
    let (trees, below, beside) = (
        base.join("trees"),
        base.join("trees/mount-provider"),
        base.join("beside"),
    );
    for path in [&below, &beside] {
        fs::create_dir_all(path).unwrap();
    }
    let named = |name: &str, path: &Path| (name.to_owned(), path.to_path_buf());
    let check = |others: &[(String, PathBuf)]| {
        let mut read_only = vec![named("trees", &trees)];
        read_only.extend_from_slice(others);
        let roots = MountRoots::with_read_only(&[], &read_only).unwrap();
        trees_root(Some(&trees), &roots, true)
    };
    let held = |other: &Path| {
        Err(format!(
            "--native-trees-root: {} and the mount root {} hold one another: every other mount \
             root is a read deny of every run, which would hide the trees",
            trees.display(),
            other.display()
        ))
    };
    assert_eq!(check(&[named("above", &base)]), held(&base));
    assert_eq!(check(&[named("below", &below)]), held(&below));
    assert_eq!(check(&[named("beside", &beside)]), Ok(Some(trees.clone())));
}

/// Asserts that the roots are listed once by path, in path order, writable when any name of
/// the path is, with only the trees root marked; and that every root but the trees root is a
/// read deny, and with no trees root every root is. Catches a trees root denied to every run
/// (its trees would be unreadable) and another root left readable.
#[test]
fn every_mount_root_but_the_trees_root_is_denied() {
    let r = roots("native-fs-roots-of");
    let root = |path: &PathBuf, read_only, trees| MountRoot {
        path: path.clone(),
        read_only,
        trees,
    };
    let listed = roots_of(&r.roots, Some(&r.trees));
    assert_eq!(
        listed,
        [
            root(&r.both, false, false),
            root(&r.put, false, false),
            root(&r.trees, true, true),
        ]
    );
    let denied: Vec<&Path> = denied_roots(&listed)
        .map(|root| root.path.as_path())
        .collect();
    assert_eq!(denied, [r.both.as_path(), r.put.as_path()]);

    let without = roots_of(&r.roots, None);
    assert!(without.iter().all(|root| !root.trees), "{without:?}");
    assert_eq!(denied_roots(&without).count(), 3);
}

/// The run the trees of [`trees`] are made for, and the folder of its trees as the provider
/// names it: the hex of `js.r1`.
const OWN: &str = "r1";
const RUN_DIR: &str = "mount-provider/aa/6a732e7231";

/// A trees root with run `r1`'s trees `a` (index 0) and `a1` (index 1), run `r2`'s tree `b`,
/// a directory outside the root, and links: `root/up` to the outside directory, `outside/in`
/// to tree `a`.
struct Trees {
    _dir: TestDir,
    root: PathBuf,
    a: PathBuf,
    a1: PathBuf,
    b: PathBuf,
    outside: PathBuf,
}

fn trees(name: &str) -> Trees {
    let dir = TestDir::under(std::env::temp_dir(), name);
    let base = fs::canonicalize(dir.path()).unwrap();
    let root = base.join("mount");
    let (a, a1, b) = (
        root.join(RUN_DIR).join("0"),
        root.join(RUN_DIR).join("1"),
        root.join("mount-provider/aa/6a732e7232/0"),
    );
    let outside = base.join("outside");
    for path in [&a, &a1, &b, &outside] {
        fs::create_dir_all(path).unwrap();
    }
    symlink(&outside, root.join("up")).unwrap();
    symlink(&a, outside.join("in")).unwrap();
    Trees {
        _dir: dir,
        root,
        a,
        a1,
        b,
        outside,
    }
}

/// A plan of the kbf shape: read-only, `no_exec`.
fn kbf(dir: &Path) -> (PathBuf, bool, bool) {
    (dir.to_path_buf(), true, true)
}

/// No tree: the run's rules still name the root, so its profile reads nothing below it.
fn none(root: &Path) -> Result<TreeRules, NativeRefusal> {
    Ok(TreeRules {
        root: root.to_path_buf(),
        trees: Vec::new(),
    })
}

/// Asserts that no plan, and plans outside the root, give rules with no tree (the root still
/// named), a directory outside the root that is not there yet (a put target) included; that two trees of the run, of the kbf shape (read-only, `no_exec`), are taken
/// canonical and in order, one named through `..` and `.` and one through a link from outside
/// the root; and that a plan beside the trees stays out of the rules. Catches refusing every
/// real build action, which an inverted rule would do (or a put target the build service never
/// makes, refused as missing), a tree left out of the run's rules
/// (unreadable to its job), and a run with no tree given no rules (every run's trees open to
/// it).
#[test]
fn trees_below_the_root_are_taken_canonical() {
    let t = trees("native-fs-tree-rules");
    assert_eq!(tree_rules(&t.root, OWN, &[]), none(&t.root));
    assert_eq!(tree_rules(&t.root, OWN, &[kbf(&t.outside)]), none(&t.root));
    // A put target outside the root that the agent makes only at the commit.
    let put = t.outside.join("put/cas/b/build-1/0123abcd");
    assert_eq!(
        tree_rules(&t.root, OWN, &[kbf(&t.a), (put, false, true)]),
        Ok(TreeRules {
            root: t.root.clone(),
            trees: vec![t.a.clone()],
        })
    );
    let beside = (t.outside.clone(), false, false);
    assert_eq!(
        tree_rules(
            &t.root,
            OWN,
            &[kbf(&t.a), beside, kbf(&t.a1.join("../1/."))]
        ),
        Ok(TreeRules {
            root: t.root.clone(),
            trees: vec![t.a.clone(), t.a1.clone()],
        })
    );
    assert_eq!(
        tree_rules(&t.root, OWN, &[kbf(&t.outside.join("in"))]),
        Ok(TreeRules {
            root: t.root.clone(),
            trees: vec![t.a.clone()],
        })
    );
}

/// Asserts the refusals of a tree, each `input-not-allowed` naming the directory as given,
/// by exact equality: the root itself, a `..` and a link that lead out of the root, another
/// run's tree, the run's own folder and the provider's (above its trees), a tree mounted
/// read-write, one without `no_exec`, and a mount that holds the root; and that a directory
/// below the root that is not there, and one outside it that cannot be looked up for another
/// reason, are `input-unavailable`. Catches a tree that opens the whole mount, one
/// that opens a directory outside it, a job that names another run's tree (or every run's)
/// as a host path, one a job may write or run, and a grant above the root that reopens every
/// run's trees.
#[test]
fn a_tree_that_is_not_one_read_only_tree_below_the_root_is_refused() {
    let t = trees("native-fs-tree-refusals");
    let root = t.root.display();
    let up = t.root.join("mount-provider/../..").join("outside");
    let link = t.root.join("up");
    let not_below = |dir: &Path| {
        not_allowed(format!(
            "{}: the tree {} is not below the mount root {root}",
            dir.display(),
            t.outside.display()
        ))
    };
    assert_eq!(tree_rules(&t.root, OWN, &[kbf(&up)]), not_below(&up));
    assert_eq!(tree_rules(&t.root, OWN, &[kbf(&link)]), not_below(&link));
    assert_eq!(
        tree_rules(&t.root, OWN, &[kbf(&t.root)]),
        not_allowed(format!("{root}: the tree {root} is the mount root itself"))
    );
    let provider = t.root.join("mount-provider/aa");
    for not_its_own in [&t.b, &t.root.join(RUN_DIR), &provider] {
        assert_eq!(
            tree_rules(&t.root, OWN, &[kbf(&t.a), kbf(not_its_own)]),
            not_allowed(format!(
                "{}: below the trees root {root}, a job mounts only a tree the provider \
                 answered for its own run (mount-provider/<provider>/<run>/<index> or \
                 mount-provider/<provider>/<run>/a<attempt>/<index>)",
                not_its_own.display()
            )),
            "{}",
            not_its_own.display()
        );
    }
    assert_eq!(
        tree_rules(&t.root, "r2", &[kbf(&t.b)]).map(|rules| rules.trees),
        Ok(vec![t.b.clone()])
    );
    assert_eq!(
        tree_rules(&t.root, OWN, &[kbf(&t.a), (t.a1.clone(), false, true)]),
        not_allowed(format!(
            "{}: a tree below the trees root {root} is mounted read-only only",
            t.a1.display()
        ))
    );
    assert_eq!(
        tree_rules(&t.root, OWN, &[(t.a.clone(), true, false)]),
        not_allowed(format!(
            "{}: a tree below the trees root {root} is mounted no_exec only: the profile \
             grants a tree reads only",
            t.a.display()
        ))
    );
    let above = t.root.parent().unwrap().to_path_buf();
    assert_eq!(
        tree_rules(&t.root, OWN, &[kbf(&above)]),
        not_allowed(format!(
            "{}: holds the trees root {root}: its grant would open every run's trees",
            above.display()
        ))
    );
    // Outside the root, only a directory that is not there is passed over: one that cannot
    // be looked up for another reason is refused.
    fs::write(t.outside.join("file"), "").unwrap();
    let through_file = t.outside.join("file/x");
    assert_eq!(
        tree_rules(&t.root, OWN, &[kbf(&through_file)]),
        Err(NativeRefusal {
            code: refusal::INPUT_UNAVAILABLE,
            why: format!("{}: Not a directory (os error 20)", through_file.display()),
        })
    );
    let gone = t.root.join("mount-provider/gone");
    assert_eq!(
        tree_rules(&t.root, OWN, &[kbf(&gone)]),
        Err(NativeRefusal {
            code: refusal::INPUT_UNAVAILABLE,
            why: format!("{}: No such file or directory (os error 2)", gone.display()),
        })
    );
}

/// Asserts which directories are a run's trees, by path alone: the run's own at any index,
/// in both of the provider's shapes (`<run>/<index>`, and `<run>/a<attempt>/<index>` for
/// attempts 1, 44 and the largest), and not another run's (numbered or not), a folder above
/// (the run's, or its attempt's), a deeper path (below a tree, or an attempt folder inside
/// another), a provider part that is not lowercase hex, an index that is not a number,
/// an attempt folder the provider never names (`a0`, `a`, `a01`, `a+3`, `A3`, `b3`, `ax`, one
/// past the largest attempt), another first folder, or a path outside the root. Catches a
/// check that takes any path below the root, one that a job could satisfy with another run's
/// name, and the refusal of every tree of a numbered attempt, which every start the agent
/// makes since it names attempts is.
#[test]
fn a_runs_tree_is_named_by_its_run() {
    let root = Path::new("/Volumes/tierstore");
    let at = |rest: &str| root.join(rest);
    for its in [
        "mount-provider/aa/6a732e7231/0",
        "mount-provider/0f9e/6a732e7231/12",
        "mount-provider/aa/6a732e7231/a1/0",
        "mount-provider/aa/6a732e7231/a44/0",
        "mount-provider/aa/6a732e7231/a18446744073709551615/3",
    ] {
        assert!(is_runs_tree(root, "r1", &at(its)), "{its}");
    }
    for not_its in [
        "mount-provider/aa/6a732e7232/0",
        "mount-provider/aa/6a732e7231",
        "mount-provider/aa/6a732e7231/0/sub",
        "mount-provider/AA/6a732e7231/0",
        "mount-provider//6a732e7231/0",
        "mount-provider/aa/6a732e7231/x",
        "trees/aa/6a732e7231/0",
        "mount-provider/aa/6a732e7232/a1/0",
        "mount-provider/AA/6a732e7231/a1/0",
        "trees/aa/6a732e7231/a1/0",
        "mount-provider/aa/6a732e7231/a1",
        "mount-provider/aa/6a732e7231/a1/x",
        "mount-provider/aa/6a732e7231/a1/0/sub",
        "mount-provider/aa/6a732e7231/a1/a2/0",
        "mount-provider/aa/6a732e7231/a0/0",
        "mount-provider/aa/6a732e7231/a/0",
        "mount-provider/aa/6a732e7231/a01/0",
        "mount-provider/aa/6a732e7231/a+3/0",
        "mount-provider/aa/6a732e7231/A3/0",
        "mount-provider/aa/6a732e7231/b3/0",
        "mount-provider/aa/6a732e7231/ax/0",
        "mount-provider/aa/6a732e7231/a18446744073709551616/0",
        "mount-provider/aa/6a732e7231/3/0",
    ] {
        assert!(!is_runs_tree(root, "r1", &at(not_its)), "{not_its}");
    }
    assert!(!is_runs_tree(
        root,
        "r1",
        Path::new("/elsewhere/mount-provider/aa/6a732e7231/0")
    ));
}

/// Asserts, on directories made below a trees root, that the tree of a numbered attempt
/// (`<run>/a<attempt>/<index>`, as tierstore answers a source whose calls name attempt 44) is
/// one of the run's trees, taken canonical beside the run's unnumbered tree; and that the
/// lookup refuses, `input-not-allowed` by exact equality naming the directory as given,
/// another run's tree of the same attempt, the attempt's folder (above its trees), a path one
/// level below the tree, a link in the attempt's folder that leads to another run's tree, and
/// one that leads out of the root. Catches the refusal of every start whose provider answered a
/// numbered attempt (on the Macs, every start that mounts a tree), and a rule widened past the
/// provider's two shapes.
#[test]
fn a_numbered_attempts_tree_is_the_runs_and_nothing_beside_it_is() {
    let t = trees("native-fs-numbered");
    let root = t.root.display();
    let numbered = t.root.join(RUN_DIR).join("a44/0");
    let other = t.root.join("mount-provider/aa/6a732e7232/a44/0");
    let deeper = numbered.join("sub");
    for dir in [&numbered, &other, &deeper] {
        fs::create_dir_all(dir).unwrap();
    }
    let to_other = t.root.join(RUN_DIR).join("a44/1");
    symlink(&other, &to_other).unwrap();
    let out = t.root.join(RUN_DIR).join("a44/2");
    symlink(&t.outside, &out).unwrap();
    assert_eq!(
        tree_rules(&t.root, OWN, &[kbf(&numbered), kbf(&t.a)]),
        Ok(TreeRules {
            root: t.root.clone(),
            trees: vec![numbered.clone(), t.a.clone()],
        })
    );
    let not_its_own = |dir: &Path| {
        not_allowed(format!(
            "{}: below the trees root {root}, a job mounts only a tree the provider answered \
             for its own run (mount-provider/<provider>/<run>/<index> or \
             mount-provider/<provider>/<run>/a<attempt>/<index>)",
            dir.display()
        ))
    };
    let attempt_dir = t.root.join(RUN_DIR).join("a44");
    for refused in [&other, &attempt_dir, &deeper, &to_other] {
        assert_eq!(
            tree_rules(&t.root, OWN, &[kbf(&numbered), kbf(refused)]),
            not_its_own(refused),
            "{}",
            refused.display()
        );
    }
    assert_eq!(
        tree_rules(&t.root, OWN, &[kbf(&out)]),
        not_allowed(format!(
            "{}: the tree {} is not below the mount root {root}",
            out.display(),
            t.outside.display()
        ))
    );
}

const ROOT: &str = "/Volumes/tierstore";
const TREE_A: &str = "/Volumes/tierstore/mount-provider/aa/6a732e7231/0";
const TREE_B: &str = "/Volumes/tierstore/mount-provider/aa/6a732e7232/0";
const OTHER_ROOT: &str = "/Users/Shared/inputs";
const RUN: &str = "/Users/js-slot-700/exec";

fn path(text: &str) -> AbsPath {
    AbsPath::parse(text).unwrap()
}

/// The roots of a Mac with tierstore: the trees root and another read-only root.
fn mac_roots() -> Vec<MountRoot> {
    vec![
        MountRoot {
            path: PathBuf::from(OTHER_ROOT),
            read_only: true,
            trees: false,
        },
        MountRoot {
            path: PathBuf::from(ROOT),
            read_only: true,
            trees: true,
        },
    ]
}

/// The profile of a run whose trees are `trees`, with `grants`, and the read denies of
/// `roots` as [`denied_roots`] makes them.
fn profile_of(
    roots: &[MountRoot],
    trees: &[&str],
    grants: Vec<MountGrant>,
) -> Result<Profile, PolicyError> {
    let rules = TreeRules {
        root: PathBuf::from(ROOT),
        trees: trees.iter().map(PathBuf::from).collect(),
    };
    let layout = SlotLayout {
        run: path(RUN),
        uid_entry: None,
        inputs: Vec::new(),
        read_denies: denied_roots(roots)
            .map(|root| AbsPath::new(&root.path).unwrap())
            .collect(),
        mounts: grants,
        trees: Some(rules.mount_trees().unwrap()),
    };
    let caps = Caps {
        net: Net::Off,
        read_model: ReadModel::Open,
    };
    Ok(Profile::for_policy(&Policy::base(layout, caps)?).unwrap())
}

fn param<'a>(profile: &'a Profile, name: &str) -> Option<&'a str> {
    profile
        .params()
        .iter()
        .find(|(given, _)| given == name)
        .map(|(_, value)| value.as_str())
}

/// Asserts, on the real profile builder, that a run's profile with the read denies the
/// agent makes of its roots denies the mount root (`MOUNT`) its reads, every exec and every
/// executable mapping, and grants back the reads of its one tree (`MT_0`), that no read deny (`RD_`) is the trees root while the other root is one, and
/// that run A's profile names its own tree and never run B's. Catches the trees root among
/// the read denies: the builder renders the read denies after the trees' grants, so that
/// later deny would hide every tree from its job; and a tree a job could run.
#[test]
fn a_runs_profile_reads_its_own_tree_and_denies_no_tree_after_the_grant() {
    let roots = mac_roots();
    let a = profile_of(&roots, &[TREE_A], Vec::new()).unwrap();
    let b = profile_of(&roots, &[TREE_B], Vec::new()).unwrap();
    assert_eq!(param(&a, "MOUNT"), Some(ROOT));
    assert_eq!(param(&a, "MT_0"), Some(TREE_A));
    assert_eq!(param(&a, "MT_1"), None);
    assert_eq!(param(&b, "MT_0"), Some(TREE_B));
    let denies: Vec<&str> = a
        .params()
        .iter()
        .filter(|(name, _)| name.starts_with("RD_"))
        .map(|(_, value)| value.as_str())
        .collect();
    assert_eq!(denies, [OTHER_ROOT]);
    assert!(
        a.text()
            .contains("(allow file-read* (subpath (param \"MT_0\")))")
    );
    for deny in ["process-exec*", "file-map-executable"] {
        let line = format!("(deny {deny} (subpath (param \"MOUNT\")))");
        assert!(a.text().contains(&line), "{line}");
    }
    for (profile, own, other) in [(&a, TREE_A, TREE_B), (&b, TREE_B, TREE_A)] {
        let values: Vec<&str> = profile.params().iter().map(|(_, v)| v.as_str()).collect();
        assert!(values.contains(&own), "{values:?}");
        assert!(!values.contains(&other), "{values:?}");
    }
}

/// Asserts that a host path's grant beside the trees root builds with the run's trees,
/// while a grant of the run's tree (what a grant of every plan would add) is refused by the
/// builder as `MountOverTrees`. Catches the tree plans left among the grants: every start
/// with a tree would fail at its profile.
#[test]
fn a_grant_beside_the_trees_builds_and_a_grant_of_a_tree_does_not() {
    let grant = |at: &str| MountGrant {
        path: path(at),
        write: false,
        no_exec: true,
    };
    let beside = profile_of(
        &mac_roots(),
        &[TREE_A],
        vec![grant("/Users/Shared/inputs/x")],
    );
    assert!(beside.is_ok(), "{beside:?}");
    assert_eq!(
        profile_of(&mac_roots(), &[TREE_A], vec![grant(TREE_A)]).unwrap_err(),
        PolicyError::MountOverTrees
    );
}

/// Asserts that the rules become the builder's trees as given, and that a root the profile
/// cannot name (a `/tmp` spelling) and a tree the builder refuses are each an error naming
/// the path. Catches a conversion that drops a tree or passes a path the profile misreads.
#[test]
fn the_rules_become_the_builders_trees_or_name_the_path() {
    let rules = TreeRules {
        root: PathBuf::from(ROOT),
        trees: vec![PathBuf::from(TREE_B), PathBuf::from(TREE_A)],
    };
    assert_eq!(
        rules.mount_trees(),
        Ok(MountTrees::new(path(ROOT), vec![path(TREE_B), path(TREE_A)]).unwrap())
    );
    let linked = TreeRules {
        root: PathBuf::from("/tmp/mount"),
        trees: Vec::new(),
    };
    assert_eq!(
        linked.mount_trees().unwrap_err().to_string(),
        "/tmp/mount: path starts with /tmp, a symbolic link; use the canonical /private \
         spelling"
    );
    let outside = TreeRules {
        root: PathBuf::from(ROOT),
        trees: vec![PathBuf::from(OTHER_ROOT)],
    };
    assert_eq!(
        outside.mount_trees().unwrap_err().to_string(),
        format!("the tree {OTHER_ROOT} is not below the mount root {ROOT}")
    );
    let tree_path = TreeRules {
        root: PathBuf::from(ROOT),
        trees: vec![PathBuf::from("/Volumes/tierstore/a\nb")],
    };
    assert_eq!(
        tree_path.mount_trees().unwrap_err().to_string(),
        "/Volumes/tierstore/a\nb: path contains a control character"
    );
}
