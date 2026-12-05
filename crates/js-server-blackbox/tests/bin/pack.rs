//! The packer: a build action of the `blackbox_test` targets (BUCK) that writes a gzip'd tarball
//! of a release again as a Debian package the blackbox runner unpacks
//! ([`js_server_blackbox::repack`]).
//!
//! `js-server-blackbox-pack TARBALL STRIP PREFIX PACKAGE OUT`: the package `PACKAGE` of the
//! tarball `TARBALL`, its entries under `PREFIX` with their first `STRIP` path parts dropped,
//! written to `OUT`. It is a `[[bin]]` (Cargo.toml), not shipped.

use std::process::ExitCode;

/// What a run with another command line says.
const USAGE: &str =
    "js-server-blackbox-pack: usage: js-server-blackbox-pack TARBALL STRIP PREFIX PACKAGE OUT";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [tarball, strip, prefix, package, out] = args.as_slice() else {
        eprintln!("{USAGE}");
        return ExitCode::from(2);
    };
    let Ok(strip) = strip.parse::<usize>() else {
        eprintln!("{USAGE}: STRIP is a count, not {strip:?}");
        return ExitCode::from(2);
    };
    let written = std::fs::read(tarball)
        .map_err(|e| format!("read {tarball}: {e}"))
        .and_then(|bytes| js_server_blackbox::repack(&bytes, strip, prefix, package))
        .and_then(|deb| std::fs::write(out, deb).map_err(|e| format!("write {out}: {e}")));
    match written {
        Ok(()) => ExitCode::SUCCESS,
        Err(why) => {
            eprintln!("js-server-blackbox-pack: {why}");
            ExitCode::FAILURE
        }
    }
}
