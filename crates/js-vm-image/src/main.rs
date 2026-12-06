//! `js-vm-image`: the build actions and the test of the Linux VM guest image ([`js_vm_image::cli`]).

use std::process::ExitCode;

fn main() -> ExitCode {
    js_vm_image::cli::main(std::env::args_os())
}
