//! The Mojo the gateway is generated as for the package `src/js_gateway` (design D12: the
//! generators stay in Rust and write Mojo), and the command `js-api-gateway-mojo` that writes
//! it.
//!
//! Two files are rendered from what [`crate::annotation::routes`] reads for the job service
//! and from the descriptors of its request messages:
//!
//! - [`ROUTES_FILE`]: `routes()`, the table of [`crate::ROUTES`]; `schema()`, the fields of
//!   every message the 14 requests reach (proto name, JSON name, number, kind, shape,
//!   presence), which the request decoder reads where the Rust crate asks a descriptor, as Mojo
//!   has no reflection; and `decodes()`, which tries proto3 JSON text as one of those messages
//!   with the generated Mojo type.
//! - [`CALLS_FILE`]: `ServiceCalls`, which calls the method of `JobService` that a route names
//!   with a request decoded from JSON, and writes the response as JSON.
//!
//! The command `js-api-gateway-mojo` ([`run`]) renders both from the encoded descriptor set
//! in the file its first argument names, into the directory its second names, made when it is
//! missing. The Buck2 target `mojo_routes` of this package (routes.bzl) runs it as a build
//! action over the descriptor set js-proto's target `proto_descriptors` writes, the set the
//! Rust builds read, and the Mojo package `src/js_gateway` is compiled from what it writes:
//! the two files are build outputs, rendered by every build that needs them, and nothing of
//! them is in the source tree. The command reads no environment variable and no other file, so
//! the action runs with an empty environment.

use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use heck::ToSnakeCase;
use prost_reflect::{DescriptorPool, FieldDescriptor, Kind, MessageDescriptor};

use crate::annotation::{AnnotationError, RouteSpec, Verb};

/// The service the gateway serves, whose routes the command renders.
const SERVICE: &str = "jobscheduler.v1.JobService";

/// The package whose messages the generated Mojo names: the job service's.
const PACKAGE: &str = "jobscheduler.v1";

/// The route table, in the output directory: a module of the Mojo package `js_gateway`.
pub const ROUTES_FILE: &str = "routes.mojo";

/// The call glue, in the output directory: a module of the Mojo package `js_gateway`.
pub const CALLS_FILE: &str = "calls.mojo";

/// The command line the command takes, printed when it is given another.
pub const USAGE: &str = "usage: js-api-gateway-mojo <descriptors.binpb> <out-dir>";

/// Why the command wrote no Mojo.
#[derive(Debug, thiserror::Error)]
pub enum MojoError {
    /// The command line did not name exactly a descriptor set and a directory.
    #[error("{}", USAGE)]
    Usage,
    /// The descriptor set file could not be read.
    #[error("cannot read {}: {source}", path.display())]
    Read {
        /// The file the command line named.
        path: PathBuf,
        /// What reading it answered.
        #[source]
        source: std::io::Error,
    },
    /// The bytes are not an encoded descriptor set that resolves.
    #[error("the descriptor set does not decode: {0}")]
    Decode(#[from] prost_reflect::DescriptorError),
    /// The job service's `google.api.http` options do not give the gateway's routes.
    #[error(transparent)]
    Routes(#[from] AnnotationError),
    /// A route reaches a message the generated Mojo cannot name: one that is not a top-level
    /// message of the job service's package, or one the set lacks.
    #[error("the routes do not render as Mojo: {0}")]
    Render(String),
    /// The directory or a file could not be written.
    #[error("cannot write {}: {source}", path.display())]
    Write {
        /// The directory or the file.
        path: PathBuf,
        /// What writing it answered.
        #[source]
        source: std::io::Error,
    },
}

/// Renders the route table and the call glue from the descriptor set in the first path of
/// `args` (the command line without the program's name) and writes them into the directory of
/// the second, making it when it is missing and replacing a file already there. Answers the
/// paths written, the route table first.
///
/// # Errors
///
/// [`MojoError::Usage`] when `args` holds other than two paths, [`MojoError::Read`] when the
/// set cannot be read, [`MojoError::Decode`] when it does not decode, [`MojoError::Routes`]
/// when the job service's options do not give its routes, [`MojoError::Render`] when a route
/// reaches a message the Mojo cannot name, and [`MojoError::Write`] for the directory or a
/// file; nothing is written but for the last.
pub fn run(args: impl IntoIterator<Item = OsString>) -> Result<Vec<PathBuf>, MojoError> {
    let mut args = args.into_iter();
    let (Some(descriptor), Some(out), None) = (args.next(), args.next(), args.next()) else {
        return Err(MojoError::Usage);
    };
    let descriptor = PathBuf::from(descriptor);
    let out = PathBuf::from(out);
    let bytes = std::fs::read(&descriptor).map_err(|source| MojoError::Read {
        path: descriptor,
        source,
    })?;
    let pool = DescriptorPool::decode(bytes.as_slice())?;
    let routes = crate::annotation::routes(&pool, SERVICE)?;
    let rendered = [
        (
            ROUTES_FILE,
            render_routes(&pool, SERVICE, &routes).map_err(MojoError::Render)?,
        ),
        (
            CALLS_FILE,
            render_calls(&pool, SERVICE, &routes).map_err(MojoError::Render)?,
        ),
    ];
    std::fs::create_dir_all(&out).map_err(write_failed(&out))?;
    let mut written = Vec::with_capacity(rendered.len());
    for (name, text) in rendered {
        let path = out.join(name);
        std::fs::write(&path, text).map_err(write_failed(&path))?;
        written.push(path);
    }
    Ok(written)
}

/// Runs the command line: nothing on success, a failure to standard error with exit status 1.
#[must_use]
pub fn main() -> ExitCode {
    match run(std::env::args_os().skip(1)) {
        Ok(_) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("js-api-gateway-mojo: {error}");
            ExitCode::FAILURE
        }
    }
}

/// The [`MojoError::Write`] of `path`.
fn write_failed(path: &Path) -> impl FnOnce(std::io::Error) -> MojoError + '_ {
    move |source| MojoError::Write {
        path: path.to_path_buf(),
        source,
    }
}

/// The name the generated server trait gives the method `rpc`, in snake case by `heck` as
/// tonic writes it (`GetJob` is `get_job`), as `src/codegen.rs` names it for the Rust
/// gateway.
fn method_name(rpc: &str) -> String {
    rpc.to_snake_case()
}

/// The header both files open with.
fn header(service: &str) -> String {
    format!(
        "# @generated by js-api-gateway from the descriptor set of `{service}`.\n\
         # Do not edit: the build renders this file from the `.proto` files (src/js_gateway/README.md).\n\n"
    )
}

/// The Mojo spelling of a verb in the table.
fn verb(verb: Verb) -> &'static str {
    verb.as_str()
}

/// The module of `js_proto` that holds the Mojo type of `message`: the stem of its `.proto`
/// file (`jobscheduler/v1/job.proto` is `job`).
fn module_of(message: &MessageDescriptor) -> String {
    let file = message.parent_file();
    let name = file.name();
    let base = name.rsplit('/').next().unwrap_or(name);
    base.strip_suffix(".proto").unwrap_or(base).to_owned()
}

/// The code of a field's kind in the schema: what the request decoder tells apart.
fn kind_code(kind: &Kind) -> &'static str {
    match kind {
        Kind::Bool => "FieldKind.BOOL",
        Kind::String => "FieldKind.STRING",
        Kind::Int32
        | Kind::Sint32
        | Kind::Sfixed32
        | Kind::Int64
        | Kind::Sint64
        | Kind::Sfixed64
        | Kind::Uint32
        | Kind::Fixed32
        | Kind::Uint64
        | Kind::Fixed64 => "FieldKind.INTEGER",
        Kind::Message(_) => "FieldKind.MESSAGE",
        Kind::Double | Kind::Float | Kind::Bytes | Kind::Enum(_) => "FieldKind.OTHER",
    }
}

/// A Mojo string literal for `text`, which holds no quote, backslash or control character
/// (names of the proto files do not).
fn quoted(text: &str) -> String {
    format!("\"{text}\"")
}

/// A Mojo bool.
fn boolean(value: bool) -> &'static str {
    if value { "True" } else { "False" }
}

/// The kind of what `field` holds: its own, or the value's for a map.
fn held_kind(field: &FieldDescriptor) -> Option<Kind> {
    if field.is_map() {
        field
            .kind()
            .as_message()
            .map(|entry| entry.map_entry_value_field().kind())
    } else {
        Some(field.kind())
    }
}

/// The messages the requests of `routes` reach, each with its fields, in the order the search
/// finds them (a request, then what its fields hold, in the order of the routes and of the
/// field numbers).
fn reachable(
    pool: &DescriptorPool,
    routes: &[RouteSpec],
) -> Result<Vec<MessageDescriptor>, String> {
    let mut found: Vec<MessageDescriptor> = Vec::new();
    let mut seen = BTreeSet::new();
    let mut pending: Vec<MessageDescriptor> = Vec::new();
    for route in routes {
        let request = pool
            .get_message_by_name(&route.input)
            .ok_or_else(|| format!("{}: no message {}", route.rpc, route.input))?;
        pending.push(request);
    }
    pending.reverse();
    while let Some(message) = pending.pop() {
        if !seen.insert(message.full_name().to_owned()) {
            continue;
        }
        if message.package_name() != PACKAGE || message.parent_message().is_some() {
            return Err(format!(
                "{} is not a top-level message of {PACKAGE}; the Mojo names it as a type of js_proto",
                message.full_name()
            ));
        }
        let mut fields: Vec<_> = message.fields().collect();
        fields.sort_by_key(FieldDescriptor::number);
        let mut inner = Vec::new();
        for field in &fields {
            if let Some(Kind::Message(nested)) = held_kind(field) {
                inner.push(nested);
            }
        }
        inner.reverse();
        pending.extend(inner);
        found.push(message);
    }
    Ok(found)
}

/// The text of one message's function in `schema()`: its fields by number.
fn message_function(message: &MessageDescriptor) -> String {
    let mut fields: Vec<_> = message.fields().collect();
    fields.sort_by_key(FieldDescriptor::number);
    let mut text = format!(
        "def {}() -> MessageInfo:\n    \"\"\"The fields of `{}`.\"\"\"\n    var message = MessageInfo({})\n",
        function_name(message),
        message.full_name(),
        quoted(message.full_name())
    );
    for field in fields {
        let (shape, kind, value_kind, nested) = if field.is_map() {
            let value = held_kind(&field);
            let nested = match &value {
                Some(Kind::Message(nested)) => nested.full_name().to_owned(),
                _ => String::new(),
            };
            let value_kind = value.as_ref().map_or("FieldKind.OTHER", kind_code);
            ("FieldShape.MAP", "FieldKind.OTHER", value_kind, nested)
        } else {
            let nested = match field.kind() {
                Kind::Message(nested) => nested.full_name().to_owned(),
                _ => String::new(),
            };
            let shape = if field.is_list() {
                "FieldShape.LIST"
            } else {
                "FieldShape.SINGLE"
            };
            (shape, kind_code(&field.kind()), "FieldKind.OTHER", nested)
        };
        text.push_str(&format!(
            "    message.add({}, {}, {}, {kind}, {shape}, {}, {value_kind}, {})\n",
            quoted(field.name()),
            quoted(field.json_name()),
            field.number(),
            quoted(&nested),
            boolean(field.supports_presence()),
        ));
    }
    text.push_str("    return message^\n");
    text
}

/// The name of the function of `schema()` that makes `message`.
fn function_name(message: &MessageDescriptor) -> String {
    format!("_{}", message.name().to_snake_case())
}

/// The imports of the Mojo types of `messages`, one `from js_proto.<module> import` per module
/// of `.proto` file.
fn imports(messages: &[MessageDescriptor]) -> String {
    let mut modules: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    for message in messages {
        modules
            .entry(module_of(message))
            .or_default()
            .insert(message.name().to_owned());
    }
    let mut text = String::new();
    for (module, names) in modules {
        if names.len() == 1 {
            let only = names.iter().next().map_or("", String::as_str);
            text.push_str(&format!("from js_proto.{module} import {only}\n"));
            continue;
        }
        text.push_str(&format!("from js_proto.{module} import (\n"));
        for name in names {
            text.push_str(&format!("    {name},\n"));
        }
        text.push_str(")\n");
    }
    text
}

/// The text of `routes.mojo` for the routes of `service` (a full name) over `pool`.
///
/// # Errors
///
/// A request reaches a message that is not a top-level message of `jobscheduler.v1`, whose Mojo
/// type the generated code could not name.
pub(crate) fn render_routes(
    pool: &DescriptorPool,
    service: &str,
    routes: &[RouteSpec],
) -> Result<String, String> {
    let messages = reachable(pool, routes)?;
    let mut text = header(service);
    text.push_str("from proto_codec import decode_json\n");
    text.push_str(&imports(&messages));
    text.push_str("\nfrom .table import FieldKind, FieldShape, MessageInfo, Route\n\n\n");
    text.push_str(&format!(
        "def routes() -> List[Route]:\n    \"\"\"The routes of `{service}`, one per annotated method, in the order of the\n    definition.\"\"\"\n    var table = List[Route]()\n"
    ));
    for route in routes {
        text.push_str(&format!(
            "    table.append(\n        Route(\n            verb={},\n            template={},\n            rpc={},\n            body={},\n            status={},\n            input={},\n            output={},\n        )\n    )\n",
            quoted(verb(route.verb)),
            quoted(&route.template),
            quoted(&route.rpc),
            boolean(route.body),
            route.status,
            quoted(&route.input),
            quoted(&route.output)
        ));
    }
    text.push_str("    return table^\n\n\n");
    text.push_str(&format!(
        "def schema() -> List[MessageInfo]:\n    \"\"\"The messages the requests of `{service}` reach, with their fields, requests first.\"\"\"\n    var table = List[MessageInfo]()\n"
    ));
    for message in &messages {
        text.push_str(&format!("    table.append({}())\n", function_name(message)));
    }
    text.push_str("    return table^\n\n\n");
    for message in &messages {
        text.push_str(&message_function(message));
        text.push_str("\n\n");
    }
    text.push_str(
        "def decodes(message: String, text: String) -> Bool:\n    \"\"\"Whether `text`, proto3 JSON, decodes as the message `message` (a full name from\n    `schema()`), as its generated type reads it; false for a name that is not one.\"\"\"\n    try:\n",
    );
    for message in &messages {
        text.push_str(&format!(
            "        if message == {}:\n            _ = decode_json[{}](text)\n            return True\n",
            quoted(message.full_name()),
            message.name()
        ));
    }
    text.push_str("    except e:\n        _ = e\n        return False\n    return False\n");
    Ok(text)
}

/// The text of `calls.mojo` for the routes of `service` over `pool`.
///
/// # Errors
///
/// A route's request or response is not a message of `pool`.
pub(crate) fn render_calls(
    pool: &DescriptorPool,
    service: &str,
    routes: &[RouteSpec],
) -> Result<String, String> {
    let mut named = Vec::new();
    for route in routes {
        for name in [&route.input, &route.output] {
            named.push(
                pool.get_message_by_name(name)
                    .ok_or_else(|| format!("{}: no message {name}", route.rpc))?,
            );
        }
    }
    let mut text = header(service);
    text.push_str(concat!(
        "from std.memory import ArcPointer\n\n",
        "from clock import Clock\n",
        "from js_job_service.caller import Caller\n",
        "from js_job_service.service import JobService\n",
        "from js_job_service.status import CallStatus\n",
        "from js_job_service.submit import Admission\n",
        "from js_jobs import IdSource\n",
        "from js_state import Store\n",
        "from proto_codec import Serializable, decode_json, encode_json\n",
    ));
    text.push_str(&imports(&named));
    text.push_str("\nfrom .rpc import RpcCalls\n\n\n");
    text.push_str(concat!(
        "def _decode[T: Serializable](text: String) raises CallStatus -> T:\n",
        "    \"\"\"The request message `text` holds; INTERNAL when it does not decode, which the\n",
        "    gateway's own decoding has ruled out.\"\"\"\n",
        "    try:\n",
        "        return decode_json[T](text)\n",
        "    except e:\n",
        "        _ = e\n",
        "        raise CallStatus.internal(String(\"request-conversion\"))\n\n\n",
        "def _encode[T: Serializable](message: T) raises CallStatus -> String:\n",
        "    \"\"\"The response message as proto3 JSON; INTERNAL when it does not write.\"\"\"\n",
        "    try:\n",
        "        return encode_json(message)\n",
        "    except e:\n",
        "        _ = e\n",
        "        raise CallStatus.internal(String(\"response-conversion\"))\n\n\n",
    ));
    text.push_str(&format!(
        "struct ServiceCalls[S: Store, I: IdSource, A: Admission, K: Clock](RpcCalls):\n    \"\"\"The methods of `{service}` of a `JobService`, called by route.\"\"\"\n\n    var service: ArcPointer[JobService[Self.S, Self.I, Self.A, Self.K]]\n    \"\"\"The service the calls reach.\"\"\"\n\n    def __init__(out self, service: ArcPointer[JobService[Self.S, Self.I, Self.A, Self.K]]):\n        \"\"\"Calls over `service`.\"\"\"\n        self.service = service\n\n    def call(mut self, caller: Optional[Caller], rpc: String, request: String) raises CallStatus -> String:\n        \"\"\"Calls the method `rpc` as `caller` with the request message `request` (proto3\n        JSON) and answers its response as proto3 JSON; UNIMPLEMENTED for a name that is\n        no route's.\"\"\"\n"
    ));
    for route in routes {
        let input = last(&route.input);
        text.push_str(&format!(
            "        if rpc == {}:\n            var message = _decode[{input}](request)\n            var reply = self.service[].{}(caller, message)\n            return _encode(reply)\n",
            quoted(&route.rpc),
            method_name(&route.rpc)
        ));
    }
    text.push_str("        raise CallStatus.unimplemented()\n");
    Ok(text)
}

/// The last component of a full name.
fn last(full_name: &str) -> &str {
    full_name.rsplit('.').next().unwrap_or(full_name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::annotation::routes;
    use crate::codegen;

    /// The pool of the job service.
    fn pool() -> DescriptorPool {
        DescriptorPool::decode(js_proto::FILE_DESCRIPTOR_SET).expect("the descriptor set decodes")
    }

    /// Asserts that the command, given the job service's descriptor set and a directory that
    /// does not exist yet, writes into it exactly the two files, `routes.mojo` the text
    /// `render_routes` gives and `calls.mojo` the text `render_calls` gives, byte for byte, and
    /// answers their paths, the route table first. Catches a command that swaps the two, writes
    /// another rendering or leaves a file out: the Mojo package is compiled from what it writes.
    #[test]
    fn the_command_writes_what_the_generator_renders() {
        let dir = js_testkit::dir::TestDir::under(std::env::temp_dir(), "js-api-gateway-mojo");
        let set = dir.path().join("descriptors.binpb");
        std::fs::write(&set, js_proto::FILE_DESCRIPTOR_SET).expect("the descriptor set");
        let out = dir.path().join("js_gateway");
        let written = run([OsString::from(&set), OsString::from(&out)]).expect("written");
        assert_eq!(written, [out.join(ROUTES_FILE), out.join(CALLS_FILE)]);
        let pool = pool();
        let routes = routes(&pool, SERVICE).expect("the options pass");
        let read = |name: &str| std::fs::read_to_string(out.join(name)).expect("a file");
        assert_eq!(
            (read(ROUTES_FILE), read(CALLS_FILE)),
            (
                render_routes(&pool, SERVICE, &routes).expect("the routes render"),
                render_calls(&pool, SERVICE, &routes).expect("the calls render")
            )
        );
    }

    /// Asserts that the route table renders a row of each route of `ROUTES`, the table the Rust
    /// gateway serves, with its template and its method: the Mojo serves the routes the Rust
    /// crate does. Catches a generator that drops, reorders the fields of or misnames a route.
    #[test]
    fn the_route_table_holds_every_route_of_the_rust_gateway() {
        let pool = pool();
        let routes = routes(&pool, SERVICE).expect("the options pass");
        let text = render_routes(&pool, SERVICE, &routes).expect("the routes render");
        for route in crate::ROUTES {
            let row = format!(
                "template={},\n            rpc={},",
                quoted(route.template),
                quoted(route.rpc.name())
            );
            assert!(text.contains(&row), "{row}");
        }
    }

    /// Asserts what the schema holds of the requests: each route's request first and in the
    /// routes' order, the messages a request reaches after it, every message once, a map field
    /// by its value, and an optional field marked as having presence.
    #[test]
    fn the_schema_holds_every_message_the_requests_reach() {
        let pool = pool();
        let routes = routes(&pool, SERVICE).expect("the options pass");
        let messages = reachable(&pool, &routes).expect("the requests reach top-level messages");
        let names: Vec<&str> = messages.iter().map(MessageDescriptor::full_name).collect();
        let requests: Vec<&str> = routes.iter().map(|route| route.input.as_str()).collect();
        let first: Vec<&str> = names
            .iter()
            .copied()
            .filter(|name| requests.contains(name))
            .collect();
        assert_eq!(first, requests);
        assert!(names.contains(&"jobscheduler.v1.JobSpec"), "{names:?}");
        let unique: BTreeSet<&&str> = names.iter().collect();
        assert_eq!(unique.len(), names.len());
        let text = render_routes(&pool, SERVICE, &routes).expect("the routes render");
        assert!(
            text.contains(
                "message.add(\"labels\", \"labels\", 2, FieldKind.OTHER, FieldShape.MAP, \"\", FieldKind.STRING, False)"
            ),
            "{text}"
        );
        assert!(
            text.contains(
                "message.add(\"queued_after_ms\", \"queuedAfterMs\", 3, FieldKind.INTEGER, FieldShape.SINGLE, \"\", FieldKind.OTHER, True)"
            ),
            "{text}"
        );
    }

    /// Asserts that a request that reaches a message outside the job service's package, or a
    /// route whose message the pool lacks, is refused with the message named.
    #[test]
    fn a_message_the_mojo_cannot_name_is_refused() {
        let pool = pool();
        let mut routes = routes(&pool, SERVICE).expect("the options pass");
        routes[0].input = "jobscheduler.v1.NoSuchRequest".to_owned();
        let refused = render_routes(&pool, SERVICE, &routes).expect_err("a missing request");
        assert_eq!(
            refused,
            "SubmitJob: no message jobscheduler.v1.NoSuchRequest"
        );
        let refused = render_calls(&pool, SERVICE, &routes).expect_err("a missing request");
        assert_eq!(
            refused,
            "SubmitJob: no message jobscheduler.v1.NoSuchRequest"
        );
        routes[0].input = "google.api.HttpRule".to_owned();
        let refused = render_routes(&pool, SERVICE, &routes).expect_err("another package");
        assert!(
            refused
                .starts_with("google.api.HttpRule is not a top-level message of jobscheduler.v1"),
            "{refused}"
        );
    }

    /// Asserts that a request that is a message nested in another (here the entry message of
    /// `JobSpec`'s `labels` map) is refused with its name, as the Mojo names only top-level
    /// messages as types of js_proto.
    #[test]
    fn a_nested_message_is_refused() {
        let pool = pool();
        let mut routes = routes(&pool, SERVICE).expect("the options pass");
        routes[0].input = "jobscheduler.v1.JobSpec.LabelsEntry".to_owned();
        let refused = render_routes(&pool, SERVICE, &routes).expect_err("a nested message");
        assert_eq!(
            refused,
            "jobscheduler.v1.JobSpec.LabelsEntry is not a top-level message of jobscheduler.v1; the Mojo names it as a type of js_proto"
        );
    }

    /// Asserts the imports of messages of two `.proto` files, one each: a module with one name
    /// is imported on one line, without parentheses.
    #[test]
    fn a_module_with_one_message_is_imported_on_one_line() {
        let pool = pool();
        let messages: Vec<MessageDescriptor> =
            ["jobscheduler.v1.ListJobsRequest", "jobscheduler.v1.JobSpec"]
                .iter()
                .map(|name| {
                    pool.get_message_by_name(name)
                        .expect("the message is in the pool")
                })
                .collect();
        assert_eq!(
            imports(&messages),
            "from js_proto.job import JobSpec\nfrom js_proto.service import ListJobsRequest\n"
        );
    }

    /// Asserts the schema row of a map field whose value is a message: the shape is a map, and
    /// the value's kind and full name are given. The job service has no such field, so the
    /// message is made here.
    #[test]
    fn a_map_of_messages_names_its_value_message() {
        use prost_types::{
            DescriptorProto, FieldDescriptorProto, FileDescriptorProto, MessageOptions,
            field_descriptor_proto::{Label, Type},
        };
        let field = |name: &str, number: i32, label: Label, kind: Type, type_name: &str| {
            FieldDescriptorProto {
                name: Some(name.to_owned()),
                json_name: Some(name.to_owned()),
                number: Some(number),
                label: Some(label as i32),
                r#type: Some(kind as i32),
                type_name: (!type_name.is_empty()).then(|| type_name.to_owned()),
                ..FieldDescriptorProto::default()
            }
        };
        let entry = DescriptorProto {
            name: Some("InnersEntry".to_owned()),
            field: vec![
                field("key", 1, Label::Optional, Type::String, ""),
                field(
                    "value",
                    2,
                    Label::Optional,
                    Type::Message,
                    ".jobscheduler.v1.Inner",
                ),
            ],
            options: Some(MessageOptions {
                map_entry: Some(true),
                ..MessageOptions::default()
            }),
            ..DescriptorProto::default()
        };
        let holder = DescriptorProto {
            name: Some("Holder".to_owned()),
            field: vec![field(
                "inners",
                1,
                Label::Repeated,
                Type::Message,
                ".jobscheduler.v1.Holder.InnersEntry",
            )],
            nested_type: vec![entry],
            ..DescriptorProto::default()
        };
        let inner = DescriptorProto {
            name: Some("Inner".to_owned()),
            field: vec![field("name", 1, Label::Optional, Type::String, "")],
            ..DescriptorProto::default()
        };
        let file = FileDescriptorProto {
            name: Some("jobscheduler/v1/maps.proto".to_owned()),
            package: Some(PACKAGE.to_owned()),
            syntax: Some("proto3".to_owned()),
            message_type: vec![holder, inner],
            ..FileDescriptorProto::default()
        };
        let mut pool = DescriptorPool::new();
        pool.add_file_descriptor_proto(file)
            .expect("the made file is a valid descriptor");
        let holder = pool
            .get_message_by_name("jobscheduler.v1.Holder")
            .expect("the made message is in the pool");
        assert_eq!(
            message_function(&holder),
            "def _holder() -> MessageInfo:\n    \"\"\"The fields of `jobscheduler.v1.Holder`.\"\"\"\n    var message = MessageInfo(\"jobscheduler.v1.Holder\")\n    message.add(\"inners\", \"inners\", 1, FieldKind.OTHER, FieldShape.MAP, \"jobscheduler.v1.Inner\", FieldKind.MESSAGE, False)\n    return message^\n"
        );
    }

    /// Asserts how a method and a message are named in the call glue: the method in snake
    /// case, the message by its own name, each route one arm in the order of the table.
    #[test]
    fn the_call_glue_has_one_arm_per_route() {
        let pool = pool();
        let routes = routes(&pool, SERVICE).expect("the options pass");
        let text = render_calls(&pool, SERVICE, &routes).expect("the calls render");
        for route in &routes {
            let arm = format!(
                "        if rpc == \"{}\":\n            var message = _decode[{}](request)\n            var reply = self.service[].{}(caller, message)\n",
                route.rpc,
                last(&route.input),
                codegen::method_name(&route.rpc)
            );
            assert!(text.contains(&arm), "{arm}");
        }
        assert!(text.ends_with("        raise CallStatus.unimplemented()\n"));
        let mut by_name = BTreeMap::new();
        for route in &routes {
            by_name.insert(route.rpc.as_str(), route.template.as_str());
        }
        assert_eq!(by_name.len(), routes.len());
    }
}
