//! A pool file that leaves `max_machines` out, beside one that names it, on a server over TLS
//! on 127.0.0.1 that admits hosts by the certificates of its CA: the pool without the key admits
//! every host whose certificate the CA signed, whatever the number, and still refuses one whose
//! certificate another CA signed; the pool with the key keeps its `pool-full`.

use serde_json::Value;

use crate::agents_support::{POOL, hello_body};
use crate::host_certs_support::{Ca, Options, Rig, Spec};

/// The second pool of the server: [`POOL`] named `open`, with no `max_machines`.
fn open_pool() -> String {
    let pool = POOL.replace("name = \"burst\"", "name = \"open\"");
    pool.replace("max_machines = 2\n", "")
}

/// The hello of `host` into the pool `pool`.
fn hello_into(host: &str, pool: &str) -> Value {
    let mut hello = hello_body(host);
    hello["pool"] = pool.into();
    hello
}

/// Asserts that the pool file without `max_machines` loads, and that its pool admits nine hosts
/// whose certificates the CA signed, the seventh and the eighth among them, each answered 200
/// and listed in `GET /v1/hosts`; while the pool beside it, whose file names
/// `max_machines = 8`, admits eight and refuses the ninth 403 `pool-full`. It catches a pool file
/// refused for the missing key, an absent cap read as a count, and a named cap no longer held.
#[tokio::test]
async fn a_pool_without_max_machines_admits_every_certified_host_and_a_capped_one_stays_full() {
    let pool = open_pool();
    assert!(!pool.contains("max_machines"), "{pool}");
    let rig = Rig::start_with("uncapped_certs", Options::FILES, Some(&pool)).await;
    for n in 1..=9 {
        let host = format!("open-{n}");
        let client = rig.client(Some(&rig.ca.issue(&Spec::host(&host))));
        let hello = client
            .hello(None, &hello_into(&host, "open"))
            .await
            .unwrap();
        assert_eq!(hello.status, 200, "{host}: {}", hello.body);
    }
    for n in 1..=9 {
        let host = format!("capped-{n}");
        let client = rig.client(Some(&rig.ca.issue(&Spec::host(&host))));
        let hello = client
            .hello(None, &hello_into(&host, "burst"))
            .await
            .unwrap();
        let want = match n {
            9 => (403, "pool-full"),
            _ => (200, ""),
        };
        let code = hello.json()["error"]
            .as_str()
            .unwrap_or_default()
            .to_owned();
        assert_eq!(
            (hello.status, code.as_str()),
            want,
            "{host}: {}",
            hello.body
        );
    }
    let listed = rig.listing().await.to_string();
    for n in 1..=9 {
        assert!(
            listed.contains(&format!("\"open-{n}\"")),
            "open-{n}: {listed}"
        );
    }
    assert!(!listed.contains("\"capped-9\""), "{listed}");
}

/// Asserts that in the pool without `max_machines` a host whose certificate another CA signed
/// fails before any request is answered and is not listed, while the same host with a
/// certificate of the server's CA is admitted. It catches a pool with no cap that admits a
/// host the CA never approved.
#[tokio::test]
async fn a_pool_without_max_machines_still_refuses_a_certificate_the_ca_did_not_sign() {
    let rig = Rig::start_with("uncapped_other_ca", Options::FILES, Some(&open_pool())).await;
    let stranger = Ca::new().issue(&Spec::host("open-1"));
    let failed = rig
        .client(Some(&stranger))
        .hello(None, &hello_into("open-1", "open"))
        .await;
    assert!(failed.is_err(), "{failed:?}");
    assert!(!rig.listing().await.to_string().contains("open-1"));
    let signed = rig.client(Some(&rig.ca.issue(&Spec::host("open-1"))));
    let hello = signed
        .hello(None, &hello_into("open-1", "open"))
        .await
        .unwrap();
    assert_eq!(hello.status, 200, "{}", hello.body);
}
