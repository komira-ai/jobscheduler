//! The generator's refusals, each on a small descriptor set made by hand: what it cannot
//! read, what it cannot render, and the retry-key entry that names a call or field the
//! definition lost; and the job service's own definition, which reads and renders.

use prost::Message as _;
use prost_types::field_descriptor_proto::{Label, Type};
use prost_types::method_options::IdempotencyLevel;
use prost_types::{
    DescriptorProto, FieldDescriptorProto, FileDescriptorProto, FileDescriptorSet, MessageOptions,
    MethodDescriptorProto, MethodOptions, ServiceDescriptorProto,
};

use super::generate;

/// A field `name` of `kind`; `type_name` names its enum or message, when it has one.
fn field(name: &str, number: i32, kind: Type, type_name: &str) -> FieldDescriptorProto {
    FieldDescriptorProto {
        name: Some(name.to_owned()),
        number: Some(number),
        label: Some(Label::Optional.into()),
        r#type: Some(kind.into()),
        type_name: Some(type_name.to_owned()),
        ..FieldDescriptorProto::default()
    }
}

/// A message `name` with `fields`.
fn message(name: &str, fields: Vec<FieldDescriptorProto>) -> DescriptorProto {
    DescriptorProto {
        name: Some(name.to_owned()),
        field: fields,
        ..DescriptorProto::default()
    }
}

/// A call `name` from `input` to the message `Empty`.
fn method(name: &str, input: &str) -> MethodDescriptorProto {
    MethodDescriptorProto {
        name: Some(name.to_owned()),
        input_type: Some(input.to_owned()),
        output_type: Some(".p.Empty".to_owned()),
        ..MethodDescriptorProto::default()
    }
}

/// The encoded set of one file of package `package` holding `messages`, the message
/// `Empty` and the service `Svc` with `methods`.
fn set(
    package: &str,
    methods: Vec<MethodDescriptorProto>,
    messages: Vec<DescriptorProto>,
) -> Vec<u8> {
    let mut messages = messages;
    messages.push(message("Empty", Vec::new()));
    let file = FileDescriptorProto {
        name: Some("p.proto".to_owned()),
        package: Some(package.to_owned()),
        message_type: messages,
        service: vec![ServiceDescriptorProto {
            name: Some("Svc".to_owned()),
            method: methods,
            ..ServiceDescriptorProto::default()
        }],
        ..FileDescriptorProto::default()
    };
    FileDescriptorSet { file: vec![file] }.encode_to_vec()
}

/// What `generate` says of `descriptor`, or "" when it renders.
fn refused(descriptor: &[u8]) -> String {
    generate(descriptor)
        .err()
        .map(|error| error.to_string())
        .unwrap_or_default()
}

/// One call `name` whose request is `Req` with `fields`.
fn one(name: &str, fields: Vec<FieldDescriptorProto>) -> String {
    refused(&set(
        "p",
        vec![method(name, ".p.Req")],
        vec![message("Req", fields)],
    ))
}

/// Asserts the refusals of what cannot be read: bytes that are not a descriptor set, a set
/// with no service or only a service with no call, a type that is not in the set (a request, a response, an enum), a map
/// entry without its two fields, and a call whose request streams.
#[test]
fn what_cannot_be_read_is_refused_by_name() {
    assert!(refused(&[0xff]).starts_with("the descriptor set does not decode: "));
    let empty = FileDescriptorSet {
        file: vec![FileDescriptorProto::default()],
    };
    assert_eq!(
        refused(&empty.encode_to_vec()),
        "the descriptor set must hold one service with calls, not 0"
    );
    assert_eq!(
        refused(&set("p", Vec::new(), Vec::new())),
        "the descriptor set must hold one service with calls, not 0"
    );
    assert_eq!(
        refused(&set(
            "p",
            vec![method("GetThing", ".p.Missing")],
            Vec::new()
        )),
        "the descriptor set has no type .p.Missing"
    );
    let mut lost = method("GetThing", ".p.Empty");
    lost.output_type = Some(".p.Gone".to_owned());
    assert_eq!(
        refused(&set("p", vec![lost], Vec::new())),
        "the descriptor set has no type .p.Gone"
    );
    assert_eq!(
        one("ListThings", vec![field("shade", 1, Type::Enum, ".p.Nope")]),
        "the descriptor set has no type .p.Nope"
    );
    let mut request = message(
        "Req",
        vec![field("pairs", 1, Type::Message, ".p.Req.Entry")],
    );
    let mut entry = message("Entry", vec![field("key", 1, Type::String, "")]);
    entry.options = Some(MessageOptions {
        map_entry: Some(true),
        ..MessageOptions::default()
    });
    request.nested_type = vec![entry];
    assert_eq!(
        refused(&set(
            "p",
            vec![method("ListThings", ".p.Req")],
            vec![request]
        )),
        "the descriptor set has no type Entry: a map entry without a key and a value"
    );
    let mut streaming = method("PutThings", ".p.Empty");
    streaming.client_streaming = Some(true);
    assert_eq!(
        refused(&set("p", vec![streaming], Vec::new())),
        "PutThings streams its requests; a generated command sends one request"
    );
}

/// Asserts the refusals of commands that cannot be: a name without a noun, a command on the
/// words `js` keeps for itself (the removed `join-token` and `lease` groups), two calls on one
/// command, a field whose flag is one of `js`'s own, and two fields with one flag.
#[test]
fn a_command_that_cannot_be_is_refused_by_name() {
    assert_eq!(
        one("Ping", Vec::new()),
        "Ping: its name has no noun after the verb"
    );
    assert_eq!(
        one("ListLeases", Vec::new()),
        "ListLeases: `js lease list` starts with a word js keeps for itself"
    );
    assert_eq!(
        one("ListJoinTokens", Vec::new()),
        "ListJoinTokens: `js join-token list` starts with a word js keeps for itself"
    );
    let two = set(
        "p",
        vec![
            method("ListJob", ".p.Empty"),
            method("ListJobs", ".p.Empty"),
        ],
        Vec::new(),
    );
    assert_eq!(refused(&two), "ListJobs: `js job list` is where ListJob is");
    assert_eq!(
        one(
            "ListThings",
            vec![
                field("server", 1, Type::String, ""),
                field("json", 2, Type::Bool, "")
            ]
        ),
        "ListThings: the flag --server is a flag of js itself"
    );
    let mut ports = field("ports", 1, Type::Message, ".p.Empty");
    ports.label = Some(Label::Repeated.into());
    assert_eq!(
        one(
            "ListThings",
            vec![ports, field("ports_file", 2, Type::String, "")]
        ),
        "ListThings: the flag --ports-file is the flag of two fields"
    );
}

/// Asserts that the retry-key entry fails loudly when the job service loses what it names:
/// the call `SubmitJob`, the field `spec`, the message on the way to the id (`spec` is no
/// message, or a repeated one), or a `spec.job_id` that is not a string. It catches the entry dropped without a word, which
/// would leave `js job submit` without its drawn id.
#[test]
fn the_retry_key_entry_fails_when_the_definition_loses_it() {
    let package = "jobscheduler.v1";
    let service = |methods, messages| {
        let mut file = FileDescriptorSet::decode(set(package, methods, messages).as_slice())
            .unwrap_or_default();
        file.file.iter_mut().for_each(|file| {
            file.service
                .iter_mut()
                .for_each(|s| s.name = Some("JobService".to_owned()))
        });
        refused(&file.encode_to_vec())
    };
    let empty = ".jobscheduler.v1.Empty";
    let mut get = method("GetJob", empty);
    get.output_type = Some(empty.to_owned());
    assert_eq!(
        service(vec![get], Vec::new()),
        "jobscheduler.v1.JobService.SubmitJob is not in the definition, which the generator's retry-key entry names"
    );
    let mut submit = method("SubmitJob", ".jobscheduler.v1.Req");
    submit.output_type = Some(empty.to_owned());
    let flat = message("Req", vec![field("spec", 1, Type::String, "")]);
    let lost = "jobscheduler.v1.JobService.SubmitJob has no singular string field spec.job_id, which the generator's retry-key entry names";
    assert_eq!(service(vec![submit.clone()], vec![flat]), lost);
    assert_eq!(
        service(vec![submit.clone()], vec![message("Req", Vec::new())]),
        lost
    );
    let mut repeated = field("spec", 1, Type::Message, ".jobscheduler.v1.Spec");
    repeated.label = Some(Label::Repeated.into());
    let text_id = message("Spec", vec![field("job_id", 1, Type::String, "")]);
    assert_eq!(
        service(
            vec![submit.clone()],
            vec![message("Req", vec![repeated]), text_id]
        ),
        lost
    );
    let nested = message(
        "Req",
        vec![field("spec", 1, Type::Message, ".jobscheduler.v1.Spec")],
    );
    let spec = message("Spec", vec![field("job_id", 1, Type::Uint64, "")]);
    assert_eq!(service(vec![submit], vec![nested, spec]), lost);
}

/// Asserts that each call's `idempotency_level` option is read into the table: none set,
/// `NO_SIDE_EFFECTS` and `IDEMPOTENT`, in the order of the calls.
#[test]
fn a_calls_idempotency_level_is_read_from_its_options() {
    let with = |name: &str, level: IdempotencyLevel| {
        let mut call = method(name, ".p.Empty");
        call.options = Some(MethodOptions {
            idempotency_level: Some(level.into()),
            ..MethodOptions::default()
        });
        call
    };
    let calls = vec![
        method("ListWidgets", ".p.Empty"),
        with("GetGadget", IdempotencyLevel::NoSideEffects),
        with("PutThing", IdempotencyLevel::Idempotent),
    ];
    let cli = generate(&set("p", calls, Vec::new()))
        .map(|generated| generated.cli)
        .unwrap_or_default();
    let levels: Vec<&str> = cli
        .lines()
        .filter_map(|line| line.trim().strip_prefix("idempotency: "))
        .collect();
    assert_eq!(
        levels,
        [
            "Idempotency::Unknown,",
            "Idempotency::NoSideEffects,",
            "Idempotency::Idempotent,"
        ]
    );
}

/// Asserts that a call whose request is a message of another package is refused by name:
/// the client names the messages of the service's own package only.
#[test]
fn a_message_of_another_package_is_refused() {
    let one = set("p", vec![method("GetThing", ".q.Thing")], Vec::new());
    let mut file = FileDescriptorSet::decode(one.as_slice()).unwrap_or_default();
    file.file.push(FileDescriptorProto {
        name: Some("q.proto".to_owned()),
        package: Some("q".to_owned()),
        message_type: vec![message("Thing", Vec::new())],
        ..FileDescriptorProto::default()
    });
    assert_eq!(
        refused(&file.encode_to_vec()),
        "GetThing: q.Thing is not in the service's package"
    );
}

/// Asserts that the job service's own definition (js-proto's descriptor set) reads and
/// renders: the surface holds every call of the service in the order the definition names
/// them, `SubmitJob` carries the retry key of [`super::surface::RETRY_KEYS`], both files open
/// with the header naming `jobscheduler.v1.JobService`, and the client has one method per
/// call. It fails when a call of the definition is dropped or reordered, or loses its method.
#[test]
fn the_job_service_renders_every_call() {
    let set = FileDescriptorSet::decode(js_proto::FILE_DESCRIPTOR_SET).expect("a descriptor set");
    let calls: Vec<String> = set
        .file
        .iter()
        .flat_map(|file| &file.service)
        .filter(|service| service.name() == "JobService")
        .flat_map(|service| &service.method)
        .map(|method| method.name().to_owned())
        .collect();
    assert!(!calls.is_empty(), "the job service has calls");
    let surface = super::surface::read(&set).expect("the job service reads");
    let names: Vec<&str> = surface.rpcs.iter().map(|rpc| rpc.name.as_str()).collect();
    assert_eq!(names, calls);
    let submit = surface.rpcs.iter().find(|rpc| rpc.name == "SubmitJob");
    let key = submit.and_then(|rpc| rpc.retry_key.as_ref());
    let entry = &super::surface::RETRY_KEYS[0];
    assert_eq!(
        key.map(|key| (key.field.join("."), key.flag.as_str())),
        Some((entry.field.to_owned(), entry.flag))
    );
    let generated = generate(js_proto::FILE_DESCRIPTOR_SET).expect("the job service renders");
    let header = "// Generated by js-job-surface from the descriptor set of \
                  `jobscheduler.v1.JobService`, into a build's output directory.\n";
    assert!(generated.client.starts_with(header));
    assert!(generated.cli.starts_with(header));
    let missing: Vec<&String> = calls
        .iter()
        .filter(|call| {
            let method = format!("pub async fn {}(", super::words::snake(call));
            !generated.client.contains(&method)
        })
        .collect();
    assert_eq!(
        missing,
        Vec::<&String>::new(),
        "calls without a client method"
    );
}
