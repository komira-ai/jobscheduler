//! `js-protoc-gen-mojo`: komira's protoc plugin `protoc-gen-mojo`, built in this workspace.
//!
//! komira's Mojo proto toolchain (`toolchains//:mojo_proto`) runs a protoc plugin that writes one
//! `<stem>.mojo` per `.proto` file. komira builds that plugin with its own Rust toolchain, which
//! cannot be this repository's `toolchains//:rust` (buildrules' toolchain, which the Cargo
//! workspace builds with): komira's Rust rules take `:rust` as a toolchain rule and buildrules'
//! as a plain dependency, and Buck2 refuses one target taken both ways. So `toolchains/BUCK`
//! gives the toolchain this program as its plugin, built by buildrules from the same library
//! komira's plugin is (`komira-proto-codegen`, at the commit the komira cell is pinned at).
//!
//! The program is what komira's `protoc-gen-mojo` does ([`respond`]): it reads a
//! `CodeGeneratorRequest` from standard input and writes the `CodeGeneratorResponse` to standard
//! output; a request that does not decode is answered with a response whose `error` names why,
//! as the plugin protocol says.

use std::io::{Read, Write};
use std::process::ExitCode;

use komira_proto_codegen::plugin::{CodeGeneratorRequest, CodeGeneratorResponse};

/// The name the program gives itself in an error.
pub const NAME: &str = "js-protoc-gen-mojo";

/// The encoded `CodeGeneratorResponse` to the encoded `CodeGeneratorRequest` `request`: the
/// Mojo of each file it asks for, or an error.
///
/// The bytes of the request are passed on whole, as komira's plugin passes them, because the
/// library reads the options prost drops from them.
#[must_use]
pub fn respond(request: &[u8]) -> Vec<u8> {
    let response = match CodeGeneratorRequest::from_stdin_bytes(request) {
        Ok(decoded) => komira_proto_codegen::respond_with_bytes(&decoded, request),
        Err(error) => CodeGeneratorResponse::with_error(format!(
            "{NAME}: failed to decode CodeGeneratorRequest: {error}"
        )),
    };
    response.to_stdout_bytes()
}

/// Reads the whole request from `input` and writes its [`respond`] to `output`.
///
/// # Errors
///
/// The error of reading `input` (nothing is written then) or of writing `output`.
pub fn run(mut input: impl Read, mut output: impl Write) -> std::io::Result<()> {
    let mut request = Vec::new();
    input.read_to_end(&mut request)?;
    output.write_all(&respond(&request))?;
    output.flush()
}

/// The exit status of a [`run`]: success, or failure with the error on standard error.
#[must_use]
pub fn exit_code(result: std::io::Result<()>) -> ExitCode {
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{NAME}: {error}");
            ExitCode::FAILURE
        }
    }
}

/// The program: [`run`] on standard input and output.
#[must_use]
pub fn main() -> ExitCode {
    exit_code(run(std::io::stdin().lock(), std::io::stdout().lock()))
}

#[cfg(test)]
mod tests;
