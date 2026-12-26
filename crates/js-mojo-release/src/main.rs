//! The `js-mojo-release` program: forwards to the library.

fn main() -> std::process::ExitCode {
    js_mojo_release::main(std::env::args_os().collect())
}
