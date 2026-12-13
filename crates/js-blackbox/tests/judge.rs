//! The judge of the black-box test, on its own: the wait and the hold on a clock the test moves,
//! the reader of the host list on answers written out here, the reader of the server's answered
//! agent requests on metrics written out here and on the server's own metrics golden, the farm's shapes rendered, the
//! tmpfiles.d judge, and the install smoke's shapes held to the install page and to what the server
//! takes. Nothing here waits, starts a program or opens a socket.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use js_blackbox::{
    AGENT_FLAGS, AGENT_JOB_FLAGS, BACK_WITHIN, BUSY_SPAN, BUSY_TRIES, ERROR_SPAN, FARM_POOL, GRACE,
    Heard, Held, HostSeen, INSTALL_POOL, INSTALL_POOL_NAME, INSTALL_SERVER_ARGS, MAC_POOL,
    NAME_SPAN, OUTAGE, PROBE_EVERY, SERVER_ARGS, SESSION_WITHIN, Seen, TMPFILES, WALK, Waited,
    Watch, agent_answers, arguments, directories, host, render, walk_problems,
};
use js_types::Monotonic;
use serde_json::json;

/// A clock the test moves.
#[derive(Debug, Clone, Default)]
struct Hand(Arc<Mutex<Duration>>);

impl Hand {
    fn advance(&self, by: Duration) {
        *self.0.lock().expect("the clock") += by;
    }
}

impl Monotonic for Hand {
    fn reading(&self) -> Duration {
        *self.0.lock().expect("the clock")
    }
}

const S: Duration = Duration::from_secs(1);

/// Runs `body` with a watch on `clock` that probes every second, its pause moving the clock.
fn with_watch<R>(clock: &Hand, body: impl FnOnce(&mut Watch<'_>) -> R) -> R {
    let paused = clock.clone();
    let mut pause = move |by: Duration| paused.advance(by);
    let mut watch = Watch::new(clock, &mut pause, S);
    body(&mut watch)
}

#[test]
fn the_pass_conditions_are_60_30_and_60_seconds() {
    assert_eq!(SESSION_WITHIN, Duration::from_secs(60));
    assert_eq!(BACK_WITHIN, Duration::from_secs(30));
    assert_eq!(OUTAGE, Duration::from_secs(60));
    assert_eq!(PROBE_EVERY, Duration::from_secs(1));
}

/// The longest the released agent waits between two tries of a request that failed (its
/// backoff's cap, 4 s), and the interval of its heartbeats in the test's pool (1 s).
const LONGEST_RETRY: Duration = Duration::from_secs(4);
const BEAT: Duration = Duration::from_secs(1);

#[test]
fn an_error_span_ends_inside_the_grace_and_the_busy_span_outlasts_it() {
    assert_eq!(GRACE, Duration::from_secs(15));
    assert_eq!(ERROR_SPAN, Duration::from_secs(6));
    assert_eq!(BUSY_SPAN, Duration::from_secs(90));
    // A host heard a beat before an error span began, that tries again at most the longest
    // retry after it ends, is heard again before the grace has passed: no listing may show it
    // lost. One busy span is longer than the grace, so the host is lost on the server before the
    // agent can say hello again.
    let silent = [BEAT, ERROR_SPAN, LONGEST_RETRY, BEAT];
    assert!(total(&silent) < GRACE, "{silent:?} outlasts the grace");
    assert!(total(&[GRACE, LONGEST_RETRY]) < BUSY_SPAN);
    // The busy span holds one try for each half of the grace, and an agent that waits at most
    // the longest retry between two tries makes more than that.
    let half_grace = GRACE / 2;
    assert_eq!(half_grace * BUSY_TRIES, BUSY_SPAN);
    assert!(LONGEST_RETRY < half_grace);
}

#[test]
fn the_name_span_is_twice_the_grace() {
    assert_eq!(NAME_SPAN, GRACE * 2);
}

/// The sum of `spans`.
fn total(spans: &[Duration]) -> Duration {
    spans.iter().sum()
}

/// A wait with a 1 s pace whose probe `n` (from 1) first moves the clock by `late(n)`, then
/// says yes when `yes(n)`, and no ("probe n") otherwise.
fn wait(limit: Duration, late: fn(u32) -> Duration, yes: fn(u32) -> bool) -> Waited {
    let clock = Hand::default();
    let moved = clock.clone();
    let mut n = 0;
    with_watch(&clock, |w| {
        w.until(limit, &mut || {
            n += 1;
            moved.advance(late(n));
            if yes(n) {
                Seen::Yes
            } else {
                Seen::No(format!("probe {n}"))
            }
        })
    })
}

#[test]
fn a_wait_is_met_by_the_first_probe_that_sees_it_within_the_limit() {
    let waited = wait(Duration::from_secs(60), |_| Duration::ZERO, |n| n == 3);
    assert_eq!(
        waited,
        Waited::Met {
            after: Duration::from_secs(2)
        }
    );
    assert_eq!(
        waited.within("the session", SESSION_WITHIN),
        Ok(Duration::from_secs(2))
    );
}

#[test]
fn a_wait_that_never_sees_it_misses_at_the_limit_with_what_it_saw_last() {
    // Catches a wait that gives up early, or never: the last probe is the one that ends at the
    // limit.
    let waited = wait(Duration::from_secs(30), |_| Duration::ZERO, |_| false);
    assert_eq!(
        waited,
        Waited::Missed {
            after: Duration::from_secs(30),
            last: "probe 31".to_owned()
        }
    );
    assert_eq!(
        waited.within("back in a session", BACK_WITHIN),
        Err(
            "back in a session: not within 30 s (gave up after 30000 ms); last seen: probe 31"
                .to_owned()
        )
    );
}

#[test]
fn a_probe_that_sees_it_only_after_the_limit_is_a_miss() {
    // Catches a wait that counts a late success: a session first seen at 61 s fails the 60 s
    // condition even though the probe said yes.
    let waited = wait(
        Duration::from_secs(60),
        |_| Duration::from_secs(61),
        |_| true,
    );
    assert_eq!(
        waited,
        Waited::Missed {
            after: Duration::from_secs(61),
            last: "seen only after the limit".to_owned()
        }
    );
    // Exactly at the limit is within it.
    let waited = wait(
        Duration::from_secs(60),
        |_| Duration::from_secs(60),
        |_| true,
    );
    assert_eq!(
        waited,
        Waited::Met {
            after: Duration::from_secs(60)
        }
    );
}

/// A hold (`until_done` false) or a hold until done (true) of `span` with a 1 s pace, whose
/// probe `n` (from 1) answers `answer(n)`.
fn hold(
    span: Duration,
    until_done: bool,
    answer: fn(u32) -> Result<bool, String>,
) -> (Held, Duration) {
    let clock = Hand::default();
    let mut n = 0;
    let held = with_watch(&clock, |w| {
        if until_done {
            w.hold_until(span, &mut || {
                n += 1;
                answer(n)
            })
        } else {
            w.hold(span, &mut || {
                n += 1;
                answer(n).map(|_| ())
            })
        }
    });
    (held, clock.reading())
}

#[test]
fn a_hold_probes_the_whole_span_and_breaks_at_the_first_failure() {
    let (held, _) = hold(OUTAGE, false, |_| Ok(false));
    // The first probe at 0 s, the last at 60 s.
    assert_eq!(held, Held::Kept { probes: 61 });
    assert_eq!(held.kept("the session"), Ok(61));

    let (held, _) = hold(OUTAGE, false, |n| {
        if n == 11 {
            Err(format!("{} at probe {n}", js_blackbox::LOST))
        } else {
            Ok(false)
        }
    });
    assert_eq!(
        held,
        Held::Broken {
            after: Duration::from_secs(10),
            seen: "HOST_STATE_LOST at probe 11".to_owned()
        }
    );
    assert_eq!(
        held.kept("the host is never shown lost"),
        Err(
            "the host is never shown lost: broken 10000 ms in: HOST_STATE_LOST at probe 11"
                .to_owned()
        )
    );
}

#[test]
fn a_hold_until_done_ends_at_the_probe_that_is_done_and_breaks_when_none_is() {
    // Catches a hold that runs on after the job it watches ended, or that passes a watch that
    // never saw the end.
    let (held, at) = hold(Duration::from_secs(600), true, |n| Ok(n == 5));
    assert_eq!(held, Held::Kept { probes: 5 });
    assert_eq!(at, Duration::from_secs(4));

    let (held, _) = hold(Duration::from_secs(3), true, |_| Ok(false));
    assert_eq!(
        held,
        Held::Broken {
            after: Duration::from_secs(3),
            seen: "not done within 3 s".to_owned()
        }
    );

    let (held, _) = hold(Duration::from_secs(3), true, |_| {
        Err("listed lost".to_owned())
    });
    assert_eq!(
        held,
        Held::Broken {
            after: Duration::ZERO,
            seen: "listed lost".to_owned()
        }
    );
}

#[test]
fn a_host_is_read_from_the_list_by_its_id() {
    let list = json!({"hosts": [
        {"id": "other", "state": "HOST_STATE_LOST"},
        {"id": "blackbox-node", "state": "HOST_STATE_LIVE", "agentVersion": "0.1.430"},
        {"id": "quiet"},
        {"id": "cordoned", "state": "HOST_STATE_LIVE", "cordonExpiresAtMs": "1796000000000"}
    ]});
    assert_eq!(
        host(&list, "blackbox-node"),
        Some(HostSeen {
            state: "HOST_STATE_LIVE".to_owned(),
            agent_version: "0.1.430".to_owned(),
            cordoned: false,
        })
    );
    // A host whose state and version are at their defaults has them left out.
    assert_eq!(
        host(&list, "quiet"),
        Some(HostSeen {
            state: "HOST_STATE_UNSPECIFIED".to_owned(),
            agent_version: String::new(),
            cordoned: false,
        })
    );
    // A cordoned host's answer names when its cordon ends (a uint64, which proto3 JSON writes
    // as a string).
    assert_eq!(
        host(&list, "cordoned"),
        Some(HostSeen {
            state: "HOST_STATE_LIVE".to_owned(),
            agent_version: String::new(),
            cordoned: true,
        })
    );
    assert_eq!(host(&list, "absent"), None);
    assert_eq!(host(&json!({}), "blackbox-node"), None);
    assert_eq!(host(&json!({"hosts": {}}), "blackbox-node"), None);
}

/// The `# TYPE` line of the server's request count, which every metrics text below declares.
const REQUESTS_TYPE: &str = "# TYPE js_requests_total counter\n";

#[test]
fn the_agents_answered_requests_are_its_hellos_and_heartbeats_summed() {
    let text = format!(
        "{REQUESTS_TYPE}js_requests_total{{route=\"/v1/agent/hello\"}} 3\n\
         js_requests_total{{route=\"GetJob\"}} 40\n\
         js_requests_total{{route=\"/v1/agent/heartbeat\"}} 17\n\
         js_request_statements_total{{route=\"/v1/agent/heartbeat\"}} 900\n"
    );
    // Another route and another family of the same route are not the agent's answers.
    assert_eq!(agent_answers(&text), Some(20));
    // A route the server has answered nothing on has no sample yet, and counts 0.
    let beats_only =
        format!("{REQUESTS_TYPE}js_requests_total{{route=\"/v1/agent/heartbeat\"}} 2\n");
    assert_eq!(agent_answers(&beats_only), Some(2));
    assert_eq!(agent_answers(REQUESTS_TYPE), Some(0));
}

#[test]
fn metrics_that_are_not_the_servers_or_hold_no_count_answer_nothing() {
    // No `# TYPE` line for the family: not the server's metrics (an empty answer, another
    // program's page), so no count is made up for it.
    assert_eq!(agent_answers(""), None);
    assert_eq!(
        agent_answers("js_requests_total{route=\"/v1/agent/heartbeat\"} 5\n"),
        None
    );
    assert_eq!(
        agent_answers("# TYPE js_requests_total_other counter\n"),
        None
    );
    // A sample of an agent route whose value is not a count.
    for value in ["1.5", "NaN", "-1", ""] {
        let text =
            format!("{REQUESTS_TYPE}js_requests_total{{route=\"/v1/agent/hello\"}} {value}\n");
        assert_eq!(agent_answers(&text), None, "value {value:?}");
    }
}

#[test]
fn the_agent_is_heard_only_once_the_count_grows_past_its_first_reading() {
    let mut heard = Heard::default();
    // The first count is the baseline, however large: a host listed live at the wait's start
    // has not been heard by that alone.
    assert_eq!(
        heard.see(Ok(7)),
        Seen::No("the server had answered 7 hello(s) and heartbeat(s) when the wait began".into())
    );
    // The same count again (a probe before the agent's next request) is not yet.
    assert_eq!(
        heard.see(Ok(7)),
        Seen::No("the server has answered no hello or heartbeat since it had answered 7".into())
    );
    // One more answer is the agent heard, and it stays heard for the rest of the wait, so a
    // listing that is not live yet can be probed again.
    assert_eq!(heard.see(Ok(8)), Seen::Yes);
    assert_eq!(heard.see(Ok(8)), Seen::Yes);
}

#[test]
fn a_count_that_cannot_be_read_is_not_yet_and_sets_no_baseline() {
    let mut heard = Heard::default();
    // A failed read at the wait's start is not yet, and is not taken as a count of 0, which
    // the next reading would pass.
    assert_eq!(
        heard.see(Err("GET /metrics: 503".into())),
        Seen::No("GET /metrics: 503".into())
    );
    assert!(matches!(heard.see(Ok(3)), Seen::No(_)));
    // A failed read after the baseline is not yet either, and keeps the baseline.
    assert_eq!(heard.see(Err("refused".into())), Seen::No("refused".into()));
    assert!(matches!(heard.see(Ok(3)), Seen::No(_)));
    assert_eq!(heard.see(Ok(4)), Seen::Yes);
    // A count below the baseline (a server restarted under the wait) is not the agent heard.
    let mut restarted = Heard::default();
    assert!(matches!(restarted.see(Ok(50)), Seen::No(_)));
    assert!(matches!(restarted.see(Ok(2)), Seen::No(_)));
}

#[test]
fn the_servers_own_metrics_are_read_as_the_driver_reads_them() {
    // The golden of the server's `/metrics` (js-lease-server's scrape test renders it): two
    // heartbeats answered, no hello. A change of the family's name or of the route's label
    // there fails this before the black-box driver waits on a count that never grows.
    let golden = repository_file("crates/js-lease-server/src/metrics/golden.prom");
    assert_eq!(agent_answers(&golden), Some(2));
}

fn values(pairs: &[(&'static str, &str)]) -> BTreeMap<&'static str, String> {
    pairs.iter().map(|(k, v)| (*k, (*v).to_owned())).collect()
}

#[test]
fn a_shape_renders_only_with_a_value_for_each_placeholder_and_a_placeholder_for_each_value() {
    let shape = "--server=https://{name}:{port}\n--pool={pool}\n";
    assert_eq!(
        render(
            shape,
            &values(&[("name", "js.test"), ("port", "7301"), ("pool", "p")])
        ),
        Ok("--server=https://js.test:7301\n--pool=p\n".to_owned())
    );
    // A placeholder twice takes its value twice.
    assert_eq!(
        render("{a}-{a}", &values(&[("a", "x")])),
        Ok("x-x".to_owned())
    );
    assert_eq!(
        render(shape, &values(&[("name", "js.test"), ("port", "7301")])),
        Err("the placeholder {pool} has no value".to_owned())
    );
    assert_eq!(
        render("plain", &values(&[("pool", "p")])),
        Err("the value pool fills no placeholder".to_owned())
    );
    for (bad, at) in [("a {open", 2), ("a } alone", 2), ("{}", 0), ("{a{b}", 0)] {
        assert_eq!(
            render(bad, &values(&[("a", "x"), ("b", "y")])),
            Err(format!("a brace that opens no placeholder at byte {at}")),
            "{bad:?}"
        );
    }
}

#[test]
fn an_argument_shape_is_its_lines_without_comments() {
    assert_eq!(
        arguments("# a comment\n--tick\n\n  1s  \n# another\n"),
        vec!["--tick".to_owned(), "1s".to_owned()]
    );
}

#[test]
fn the_farm_shapes_render_with_the_values_the_black_box_driver_gives() {
    // The driver fills exactly these; a shape that gains or loses a placeholder fails here before
    // it fails on the build farm.
    let flags = render(
        AGENT_FLAGS,
        &values(&[
            ("server_name", "js.blackbox.test"),
            ("agent_port", "7301"),
            ("pool", "blackbox"),
            ("facts", "/scratch/facts.json"),
            ("ca_cert", "/scratch/ca.pem"),
            ("host_cert", "/scratch/host.crt"),
            ("host_key", "/scratch/host.key"),
        ]),
    )
    .expect("the agent's flags");
    let lines = arguments(&flags);
    assert_eq!(lines[0], "--server=https://js.blackbox.test:7301");
    assert!(lines.contains(&"--host-cert=/scratch/host.crt".to_owned()));
    // The flags the packaged unit sets are not repeated.
    for set in [
        "--token-file",
        "--health-listen",
        "--state-root",
        "--scratch-root",
        "--job-user",
    ] {
        assert!(!flags.contains(set), "{set}");
    }
    let jobs = render(
        AGENT_JOB_FLAGS,
        &values(&[("egress_endpoint", "192.0.2.5:9300")]),
    )
    .expect("the agent's job flags");
    assert!(arguments(&jobs).contains(&"--egress-allow=192.0.2.5:9300".to_owned()));

    let args = render(
        SERVER_ARGS,
        &values(&[
            ("agent_port", "7301"),
            ("job_port", "7302"),
            ("ready_port", "7303"),
            ("metrics_port", "7304"),
            ("secrets", "/scratch/secrets"),
            ("etc", "/scratch/etc"),
            ("state", "/scratch/state"),
        ]),
    )
    .expect("the server's arguments");
    let args = arguments(&args);
    assert_eq!(
        args[..2],
        ["--listen".to_owned(), "127.0.0.1:7301".to_owned()]
    );
    assert!(args.windows(2).any(|w| w == ["--boot", "resume"]));
    assert!(
        args.windows(2)
            .any(|w| w == ["--store", "/scratch/secrets/store.url"])
    );

    for pool in [FARM_POOL, MAC_POOL] {
        let text = render(pool, &values(&[("pool", "blackbox")])).expect("a pool file");
        assert!(text.contains("name = \"blackbox\""));
        assert!(text.contains("heartbeat_interval = \"1s\""));
    }
}

/// A file of the repository, read when the test runs.
fn repository_file(path: &str) -> String {
    let at = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .join(path);
    std::fs::read_to_string(&at).unwrap_or_else(|e| panic!("read {}: {e}", at.display()))
}

#[test]
fn a_tmpfiles_file_is_read_as_systemd_reads_its_directory_lines() {
    // Catches: a later line read over the first (systemd applies the first), or a mode read as
    // decimal.
    let text = "# a comment\nd /a 0711 root root -\nd /a 0700 root root -\nf /file 0600 - - -\nd /b rwx root root -\n\nd /c 0750\n";
    assert_eq!(
        directories(text),
        BTreeMap::from([
            ("/a".to_owned(), Some(0o711)),
            ("/b".to_owned(), None),
            ("/c".to_owned(), Some(0o750)),
        ])
    );
}

#[test]
fn the_packaged_tmpfiles_file_opens_the_walk_and_the_one_of_1013_does_not() {
    // Catches: komira-ai/jobscheduler#1013's package, whose tmpfiles.d file gave the scratch mount
    // point 0700, so that no job's ids could reach its run directory, passing the install smoke;
    // and a sound package failing it.
    let packaged = repository_file("packaging/js-agent/deb/tmpfiles.conf");
    assert_eq!(walk_problems(&packaged), Vec::<String>::new());
    let closed = packaged.replace(
        "d /var/lib/js-agent/scratch 0711 root root -",
        "d /var/lib/js-agent/scratch 0700 root root -",
    );
    assert_ne!(
        closed, packaged,
        "the package declares the scratch mount point 0711"
    );
    assert_eq!(
        walk_problems(&closed),
        [
            "/usr/lib/tmpfiles.d/js-agent-crun.conf gives /var/lib/js-agent/scratch mode 0700: a job's ids cannot search it on the way to the run directory (others need x)"
        ]
    );
    assert_eq!(
        walk_problems(
            "d /var/lib/js-agent 0701 root root -\nd /var/lib/js-agent/scratch 7x1 root root -\n"
        ),
        [
            "/usr/lib/tmpfiles.d/js-agent-crun.conf gives /var/lib/js-agent/scratch a mode that is not octal",
            "/usr/lib/tmpfiles.d/js-agent-crun.conf does not declare /var/lib/js-agent/scratch/runs",
        ]
    );
    assert_eq!(WALK.len(), 3);
    assert_eq!(TMPFILES, "usr/lib/tmpfiles.d/js-agent-crun.conf");
}

/// The text of the install page after the first `start`, up to the closing fence of its block (a line
/// that is exactly ```` ``` ````), without the line break before that fence.
fn page_block(page: &str, start: &str) -> String {
    let at = page
        .find(start)
        .unwrap_or_else(|| panic!("the install page has no {start:?}"));
    let rest = &page[at + start.len()..];
    rest[..rest.find("\n```\n").expect("the block's end")].to_owned()
}

#[test]
fn a_block_of_the_install_page_is_read_to_its_closing_fence() {
    // Catches: a block read past its fence into the next one, or cut at a fence of another
    // language inside it.
    let page = "# P\n\n```toml\n# a\nx = 1\n```sh\ny\n```\n\n```sh\nz\n```\n";
    assert_eq!(page_block(page, "```toml\n# a\n"), "x = 1\n```sh\ny");
    assert_eq!(page_block(page, "```sh\nz"), "");
}

#[test]
fn the_install_smokes_server_and_pool_are_the_install_pages() {
    // Catches: the install page's "Start the server" changed and the install smoke still running
    // the old command line or pool, so that a page whose example no longer starts is not seen.
    let page = repository_file("docs/install.md");
    let pool = page_block(
        &page,
        "```toml\n# agent-pool.toml: the pool the agents join\n",
    );
    assert_eq!(pool, INSTALL_POOL);
    assert!(INSTALL_POOL.contains(&format!("name = \"{INSTALL_POOL_NAME}\"\n")));

    let command = page_block(&page, "\njs-lease-server ");
    let page_flags: Vec<&str> = command
        .split_whitespace()
        .filter(|w| w.starts_with("--"))
        .collect();
    let args = render(
        INSTALL_SERVER_ARGS,
        &values(&[
            ("agent_port", "7300"),
            ("job_port", "7301"),
            ("state", "/s/state"),
            ("client_token", "/s/client-token"),
            ("pool", "/s/agent-pool.toml"),
        ]),
    )
    .expect("the install page's server arguments");
    let args = arguments(&args);
    let shape_flags: Vec<&str> = args
        .iter()
        .map(String::as_str)
        .filter(|w| w.starts_with("--"))
        .collect();
    assert_eq!(shape_flags, page_flags);
    // The page's own values where the smoke does not need its own: the ports it shows and the
    // first start.
    for pair in [
        ["--listen", "127.0.0.1:7300"],
        ["--job-listen", "127.0.0.1:7301"],
        ["--boot", "initialise"],
    ] {
        assert!(command.contains(&pair.join(" ")), "{pair:?} in {command}");
        assert!(args.windows(2).any(|w| w == pair), "{pair:?}");
    }
    // The flags the install smoke adds after the command line, for its agent to be admitted by
    // its certificate, are the ones the page names beside it, and not on the command line.
    for flag in ["--tls-cert", "--tls-key", "--agent-client-ca"] {
        assert!(page.contains(&format!("`{flag}`")), "{flag}");
        assert!(!page_flags.contains(&flag), "{flag}");
    }
}

#[cfg(target_os = "linux")]
#[test]
fn the_server_takes_the_install_pages_command_line_and_pool() {
    // Catches: an install page whose "Start the server" the server refuses (a pool file it cannot
    // place on, a flag it does not know), which the install smoke would then find on the farm.
    use std::os::unix::fs::PermissionsExt as _;
    let dir = js_testkit::dir::TestDir::under(std::env::temp_dir(), "js-blackbox-install-page");
    let put = |name: &str, text: &str, mode: u32| {
        let path = dir.join(name);
        std::fs::write(&path, text).expect("write");
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode)).expect("mode");
        path.display().to_string()
    };
    let client_token = put(
        "client-token",
        "a-client-token-of-at-least-thirty-two-bytes",
        0o600,
    );
    let pool = put("agent-pool.toml", INSTALL_POOL, 0o644);
    let state = dir.join("state").display().to_string();
    let args = render(
        INSTALL_SERVER_ARGS,
        &values(&[
            ("agent_port", "7300"),
            ("job_port", "7301"),
            ("state", &state),
            ("client_token", &client_token),
            ("pool", &pool),
        ]),
    )
    .expect("the install page's server arguments");
    let mut argv = vec!["js-lease-server".to_owned()];
    argv.extend(arguments(&args));
    let cli = js_lease_server::Cli::try_parse_from(argv).expect("the server's flags");
    js_lease_server::Config::from_cli(cli).expect("the server takes the install page's files");
}
