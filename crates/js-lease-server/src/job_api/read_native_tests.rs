//! What `GetJob` shows of a native job's options (`read/view.rs`): the `unix-sockets` and
//! `local-mounts` capabilities its record holds, as `spec.native`, read over both transports by
//! the rig of `read_tests.rs`.

use std::collections::BTreeMap;

use js_jobs::{Constraints, JobSpec};
use js_proto::v1;

use super::read_tests::{Rig, clock, over_fake, queue, spec};

/// A job whose constraints hold exactly the capabilities `pairs`.
fn holding(pairs: &[(&str, &str)]) -> JobSpec {
    let capabilities: BTreeMap<String, String> = pairs
        .iter()
        .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
        .collect();
    JobSpec {
        constraints: Constraints {
            capabilities,
            ..Constraints::default()
        },
        ..spec(&[])
    }
}

/// Asserts that a job recorded with `unix-sockets`, with `local-mounts` and with both shows
/// the options of those capabilities and no others, and that a job that holds neither (it
/// holds another capability, or none) shows no `native` at all. Catches a capability read
/// into the wrong option, one dropped on its way out of the record, and an empty options
/// message shown for a job that asked for nothing.
#[tokio::test]
async fn get_job_shows_the_native_options_its_capabilities_record() {
    let clock = clock();
    let rig = Rig::over(over_fake(&clock), clock).await;
    let jobs = &rig.jobs;
    let sockets = ("unix-sockets", "true");
    let mounts = ("local-mounts", "true");
    let cases = [
        ("sockets-1", vec![sockets], Some((true, false))),
        ("mounts-1", vec![mounts], Some((false, true))),
        ("both-1", vec![mounts, sockets], Some((true, true))),
        ("other-1", vec![("xcode", "16C5032a")], None),
        ("none-1", Vec::new(), None),
    ];
    for (named, pairs, expected) in cases {
        queue(jobs, named, holding(&pairs));
        let job = rig.get_job(named).await.expect("read");
        let shown = job.spec.expect("a spec");
        let expected = expected.map(|(unix_sockets, local_mounts)| v1::NativeOptions {
            unix_sockets,
            local_mounts,
        });
        assert_eq!(shown.native, expected, "{named}");
    }
}
