//! The command `js-proto-descriptors` (`src/descriptors.rs`): what it writes, read back with
//! prost-reflect, holds the job service as counted here by hand (files, services, methods with
//! their HTTP verbs, messages, fields, enums, enum values, extensions), its comments and its
//! options; two runs with an empty environment write the same bytes; and a command line
//! naming no file, or two, or a file that cannot be written, writes nothing and says why.
//!
//! The counts are the ones a reader of `descriptors.binpb` outside Rust must find too.

use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicU32, Ordering};

use js_proto::FILE_DESCRIPTOR_SET;
use js_proto::descriptors::{self, DumpError};
use prost::Message;
use prost_reflect::{DescriptorPool, MethodDescriptor, Value};
use prost_types::FileDescriptorSet;

/// The package of the job service.
const PACKAGE: &str = "jobscheduler.v1";

/// Every file of the set, the imported ones included, by name in sorted order.
const FILES: &[&str] = &[
    "buildrules/mcp/options.proto",
    "google/api/annotations.proto",
    "google/api/http.proto",
    "google/protobuf/descriptor.proto",
    "jobscheduler/v1/fleet.proto",
    "jobscheduler/v1/job.proto",
    "jobscheduler/v1/service.proto",
    "jobscheduler/v1/usage.proto",
];

/// The methods of `JobService` in the order `service.proto` declares them, each with the
/// verb of its `google.api.http` option: GET for a read, POST for a call that changes state.
const METHODS: [(&str, &str); 14] = [
    ("SubmitJob", "POST"),
    ("GetJob", "GET"),
    ("ListJobs", "GET"),
    ("CancelJob", "POST"),
    ("GetResult", "GET"),
    ("GetLogs", "GET"),
    ("ListHosts", "GET"),
    ("CordonHost", "POST"),
    ("UncordonHost", "POST"),
    ("ClearHostTaint", "POST"),
    ("RetireHost", "POST"),
    ("ListPools", "GET"),
    ("ListProviders", "GET"),
    ("GetUsage", "GET"),
];

/// What one file of package `jobscheduler.v1` declares, nested declarations included.
#[derive(Debug, PartialEq, Eq)]
struct Counts {
    /// The messages written in the file, without the entry messages of map fields.
    messages: usize,
    /// The entry messages the compiler makes, one for each map field.
    map_entries: usize,
    /// The fields of `messages` (an entry message's two fields are not counted).
    fields: usize,
    /// The enums.
    enums: usize,
    /// The values of `enums`.
    enum_values: usize,
    /// The extensions (custom options) the file declares.
    extensions: usize,
}

/// The counts of each file of package `jobscheduler.v1`, written by hand from the `.proto`
/// files, by file name in sorted order.
const PACKAGE_COUNTS: [(&str, Counts); 4] = [
    (
        "jobscheduler/v1/fleet.proto",
        Counts {
            messages: 13,
            map_entries: 2,
            fields: 78,
            enums: 4,
            enum_values: 16,
            extensions: 0,
        },
    ),
    (
        "jobscheduler/v1/job.proto",
        Counts {
            messages: 23,
            map_entries: 2,
            fields: 134,
            enums: 16,
            enum_values: 80,
            extensions: 0,
        },
    ),
    (
        "jobscheduler/v1/service.proto",
        Counts {
            messages: 29,
            map_entries: 1,
            fields: 59,
            enums: 1,
            enum_values: 3,
            extensions: 1,
        },
    ),
    (
        "jobscheduler/v1/usage.proto",
        Counts {
            messages: 7,
            map_entries: 0,
            fields: 44,
            enums: 3,
            enum_values: 13,
            extensions: 0,
        },
    ),
];

/// A directory of its own under the test target's scratch directory, removed when dropped.
struct Scratch(PathBuf);

impl Scratch {
    fn new(name: &str) -> Self {
        static COUNTER: AtomicU32 = AtomicU32::new(0);
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        let path = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(format!(
            "js-proto-descriptors-{name}-{}-{n}",
            std::process::id()
        ));
        if path.exists() {
            std::fs::remove_dir_all(&path).expect("remove an old scratch directory");
        }
        std::fs::create_dir_all(&path).expect("make the scratch directory");
        Self(path)
    }

    fn join(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// Runs the command with `args` and an empty environment. The one variable passed on is the
/// coverage run's `LLVM_PROFILE_FILE`, read by the instrumented binary's runtime and not by
/// the command, so that the run counts toward the crate's coverage.
fn dump(args: &[&OsStr]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_js-proto-descriptors"))
        .env_clear()
        .envs(std::env::var_os("LLVM_PROFILE_FILE").map(|profile| ("LLVM_PROFILE_FILE", profile)))
        .args(args)
        .output()
        .expect("the command starts")
}

/// Runs the command to write `path` and answers the bytes it wrote.
fn dumped(path: &Path) -> Vec<u8> {
    let output = dump(&[path.as_os_str()]);
    assert_eq!(
        (
            output.status.code(),
            output.stdout.as_slice(),
            output.stderr.as_slice()
        ),
        (Some(0), &b""[..], &b""[..]),
        "a run with one path succeeds and prints nothing"
    );
    std::fs::read(path).expect("the command wrote the file")
}

/// The verb of the `google.api.http` option `method` carries: "GET" or "POST", or what the
/// option holds instead.
fn verb(pool: &DescriptorPool, method: &MethodDescriptor) -> String {
    let http = pool
        .get_extension_by_name("google.api.http")
        .expect("the set holds google.api.http");
    let options = method.options();
    assert!(
        options.has_extension(&http),
        "{} carries no google.api.http option",
        method.name()
    );
    let rule = options.get_extension(&http);
    let rule = rule.as_message().expect("the option is a HttpRule");
    let verbs: Vec<String> = ["get", "put", "post", "delete", "patch", "custom"]
        .into_iter()
        .filter(|name| rule.has_field_by_name(name))
        .map(str::to_uppercase)
        .collect();
    verbs.join("+")
}

/// The counts of `file` of the decoded set.
fn counts(pool: &DescriptorPool, file: &str) -> Counts {
    let file = pool.get_file_by_name(file).expect("the file is in the set");
    let mut counts = Counts {
        messages: 0,
        map_entries: 0,
        fields: 0,
        enums: 0,
        enum_values: 0,
        extensions: file.extensions().len(),
    };
    let mut pending: Vec<_> = file.messages().collect();
    for e in file.enums() {
        counts.enums += 1;
        counts.enum_values += e.values().len();
    }
    while let Some(message) = pending.pop() {
        if message.is_map_entry() {
            counts.map_entries += 1;
        } else {
            counts.messages += 1;
            counts.fields += message.fields().len();
        }
        for e in message.child_enums() {
            counts.enums += 1;
            counts.enum_values += e.values().len();
        }
        counts.extensions += message.child_extensions().len();
        pending.extend(message.child_messages());
    }
    counts
}

/// Asserts that what the command writes holds the files, the one service, its methods in order
/// with their verbs (8 GET reads, 6 POST writes), and the counts of each file of the package,
/// all as listed by hand above: a method, message, field, enum, value or extension added to the
/// `.proto` files without the lists changing fails it.
#[test]
fn counts_of_job_service() {
    let scratch = Scratch::new("counts");
    let bytes = dumped(&scratch.join("descriptors.binpb"));
    let pool = DescriptorPool::decode(bytes.as_slice()).expect("the written set decodes");

    let mut files: Vec<String> = pool.files().map(|file| file.name().to_owned()).collect();
    files.sort_unstable();
    assert_eq!(files, FILES);

    let services: Vec<String> = pool
        .services()
        .map(|service| service.full_name().to_owned())
        .collect();
    assert_eq!(services, ["jobscheduler.v1.JobService"]);

    let service = pool
        .get_service_by_name("jobscheduler.v1.JobService")
        .expect("the service is in the set");
    let methods: Vec<(String, String)> = service
        .methods()
        .map(|method| (method.name().to_owned(), verb(&pool, &method)))
        .collect();
    let listed: Vec<(String, String)> = METHODS
        .iter()
        .map(|(name, http)| ((*name).to_owned(), (*http).to_owned()))
        .collect();
    assert_eq!(methods, listed);
    let reads = METHODS.iter().filter(|(_, http)| *http == "GET").count();
    let writes = METHODS.iter().filter(|(_, http)| *http == "POST").count();
    assert_eq!((METHODS.len(), reads, writes), (14, 8, 6));

    let mut package: Vec<String> = pool
        .files()
        .filter(|file| file.package_name() == PACKAGE)
        .map(|file| file.name().to_owned())
        .collect();
    package.sort_unstable();
    let listed: Vec<&str> = PACKAGE_COUNTS.iter().map(|(file, _)| *file).collect();
    assert_eq!(package, listed);
    for (file, expected) in &PACKAGE_COUNTS {
        assert_eq!(&counts(&pool, file), expected, "{file}");
    }
    let total = |count: fn(&Counts) -> usize| -> usize {
        PACKAGE_COUNTS.iter().map(|(_, c)| count(c)).sum()
    };
    assert_eq!(
        [
            total(|c| c.messages),
            total(|c| c.map_entries),
            total(|c| c.fields),
            total(|c| c.enums),
            total(|c| c.enum_values),
            total(|c| c.extensions),
        ],
        [72, 5, 315, 24, 112, 1]
    );
}

/// Asserts that the written set keeps the comments of the `.proto` files (source info) and the
/// custom options: the leading comment of `JobService`, a location with comments in each file
/// of the package, and SubmitJob's `jobscheduler.v1.http_success_status` of 201.
#[test]
fn dump_keeps_comments_and_custom_options() {
    let scratch = Scratch::new("source-info");
    let bytes = dumped(&scratch.join("descriptors.binpb"));

    let set = FileDescriptorSet::decode(bytes.as_slice()).expect("the written set decodes");
    let mut commented: Vec<&str> = set
        .file
        .iter()
        .filter(|file| file.package() == PACKAGE)
        .filter(|file| {
            file.source_code_info.as_ref().is_some_and(|info| {
                info.location
                    .iter()
                    .any(|location| !location.leading_comments().is_empty())
            })
        })
        .map(|file| file.name())
        .collect();
    commented.sort_unstable();
    let package: Vec<&str> = PACKAGE_COUNTS.iter().map(|(file, _)| *file).collect();
    assert_eq!(commented, package);

    let service_proto = set
        .file
        .iter()
        .find(|file| file.name() == "jobscheduler/v1/service.proto")
        .expect("service.proto is in the set");
    // Field 6 of FileDescriptorProto is `service`; `[6, 0]` is the first service.
    let service_comment = service_proto
        .source_code_info
        .as_ref()
        .and_then(|info| {
            info.location
                .iter()
                .find(|location| location.path == [6, 0])
        })
        .map(|location| location.leading_comments());
    assert_eq!(service_comment, Some(" The job service.\n"));

    let pool = DescriptorPool::decode(bytes.as_slice()).expect("the written set decodes");
    let status = pool
        .get_extension_by_name("jobscheduler.v1.http_success_status")
        .expect("the set holds http_success_status");
    let statuses: Vec<(String, u32)> = pool
        .get_service_by_name("jobscheduler.v1.JobService")
        .expect("the service is in the set")
        .methods()
        .filter(|method| method.options().has_extension(&status))
        .map(|method| {
            let value = method.options().get_extension(&status).into_owned();
            let Value::U32(code) = &value else {
                panic!("{}: http_success_status is {value:?}", method.name());
            };
            (method.name().to_owned(), *code)
        })
        .collect();
    assert_eq!(statuses, [("SubmitJob".to_owned(), 201)]);
}

/// Asserts that two runs of the command, each with an empty environment and its own output
/// file, write the same bytes, and that they are `FILE_DESCRIPTOR_SET` exactly.
#[test]
fn dump_is_byte_stable_two_runs() {
    let scratch = Scratch::new("stable");
    let first = dumped(&scratch.join("first.binpb"));
    let second = dumped(&scratch.join("second.binpb"));
    assert_eq!(first, second);
    assert_eq!(first, FILE_DESCRIPTOR_SET);
}

/// Asserts that a run over an existing file replaces it whole, even a longer one.
#[test]
fn dump_replaces_an_existing_file() {
    let scratch = Scratch::new("replace");
    let path = scratch.join("descriptors.binpb");
    std::fs::write(&path, vec![0xff; FILE_DESCRIPTOR_SET.len() + 100]).expect("write the old file");
    assert_eq!(dumped(&path), FILE_DESCRIPTOR_SET);
}

/// Asserts that a command line naming no file, or two, exits 1 with the usage line on standard
/// error and writes nothing.
#[test]
fn dump_refuses_no_path_and_two_paths() {
    let scratch = Scratch::new("usage");
    let first = scratch.join("first.binpb");
    let second = scratch.join("second.binpb");
    for args in [vec![], vec![first.as_os_str(), second.as_os_str()]] {
        let output = dump(&args);
        assert_eq!(
            (
                output.status.code(),
                String::from_utf8_lossy(&output.stdout).into_owned(),
                String::from_utf8_lossy(&output.stderr).into_owned()
            ),
            (
                Some(1),
                String::new(),
                "js-proto-descriptors: usage: js-proto-descriptors <out.binpb>\n".to_owned()
            ),
            "{args:?}"
        );
    }
    assert_eq!((first.exists(), second.exists()), (false, false));
}

/// Asserts that a path in a directory that does not exist exits 1, names the path and the
/// error on standard error, and writes nothing.
#[test]
fn dump_names_the_file_it_cannot_write() {
    let scratch = Scratch::new("unwritable");
    let path = scratch.join("missing").join("descriptors.binpb");
    let output = dump(&[path.as_os_str()]);
    assert_eq!(
        (
            output.status.code(),
            String::from_utf8_lossy(&output.stderr).into_owned()
        ),
        (
            Some(1),
            format!(
                "js-proto-descriptors: cannot write {}: No such file or directory (os error 2)\n",
                path.display()
            )
        )
    );
    assert!(!path.exists());
}

/// Asserts the library's answers: the path written, [`DumpError::Usage`] for no path and for
/// two, and [`DumpError::Write`] with the path for a file that cannot be written.
#[test]
fn run_answers_the_path_or_why_not() {
    let scratch = Scratch::new("run");
    let path = scratch.join("descriptors.binpb");
    let written = descriptors::run([OsString::from(&path)]).expect("one path is written");
    assert_eq!(written, path);
    assert_eq!(std::fs::read(&path).expect("read it"), FILE_DESCRIPTOR_SET);

    for args in [vec![], vec![OsString::from("a"), OsString::from("b")]] {
        let error = descriptors::run(args).expect_err("no path, or two, is refused");
        assert!(matches!(error, DumpError::Usage), "{error:?}");
        assert_eq!(error.to_string(), descriptors::USAGE);
    }

    let missing = scratch.join("missing").join("descriptors.binpb");
    let error = descriptors::run([OsString::from(&missing)]).expect_err("the write fails");
    let DumpError::Write { path, source } = &error else {
        panic!("{error:?}");
    };
    assert_eq!(
        (path, source.kind()),
        (&missing, std::io::ErrorKind::NotFound)
    );
    assert_eq!(
        error.to_string(),
        format!(
            "cannot write {}: No such file or directory (os error 2)",
            missing.display()
        )
    );
}
