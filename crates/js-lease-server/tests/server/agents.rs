//! Agents registering hosts: the routes, who may call them, what a client of the host list sees,
//! and what hostile input gets.

use std::time::Duration;

use js_lease_server::BODY_LIMIT;
use serde_json::{Value, json};

use crate::agents_support::{
    Session, agent_args, beat, entry, hello_as, hello_body, hosts, join, listed, post, post_raw,
    session, start_agents, without_certificate,
};
use crate::host_certs_support::{Spec, shared_ca};
use crate::jobs_support::{JobBody, job_server};
use crate::support::{Harness, LogCapture, Scratch, TOKEN, guard_tasks, request};

fn secs(n: u64) -> Duration {
    Duration::from_secs(n)
}

/// The reply of an empty heartbeat: no commands, nothing acknowledged.
fn empty_reply() -> Value {
    json!({ "commands": [], "result_acks": [], "taint_ack": false })
}

/// Asserts the whole path of a registered host: the first hello is welcomed at epoch 1
/// with a 64-digit session secret, a heartbeat of the session is answered with no
/// command and nothing acknowledged, and the listing shows the host live and free. It
/// catches a registry that is not wired into the listing, and a welcome that carries no
/// session.
#[tokio::test]
async fn a_registered_host_is_welcomed_heard_and_listed() {
    let h = start_agents("agents_registered").await;
    assert!(listed(&hosts(&h).await).is_empty());

    let me = join(&h, "burst-1").await;
    assert_eq!(me.epoch, 1);
    assert_eq!(me.secret.len(), 64);
    let heard = beat(&h, &me).await;
    assert_eq!(heard.status, 200, "{}", heard.body);
    assert_eq!(heard.json(), empty_reply());

    let host = entry(&hosts(&h).await, "burst-1");
    assert_eq!(host["state"], "live");
    assert!(host.get("lease").is_none());
}

/// Asserts that a host certificate opens no client route and no listing: every route of the
/// client API, and the paths of the removed lease API, answer 401 with an empty body to a
/// connection that presents one and no client token, whatever the method. It catches the
/// two kinds of caller being one.
#[tokio::test]
async fn a_host_certificate_opens_no_client_route() {
    let h = start_agents("agents_cert_on_client_routes").await;
    let identity = shared_ca().issue(&Spec::host("burst-1"));
    let client = h.client(Some(identity));
    let routes = [
        ("GET", "/v1/hosts"),
        ("GET", "/v1/usage/nodes/gpu-01"),
        ("GET", "/v1/leases"),
        ("POST", "/v1/leases"),
        ("DELETE", "/v1/leases/1-1"),
        ("GET", "/v1/unknown"),
    ];
    for (method, path) in routes {
        let reply = client
            .send(method, path, None, Some(&json!({})))
            .await
            .unwrap();
        assert_eq!(reply.status, 401, "{method} {path}");
        assert_eq!(reply.body, "", "{method} {path}");
    }
}

/// Asserts that the client token opens no agent route: both routes answer it 401
/// `host-certificate-required` when it comes with no certificate, and a hello made so admits no
/// host. It catches a client that can register hosts.
#[tokio::test]
async fn client_token_does_not_open_agent_routes() {
    let h = start_agents("agents_client_on_agent_routes").await;
    let hello = hello_body("burst-1");
    let hello = without_certificate(&h, "POST", "/v1/agent/hello", Some(TOKEN), Some(&hello)).await;
    assert_eq!((hello.status, hello.json()), (401, REQUIRED.clone()));
    let beat = json!({ "host_id": "burst-1", "epoch": 1, "session": "x", "phase": "serving" });
    let heard =
        without_certificate(&h, "POST", "/v1/agent/heartbeat", Some(TOKEN), Some(&beat)).await;
    assert_eq!((heard.status, heard.json()), (401, REQUIRED.clone()));
    assert!(listed(&hosts(&h).await).is_empty());
}

/// Asserts that a request to an agent route (hello, heartbeat, the dispatch poll, and a host's
/// own route) that presents no client certificate is 401 with exactly
/// `{"error":"host-certificate-required"}`, whether it carries no bearer, an empty or a wrong
/// one, the client token, a token of the old pool-token kind, or another scheme; and that the
/// same call with the certificate of its host passes the check. It catches an agent route that
/// admits a caller by a bearer.
#[tokio::test]
async fn no_host_certificate_is_401_host_certificate_required() {
    let h = start_agents("agents_no_certificate").await;
    let routes = [
        ("POST", "/v1/agent/hello"),
        ("POST", "/v1/agent/heartbeat"),
        ("POST", js_agent_wire::DISPATCH_PATH),
        ("GET", "/v1/hosts/burst-1"),
    ];
    let old_pool_token = "join-token-A-0123456789-abcdefghijklmnop";
    for (method, path) in routes {
        for bearer in [
            None,
            Some(""),
            Some("nope"),
            Some(old_pool_token),
            Some(TOKEN),
        ] {
            let reply = without_certificate(&h, method, path, bearer, Some(&json!({}))).await;
            assert_eq!(reply.status, 401, "{method} {path} {bearer:?}");
            assert_eq!(reply.json(), REQUIRED.clone(), "{method} {path} {bearer:?}");
            assert_eq!(
                reply.body, r#"{"error":"host-certificate-required"}"#,
                "{method} {path} {bearer:?}"
            );
        }
    }
    let passed = request(h.addr(), "POST", "/v1/agent/hello", None, Some(b"{}")).await;
    assert_eq!(passed.status, 400, "{}", passed.body);
}

/// The body of a refusal for want of a host certificate.
static REQUIRED: std::sync::LazyLock<Value> =
    std::sync::LazyLock::new(|| json!({ "error": "host-certificate-required" }));

/// Asserts that a method the agent routes do not take is a 405 for a caller with a host
/// certificate and a 401 for one without, and that an unknown path under the agent prefix is
/// a 404 for the client token.
#[tokio::test]
async fn agent_routes_take_post_only() {
    let h = start_agents("agents_methods").await;
    for path in ["/v1/agent/hello", "/v1/agent/heartbeat"] {
        let body = hello_body("burst-1").to_string().into_bytes();
        let refused = request(h.addr(), "GET", path, None, Some(&body)).await;
        assert_eq!(refused.status, 405, "{path}");
        let unauthenticated = without_certificate(&h, "GET", path, None, None).await;
        assert_eq!(unauthenticated.status, 401, "{path}");
    }
    let unknown = h.call("GET", "/v1/agent/elsewhere", None).await;
    assert_eq!(unknown.status, 404);
}

/// Asserts that a server on the agent flags lists no host until one says hello, keeps no
/// agent file beside the state file after a tick with nothing to write, and counts no agent
/// error; a hello with the client token and no certificate is refused 401. It catches a server that lists a host no agent registered (the removed
/// removed agentless pool's hosts), and one that writes the agent file with nothing in it.
#[tokio::test]
async fn a_server_lists_no_host_until_one_says_hello() {
    let h = start_agents("agents_none_yet").await;
    let hello = hello_body("burst-1");
    let hello = without_certificate(&h, "POST", "/v1/agent/hello", Some(TOKEN), Some(&hello)).await;
    assert_eq!((hello.status, hello.json()), (401, REQUIRED.clone()));
    assert!(listed(&hosts(&h).await).is_empty());
    h.ticks.step().await;
    let mut agent_file = h.scratch.state().into_os_string();
    agent_file.push(".agents");
    assert!(!std::path::Path::new(&agent_file).exists());
    assert_eq!(h.running.agent_errors(), 0);
    assert!(listed(&hosts(&h).await).is_empty());
}

/// Asserts that bodies that are not the message get fixed codes and nothing of what the
/// peer sent: JSON that does not parse, of the wrong type, a field of the wrong type
/// (whose serde message would quote the value), an empty body, a body cut short by the
/// peer closing, and one over the cap (413 `body-too-large`) on both routes; no host
/// appears from any of them. It catches an answer that repeats a hostile string, and a
/// decode failure that is a 500 or a hang.
#[tokio::test]
async fn malformed_and_oversized_bodies_get_fixed_codes() {
    let h = start_agents("agents_malformed").await;
    let marker = "SECRET-MARKER-9f3c";
    let routes = [
        ("/v1/agent/hello", "invalid-hello"),
        ("/v1/agent/heartbeat", "invalid-heartbeat"),
    ];
    for (path, code) in routes {
        let bodies = [
            "{nope".to_string(),
            "[]".to_string(),
            String::new(),
            format!("{{\"host_id\":5,\"phase\":\"{marker}\"}}"),
            format!("{{\"host_id\":\"{marker}\",\"epoch\":\"{marker}\",\"phase\":7}}"),
        ];
        for body in bodies {
            let reply = request(h.addr(), "POST", path, None, Some(body.as_bytes())).await;
            assert_eq!(reply.status, 400, "{path} {body}: {}", reply.body);
            assert_eq!(reply.json(), json!({ "error": code }), "{path} {body}");
            assert!(!reply.body.contains(marker));
        }
        let cut = post_raw(&h, path, b"{\"host_id\"", Some(500)).await;
        assert_eq!(cut.status, 400, "{path}: {}", cut.body);
        assert_eq!(
            serde_json::from_str::<Value>(&cut.body).unwrap(),
            json!({ "error": code })
        );

        let big = vec![b' '; BODY_LIMIT + 1];
        let over = request(h.addr(), "POST", path, None, Some(&big)).await;
        assert_eq!(over.status, 413, "{path}");
        assert_eq!(over.json(), json!({ "error": "body-too-large" }));
    }
    assert!(listed(&hosts(&h).await).is_empty());
}

/// Asserts that every message is validated before the registry sees it: a hello with a
/// reserved label, a host id outside the alphabet, a shape above the wire's caps or an
/// unknown protocol range, and a heartbeat with a malformed host id or session, are each
/// answered 400 with the wire's code and none of the offending text, and admit nothing.
/// An unsupported protocol also says which majors the server serves. It catches a hello
/// that reaches the registry unchecked.
#[tokio::test]
async fn every_decoded_message_is_validated_before_use() {
    let h = start_agents("agents_validated").await;
    let marker = "hostile-marker";
    let mut bad_label = hello_body("burst-1");
    bad_label["labels"] = json!({ "jobscheduler.dev/owner": marker });
    let mut bad_id = hello_body(marker);
    bad_id["host_id"] = json!(format!("UPPER {marker}"));
    let mut huge = hello_body("burst-1");
    huge["shape"]["cpu_millis"] = json!(u64::MAX);
    let mut protocol = hello_body("burst-1");
    protocol["protocol"] = json!({ "min": 2, "max": 3 });
    let cases = [
        (bad_label, 400, "reserved-label"),
        (bad_id, 400, "invalid-hello"),
        (huge, 400, "invalid-hello"),
        (protocol, 400, "unsupported-protocol"),
    ];
    for (body, status, code) in cases {
        let reply = post(&h, "/v1/agent/hello", None, &body).await;
        assert_eq!(reply.status, status, "{code}: {}", reply.body);
        assert_eq!(reply.json()["error"], code);
        assert!(!reply.body.contains(marker), "{}", reply.body);
        if code == "unsupported-protocol" {
            assert_eq!(reply.json()["supported"], json!({ "min": 1, "max": 1 }));
        } else {
            assert!(reply.json().get("supported").is_none());
        }
    }
    let beats = [
        json!({ "host_id": format!("UPPER {marker}"), "epoch": 1, "phase": "serving" }),
        json!({ "host_id": "burst-1", "epoch": 1, "session": format!("bad {marker}"), "phase": "serving" }),
    ];
    for body in beats {
        let reply = post(&h, "/v1/agent/heartbeat", None, &body).await;
        assert_eq!(reply.status, 400, "{}", reply.body);
        assert_eq!(reply.json(), json!({ "error": "invalid-heartbeat" }));
    }
    assert!(listed(&hosts(&h).await).is_empty());
}

/// Asserts each registry refusal on the wire with the status the API documents and
/// nothing but the code in the body: unknown pool, shape not accepted (with the reason, `below-floor` for a capability the pool names that the host reports with another value, or `quota-without-pool-disk`) and a full pool
/// (403), a hello while the host is live (409), and on the heartbeat an unknown host and
/// a stale epoch (409), a missing and a wrong session (403). It catches a status that
/// tells an agent to say hello when it should wait, and a code that is not the wire's.
#[tokio::test]
async fn refusals_have_their_status_and_code() {
    let h = start_agents("agents_refusals").await;
    let a = join(&h, "burst-1").await;
    let mut elsewhere = hello_body("burst-2");
    elsewhere["pool"] = json!("other");
    let mut other_arch = hello_body("burst-2");
    other_arch["capabilities"]["arch"] = json!("arm64");
    // The pool books no disk and does not name `scratch-quota`; a host that enforces one
    // is refused for that, and says so under `reason`.
    let mut quota = hello_body("burst-2");
    quota["capabilities"]["scratch-quota"] = json!("project");
    quota["capabilities"]["scratch-default-gib"] = json!("10");
    let hellos = [
        (hello_body("burst-1"), 409, json!({ "error": "host-live" })),
        (elsewhere, 403, json!({ "error": "unknown-pool" })),
        (
            other_arch,
            403,
            json!({ "error": "shape-not-accepted", "reason": "below-floor" }),
        ),
        (
            quota,
            403,
            json!({ "error": "shape-not-accepted", "reason": "quota-without-pool-disk" }),
        ),
    ];
    for (body, status, expected) in hellos {
        let reply = post(&h, "/v1/agent/hello", None, &body).await;
        assert_eq!(reply.status, status, "{expected}: {}", reply.body);
        assert_eq!(reply.json(), expected);
    }
    join(&h, "burst-2").await;
    let full = hello_as(&h, "burst-3").await;
    assert_eq!(
        (full.status, full.json()),
        (403, json!({ "error": "pool-full" }))
    );

    let ghost = Session {
        host: "burst-9".into(),
        ..a.clone()
    };
    let stale = Session {
        epoch: a.epoch + 1,
        ..a.clone()
    };
    let wrong = Session {
        secret: "0".repeat(64),
        ..a.clone()
    };
    let missing = Session {
        secret: String::new(),
        ..a.clone()
    };
    let beats = [
        (ghost, 409, "unknown-host"),
        (stale, 409, "stale-epoch"),
        (wrong, 403, "session-mismatch"),
        (missing, 403, "session-mismatch"),
    ];
    for (session, status, code) in beats {
        let reply = beat(&h, &session).await;
        assert_eq!(reply.status, status, "{code}: {}", reply.body);
        assert_eq!(reply.json(), json!({ "error": code }));
    }
    assert_eq!(beat(&h, &a).await.status, 200);
}

/// Asserts the listing of registered hosts: id, source, state, phase, lease, shape,
/// capabilities, labels and agent version; and that a host silent past the grace period reads `lost` with `lost: true`, and live
/// again after a heartbeat. It catches a listing that hides a lost host or shows the
/// host's own claim instead of the shape that is booked.
#[tokio::test]
async fn hosts_lists_registered_hosts_with_their_state() {
    let h = start_agents("agents_hosts").await;
    let a = join(&h, "burst-1").await;
    let listing = hosts(&h).await;
    assert_eq!(listed(&listing), ["burst-1"]);
    let host = entry(&listing, "burst-1");
    assert_eq!(host["source"], "registered");
    assert_eq!(host["state"], "live");
    assert_eq!(host["lost"], false);
    assert_eq!(host["phase"], "serving");
    assert_eq!(host["agent_version"], "0.1.0");
    assert_eq!(host["labels"], json!({ "rack": "r1" }));
    assert_eq!(
        host["capabilities"],
        json!({ "arch": "x86_64", "isa": "x86-64-v3" })
    );
    assert_eq!(
        host["shape"],
        // The claimed 16 GiB, cut to the 90% a pool that sets no percent books.
        json!({ "cpu_millis": 8000, "memory_bytes": 17179869184u64 * 90 / 100, "gpus": 1, "gpu_class": "nvidia-a100" })
    );
    assert!(host.get("lease").is_none());

    h.clock.advance(secs(16));
    let lost = entry(&hosts(&h).await, "burst-1");
    assert_eq!(
        (lost["state"].clone(), lost["lost"].clone()),
        (json!("lost"), json!(true))
    );
    assert_eq!(beat(&h, &a).await.status, 200);
    assert_eq!(entry(&hosts(&h).await, "burst-1")["state"], "live");
}

/// Asserts that `GET /v1/hosts` lists the memory cap a host's agent reported in its hello: a
/// host whose hello carries `memory-cap-bytes` of 15 GiB is listed with exactly that value
/// beside its other capabilities (a host whose hello carries none is listed without it, as
/// [`hosts_lists_registered_hosts_with_their_state`] asserts in full). It catches a cap the
/// registry takes in but the served listing drops, so an operator could not tell which hosts
/// the placer may judge by memory curve.
#[tokio::test]
async fn hosts_lists_the_memory_cap_a_hosts_agent_reported() {
    let h = start_agents("agents_hosts_memory_cap").await;
    let mut hello = hello_body("burst-1");
    let cap = (15_u64 << 30).to_string();
    hello["capabilities"]["memory-cap-bytes"] = json!(cap);
    session(&post(&h, "/v1/agent/hello", None, &hello).await, "burst-1");
    let host = entry(&hosts(&h).await, "burst-1");
    assert_eq!(
        host["capabilities"],
        json!({ "arch": "x86_64", "isa": "x86-64-v3", "memory-cap-bytes": cap })
    );
}

/// Asserts that heartbeats from several agents and job calls and listings run side by
/// side on a multi-threaded runtime and all complete, with the answers they should have.
/// The table's lock is taken before the registry's and the agent handlers take only the
/// registry's; a handler that took them the other way round would deadlock here. It
/// asserts completion and answers, never time.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn heartbeats_hammered_during_job_calls_complete() {
    let h = job_server("agents_hammer").await;
    let jobs = h.running.job_addr().unwrap();
    let sessions = [join(&h, "burst-1").await, join(&h, "burst-2").await];
    let addr = h.addr();
    let mut tasks = Vec::new();
    for (name, session) in ["beat-1", "beat-2", "beat-1-again", "beat-2-again"]
        .into_iter()
        .zip(sessions.iter().chain(sessions.iter()))
    {
        let body = session.beat().to_string().into_bytes();
        tasks.push((
            name,
            tokio::spawn(async move {
                for _ in 0..40 {
                    let path = "/v1/agent/heartbeat";
                    let reply = request(addr, "POST", path, None, Some(&body)).await;
                    assert_eq!(reply.status, 200, "{}", reply.body);
                }
            }),
        ));
    }
    tasks.push((
        "job-calls",
        tokio::spawn(async move {
            for n in 0..30 {
                let id = format!("job-{n}");
                let body = JobBody::new(&id).json().to_string().into_bytes();
                let made = request(jobs, "POST", "/v1/jobs", Some(TOKEN), Some(&body)).await;
                assert_eq!(made.status, 201, "{}", made.body);
                let read = request(jobs, "GET", &format!("/v1/jobs/{id}"), Some(TOKEN), None).await;
                assert_eq!(read.status, 200, "{}", read.body);
                let path = format!("/v1/jobs/{id}:cancel");
                let freed = request(jobs, "POST", &path, Some(TOKEN), Some(b"{}")).await;
                assert_eq!(freed.status, 200, "{}", freed.body);
            }
        }),
    ));
    tasks.push((
        "host-listings",
        tokio::spawn(async move {
            for _ in 0..30 {
                let listing = request(addr, "GET", "/v1/hosts", Some(TOKEN), None).await;
                assert_eq!(listing.status, 200);
            }
        }),
    ));
    guard_tasks(tasks).await;
}

/// Asserts the hello rate limit at the transport, per host certificate, on the injected clock:
/// a host that spends its burst gets 429 `rate-limited` with a `Retry-After` in whole
/// seconds (refusals count, so a loop of bad hellos is held too), the same host's
/// heartbeats and another host's hellos are not held, and moving the clock by the
/// interval lets one hello through again. It catches a limiter that never limits, one
/// shared by all tokens, one that also holds heartbeats (hosts would be lost), and one
/// on the system clock.
#[tokio::test]
async fn hello_rate_limit_holds_a_credential_not_the_others() {
    let scratch = Scratch::new("agents_rate");
    let mut args = agent_args(&scratch);
    args.extend(["--agent-hello-burst", "2", "--agent-hello-interval", "10s"].map(Into::into));
    let h = Harness::with(scratch, args).await;

    let a = join(&h, "burst-1").await;
    let live = hello_as(&h, "burst-1").await;
    assert_eq!(live.status, 409);
    let held = post_raw(
        &h,
        "/v1/agent/hello",
        hello_body("burst-1").to_string().as_bytes(),
        None,
    )
    .await;
    assert_eq!(held.status, 429, "{}", held.body);
    assert_eq!(
        serde_json::from_str::<Value>(&held.body).unwrap(),
        json!({ "error": "rate-limited" })
    );
    assert!(held.head.contains("retry-after: 10"), "{}", held.head);

    assert_eq!(beat(&h, &a).await.status, 200);
    let other = hello_as(&h, "burst-2").await;
    assert_eq!(other.status, 200, "{}", other.body);

    h.clock.advance(secs(10));
    let once = hello_as(&h, "burst-1").await;
    assert_eq!(once.status, 409);
    let again = hello_as(&h, "burst-1").await;
    assert_eq!(again.status, 429);
    h.clock.advance(secs(3));
    let still = post_raw(
        &h,
        "/v1/agent/hello",
        hello_body("burst-1").to_string().as_bytes(),
        None,
    )
    .await;
    assert!(still.head.contains("retry-after: 7"), "{}", still.head);
    assert_eq!(session(&other, "burst-2").epoch, 1);
}

/// Asserts that a host that keeps saying hello past its limit gets a 429 each
/// time but is logged once per interval, not once per request: many refusals in one
/// interval leave one line, and the first refusal of the next interval leaves another.
/// It catches a warning per refusal, which lets a host fill the log at
/// the speed of its requests, and a limiter that never says so.
#[tokio::test]
async fn refusals_for_the_hello_limit_are_logged_once_per_interval() {
    let logs = LogCapture::start();
    let scratch = Scratch::new("agents_rate_log");
    let mut args = agent_args(&scratch);
    args.extend(["--agent-hello-burst", "1", "--agent-hello-interval", "10s"].map(Into::into));
    let h = Harness::with(scratch, args).await;
    let held = "held to the rate limit";
    assert_eq!(hello_as(&h, "burst-1").await.status, 200);
    for _ in 0..5 {
        assert_eq!(hello_as(&h, "burst-1").await.status, 429);
    }
    assert_eq!(logs.text().matches(held).count(), 1, "{}", logs.text());
    assert_eq!(hello_as(&h, "burst-2").await.status, 200);
    for _ in 0..3 {
        assert_eq!(hello_as(&h, "burst-2").await.status, 429);
    }
    assert_eq!(logs.text().matches(held).count(), 2, "{}", logs.text());

    h.clock.advance(secs(10));
    assert_eq!(hello_as(&h, "burst-1").await.status, 409);
    for _ in 0..3 {
        assert_eq!(hello_as(&h, "burst-1").await.status, 429);
    }
    assert_eq!(logs.text().matches(held).count(), 3, "{}", logs.text());
}

/// Asserts that every welcome says `Cache-Control: no-store` and `Pragma: no-cache`: a welcome
/// carries the session secret, which no cache may keep. It catches a welcome that a cache may
/// store.
#[tokio::test]
async fn a_welcome_is_not_cacheable() {
    let h = start_agents("agents_welcome_no_store").await;
    for host in ["burst-1", "burst-2"] {
        let welcome = hello_as(&h, host).await;
        assert_eq!(welcome.status, 200, "{}", welcome.body);
        assert!(
            welcome.head.contains("cache-control: no-store"),
            "{}",
            welcome.head
        );
        assert!(
            welcome.head.contains("pragma: no-cache"),
            "{}",
            welcome.head
        );
    }
}

/// Asserts that a second server over the state files of a running one is refused at start,
/// naming `--usage-db` (the usage file is locked by the first). It catches a start that
/// serves while another process owns the files.
#[tokio::test]
async fn a_second_server_over_the_same_state_is_refused() {
    let h = start_agents("agents_second_server").await;
    assert_eq!(hello_as(&h, "burst-1").await.status, 200);
    let args = crate::support::replace(agent_args(&h.scratch), "--boot", "resume");
    let (_, ticker) = js_lease_server::channel_ticker();
    let clock = js_lease_server::SharedClock::new(js_types::ManualClock::default());
    let started = crate::support::start(crate::support::config(args).unwrap(), clock, ticker).await;
    let refusal = started.err().expect("the second start should be refused");
    assert_eq!(refusal.flag(), "--usage-db");
    assert!(refusal.reason().contains("lock"), "{}", refusal.reason());
}
