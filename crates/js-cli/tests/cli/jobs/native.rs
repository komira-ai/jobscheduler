//! The native options flags of `js job submit`, against the in-memory job server of
//! `fake_jobs`: what the request's spec holds when each flag is given and when none is.

use js_proto::v1::{NativeOptions, SubmitJobRequest};

use super::{call, js, only};
use crate::fake_jobs::Fake;
use crate::support::Scratch;

/// Submits a job with the flags `given` after its id and command, and answers its spec's
/// native options.
fn submitted(name: &str, given: &[&str]) -> Option<NativeOptions> {
    let scratch = Scratch::new(name);
    let fake = Fake::new();
    let mut args = vec![
        "job",
        "submit",
        "--id",
        "native-1",
        "--spec.command",
        "/bin/run",
    ];
    args.extend_from_slice(given);
    let got = js(&scratch, fake.dialer(), &args);
    assert_eq!((got.code, got.err.as_str()), (0, ""));
    let (path, request) = only::<SubmitJobRequest>(&fake);
    assert_eq!(path, call("SubmitJob"));
    request.spec.unwrap().native
}

/// Asserts that `--spec.native.unix-sockets` and `--spec.native.local-mounts` each set their
/// own option and no other, that both together set both, and that a submit with neither flag
/// sends no `native`. It catches a flag wired to the other option, and a submit that sends an
/// empty options message no flag asked for.
#[test]
fn the_native_flags_fill_their_own_option_of_the_spec() {
    let sockets = ["--spec.native.unix-sockets", "true"];
    let mounts = ["--spec.native.local-mounts", "true"];
    let on = |unix_sockets, local_mounts| {
        Some(NativeOptions {
            unix_sockets,
            local_mounts,
        })
    };
    assert_eq!(submitted("jobs_native_sockets", &sockets), on(true, false));
    assert_eq!(submitted("jobs_native_mounts", &mounts), on(false, true));
    let both = [sockets, mounts].concat();
    assert_eq!(submitted("jobs_native_both", &both), on(true, true));
    assert_eq!(submitted("jobs_native_none", &[]), None);
}
