//! `js-vm-overlay-init`: the guest's first program, before systemd ([`js_vm_image::overlay`]).

use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    js_vm_image::overlay::main(&args)
}
