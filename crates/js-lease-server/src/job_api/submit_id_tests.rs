//! `SubmitJob` of a client's job id, over both transports through the mounted handler: the id
//! grammar (1 to 100 bytes of letters, digits, `.`, `_` and `-`) and the refusal that names
//! the fault and its offset, never the id, and an id as long as a target's key.

use super::*;

/// Asserts the job id's grammar at submit: an empty id is minted (32 hex digits); 101 bytes,
/// a space, a slash and a non-ASCII letter are refused `INVALID_ARGUMENT` with the exact
/// message `field: spec.jobId: <fault>` over gRPC (the length of the id, or the offset of its
/// first byte outside the alphabet) and 400 over JSON with that same text as its field, so
/// no answer repeats the offered id; 100 bytes are accepted. It catches an id that reaches
/// the store unchecked, one echoed back, an offset counted in characters, and a length bound
/// left at 63.
#[tokio::test]
async fn the_id_grammar_is_enforced() {
    let (_, writes) = over_fake(Fixed::new(true)).await;
    let minted = writes.submit(Via::Grpc, &wire("")).await.unwrap();
    assert_eq!(minted.id.len(), 32);
    assert!(minted.id.bytes().all(|byte| byte.is_ascii_hexdigit()));
    let long = "a".repeat(101);
    let bad_byte = "has a byte other than a letter, a digit, '.', '_' or '-' at offset";
    for (bad, reason) in [
        (long.as_str(), "is 101 bytes, more than 100".to_owned()),
        ("a b", format!("{bad_byte} 1")),
        ("a/b", format!("{bad_byte} 1")),
        ("é", format!("{bad_byte} 0")),
    ] {
        let status = writes.submit_grpc(&wire(bad)).await.unwrap_err();
        let text = format!("field: spec.jobId: {reason}");
        assert_eq!(
            (status.code(), status.message()),
            (Code::InvalidArgument, text.as_str()),
            "{bad:?}"
        );
        let (http, body) = writes.submit(Via::Json, &wire(bad)).await.unwrap_err();
        assert_eq!(http, StatusCode::BAD_REQUEST, "{bad:?}");
        assert_eq!(body["error"], "invalid-argument", "{bad:?}");
        assert_eq!(
            body["field"],
            json!(format!("spec.jobId: {reason}")),
            "{bad:?}"
        );
    }
    assert_eq!(rows(&writes.jobs), 1);
    let longest = "a".repeat(100);
    let made = writes.submit(Via::Json, &wire(&longest)).await.unwrap();
    assert_eq!(made.id, longest);
}

/// Asserts that a target's job id (64 hex digits, a separator and a platform suffix, 77 bytes)
/// is accepted over both transports and that a resubmit of it answers the same job (one row).
/// It catches a long id refused, and a resubmit of one that makes a second job.
#[tokio::test]
async fn a_target_key_id_is_accepted_and_a_resubmit_answers_the_same_job() {
    let (_, writes) = over_fake(Fixed::new(true)).await;
    let key = format!("{}-linux-x86_64", "0123456789abcdef".repeat(4));
    assert_eq!(key.len(), 77);
    let first = writes.submit(Via::Grpc, &wire(&key)).await.unwrap();
    assert_eq!(first.id, key);
    for via in Via::BOTH {
        let again = writes.submit(via, &wire(&key)).await.unwrap();
        assert_eq!(again, first, "{via:?}");
    }
    assert_eq!(rows(&writes.jobs), 1);
}
