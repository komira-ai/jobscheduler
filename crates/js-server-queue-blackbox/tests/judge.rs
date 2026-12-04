//! The judges of the black-box test of the lease server, on their own: the order of Q1 on
//! placements whose queued times the test sets (an injected clock), the passes of Q2, the
//! counts of Q3 on scrapes written out here, the reader of `/metrics`, the configuration file of
//! a command line, and the packages read back. Nothing here starts a program or opens a socket.

use std::collections::BTreeMap;
use std::io::Read;

use flate2::Compression;
use flate2::read::GzDecoder;
use flate2::write::GzEncoder;
use js_server_queue_blackbox::backfill::{BOUND_PASSES, Started, Tick, bound_kept, held_host};
use js_server_queue_blackbox::config::{ClassedClient, ConfigError, config_file};
use js_server_queue_blackbox::cost::{
    HEARTBEAT_STATEMENTS, HEARTBEATS, IDS_PER_HEARTBEAT, QUEUE_STATUS_WRITES, STORE_CALL_THREADS,
    SUBMIT_STATEMENTS, SUBMITS, Submits, Window, submit_breaks, window_breaks,
};
use js_server_queue_blackbox::deb::{Control, DebError, Entry, archive_member, deb, parents};
use js_server_queue_blackbox::metrics::{NotASample, Scrape};
use js_server_queue_blackbox::order::{CLASS_STEP_MS, Class, Placement, order_breaks};

// ---- metrics ---------------------------------------------------------------------------------

#[test]
fn a_scrape_reads_samples_and_skips_comments_and_blank_lines() {
    let scrape = Scrape::parse(
        "# HELP js_x a count\n# TYPE js_x counter\n\njs_x 3\njs_y{route=\"/a b\"} 2.5\n  js_z   7  \n",
    )
    .expect("a scrape");
    assert_eq!(scrape.get("js_x"), Some(3.0));
    assert_eq!(scrape.get("js_y{route=\"/a b\"}"), Some(2.5));
    assert_eq!(scrape.get("js_z"), Some(7.0));
    assert_eq!(scrape.get("js_absent"), None);
    assert_eq!(Scrape::parse("").expect("empty"), Scrape::default());
}

#[test]
fn a_line_that_is_not_a_sample_is_refused_by_its_number() {
    assert_eq!(
        Scrape::parse("js_x 1\njs_lonely\n"),
        Err(NotASample {
            line: 2,
            text: "js_lonely".to_owned()
        })
    );
    let refused = Scrape::parse("# c\njs_x one\n").expect_err("not a number");
    assert_eq!(
        refused,
        NotASample {
            line: 2,
            text: "js_x one".to_owned()
        }
    );
    assert_eq!(
        refused.to_string(),
        "line 2 of /metrics is not a sample: \"js_x one\""
    );
}

#[test]
fn a_count_is_a_whole_number_from_zero_below_two_to_the_53() {
    let scrape = Scrape::parse("whole 12\nzero 0\nnegative -1\nhalf 1.5\nhuge 1e16\nedge 9e15\n")
        .expect("a scrape");
    assert_eq!(scrape.count("whole"), Some(12));
    assert_eq!(scrape.count("zero"), Some(0));
    assert_eq!(scrape.count("edge"), Some(9_000_000_000_000_000));
    assert_eq!(scrape.count("negative"), None);
    assert_eq!(scrape.count("half"), None);
    assert_eq!(scrape.count("huge"), None);
    assert_eq!(scrape.count("absent"), None);
}

#[test]
fn a_rise_is_none_when_a_count_is_missing_or_fell() {
    let before = Scrape::parse("a 3\nb 5\n").expect("before");
    let after = Scrape::parse("a 10\nb 4\nc 1\n").expect("after");
    assert_eq!(after.rise(&before, "a"), Some(7));
    assert_eq!(after.rise(&after, "a"), Some(0));
    assert_eq!(after.rise(&before, "b"), None, "a count that fell");
    assert_eq!(after.rise(&before, "c"), None, "missing before");
    assert_eq!(before.rise(&after, "c"), None, "missing after");
}

// ---- order (Q1) ------------------------------------------------------------------------------

/// The clock the test sets: minute `m` after a start.
const fn minute(m: u64) -> u64 {
    1_700_000_000_000 + m * 60_000
}

fn placed(job: &str, class: Class, queued_at_ms: u64) -> Placement {
    Placement {
        job: job.to_owned(),
        class,
        queued_at_ms,
    }
}

#[test]
fn the_classes_are_named_as_the_configuration_names_them() {
    assert_eq!(Class::Release.name(), "release");
    assert_eq!(Class::PrCheck.name(), "pr-check");
    assert_eq!(CLASS_STEP_MS, 1_800_000);
}

#[test]
fn a_release_job_ahead_of_older_checks_in_submit_order_breaks_nothing() {
    // The scenario's order: twenty checks a second apart, then the release job.
    let mut order = vec![placed("release-00", Class::Release, minute(1))];
    for at in 0..20 {
        order.push(placed(
            &format!("check-{at:02}"),
            Class::PrCheck,
            minute(0) + at * 1000,
        ));
    }
    assert_eq!(order_breaks(&order), Vec::<String>::new());
    assert_eq!(order_breaks(&[]), Vec::<String>::new());
}

#[test]
fn checks_in_submit_order_ahead_of_the_release_job_break_the_order() {
    // The order before job classes: everything in submit order.
    let order = [
        placed("check-00", Class::PrCheck, minute(0)),
        placed("check-01", Class::PrCheck, minute(0) + 1000),
        placed("release-00", Class::Release, minute(1)),
    ];
    assert_eq!(
        order_breaks(&order),
        [
            "the pr-check job check-00 was placed before the release job release-00, submitted 60000 ms after it: a release job goes ahead of every pr-check job submitted less than 30 min before it",
            "the pr-check job check-01 was placed before the release job release-00, submitted 59000 ms after it: a release job goes ahead of every pr-check job submitted less than 30 min before it",
        ]
    );
}

#[test]
fn a_check_submitted_after_the_release_job_and_placed_first_breaks_the_order() {
    let order = [
        placed("check-late", Class::PrCheck, minute(5)),
        placed("release-00", Class::Release, minute(1)),
    ];
    assert_eq!(
        order_breaks(&order),
        [
            "the pr-check job check-late was placed before the release job release-00, submitted 0 ms after it: a release job goes ahead of every pr-check job submitted less than 30 min before it"
        ]
    );
}

#[test]
fn a_check_older_by_the_whole_class_step_may_go_first_and_one_ms_less_may_not() {
    let release = minute(40);
    let old = [
        placed("check-old", Class::PrCheck, release - CLASS_STEP_MS),
        placed("release-00", Class::Release, release),
    ];
    assert_eq!(order_breaks(&old), Vec::<String>::new());
    let young = [
        placed("check-young", Class::PrCheck, release - CLASS_STEP_MS + 1),
        placed("release-00", Class::Release, release),
    ];
    assert_eq!(
        order_breaks(&young),
        [
            "the pr-check job check-young was placed before the release job release-00, submitted 1799999 ms after it: a release job goes ahead of every pr-check job submitted less than 30 min before it"
        ]
    );
}

#[test]
fn a_class_placed_out_of_submit_order_breaks_the_order() {
    let order = [
        placed("release-01", Class::Release, minute(2)),
        placed("release-00", Class::Release, minute(1)),
        placed("check-01", Class::PrCheck, minute(0)),
        placed("check-00", Class::PrCheck, minute(0)),
    ];
    assert_eq!(
        order_breaks(&order),
        [
            "release-01 (release) was placed before release-00, which was submitted before it in the same class",
            "check-01 (pr-check) was placed before check-00, which was submitted before it in the same class",
        ]
    );
}

// ---- backfill (Q2) ---------------------------------------------------------------------------

fn hosts() -> Vec<String> {
    ["standin-0", "standin-1", "standin-2"]
        .map(str::to_owned)
        .to_vec()
}

fn tick(pass: u64, big_host: Option<&str>, smalls: &[(&str, u32)]) -> Tick {
    Tick {
        pass,
        big_host: big_host.map(str::to_owned),
        smalls_by_host: smalls.iter().map(|(h, n)| ((*h).to_owned(), *n)).collect(),
    }
}

#[test]
fn small_jobs_on_every_host_but_one_hold_that_one_for_the_big_job() {
    let ticks = [
        tick(4, None, &[("standin-1", 3), ("standin-2", 3)]),
        tick(5, None, &[("standin-1", 3), ("standin-2", 3)]),
    ];
    assert_eq!(held_host(&hosts(), &ticks), Ok("standin-0".to_owned()));
}

#[test]
fn no_pass_read_holds_no_host() {
    assert_eq!(
        held_host(&hosts(), &[]),
        Err("no pass of the server was read".to_owned())
    );
}

#[test]
fn a_pass_with_no_small_job_placed_is_the_waiting_job_closing_every_host() {
    // The order before backfill: nothing behind the big job is placed.
    let ticks = [tick(4, None, &[("standin-1", 3)]), tick(5, None, &[])];
    assert_eq!(
        held_host(&hosts(), &ticks),
        Err("pass 5: no small job was placed while the big job waited, though the hosts had room for them: the waiting job closed every host to the queue behind it".to_owned())
    );
    let zero = [tick(4, None, &[("standin-1", 0)])];
    assert!(held_host(&hosts(), &zero).is_err_and(|e| e.starts_with("pass 4: no small job")));
}

#[test]
fn the_big_job_placed_on_a_host_without_room_is_refused() {
    let ticks = [tick(4, Some("standin-1"), &[("standin-2", 3)])];
    assert_eq!(
        held_host(&hosts(), &ticks),
        Err("pass 4: the big job was placed on standin-1, which had no room for it".to_owned())
    );
}

#[test]
fn small_jobs_on_every_host_hold_none() {
    let ticks = [
        tick(4, None, &[("standin-0", 1), ("standin-1", 3)]),
        tick(5, None, &[("standin-2", 3)]),
    ];
    assert_eq!(
        held_host(&hosts(), &ticks),
        Err("small jobs were placed on every host (standin-0, standin-1, standin-2), so none was held for the big job".to_owned())
    );
}

#[test]
fn two_hosts_without_small_jobs_hold_too_many() {
    let ticks = [tick(4, None, &[("standin-1", 3)])];
    assert_eq!(
        held_host(&hosts(), &ticks),
        Err("2 hosts took no small job (standin-0, standin-2): the big job holds one host, the others take the queue behind it".to_owned())
    );
}

fn started(host: &str, pass: u64) -> Started {
    Started {
        host: host.to_owned(),
        pass,
    }
}

#[test]
fn the_big_job_on_its_host_within_the_bound_keeps_it() {
    assert_eq!(BOUND_PASSES, 3);
    assert_eq!(
        bound_kept("standin-0", 10, Some(&started("standin-0", 11)), &[]),
        Ok(())
    );
    assert_eq!(
        bound_kept("standin-0", 10, Some(&started("standin-0", 13)), &[]),
        Ok(())
    );
}

#[test]
fn the_big_job_past_the_bound_or_still_queued_breaks_it() {
    assert_eq!(
        bound_kept("standin-0", 10, Some(&started("standin-0", 14)), &[]),
        Err("the big job was placed 4 passes after standin-0 emptied, more than 3".to_owned())
    );
    assert_eq!(
        bound_kept("standin-0", 10, None, &[]),
        Err(
            "the big job was still queued 3 passes after standin-0, the host it held, emptied"
                .to_owned()
        )
    );
}

#[test]
fn the_big_job_on_another_host_or_behind_small_jobs_breaks_the_bound() {
    assert_eq!(
        bound_kept("standin-0", 10, Some(&started("standin-1", 11)), &[]),
        Err("the big job was placed on standin-1, not on standin-0, the host it held".to_owned())
    );
    let ahead = ["small-007".to_owned(), "small-008".to_owned()];
    assert_eq!(
        bound_kept("standin-0", 10, Some(&started("standin-0", 11)), &ahead),
        Err("small jobs were placed on standin-0 before the big job it was held for: small-007, small-008".to_owned())
    );
}

// ---- cost (Q3) -------------------------------------------------------------------------------

/// A scrape of the counts Q3 reads, each `None` left out.
fn counts(
    threads: Option<u64>,
    beats: Option<u64>,
    beat_statements: u64,
    status_writes: Option<u64>,
) -> Scrape {
    let mut text = String::new();
    if let Some(threads) = threads {
        text += &format!("{STORE_CALL_THREADS} {threads}\n");
    }
    if let Some(beats) = beats {
        text += &format!("{HEARTBEATS} {beats}\n{HEARTBEAT_STATEMENTS} {beat_statements}\n");
    }
    if let Some(writes) = status_writes {
        text += &format!("{QUEUE_STATUS_WRITES} {writes}\n");
    }
    Scrape::parse(&text).expect("a scrape")
}

/// A window at `queued` of 80 heartbeats costing `per_beat` statements each, the store threads
/// and queue statuses as given.
fn window(
    queued: u64,
    per_beat: u64,
    threads: Option<u64>,
    writes: (u64, u64),
    ids_taken: u64,
) -> Window {
    Window {
        queued,
        before: counts(threads, Some(100), 1000, Some(writes.0)),
        after: counts(threads, Some(180), 1000 + 80 * per_beat, Some(writes.1)),
        heartbeats: 80,
        ids_taken,
    }
}

#[test]
fn heartbeats_at_a_flat_cost_with_no_thread_or_status_write_keep_the_contract() {
    // The fixed server: 32 statements a heartbeat at both lengths, a few pool threads.
    let short = window(20, 32, Some(0), (5, 5), 12);
    let long = window(2000, 32, Some(0), (40, 40), 12);
    assert_eq!(window_breaks(&short, &long), Vec::<String>::new());
    // Cheaper over the long queue is no break either.
    assert_eq!(
        window_breaks(&short, &window(2000, 31, Some(0), (40, 40), 0)),
        Vec::<String>::new()
    );
}

#[test]
fn a_heartbeat_that_costs_more_over_the_long_queue_breaks_the_contract() {
    let short = window(20, 32, Some(0), (5, 5), 0);
    let long = window(2000, 33, Some(0), (40, 40), 0);
    assert_eq!(
        window_breaks(&short, &long),
        [
            "a heartbeat cost 2560/80 statements at 20 queued jobs and 2640/80 at 2000: the cost grows with the queue"
        ]
    );
}

#[test]
fn store_threads_thread_ids_and_status_writes_each_break_the_contract() {
    // One threshold below and at it: 4 ids a heartbeat over 80 heartbeats is 320.
    let short = window(20, 32, Some(3), (5, 7), IDS_PER_HEARTBEAT * 80 - 1);
    let long = window(2000, 32, Some(0), (40, 40), IDS_PER_HEARTBEAT * 80);
    assert_eq!(
        window_breaks(&short, &long),
        [
            "at 20 queued jobs the store has started 3 threads for its calls: it starts none",
            "at 20 queued jobs the passes wrote 2 queue statuses while only heartbeats that changed nothing came in",
            "at 2000 queued jobs 320 thread ids were taken while 80 heartbeats were answered: the server starts threads for its store calls",
        ]
    );
}

#[test]
fn a_release_without_the_counters_breaks_the_contract_by_naming_them() {
    // A release from before the counters: no thread count, no per-route counts, no status writes;
    // and the thread ids of a thread a statement.
    let bare = |queued| Window {
        queued,
        before: Scrape::default(),
        after: Scrape::default(),
        heartbeats: 80,
        ids_taken: 4800,
    };
    assert_eq!(
        window_breaks(&bare(20), &bare(2000)),
        [
            "at 20 queued jobs the server's /metrics has no js_store_call_threads_total: a release from before it does not count the threads its store starts",
            "at 20 queued jobs 4800 thread ids were taken while 80 heartbeats were answered: the server starts threads for its store calls",
            "at 20 queued jobs the server's /metrics has no count js_queue_status_writes_total: a release from before it does not count it",
            "at 2000 queued jobs the server's /metrics has no js_store_call_threads_total: a release from before it does not count the threads its store starts",
            "at 2000 queued jobs 4800 thread ids were taken while 80 heartbeats were answered: the server starts threads for its store calls",
            "at 2000 queued jobs the server's /metrics has no count js_queue_status_writes_total: a release from before it does not count it",
            "at 20 queued jobs the server's /metrics has no count js_requests_total{route=\"/v1/agent/heartbeat\"}: a release from before it does not count it",
            "at 2000 queued jobs the server's /metrics has no count js_requests_total{route=\"/v1/agent/heartbeat\"}: a release from before it does not count it",
        ]
    );
}

#[test]
fn a_window_with_no_heartbeat_counted_or_statements_missing_is_named() {
    let short = window(20, 32, Some(0), (5, 5), 0);
    let mut silent = window(2000, 32, Some(0), (40, 40), 0);
    silent.after = counts(Some(0), Some(100), 1000, Some(40));
    assert_eq!(
        window_breaks(&short, &silent),
        [
            "at 2000 queued jobs the server counted no request of js_requests_total{route=\"/v1/agent/heartbeat\"}"
        ]
    );
    let mut no_statements = window(2000, 32, Some(0), (40, 40), 0);
    no_statements.after = Scrape::parse(&format!(
        "{STORE_CALL_THREADS} 0\n{HEARTBEATS} 180\n{QUEUE_STATUS_WRITES} 40\n"
    ))
    .expect("a scrape");
    assert_eq!(
        window_breaks(&no_statements, &short),
        [
            "at 2000 queued jobs the server's /metrics has no count js_request_statements_total{route=\"/v1/agent/heartbeat\"}: a release from before it does not count it"
        ]
    );
}

fn submits(queued: u64, calls: u64, statements: u64) -> Submits {
    Submits {
        queued,
        before: Scrape::parse(&format!("{SUBMITS} 10\n{SUBMIT_STATEMENTS} 130\n")).expect("before"),
        after: Scrape::parse(&format!(
            "{SUBMITS} {}\n{SUBMIT_STATEMENTS} {}\n",
            10 + calls,
            130 + statements
        ))
        .expect("after"),
    }
}

#[test]
fn a_submit_at_a_flat_cost_keeps_the_contract_and_a_growing_one_breaks_it() {
    assert_eq!(
        submit_breaks(&submits(20, 5, 65), &submits(2000, 5, 65)),
        Vec::<String>::new()
    );
    assert_eq!(
        submit_breaks(&submits(20, 5, 65), &submits(2000, 5, 66)),
        [
            "a SubmitJob call cost 65/5 statements at 20 queued jobs and 66/5 at 2000: the cost grows with the queue"
        ]
    );
}

#[test]
fn a_submit_window_without_counts_or_calls_is_named() {
    let bare = Submits {
        queued: 20,
        before: Scrape::default(),
        after: Scrape::default(),
    };
    assert_eq!(
        submit_breaks(&bare, &submits(2000, 0, 0)),
        [
            "at 20 queued jobs the server's /metrics has no count js_requests_total{route=\"SubmitJob\"}: a release from before it does not count it",
            "at 2000 queued jobs the server counted no request of js_requests_total{route=\"SubmitJob\"}",
        ]
    );
}

// ---- config ----------------------------------------------------------------------------------

fn words(line: &str) -> Vec<String> {
    line.split_whitespace().map(str::to_owned).collect()
}

fn pools() -> BTreeMap<String, String> {
    BTreeMap::from([(
        "/etc/pool.toml".to_owned(),
        "name = \"farm\"\nmax_machines = 6\n[capabilities]\narch = \"x86_64\"\n".to_owned(),
    )])
}

#[test]
fn the_farm_flags_become_the_keys_that_take_their_places() {
    let argv = words(
        "--listen 127.0.0.1:1 --job-listen 127.0.0.1:2 --token-file /s/token --agent-token-file /s/agents \
         --agent-pool-config /etc/pool.toml --client-token farm=/s/farm --client-token ops:admin=/s/ops \
         --cold-cpu-millis-on macos=1500 --cold-cpu-millis-on linux=4000 --cold-memory-bytes-on macos=6442450944 \
         --tick 1s --cpu-slack 1.1 --cold-cpu-millis 4000 --require-host-cert",
    );
    let clients = [
        ClassedClient {
            name: "release-client".to_owned(),
            token_file: "/s/release".to_owned(),
            class: Class::Release,
        },
        ClassedClient {
            name: "check-client".to_owned(),
            token_file: "/s/check".to_owned(),
            class: Class::PrCheck,
        },
    ];
    let file = config_file(&argv, &pools(), "127.0.0.1:9", &clients).expect("a configuration");
    let read: toml::Table = toml::from_str(&file).expect("the file is TOML");
    let expected: toml::Table = toml::from_str(
        r#"
        [server]
        agent_listen = "127.0.0.1:1"
        listen = "127.0.0.1:9"
        job_listen = "127.0.0.1:2"
        client_token_file = "/s/token"
        tick = "1s"
        cpu_slack = "1.1"
        cold_cpu_millis = 4000
        require_host_cert = true
        cold_cpu_millis_on = { macos = 1500, linux = 4000 }
        cold_memory_bytes_on = { macos = 6442450944 }

        [[pool]]
        name = "farm"
        max_machines = 6
        kind = "joined"
        capabilities = { arch = "x86_64" }

        [[client]]
        name = "farm"
        token_file = "/s/farm"

        [[client]]
        name = "ops"
        role = "admin"
        token_file = "/s/ops"

        [[client]]
        name = "release-client"
        token_file = "/s/release"
        class = "release"

        [[client]]
        name = "check-client"
        token_file = "/s/check"
        class = "pr-check"
        "#,
    )
    .expect("the expected file");
    assert_eq!(read, expected);
}

#[test]
fn a_command_line_with_no_pool_or_client_has_only_a_server_table() {
    let file = config_file(&words("--tick 1s"), &BTreeMap::new(), "127.0.0.1:9", &[])
        .expect("a configuration");
    assert_eq!(file, "[server]\ntick = \"1s\"\n");
}

#[test]
fn a_command_line_that_cannot_be_written_is_refused_by_name() {
    let refused =
        |line: &str| config_file(&words(line), &pools(), "127.0.0.1:9", &[]).expect_err("refused");
    assert_eq!(refused("tick 1s"), ConfigError::NotAFlag("tick".to_owned()));
    assert_eq!(
        refused("--client-token farm"),
        ConfigError::NotAPair {
            flag: "--client-token".to_owned(),
            value: "farm".to_owned()
        }
    );
    assert_eq!(
        refused("--cold-cpu-millis-on macos"),
        ConfigError::NotAPair {
            flag: "--cold-cpu-millis-on".to_owned(),
            value: "macos".to_owned()
        }
    );
    assert_eq!(
        refused("--cold-memory-bytes-on macos=lots"),
        ConfigError::NotANumber {
            flag: "--cold-memory-bytes-on".to_owned(),
            value: "macos=lots".to_owned()
        }
    );
    assert_eq!(
        refused("--agent-pool-config /etc/other.toml"),
        ConfigError::NoPoolFile("/etc/other.toml".to_owned())
    );
    let broken = BTreeMap::from([("/p".to_owned(), "name = ".to_owned())]);
    let refusal = config_file(
        &words("--agent-pool-config /p"),
        &broken,
        "127.0.0.1:9",
        &[],
    )
    .expect_err("refused");
    assert!(
        matches!(&refusal, ConfigError::PoolFile { path, .. } if path == "/p"),
        "{refusal:?}"
    );
    assert!(
        refusal
            .to_string()
            .starts_with("the pool file /p is not TOML: "),
        "{refusal}"
    );
    assert_eq!(
        ConfigError::NotAFlag("x".to_owned()).to_string(),
        "`x` stands where a flag of the server's command line was expected"
    );
    assert_eq!(
        ConfigError::NotAPair {
            flag: "--f".to_owned(),
            value: "v".to_owned()
        }
        .to_string(),
        "`--f v`: the value is not NAME=VALUE"
    );
    assert_eq!(
        ConfigError::NotANumber {
            flag: "--f".to_owned(),
            value: "a=b".to_owned()
        }
        .to_string(),
        "`--f a=b`: the value does not end in a whole number"
    );
    assert_eq!(
        ConfigError::NoPoolFile("/q".to_owned()).to_string(),
        "the pool file /q was not given"
    );
}

// ---- deb -------------------------------------------------------------------------------------

/// The members of the `ar` archive `bytes`, by name, in order.
fn ar_members(bytes: &[u8]) -> Vec<(String, Vec<u8>)> {
    assert_eq!(&bytes[..8], b"!<arch>\n");
    let mut at = 8;
    let mut members = Vec::new();
    while at < bytes.len() {
        let header = std::str::from_utf8(&bytes[at..at + 60]).expect("an ASCII header");
        assert_eq!(&header[58..], "`\n");
        assert_eq!(
            header[16..48].split_whitespace().collect::<Vec<_>>(),
            ["0", "0", "0", "100644"]
        );
        let name = header[..16].trim_end().to_owned();
        let size: usize = header[48..58].trim_end().parse().expect("a size");
        let data = bytes[at + 60..at + 60 + size].to_vec();
        at += 60 + size + size % 2;
        members.push((name, data));
    }
    assert_eq!(
        at,
        bytes.len(),
        "the members end the archive, each padded to an even length"
    );
    members
}

/// One entry of a tar as the tests compare it: path, kind (`d`, `f` or `l`), mode, (uid, gid,
/// mtime), and contents or link target.
type TarEntry = (String, char, u32, (u64, u64, u64), Vec<u8>);

/// The entries of the gzip'd tar `gz`.
fn tar_entries(gz: &[u8]) -> Vec<TarEntry> {
    let mut archive = tar::Archive::new(GzDecoder::new(gz));
    let mut out = Vec::new();
    for entry in archive.entries().expect("a tar") {
        let mut entry = entry.expect("an entry");
        let header = entry.header().clone();
        let kind = match header.entry_type() {
            tar::EntryType::Directory => 'd',
            tar::EntryType::Regular => 'f',
            tar::EntryType::Symlink => 'l',
            other => panic!("an entry of kind {other:?}"),
        };
        let mut body = Vec::new();
        if kind == 'l' {
            body = entry.link_name_bytes().expect("a target").into_owned();
        } else {
            entry.read_to_end(&mut body).expect("its bytes");
        }
        let path = entry.path().expect("a path").to_string_lossy().into_owned();
        let owner = (
            header.uid().expect("uid"),
            header.gid().expect("gid"),
            header.mtime().expect("mtime"),
        );
        out.push((path, kind, header.mode().expect("mode"), owner, body));
    }
    out
}

fn control(description: &str) -> Control {
    Control {
        package: "pkg".to_owned(),
        version: "0".to_owned(),
        description: description.to_owned(),
    }
}

#[test]
fn a_package_is_debian_binary_then_control_then_data_owned_by_root_with_no_time() {
    let entries = [
        Entry::Dir {
            path: "usr".to_owned(),
        },
        Entry::Dir {
            path: "usr/bin".to_owned(),
        },
        Entry::File {
            path: "usr/bin/tool".to_owned(),
            mode: 0o755,
            bytes: b"#!x\n".to_vec(),
        },
        Entry::Link {
            path: "usr/bin/alias".to_owned(),
            target: "tool".to_owned(),
        },
    ];
    let members = ar_members(&deb(&control("a tool"), &entries).expect("a package"));
    let names: Vec<&str> = members.iter().map(|(n, _)| n.as_str()).collect();
    assert_eq!(names, ["debian-binary", "control.tar.gz", "data.tar.gz"]);
    assert_eq!(members[0].1, b"2.0\n");
    assert_eq!(
        tar_entries(&members[1].1),
        [(
            "control".to_owned(),
            'f',
            0o644,
            (0, 0, 0),
            b"Package: pkg\nVersion: 0\nArchitecture: amd64\nMaintainer: komira-ai/jobscheduler\nDescription: a tool\n".to_vec()
        )]
    );
    assert_eq!(
        tar_entries(&members[2].1),
        [
            ("usr".to_owned(), 'd', 0o755, (0, 0, 0), Vec::new()),
            ("usr/bin".to_owned(), 'd', 0o755, (0, 0, 0), Vec::new()),
            (
                "usr/bin/tool".to_owned(),
                'f',
                0o755,
                (0, 0, 0),
                b"#!x\n".to_vec()
            ),
            (
                "usr/bin/alias".to_owned(),
                'l',
                0o777,
                (0, 0, 0),
                b"tool".to_vec()
            ),
        ]
    );
    assert_eq!(entries[0].path(), "usr");
    assert_eq!(entries[2].path(), "usr/bin/tool");
    assert_eq!(entries[3].path(), "usr/bin/alias");
}

#[test]
fn members_of_odd_and_even_lengths_are_both_padded_to_keep_the_archive_readable() {
    // The control member's length follows its description; among these, both parities occur.
    let mut lengths = Vec::new();
    for n in 0..16 {
        let members = ar_members(&deb(&control(&"d".repeat(n * 7 + 1)), &[]).expect("a package"));
        lengths.push(members[1].1.len() % 2);
    }
    assert!(lengths.contains(&0) && lengths.contains(&1), "{lengths:?}");
}

#[test]
fn an_entry_that_climbs_out_of_the_root_is_refused_by_its_path() {
    let refused = deb(
        &control("x"),
        &[Entry::File {
            path: "../etc/x".to_owned(),
            mode: 0o644,
            bytes: Vec::new(),
        }],
    )
    .expect_err("refused");
    assert!(
        matches!(&refused, DebError::Entry { path, .. } if path == "../etc/x"),
        "{refused:?}"
    );
    assert!(
        refused
            .to_string()
            .starts_with("../etc/x cannot be put into a package: "),
        "{refused}"
    );
}

/// A release archive: gzip'd tar of `entries`, as a release lays its program out.
fn release(entries: &[(&str, tar::EntryType, &[u8])]) -> Vec<u8> {
    let mut builder = tar::Builder::new(Vec::new());
    for (path, kind, bytes) in entries {
        let mut header = tar::Header::new_gnu();
        header.set_entry_type(*kind);
        header.set_mode(0o755);
        header.set_size(bytes.len() as u64);
        builder
            .append_data(&mut header, path, *bytes)
            .expect("an entry");
    }
    let mut gz = GzEncoder::new(Vec::new(), Compression::default());
    std::io::Write::write_all(&mut gz, &builder.into_inner().expect("a tar")).expect("gzip");
    gz.finish().expect("gzip")
}

#[test]
fn the_program_is_read_out_of_the_release_archive_by_its_name() {
    let archive = release(&[
        (
            "js-lease-server-0.1.609/js-lease-server",
            tar::EntryType::Directory,
            b"",
        ),
        (
            "js-lease-server-0.1.609/README",
            tar::EntryType::Regular,
            b"read me",
        ),
        (
            "js-lease-server-0.1.609/bin/js-lease-server",
            tar::EntryType::Regular,
            b"\x7fELF server",
        ),
        (
            "js-lease-server-0.1.609/other/js-lease-server",
            tar::EntryType::Regular,
            b"second",
        ),
    ]);
    assert_eq!(
        archive_member(&archive, "js-lease-server"),
        Ok(b"\x7fELF server".to_vec())
    );
    assert_eq!(
        archive_member(&archive, "js-agent"),
        Err(DebError::NoMember("js-agent".to_owned()))
    );
    assert_eq!(
        DebError::NoMember("x".to_owned()).to_string(),
        "the release archive holds no file named x"
    );
}

#[test]
fn an_archive_that_is_not_gzip_or_tar_is_refused() {
    let refused = archive_member(b"not an archive at all", "js-lease-server").expect_err("refused");
    assert!(matches!(refused, DebError::Io(_)), "{refused:?}");
    assert!(
        refused
            .to_string()
            .starts_with("an archive cannot be read or written: "),
        "{refused}"
    );
    // gzip of bytes that are not a tar: the entry read fails.
    let mut gz = GzEncoder::new(Vec::new(), Compression::default());
    std::io::Write::write_all(&mut gz, &[7u8; 700]).expect("gzip");
    let refused =
        archive_member(&gz.finish().expect("gzip"), "js-lease-server").expect_err("refused");
    assert!(matches!(refused, DebError::Io(_)), "{refused:?}");
}

#[test]
fn the_directories_of_a_path_come_outermost_first() {
    let dir = |path: &str| Entry::Dir {
        path: path.to_owned(),
    };
    assert_eq!(
        parents("usr/lib/js-server-queue-blackbox/pg_run"),
        [
            dir("usr"),
            dir("usr/lib"),
            dir("usr/lib/js-server-queue-blackbox")
        ]
    );
    assert_eq!(parents("control"), Vec::<Entry>::new());
}
