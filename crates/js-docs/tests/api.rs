//! The check of the API pages and the allow file (`js-docs-api`, `js_docs::api`) on descriptor sets written in code, and on
//! the job service's own set and allow file.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::process::Command;

use js_docs::api::{allow_faults, api_run, elements, excluded, missing_pages};
use prost::Message;
use prost_types::source_code_info::Location;
use prost_types::{
    DescriptorProto, EnumDescriptorProto, EnumValueDescriptorProto, FieldDescriptorProto,
    FileDescriptorProto, FileDescriptorSet, MethodDescriptorProto, ServiceDescriptorProto,
    SourceCodeInfo,
};

/// A scratch directory of its own for the test `name`, empty.
fn scratch(name: &str) -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
        .join("api")
        .join(name);
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("make the scratch directory");
    dir
}

fn named<T: Default>(make: impl FnOnce(&mut T, String), name: &str) -> T {
    let mut item = T::default();
    make(&mut item, name.to_owned());
    item
}

fn field(name: &str) -> FieldDescriptorProto {
    named(|f: &mut FieldDescriptorProto, n| f.name = Some(n), name)
}

fn value(name: &str) -> EnumValueDescriptorProto {
    named(|v: &mut EnumValueDescriptorProto, n| v.name = Some(n), name)
}

fn method(name: &str) -> MethodDescriptorProto {
    named(|m: &mut MethodDescriptorProto, n| m.name = Some(n), name)
}

/// A location at `path` with these comments.
fn at(path: &[i32], leading: Option<&str>, trailing: Option<&str>) -> Location {
    Location {
        path: path.to_vec(),
        leading_comments: leading.map(str::to_owned),
        trailing_comments: trailing.map(str::to_owned),
        ..Location::default()
    }
}

/// The set of the tests: `demo.proto` of package `demo.v1`, its elements documented in each way a comment can be given or
/// missed, and `bare.proto`, of no package and no source info.
fn set() -> FileDescriptorSet {
    let demo = FileDescriptorProto {
        name: Some("demo.proto".to_owned()),
        package: Some("demo.v1".to_owned()),
        message_type: vec![DescriptorProto {
            name: Some("Req".to_owned()),
            field: vec![field("id"), field("note")],
            extension: vec![field("ext")],
            nested_type: vec![DescriptorProto {
                name: Some("Inner".to_owned()),
                field: vec![field("x")],
                ..DescriptorProto::default()
            }],
            enum_type: vec![EnumDescriptorProto {
                name: Some("Kind".to_owned()),
                value: vec![value("KIND_A")],
                ..EnumDescriptorProto::default()
            }],
            ..DescriptorProto::default()
        }],
        enum_type: vec![EnumDescriptorProto {
            name: Some("Color".to_owned()),
            value: vec![value("COLOR_RED"), value("COLOR_BLUE")],
            ..EnumDescriptorProto::default()
        }],
        extension: vec![field("opt")],
        service: vec![ServiceDescriptorProto {
            name: Some("Svc".to_owned()),
            method: vec![method("Get"), method("Put")],
            ..ServiceDescriptorProto::default()
        }],
        source_code_info: Some(SourceCodeInfo {
            location: vec![
                at(&[4, 0], Some(" The request.\n"), None),
                at(&[4, 0, 2, 0], None, Some(" The id.\n")),
                at(&[4, 0, 2, 1], Some("  \n"), None),
                at(&[4, 0, 6, 0], Some(" \n"), Some(" An extension.\n")),
                at(&[4, 0, 3, 0], Some(" Nested.\n"), None),
                at(&[4, 0, 3, 0, 2, 0], None, None),
                at(&[4, 0, 4, 0], Some(" A kind.\n"), None),
                at(&[4, 0, 4, 0, 2, 0], Some(" The kind A.\n"), None),
                at(&[5, 0], Some(" A colour.\n"), None),
                at(&[5, 0, 2, 0], Some(" Red.\n"), None),
                at(&[7, 0], Some(" An option.\n"), None),
                at(&[6, 0], Some(" The service.\n"), None),
                at(&[6, 0, 2, 0], Some(" Gets.\n"), None),
            ],
        }),
        ..FileDescriptorProto::default()
    };
    let bare = FileDescriptorProto {
        name: Some("bare.proto".to_owned()),
        message_type: vec![DescriptorProto {
            name: Some("Loose".to_owned()),
            ..DescriptorProto::default()
        }],
        ..FileDescriptorProto::default()
    };
    FileDescriptorSet {
        file: vec![demo, bare],
    }
}

/// Asserts every element of the set by its full name and whether it is documented: a leading comment, a trailing one alone,
/// a trailing one after a blank leading one, and blank or missing comments; an enum value scoped as a sibling of its enum; a
/// file of no package and no source info. Catches an element missed by the walk, or a comment read from another element.
#[test]
fn every_element_is_found_with_whether_it_is_documented() {
    let found = elements(&set());
    let expected: BTreeMap<String, bool> = [
        ("demo.v1.Req", true),
        ("demo.v1.Req.id", true),
        ("demo.v1.Req.note", false),
        ("demo.v1.Req.ext", true),
        ("demo.v1.Req.Inner", true),
        ("demo.v1.Req.Inner.x", false),
        ("demo.v1.Req.Kind", true),
        ("demo.v1.Req.KIND_A", true),
        ("demo.v1.Color", true),
        ("demo.v1.COLOR_RED", true),
        ("demo.v1.COLOR_BLUE", false),
        ("demo.v1.opt", true),
        ("demo.v1.Svc", true),
        ("demo.v1.Svc.Get", true),
        ("demo.v1.Svc.Put", false),
        ("Loose", false),
    ]
    .into_iter()
    .map(|(name, documented)| (name.to_owned(), documented))
    .collect();
    assert_eq!(found, expected);
}

/// Writes an empty page for each of `methods` under `dir`, as `protodoc pages` names them.
fn pages(dir: &Path, methods: &[&str]) {
    for method in methods {
        let page = dir.join(format!("{method}.md"));
        std::fs::create_dir_all(page.parent().expect("a parent")).expect("make its directory");
        std::fs::write(page, "# page\n").expect("write the page");
    }
}

/// Asserts that every method of every service of a set has its page or a reason: with a page for each method nothing is
/// missing; a method with no page is named with the page it lacks; a key of `[api.excluded]` stands for the page; and the job
/// service's own set, given a page for each of its methods but one, names that one alone. Catches a site whose reference
/// leaves a method out unsaid.
#[test]
fn every_method_has_a_page_or_a_reason() {
    let dir = scratch("pages");
    pages(&dir, &["Svc/Get", "Svc/Put"]);
    assert_eq!(
        missing_pages(&set(), &dir, &BTreeSet::new()),
        Vec::<String>::new()
    );
    let some = scratch("some-pages");
    pages(&some, &["Svc/Get"]);
    let missing = vec![format!(
        "Svc/Put: no page {} and no reason in [api.excluded]",
        some.join("Svc/Put.md").display()
    )];
    assert_eq!(missing_pages(&set(), &some, &BTreeSet::new()), missing);
    let reason = BTreeSet::from(["Svc/Put".to_owned()]);
    assert_eq!(missing_pages(&set(), &some, &reason), Vec::<String>::new());

    let service =
        FileDescriptorSet::decode(js_proto::FILE_DESCRIPTOR_SET).expect("the job service's set");
    let methods: Vec<String> = service
        .file
        .iter()
        .flat_map(|file| &file.service)
        .flat_map(|service| {
            service
                .method
                .iter()
                .map(|method| format!("{}/{}", service.name(), method.name()))
        })
        .collect();
    assert!(
        methods.contains(&"JobService/SubmitJob".to_owned()),
        "{methods:?}"
    );
    let all = scratch("job-service");
    let written: Vec<&str> = methods
        .iter()
        .map(String::as_str)
        .filter(|m| *m != "JobService/GetJob")
        .collect();
    pages(&all, &written);
    let missing = vec![format!(
        "JobService/GetJob: no page {} and no reason in [api.excluded]",
        all.join("JobService/GetJob.md").display()
    )];
    assert_eq!(missing_pages(&service, &all, &BTreeSet::new()), missing);
}

/// Asserts that the allow file only shrinks: a line of an element with no comment passes; a line of an element that has a
/// comment now is refused until it is taken out; a name that is no element, a line out of byte order and a name given twice
/// are refused; comment and blank lines are skipped. And the job service's own allow file names only elements of its set
/// that have no comment, in order. Catches an allow file that keeps an element after its comment was written.
#[test]
fn allowlist_only_shrinks() {
    let found = elements(&set());
    let good = "# The elements with no comment.\n\ndemo.v1.COLOR_BLUE\ndemo.v1.Req.note\n";
    assert_eq!(allow_faults(good, &found), Vec::<String>::new());
    let documented = "demo.v1.COLOR_BLUE\ndemo.v1.Req.id\n";
    assert_eq!(
        allow_faults(documented, &found),
        ["line 2: demo.v1.Req.id has a comment now: take its line out"]
    );
    let faults = allow_faults(
        "demo.v1.Req.note\ndemo.v1.COLOR_BLUE\ndemo.v1.COLOR_BLUE\ndemo.v1.Gone\n",
        &found,
    );
    assert_eq!(
        faults,
        [
            "line 2: demo.v1.COLOR_BLUE is not after the line before it: the file is in byte order, each name once",
            "line 3: demo.v1.COLOR_BLUE is not after the line before it: the file is in byte order, each name once",
            "line 4: demo.v1.Gone is no element of the descriptor set",
        ]
    );

    let service =
        FileDescriptorSet::decode(js_proto::FILE_DESCRIPTOR_SET).expect("the job service's set");
    let file = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../docs/api-undocumented.txt");
    let text = std::fs::read_to_string(file).expect("the allow file");
    assert_eq!(
        allow_faults(&text, &elements(&service)),
        Vec::<String>::new()
    );
}

/// Asserts that the keys of `[api.excluded]` are read from docs.toml, none when there is no `[api]` or no table, and that a
/// file that is not TOML is refused.
#[test]
fn the_excluded_methods_are_read_from_docs_toml() {
    let toml = "name = \"x\"\n[api]\ncli = \"js\"\n[api.excluded]\n\"Svc/Put\" = \"A reason of some length.\"\n";
    assert_eq!(excluded(toml), Ok(BTreeSet::from(["Svc/Put".to_owned()])));
    assert_eq!(excluded("[api]\ncli = \"js\"\n"), Ok(BTreeSet::new()));
    assert_eq!(excluded("name = \"x\"\n"), Ok(BTreeSet::new()));
    assert!(excluded("[api\n").is_err());
}

/// The run of `js-docs-api` with `args`: its status and what it wrote to stderr.
fn run(args: &[&str]) -> (u8, String) {
    let args: Vec<String> = args.iter().map(|arg| (*arg).to_owned()).collect();
    let mut err = Vec::new();
    let status = api_run(&args, &mut err);
    (status, String::from_utf8(err).expect("utf-8"))
}

/// Asserts a whole run: exit 0 and nothing printed when the pages and the allow file pass, exit 1 with each fault on a line
/// (a missing page, then the allow file's faults, each after its path) when they do not.
#[test]
fn a_run_prints_each_fault_and_exits_1() {
    let dir = scratch("run");
    let descriptors = dir.join("set.binpb");
    std::fs::write(&descriptors, set().encode_to_vec()).expect("write the set");
    let docs = dir.join("docs.toml");
    std::fs::write(
        &docs,
        "[api.excluded]\n\"Svc/Put\" = \"A reason of some length.\"\n",
    )
    .expect("write docs.toml");
    let allow = dir.join("allow.txt");
    std::fs::write(&allow, "demo.v1.COLOR_BLUE\n").expect("write the allow file");
    let pages_dir = dir.join("pages");
    pages(&pages_dir, &["Svc/Get"]);
    let path = |p: &Path| p.to_str().expect("utf-8").to_owned();
    let (d, p, t, a) = (
        path(&descriptors),
        path(&pages_dir),
        path(&docs),
        path(&allow),
    );
    let args = [
        "--descriptors",
        &d,
        "--pages",
        &p,
        "--docs",
        &t,
        "--allow",
        &a,
    ];
    assert_eq!(run(&args), (0, String::new()));

    std::fs::write(&docs, "name = \"x\"\n").expect("write docs.toml");
    std::fs::write(&allow, "demo.v1.Req.id\n").expect("write the allow file");
    let expected = format!(
        "Svc/Put: no page {} and no reason in [api.excluded]\n{a}: line 1: demo.v1.Req.id has a comment now: take its line out\n",
        pages_dir.join("Svc/Put.md").display()
    );
    assert_eq!(run(&args), (1, expected));
}

/// Asserts the runs that exit 2 and the line each prints: bad usage, and a descriptor set, a docs.toml or an allow file that
/// cannot be read, a set that does not decode, and a docs.toml that is not TOML.
#[test]
fn a_run_with_bad_usage_or_inputs_exits_2() {
    let dir = scratch("inputs");
    let good_set = dir.join("set.binpb");
    std::fs::write(&good_set, set().encode_to_vec()).expect("write the set");
    let bad_set = dir.join("bad.binpb");
    std::fs::write(&bad_set, [0xff]).expect("write bytes that are no set");
    let docs = dir.join("docs.toml");
    std::fs::write(&docs, "name = \"x\"\n").expect("write docs.toml");
    let bad_docs = dir.join("bad.toml");
    std::fs::write(&bad_docs, "[api\n").expect("write it");
    let missing = dir.join("missing");
    let s = |p: &Path| p.to_str().expect("utf-8").to_owned();
    let (good, bad, d, bd, m) = (
        s(&good_set),
        s(&bad_set),
        s(&docs),
        s(&bad_docs),
        s(&missing),
    );
    let usage =
        "usage: js-docs-api --descriptors FILE --pages DIR --docs FILE --allow FILE\n".to_owned();
    assert_eq!(run(&[]), (2, usage.clone()));
    assert_eq!(
        run(&[
            "--pages",
            &d,
            "--descriptors",
            &good,
            "--docs",
            &d,
            "--allow",
            &d
        ]),
        (2, usage)
    );
    let runs = [
        (
            [m.as_str(), d.as_str(), d.as_str()],
            format!("{m}: cannot read it: "),
        ),
        (
            [bad.as_str(), d.as_str(), d.as_str()],
            format!("{bad}: not a descriptor set: "),
        ),
        (
            [good.as_str(), m.as_str(), d.as_str()],
            format!("{m}: cannot read it: "),
        ),
        ([good.as_str(), bd.as_str(), d.as_str()], format!("{bd}: ")),
        (
            [good.as_str(), d.as_str(), m.as_str()],
            format!("{m}: cannot read it: "),
        ),
    ];
    for ([set, docs, allow], start) in runs {
        let (status, err) = run(&[
            "--descriptors",
            set,
            "--pages",
            &d,
            "--docs",
            docs,
            "--allow",
            allow,
        ]);
        assert_eq!(status, 2, "{err}");
        assert!(err.starts_with(&start), "{err}");
    }
}

/// Asserts that the binary forwards its arguments and its status: with no argument it prints its usage and exits 2.
#[test]
fn the_binary_forwards_its_arguments_and_status() {
    let exe = env!("CARGO_BIN_EXE_js-docs-api");
    let out = Command::new(exe).output().expect("run js-docs-api");
    assert_eq!(out.status.code(), Some(2));
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        "usage: js-docs-api --descriptors FILE --pages DIR --docs FILE --allow FILE\n"
    );
}
