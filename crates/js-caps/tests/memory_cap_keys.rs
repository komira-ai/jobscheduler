//! The memory cap capability key: named, detected so an operator cannot claim it, and not a
//! key a request can name.

use js_caps::{DETECTED_KEYS, MEMORY_CAP_BYTES, Request, RequestError};

/// Asserts that the key carries the name the agent writes in its hello, is in `DETECTED_KEYS`
/// (the list the agent refuses an operator's `--capability` against), and is refused by name
/// when a request names it. It catches a key left out of the list, so that a flag could claim a
/// cap the host's jobs are not held to and have the placer lift the flat memory guard there, and
/// a request that could ask for a cap of a given number of bytes.
#[test]
fn flag_cannot_claim_a_memory_cap_and_a_request_cannot_name_one() {
    assert_eq!(MEMORY_CAP_BYTES, "memory-cap-bytes");
    assert!(DETECTED_KEYS.contains(&MEMORY_CAP_BYTES));
    let refused = Request::parse([(MEMORY_CAP_BYTES, "1073741824")]);
    assert_eq!(
        refused,
        Err(RequestError::UnknownKey(MEMORY_CAP_BYTES.to_owned()))
    );
}
