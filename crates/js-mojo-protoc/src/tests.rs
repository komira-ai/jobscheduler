//! The plugin's answers: the Mojo module of a file it is asked for, the error of bytes that are no
//! request, and what reading and writing failures do.

use prost::Message as _;
use prost_types::compiler::{CodeGeneratorRequest, CodeGeneratorResponse};
use prost_types::field_descriptor_proto::{Label, Type};
use prost_types::{DescriptorProto, FieldDescriptorProto, FileDescriptorProto};

use super::{exit_code, respond, run};

/// A request for `p/thing.proto`, package `p`, which holds `message Thing { string name = 1; }`,
/// with the options komira's Mojo proto rules pass for messages only.
fn request() -> Vec<u8> {
    let file = FileDescriptorProto {
        name: Some("p/thing.proto".to_owned()),
        package: Some("p".to_owned()),
        syntax: Some("proto3".to_owned()),
        message_type: vec![DescriptorProto {
            name: Some("Thing".to_owned()),
            field: vec![FieldDescriptorProto {
                name: Some("name".to_owned()),
                json_name: Some("name".to_owned()),
                number: Some(1),
                label: Some(Label::Optional.into()),
                r#type: Some(Type::String.into()),
                ..FieldDescriptorProto::default()
            }],
            ..DescriptorProto::default()
        }],
        ..FileDescriptorProto::default()
    };
    CodeGeneratorRequest {
        file_to_generate: vec!["p/thing.proto".to_owned()],
        parameter: Some("package_prefix=things,messages_only=true".to_owned()),
        proto_file: vec![file],
        ..CodeGeneratorRequest::default()
    }
    .encode_to_vec()
}

/// The decoded response to `request`.
fn answer(request: &[u8]) -> CodeGeneratorResponse {
    CodeGeneratorResponse::decode(respond(request).as_slice()).unwrap_or_default()
}

/// Asserts that a request for one file is answered with that file's module, `thing.mojo`, which
/// holds its message as a Mojo struct, and no error. It catches a plugin that answers nothing or
/// names the module after something other than the file's stem.
#[test]
fn a_request_is_answered_with_the_module_of_its_file() {
    let response = answer(&request());
    assert_eq!(response.error, None);
    let names: Vec<&str> = response.file.iter().map(|file| file.name()).collect();
    assert_eq!(names, ["thing.mojo"]);
    let content = response
        .file
        .first()
        .map(|file| file.content())
        .unwrap_or_default();
    assert!(content.contains("struct Thing("), "{content}");
}

/// Asserts that bytes that are no request are answered with a response that holds no file and
/// an error naming this program and what failed. It catches a plugin that answers garbage with
/// an empty, successful response, which protoc would take as "nothing to write".
#[test]
fn bytes_that_are_no_request_are_answered_with_an_error() {
    let response = answer(&[0xff]);
    assert!(response.file.is_empty());
    let error = response.error.unwrap_or_default();
    assert!(
        error.starts_with("js-protoc-gen-mojo: failed to decode CodeGeneratorRequest: "),
        "{error}"
    );
}

/// A reader or a writer that fails.
struct Broken;

impl std::io::Read for Broken {
    fn read(&mut self, _: &mut [u8]) -> std::io::Result<usize> {
        Err(std::io::Error::other("the input is gone"))
    }
}

impl std::io::Write for Broken {
    fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
        Err(std::io::Error::other("the output is gone"))
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Asserts that `run` writes exactly the response to what it read, that an input it cannot read
/// writes nothing and fails with the reader's error, and that an output it cannot write fails
/// with the writer's error; and the exit status of each.
#[test]
fn run_writes_the_response_or_fails_with_the_io_error() {
    let mut output = Vec::new();
    let done = run(request().as_slice(), &mut output);
    assert_eq!(done.as_ref().map_err(ToString::to_string), Ok(&()));
    assert_eq!(output, respond(&request()));
    assert_eq!(exit_code(done), std::process::ExitCode::SUCCESS);

    let mut untouched = Vec::new();
    let unread = run(Broken, &mut untouched);
    assert_eq!(
        unread.as_ref().map_err(ToString::to_string),
        Err("the input is gone".to_owned())
    );
    assert!(untouched.is_empty());
    assert_eq!(exit_code(unread), std::process::ExitCode::FAILURE);

    let unwritten = run(request().as_slice(), Broken);
    assert_eq!(
        unwritten.map_err(|error| error.to_string()),
        Err("the output is gone".to_owned())
    );
}
