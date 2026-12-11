//! `release desired` and the VM payload package: when `SHA256SUMS` lists it, the stable index of
//! `amd64` must list it at that digest, and the outputs gain `set-vm-payload` and
//! `vm-payload-targets`.

use super::*;

const PAYLOAD: &str = "4444444444444444444444444444444444444444444444444444444444444444";

/// `SHA256SUMS` of 1.2.3 that lists the VM payload `.deb` too.
fn sums_with_payload() -> String {
    format!("{}{PAYLOAD}  js-vm-payload_1.2.3_amd64.deb\n", sums())
}

/// A stanza of the `amd64` index for the VM payload `.deb` at `sha256`.
fn payload_stanza(sha256: &str) -> String {
    format!(
        "Package: js-vm-payload\nVersion: 1.2.3\nFilename: pool/jobscheduler/js-vm-payload_1.2.3_amd64.deb\nSize: 10\nSHA256: {sha256}\n"
    )
}

/// The stand-ins for a release whose sums list the VM payload `.deb` and whose `amd64` index
/// holds `payload` after js-agent's stanzas.
fn with_payload(dir: &TestDir, payload: &str) -> DesiredArgs {
    let gh = gh(dir, &release_cases(dir, &sums_with_payload()));
    let amd64 = format!(
        "{}\n{payload}",
        packages("pool/jobscheduler/js-agent_1.2.3_amd64.deb", AMD64)
    );
    let arm64 = packages("pool/jobscheduler/js-agent_1.2.3_arm64.deb", ARM64);
    let curl = curl(dir, &Index::Text(&amd64), &Index::Text(&arm64));
    args(dir, gh, curl)
}

/// The `vm-payload-targets` value for 1.2.3 at `PAYLOAD`, written out: one `linux-x86_64`
/// platform with one `apt` entry whose manifest has no hook command, `run`, `params` or
/// `healthUrl`.
fn payload_golden() -> String {
    format!(
        "{{\"linux-x86_64\":{{\"entries\":[{{\"digest\":\"{PAYLOAD}\",\"installer\":\"apt\",\"manifest\":{{\"hook\":{{\"cleanupRetries\":3,\"timeoutSecs\":{{\"cleanup\":\"120\",\"cutover\":\"300\",\"prepare\":\"300\",\"rollback\":\"300\",\"verify\":\"300\"}},\"verifyDeadlineSecs\":\"600\"}},\"installerBounds\":{{\"activateSecs\":\"300\",\"removeSecs\":\"300\",\"stageSecs\":\"600\"}},\"minHostkeeper\":\"0.1.225\",\"package\":\"js-vm-payload\"}},\"packageVersion\":\"1.2.3\",\"repository\":\"komira-stable\"}}]}}}}"
    )
}

/// Asserts a release whose sums list the VM payload `.deb` and whose stable index lists it at
/// that digest: the outputs are js-agent's, then `set-vm-payload=true` and the exact targets of
/// the payload; the printed text says the stable suite lists it; and `curl` read each index once
/// (the `amd64` one is not downloaded again for the payload).
#[test]
fn a_vm_payload_the_stable_suite_lists_is_set_with_its_targets() {
    let _serial = serial();
    let dir = scratch("desired-payload");
    let args = with_payload(&dir, &payload_stanza(PAYLOAD));
    let printed = run(&args).expect("the run passes");
    let lines = format!(
        "set=true\npackage-version=1.2.3\ntargets={}\nset-vm-payload=true\nvm-payload-targets={}\n",
        golden(),
        payload_golden()
    );
    assert_eq!(
        std::fs::read_to_string(dir.join("out")).expect("output"),
        lines
    );
    assert_eq!(
        printed,
        format!(
            "release v1.2.3: the stable suite lists js-agent 1.2.3 for each of 2 architectures, each with the digest SHA256SUMS lists\nthe stable suite lists js-vm-payload 1.2.3 for amd64 with the digest SHA256SUMS lists\n{}",
            lines.trim_end()
        )
    );
    assert_eq!(log(&dir, "curl.log").lines().count(), 2);
}

/// Asserts that sums listing the payload while the stable index does not is refused whole, with
/// the message a js-agent `.deb` that is not promoted gets, and that nothing is written.
#[test]
fn a_vm_payload_the_stable_suite_does_not_list_is_refused() {
    let _serial = serial();
    let dir = scratch("desired-payload-missing");
    let args = with_payload(&dir, "");
    assert_eq!(
        refused(run(&args)),
        [
            "the stable suite lists no js-vm-payload_1.2.3_amd64.deb: the release is not promoted there"
        ]
    );
    assert!(!dir.join("out").exists());
}

/// Asserts that a stable index listing the payload at another digest than the sums is refused,
/// naming both digests.
#[test]
fn a_vm_payload_at_another_digest_than_the_sums_is_refused() {
    let _serial = serial();
    let dir = scratch("desired-payload-digest");
    let args = with_payload(&dir, &payload_stanza(OTHER));
    assert_eq!(
        refused(run(&args)),
        [format!(
            "the stable suite lists js-vm-payload_1.2.3_amd64.deb with sha256 {OTHER}, but SHA256SUMS lists {PAYLOAD}"
        )]
    );
    assert!(!dir.join("out").exists());
}

/// Asserts that a stable stanza of the payload without a `SHA256` field is refused.
#[test]
fn a_vm_payload_stanza_without_a_sha256_field_is_refused() {
    let _serial = serial();
    let dir = scratch("desired-payload-nofield");
    let stanza =
        "Package: js-vm-payload\nFilename: pool/jobscheduler/js-vm-payload_1.2.3_amd64.deb\n";
    let args = with_payload(&dir, stanza);
    assert_eq!(
        refused(run(&args)),
        ["the stable suite lists js-vm-payload_1.2.3_amd64.deb with no SHA256 field"]
    );
}

/// Asserts the VM payload's manifest as a whole, written out: the built-in hook (no command, so
/// no drain or resume), the bounds as strings, no `run`, `params` or `healthUrl`, and the
/// verify deadline covering `verify` plus `rollback`.
#[test]
fn the_vm_payload_manifest_is_the_built_in_hook_alone() {
    let _serial = serial();
    let manifest = manifest::vm_payload_manifest();
    let golden: Value = serde_json::from_str(&payload_golden()).expect("golden");
    assert_eq!(golden["linux-x86_64"]["entries"][0]["manifest"], manifest);
    assert_eq!(manifest::vm_payload_targets("1.2.3", PAYLOAD), golden);
    for key in ["run", "params", "healthUrl"] {
        assert!(manifest.get(key).is_none(), "{key}");
    }
    for key in ["command", "drain", "resume"] {
        assert!(manifest["hook"].get(key).is_none(), "{key}");
    }
    const {
        assert!(
            manifest::VM_PAYLOAD_VERIFY_DEADLINE_SECS
                >= manifest::VM_PAYLOAD_VERIFY_SECS + manifest::VM_PAYLOAD_ROLLBACK_SECS
        );
        assert!(manifest::VM_PAYLOAD_PREPARE_SECS > 0);
        assert!(manifest::VM_PAYLOAD_CUTOVER_SECS > 0);
        assert!(manifest::VM_PAYLOAD_VERIFY_SECS > 0);
        assert!(manifest::VM_PAYLOAD_ROLLBACK_SECS > 0);
        assert!(manifest::VM_PAYLOAD_CLEANUP_SECS > 0);
    }
}
