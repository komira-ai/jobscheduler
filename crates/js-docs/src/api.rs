//! `js-docs-api --descriptors FILE --pages DIR --docs FILE --allow FILE` holds the API pages of the site to the job service's
//! descriptor set, the one the site's reference is written from (`//crates/js-proto:proto_descriptors`):
//!
//! - every method of every service of the set has its page, `<Service>/<Method>.md` under `--pages` (the directory
//!   `protodoc pages` wrote, `:docs_api`), or a reason in `[api.excluded]` of `--docs` (docs.toml), keyed `<Service>/<Method>`;
//! - the allow file `--allow`, the elements protodoc may show with no comment (a full name a line; `#` lines and blank lines
//!   skipped), names only elements of the set that still have no comment, each once, in byte order. So the file only shrinks:
//!   an element given its comment leaves the file in the same change, and protodoc refuses an element with no comment that the
//!   file does not list (`undocumented-new`).
//!
//! An element is documented when its leading comment, else its trailing one, holds text, as protodoc reads them. The full name of
//! an enum value is its enum's scope and its own name (protobuf's scoping: a sibling of its enum).
//!
//! It prints one line for each fault, to stderr, and exits 1 when there is one, 0 when there is none, and 2 on bad usage or a
//! file it cannot read or decode.

use std::collections::{BTreeMap, BTreeSet};
use std::io::Write;
use std::path::Path;
use std::process::ExitCode;

use prost::Message;
use prost_types::source_code_info::Location;
use prost_types::{DescriptorProto, EnumDescriptorProto, FileDescriptorSet};

/// The usage line, printed with exit status 2.
const USAGE: &str = "usage: js-docs-api --descriptors FILE --pages DIR --docs FILE --allow FILE";

// The field numbers of descriptor.proto that a source location's path is made of.
/// `FileDescriptorProto.message_type`.
const FILE_MESSAGE: i32 = 4;
/// `FileDescriptorProto.enum_type`.
const FILE_ENUM: i32 = 5;
/// `FileDescriptorProto.service`.
const FILE_SERVICE: i32 = 6;
/// `FileDescriptorProto.extension`.
const FILE_EXTENSION: i32 = 7;
/// `DescriptorProto.field`.
const MESSAGE_FIELD: i32 = 2;
/// `DescriptorProto.nested_type`.
const MESSAGE_NESTED: i32 = 3;
/// `DescriptorProto.enum_type`.
const MESSAGE_ENUM: i32 = 4;
/// `DescriptorProto.extension`.
const MESSAGE_EXTENSION: i32 = 6;
/// `EnumDescriptorProto.value`.
const ENUM_VALUE: i32 = 2;
/// `ServiceDescriptorProto.method`.
const SERVICE_METHOD: i32 = 2;

/// Every element of `set` by its full name (without a leading dot), and whether it is documented.
#[must_use]
pub fn elements(set: &FileDescriptorSet) -> BTreeMap<String, bool> {
    let mut found = BTreeMap::new();
    for file in &set.file {
        let comments: BTreeMap<&[i32], bool> = file
            .source_code_info
            .iter()
            .flat_map(|info| &info.location)
            .map(|location| (location.path.as_slice(), documented(location)))
            .collect();
        let mut walk = Walk {
            comments: &comments,
            found: &mut found,
        };
        let package = file.package();
        for (at, message) in (0..).zip(&file.message_type) {
            walk.message(package, &[FILE_MESSAGE, at], message);
        }
        for (at, enumeration) in (0..).zip(&file.enum_type) {
            walk.enumeration(package, &[FILE_ENUM, at], enumeration);
        }
        for (at, field) in (0..).zip(&file.extension) {
            walk.add(package, field.name(), &[FILE_EXTENSION, at]);
        }
        for (at, service) in (0..).zip(&file.service) {
            let path = [FILE_SERVICE, at];
            let name = walk.add(package, service.name(), &path);
            for (at, method) in (0..).zip(&service.method) {
                walk.add(
                    &name,
                    method.name(),
                    &[FILE_SERVICE, path[1], SERVICE_METHOD, at],
                );
            }
        }
    }
    found
}

/// Whether a location holds a comment with text: its leading one, else its trailing one.
fn documented(location: &Location) -> bool {
    let comment = location
        .leading_comments
        .as_deref()
        .filter(|text| !text.trim().is_empty())
        .or(location.trailing_comments.as_deref());
    comment.is_some_and(|text| !text.trim().is_empty())
}

/// The walk of one file's elements into the map of all of them.
struct Walk<'a> {
    comments: &'a BTreeMap<&'a [i32], bool>,
    found: &'a mut BTreeMap<String, bool>,
}

impl Walk<'_> {
    /// Adds the element `name` in `scope`, at `path`, and gives its full name.
    fn add(&mut self, scope: &str, name: &str, path: &[i32]) -> String {
        let full = match scope.is_empty() {
            true => name.to_owned(),
            false => format!("{scope}.{name}"),
        };
        let documented = self.comments.get(path).copied().unwrap_or(false);
        self.found.insert(full.clone(), documented);
        full
    }

    fn message(&mut self, scope: &str, path: &[i32], message: &DescriptorProto) {
        let name = self.add(scope, message.name(), path);
        let at = |kind: i32, index: i32| [path, &[kind, index]].concat();
        for (index, field) in (0..).zip(&message.field) {
            self.add(&name, field.name(), &at(MESSAGE_FIELD, index));
        }
        for (index, field) in (0..).zip(&message.extension) {
            self.add(&name, field.name(), &at(MESSAGE_EXTENSION, index));
        }
        for (index, nested) in (0..).zip(&message.nested_type) {
            self.message(&name, &at(MESSAGE_NESTED, index), nested);
        }
        for (index, enumeration) in (0..).zip(&message.enum_type) {
            self.enumeration(&name, &at(MESSAGE_ENUM, index), enumeration);
        }
    }

    fn enumeration(&mut self, scope: &str, path: &[i32], enumeration: &EnumDescriptorProto) {
        self.add(scope, enumeration.name(), path);
        for (index, value) in (0..).zip(&enumeration.value) {
            self.add(scope, value.name(), &[path, &[ENUM_VALUE, index]].concat());
        }
    }
}

/// The methods of `set` with neither a page under `pages` nor a key in `excluded`, one line each.
#[must_use]
pub fn missing_pages(
    set: &FileDescriptorSet,
    pages: &Path,
    excluded: &BTreeSet<String>,
) -> Vec<String> {
    let mut faults = Vec::new();
    for file in &set.file {
        for service in &file.service {
            for method in &service.method {
                let key = format!("{}/{}", service.name(), method.name());
                let page = pages.join(format!("{key}.md"));
                if !page.is_file() && !excluded.contains(&key) {
                    faults.push(format!(
                        "{key}: no page {} and no reason in [api.excluded]",
                        page.display()
                    ));
                }
            }
        }
    }
    faults
}

/// The faults of the allow file `text` against `elements` (see the module docs), one line each.
#[must_use]
pub fn allow_faults(text: &str, elements: &BTreeMap<String, bool>) -> Vec<String> {
    let mut faults = Vec::new();
    let mut last: Option<&str> = None;
    for (at, line) in text.lines().enumerate() {
        let name = line.trim();
        if name.is_empty() || name.starts_with('#') {
            continue;
        }
        let number = at + 1;
        match elements.get(name) {
            None => faults.push(format!(
                "line {number}: {name} is no element of the descriptor set"
            )),
            Some(true) => faults.push(format!(
                "line {number}: {name} has a comment now: take its line out"
            )),
            Some(false) => {}
        }
        if last.is_some_and(|last| last >= name) {
            faults.push(format!(
                "line {number}: {name} is not after the line before it: the file is in byte order, each name once"
            ));
        }
        last = Some(name);
    }
    faults
}

/// The keys of `[api.excluded]` of the docs.toml `text`.
///
/// # Errors
///
/// The parser's message when `text` is not TOML.
pub fn excluded(text: &str) -> Result<BTreeSet<String>, String> {
    let table: toml::Table = text.parse().map_err(|e: toml::de::Error| e.to_string())?;
    let keys = table
        .get("api")
        .and_then(|api| api.get("excluded"))
        .and_then(toml::Value::as_table)
        .map(|excluded| excluded.keys().cloned().collect());
    Ok(keys.unwrap_or_default())
}

/// `js-docs-api` with the process's arguments and stderr (see the module docs).
#[must_use]
pub fn api_main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    ExitCode::from(api_run(&args, &mut std::io::stderr()))
}

/// The run of `js-docs-api` on `args` (without the program's name), its lines written to `err`: the exit status.
pub fn api_run(args: &[String], err: &mut dyn Write) -> u8 {
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let [
        "--descriptors",
        descriptors,
        "--pages",
        pages,
        "--docs",
        docs,
        "--allow",
        allow,
    ] = args.as_slice()
    else {
        let _ = writeln!(err, "{USAGE}");
        return 2;
    };
    let read = |path: &str| std::fs::read(path).map_err(|e| format!("{path}: cannot read it: {e}"));
    let text = |path: &str| read(path).map(|bytes| String::from_utf8_lossy(&bytes).into_owned());
    let inputs = read(descriptors)
        .and_then(|bytes| {
            FileDescriptorSet::decode(bytes.as_slice())
                .map_err(|e| format!("{descriptors}: not a descriptor set: {e}"))
        })
        .and_then(|set| {
            Ok((
                set,
                excluded(&text(docs)?).map_err(|e| format!("{docs}: {e}"))?,
            ))
        })
        .and_then(|(set, excluded)| Ok((set, excluded, text(allow)?)));
    let (set, excluded, allow_text) = match inputs {
        Ok(inputs) => inputs,
        Err(why) => {
            let _ = writeln!(err, "{why}");
            return 2;
        }
    };
    let mut faults = missing_pages(&set, Path::new(pages), &excluded);
    faults.extend(
        allow_faults(&allow_text, &elements(&set))
            .into_iter()
            .map(|fault| format!("{allow}: {fault}")),
    );
    for fault in &faults {
        let _ = writeln!(err, "{fault}");
    }
    u8::from(!faults.is_empty())
}
