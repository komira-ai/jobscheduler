//! What the downloads suite judges by and builds from (`js_blackbox::downloads`), on its own: the
//! shapes it fills in, the tree and the command of a job, the readers of `job-build`'s, the store's
//! and the firewall's output, and the judges, on answers written out here. Nothing here starts a
//! program, opens a socket or boots a VM.

use std::collections::{BTreeMap, BTreeSet};

use base64::Engine as _;
use js_blackbox::downloads::{
    AGENT_JOB_FLAGS, BUCKET, Change, Download, Firewall, JOB_BUILD, Observed, POOL, REFUSED,
    STORE_CONFIG, Store, Target, built, changed, command, job_body, key, landed, listing,
    mispinned, refused, sha256, store_listens, tree,
};
use js_blackbox::vm::{SHELL_FILES, shell_layer_with};
use js_blackbox::{FARM_POOL, render};
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

/// A key, and a result's hash.
const HEX: &str = "0b141ebf2f7f92c5d5f50489e64ff297ffe27ad6b44c3f3e8615d9d20449bb1b";

/// The target every judge is given.
const LABEL: &str = "root//d:f (root//cfg:linux#b1009a36130db53e)";

/// The URL every judge is given.
const URL: &str = "http://192.0.2.20:8080/file.bin";

fn target() -> Target {
    Target {
        label: LABEL.to_owned(),
        key: HEX.to_owned(),
    }
}

/// The result of a job whose command exited `code` with these outputs.
fn exited(code: i32, stdout: &str, stderr: &str) -> Value {
    let b64 = |text: &str| base64::engine::general_purpose::STANDARD.encode(text);
    json!({
        "reason": "RESULT_REASON_EXIT",
        "exitCode": code,
        "stdoutTail": b64(stdout),
        "stderrTail": b64(stderr),
    })
}

fn set(keys: &[&str]) -> BTreeSet<String> {
    keys.iter().map(|k| (*k).to_owned()).collect()
}

/// The lines of `text` that are not empty and not a comment.
fn lines(text: &str) -> Vec<&str> {
    text.lines()
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .collect()
}

/// Asserts that the suite's pool renders as the farm's does without the two capabilities its agent
/// does not report, and keeps the farm's egress ceiling.
#[test]
fn the_pool_is_the_farms_with_its_egress_and_without_its_trees() {
    let values = BTreeMap::from([("pool", "blackbox".to_owned())]);
    let pool = render(POOL, &values).expect("the pool");
    let farm = render(FARM_POOL, &values).expect("the farm's pool");
    let farm: Vec<&str> = lines(&farm)
        .into_iter()
        .filter(|l| !l.contains("layered-rootfs") && !l.contains("mount-provider"))
        .collect();
    assert_eq!(lines(&pool), farm);
    assert!(farm.contains(&"egress = \"allow-list\""));
}

/// Asserts that the agent's job flags name the registry and the allow-list level and admit no
/// endpoint of their own: each one a job reaches is a phase's.
#[test]
fn the_job_flags_set_the_allow_list_and_admit_nothing() {
    let values = BTreeMap::from([("registry", "127.0.0.1:5000/blackbox/".to_owned())]);
    let flags = render(AGENT_JOB_FLAGS, &values).expect("the flags");
    assert_eq!(
        lines(&flags),
        [
            "--image-allow-loopback=127.0.0.1:5000/blackbox/",
            "--egress=allow-list"
        ]
    );
}

/// Asserts that the store's configuration renders with each value in its place, and is refused
/// without one.
#[test]
fn the_store_config_names_its_address_bucket_key_and_directories() {
    let mut values = BTreeMap::from([
        ("address", "192.0.2.10".to_owned()),
        ("bucket", BUCKET.to_owned()),
        ("access_key", "/s/access-key".to_owned()),
        ("hot", "/s/hot".to_owned()),
        ("cold", "/s/cold".to_owned()),
    ]);
    let config = render(STORE_CONFIG, &values).expect("the configuration");
    for line in [
        "addresses = [\"192.0.2.10:0\"]",
        "bucket          = \"farm\"",
        "access_key_file = \"/s/access-key\"",
        "path   = \"/s/hot\"",
        "path = \"/s/cold\"",
    ] {
        assert!(lines(&config).contains(&line), "{line} in {config}");
    }
    values.remove("cold");
    assert_eq!(
        render(STORE_CONFIG, &values),
        Err("the placeholder {cold} has no value".to_owned())
    );
}

/// Asserts that a download is pinned to the bytes' own SHA-256 and size, and that its tree declares
/// it, with its note, in the one target the suite builds.
#[test]
fn a_tree_declares_the_download_as_it_is_pinned() {
    let download = Download::of(URL, b"abc", "a note");
    assert_eq!(
        download,
        Download {
            url: URL.to_owned(),
            sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad".to_owned(),
            size: 3,
            note: "a note".to_owned(),
        }
    );
    let files: BTreeMap<&str, String> = tree(&download).into_iter().collect();
    assert_eq!(
        files.keys().copied().collect::<Vec<_>>(),
        [
            "RULES.toml",
            "cfg/RULES",
            "d/RULES",
            "d/defs.bzl",
            "prelude/prelude.bzl"
        ]
    );
    assert_eq!(
        files["d/RULES"],
        format!(
            "load(\"//d:defs.bzl\", \"dl\")\ndl(name = \"f\", url = \"{URL}\", sha256 = \"{}\", size = 3, note = \"a note\")\n",
            sha256(b"abc")
        )
    );
    assert!(
        files["d/defs.bzl"].contains("\n    ctx.actions.write(\"note.txt\", ctx.attrs.note)\n")
    );
}

/// Asserts the command over each store, and that without a key it is given one no target has.
#[test]
fn a_command_names_its_store_and_its_key() {
    let s3 = Store::S3 {
        at: "192.0.2.10:9000".parse().expect("an address"),
        credentials: "/etc/key",
    };
    assert_eq!(
        command("/t", &s3, Some(HEX)).join(" "),
        format!(
            "{JOB_BUILD} job-build --tree /t --endpoint http://192.0.2.10:9000 --bucket farm --credentials-file /etc/key --target //d:f --platform //cfg:linux --principal ci --class trusted --key {HEX}"
        )
    );
    assert_eq!(
        command("/t", &Store::Directory("/s"), None).join(" "),
        format!(
            "{JOB_BUILD} job-build --tree /t --store /s --target //d:f --platform //cfg:linux --principal ci --class trusted --key {}",
            "0".repeat(64)
        )
    );
}

/// Asserts that a job runs the command in the image at the network level `allow-list`.
#[test]
fn a_job_runs_its_command_at_the_level_allow_list() {
    let line = ["/usr/bin/buildrules".to_owned(), "job-build".to_owned()];
    let body = job_body("lands", "img", &line);
    let spec = &body["spec"];
    assert_eq!(spec["jobId"], json!("lands"));
    assert_eq!(spec["image"], json!("img"));
    assert_eq!(
        spec["args"],
        json!(["-c", "exec /usr/bin/buildrules job-build"])
    );
    assert_eq!(spec["network"], json!("NETWORK_LEVEL_ALLOW_LIST"));
}

/// Asserts that the shell's image takes further files, each in its directory, and that they
/// change the layer.
#[test]
fn an_image_holds_further_files_beside_the_shell() {
    let shell: Vec<Vec<u8>> = SHELL_FILES.iter().map(|f| f.as_bytes().to_vec()).collect();
    let extra = [("var/lib/x/f".to_owned(), b"bytes".to_vec())];
    let layer = shell_layer_with(&shell, &extra).expect("the layer");
    let tar = flate2::read::GzDecoder::new(layer.gzip.as_slice());
    let mut archive = tar::Archive::new(tar);
    let paths: Vec<String> = archive
        .entries()
        .expect("entries")
        .map(|e| {
            e.expect("entry")
                .path()
                .expect("path")
                .display()
                .to_string()
        })
        .collect();
    let at = |path: &str| paths.iter().position(|p| p == path).expect(path);
    assert!(at("var/") < at("var/lib/"));
    assert!(at("var/lib/x/") < at("var/lib/x/f"));
    assert!(at("usr/bin/dash") < at("var/lib/x/f"));
    let without = shell_layer_with(&shell, &[]).expect("the layer");
    assert_ne!(without.diff_id, layer.diff_id);
}

/// Asserts that the target and its key are read from the line `job-build` refuses a wrong key
/// with, and that any other output is refused with what it was.
#[test]
fn a_key_is_read_from_the_refusal_of_a_wrong_one() {
    let line = format!(
        "buildrules: job-build: {LABEL}: its key at this tree is {HEX}, not the expected {}\n",
        "0".repeat(64)
    );
    assert_eq!(key(&line), Ok(target()));
    for other in [
        String::new(),
        "buildrules: job-build: no such target\n".to_owned(),
        line.replace("buildrules: ", ""),
        line.replace(", not", " not"),
        line.replace(HEX, "0b14"),
        line.replace(HEX, &HEX.to_uppercase()),
    ] {
        assert_eq!(
            key(&other),
            Err(format!("job-build named no key: {other:?}"))
        );
    }
}

/// Asserts that a build is one that exits 0 and says it wrote the target having run the actions
/// expected; any other count, hash, exit or word, and a result found and not built, is refused.
#[test]
fn a_built_target_is_told_from_any_other_end() {
    let said = format!("built {HEX} shared written ran 2\n");
    assert_eq!(built(&exited(0, &said, ""), 2), Ok(()));
    assert_eq!(
        built(&exited(0, &said, "a word"), 1),
        Err(format!(
            "not a target built with 1 actions run: exit Some(0), standard output {said:?}, standard error \"a word\""
        ))
    );
    for (code, other) in [
        (1, said.clone()),
        (0, String::new()),
        (0, format!("hit {HEX} shared\n")),
        (0, format!("built {HEX} shared existed ran 2\n")),
        (0, "built 0b14 shared written ran 2\n".to_owned()),
    ] {
        assert!(built(&exited(code, &other, ""), 2).is_err(), "{other}");
    }
}

/// Asserts that a job that never ran its command to an exit, and one whose outputs cannot be read,
/// are no end a judge takes.
#[test]
fn a_job_that_did_not_exit_is_refused() {
    let lost = json!({"reason": "RESULT_REASON_START_FAILED"});
    let why = Err(format!("the command did not run to its exit: {lost}"));
    assert_eq!(built(&lost, 2), why);
    assert_eq!(refused(&lost, &target(), URL), why);
    let mut stdout = exited(0, "", "");
    stdout["stdoutTail"] = json!(5);
    assert_eq!(
        built(&stdout, 2),
        Err("stdoutTail is not a string: 5".to_owned())
    );
    let mut stderr = exited(1, "", "");
    stderr["stderrTail"] = json!(5);
    assert_eq!(
        refused(&stderr, &target(), URL),
        Err("stderrTail is not a string: 5".to_owned())
    );
}

/// Asserts that a refused download is exactly the one line that names it, the refusal and its URL,
/// with exit 1 and no output; another error, URL, exit or a line more is not one.
#[test]
fn a_refused_download_names_the_refusal_and_the_url() {
    let said = format!(
        "buildrules: job-build: {LABEL}: action `download_file file.bin`: {REFUSED} `{URL}`\n"
    );
    assert_eq!(refused(&exited(1, "", &said), &target(), URL), Ok(()));
    assert_eq!(
        refused(&exited(0, "x", ""), &target(), URL),
        Err(format!(
            "exit Some(0), standard output \"x\", standard error \"\"; expected exit 1, nothing, {said:?}"
        ))
    );
    for (code, stdout, stderr) in [
        (3, "", said.clone()),
        (1, "built", said.clone()),
        (1, "", said.replace(REFUSED, "ConnectionTimedOut")),
        (1, "", said.replace("192.0.2.20", "192.0.2.30")),
        (1, "", format!("{said}and more\n")),
    ] {
        let result = exited(code, stdout, &stderr);
        assert!(refused(&result, &target(), URL).is_err(), "{stderr}");
    }
}

/// Asserts that a wrong pin is exactly the two lines that name the mismatch, the hash the bytes
/// have, the pinned one, and that nothing was stored.
#[test]
fn a_wrong_pin_names_both_hashes_and_that_nothing_was_stored() {
    let mut download = Download::of(URL, b"abc", "");
    let got = sha256(b"abc");
    download.sha256 = sha256(b"other");
    let said = format!(
        "buildrules: job-build: {LABEL}: action `download_file file.bin`: PinMismatch `{URL}`\n\
         buildrules: job-build: the bytes at {URL} have sha256 {got}; the pin says {}. Nothing was stored\n",
        download.sha256
    );
    let judge = |stderr: &str| mispinned(&exited(1, "", stderr), &target(), &download, &got);
    assert_eq!(judge(&said), Ok(()));
    let first = said.lines().next().expect("a line");
    assert!(judge(&format!("{first}\n")).is_err());
    assert!(judge(&said.replace(". Nothing was stored", "")).is_err());
}

/// Asserts that the store's address is read from its own line alone, once it is written whole.
#[test]
fn the_stores_address_is_read_from_its_line() {
    let budget = "tierstore: the budget of a resource listen=192.0.2.9:1\n";
    let line = "tierstore 0.3.301 listen=192.0.2.10:40127 commit=27137a05a7fe\n";
    assert_eq!(
        store_listens(&format!("{budget}{line}")),
        Some("192.0.2.10:40127".parse().expect("an address"))
    );
    assert_eq!(store_listens(budget), None);
    assert_eq!(store_listens("tierstore 0.3.301 listen=192.0"), None);
    assert_eq!(store_listens(""), None);
}

/// Asserts that a listing gives its keys, that an empty one is empty, and that one cut short, one
/// with fewer keys than it counts, and an answer that is no listing are refused.
#[test]
fn a_listing_is_whole_or_refused() {
    let of = |count: usize, truncated: &str, keys: &[&str]| {
        let keys: String = keys
            .iter()
            .map(|k| format!("<Contents><Key>{k}</Key><Size>1</Size></Contents>"))
            .collect();
        format!(
            "<ListBucketResult><KeyCount>{count}</KeyCount><IsTruncated>{truncated}</IsTruncated>{keys}</ListBucketResult>"
        )
    };
    assert_eq!(listing(&of(0, "false", &[])), Ok(BTreeSet::new()));
    assert_eq!(
        listing(&of(2, "false", &["cas/l/b", "a"])),
        Ok(set(&["a", "cas/l/b"]))
    );
    let cut = of(1, "true", &["a"]);
    assert_eq!(listing(&cut), Err(format!("not a whole listing: {cut}")));
    let short = of(2, "false", &["a"]);
    assert_eq!(
        listing(&short),
        Err(format!("not as many keys as the listing says: {short}"))
    );
    assert_eq!(
        listing("<Error/>"),
        Err("not a whole listing: <Error/>".to_owned())
    );
    assert!(listing("<IsTruncated>false").is_err());
}

/// Asserts that a download landed when the store holds its bytes under their hash, an action's
/// record that names them and the target's record, and that each one missing is named.
#[test]
fn a_download_landed_when_its_blob_and_both_records_are_there() {
    let bytes = b"abc";
    let blob = format!("cas/l/{}", sha256(bytes));
    let record = format!("ns/shared/tr/{HEX}");
    let mut names_it = b"head".to_vec();
    names_it.extend_from_slice(&Sha256::digest(bytes));
    names_it.extend_from_slice(b"tail");
    let whole = BTreeMap::from([
        (blob.clone(), bytes.to_vec()),
        ("ns/shared/ac/1".to_owned(), b"another action's".to_vec()),
        ("ns/shared/ac/2".to_owned(), names_it.clone()),
        (record.clone(), Vec::new()),
    ]);
    assert_eq!(landed(&whole, &target(), bytes), Ok(()));

    let without = |key: &str| {
        let mut objects = whole.clone();
        objects.remove(key);
        let keys: Vec<String> = objects.keys().cloned().collect();
        (landed(&objects, &target(), bytes), keys)
    };
    let (why, keys) = without(&blob);
    assert_eq!(
        why,
        Err(format!("no blob {blob}: the store holds {keys:?}"))
    );
    let (why, keys) = without("ns/shared/ac/2");
    assert_eq!(
        why,
        Err(format!(
            "no action's record names the blob {blob}: the store holds {keys:?}"
        ))
    );
    let (why, keys) = without(&record);
    assert_eq!(
        why,
        Err(format!("no record {record}: the store holds {keys:?}"))
    );

    let mut other_bytes = whole.clone();
    other_bytes.insert(blob.clone(), b"abd".to_vec());
    assert_eq!(
        landed(&other_bytes, &target(), bytes),
        Err(format!("the blob {blob} does not hold the host's bytes"))
    );
    // The digest in an object that is no action's record names nothing.
    let mut elsewhere = whole.clone();
    elsewhere.remove("ns/shared/ac/2");
    elsewhere.insert("ns/shared/tr/2".to_owned(), names_it);
    assert!(landed(&elsewhere, &target(), bytes).is_err());
}

/// A rule of `nft -j`'s, with its comment and statements.
fn rule(comment: &str, expr: &Value) -> Value {
    json!({"rule": {"chain": "forward", "comment": comment, "expr": expr}})
}

/// A match of `nft -j`'s on a header's field.
fn matches(protocol: &str, field: &str, right: &Value) -> Value {
    json!({"match": {
        "op": "==",
        "left": {"payload": {"protocol": protocol, "field": field}},
        "right": right,
    }})
}

/// The table with a target endpoint admitted, another job's endpoint, and three refusals.
fn table() -> Value {
    let counter = |packets: u64| json!({"counter": {"packets": packets, "bytes": 60}});
    let to = |address: &str| matches("ip", "daddr", &json!(address));
    let port = |port: u16| matches("tcp", "dport", &json!(port));
    json!({"nftables": [
        {"metainfo": {"version": "1.1.3"}},
        {"chain": {"name": "forward"}},
        rule("reply", &json!([counter(9), {"accept": null}])),
        rule("allow-0", &json!([to("192.0.2.40"), port(1), counter(0), {"accept": null}])),
        rule("target-allow-0", &json!([to("192.0.2.10"), port(9000), counter(4), {"accept": null}])),
        rule("inbound", &json!([counter(0), {"drop": null}])),
        rule("default-reject", &json!([counter(2), {"reject": {"type": "icmp", "expr": "admin-prohibited"}}])),
        rule("input", &json!([counter(1), {"reject": {"type": "icmp", "expr": "admin-prohibited"}}])),
    ]})
}

/// Asserts that the firewall is read as the endpoints a target's job is admitted to and the count
/// of each rule that refuses, and nothing of any other rule.
#[test]
fn a_firewall_is_what_it_admits_and_what_it_refused() {
    let firewall = Firewall::read(&table().to_string()).expect("the table");
    assert_eq!(firewall.admits, set(&["192.0.2.10:9000"]));
    assert_eq!(
        firewall.refusals,
        BTreeMap::from([
            ("default-reject".to_owned(), 2),
            ("inbound".to_owned(), 0),
            ("input".to_owned(), 1),
        ])
    );
    assert_eq!(firewall.rejected(), 2);
    assert_eq!(Firewall::default().rejected(), 0);
}

/// Asserts that a target's rule without an address or a port admits nothing, that a rule without
/// statements or a comment is passed over, and that an answer that is not nft's is refused.
#[test]
fn a_firewall_that_does_not_read_admits_nothing() {
    let partial = json!({"nftables": [
        rule("target-allow-0", &json!([matches("ip", "daddr", &json!("192.0.2.10"))])),
        rule("target-allow-1", &json!([matches("tcp", "dport", &json!(80))])),
        rule("target-allow-2", &json!([
            matches("ip", "daddr", &json!({"prefix": {"addr": "192.0.2.0", "len": 24}})),
            matches("tcp", "dport", &json!(80)),
        ])),
        {"rule": {}},
    ]});
    assert_eq!(
        Firewall::read(&partial.to_string()),
        Ok(Firewall::default())
    );
    assert_eq!(
        Firewall::read("{}"),
        Err("nft's answer lists nothing: {}".to_owned())
    );
    assert!(Firewall::read("no table").is_err_and(|e| e.starts_with("not nft's JSON: ")));
}

/// What a driver sees: the store's keys, the hosts' connections, and the firewall's refusals.
fn observed(stored: &[&str], taken: [u64; 2], rejected: u64, input: u64) -> Observed {
    Observed {
        stored: set(stored),
        taken: ["admitted", "unlisted"]
            .map(str::to_owned)
            .into_iter()
            .zip(taken)
            .collect(),
        firewall: Firewall {
            admits: BTreeSet::new(),
            refusals: BTreeMap::from([
                ("default-reject".to_owned(), rejected),
                ("input".to_owned(), input),
            ]),
        },
    }
}

/// Asserts each case's change as the suite expects it, and the ones it must not take for it: a
/// store that changed or did not, a connection to a host or none, and a refusal or none.
#[test]
fn a_change_is_exactly_what_the_case_expects() {
    let before = observed(&["a"], [1, 0], 3, 0);
    let refusal = Change {
        stores: false,
        connects: None,
        refuses: true,
    };
    let wrong_pin = Change {
        stores: false,
        connects: Some("admitted"),
        refuses: false,
    };
    let lands = Change {
        stores: true,
        connects: Some("admitted"),
        refuses: false,
    };
    let found = Change {
        stores: true,
        connects: None,
        refuses: false,
    };
    for (expected, after) in [
        (&refusal, observed(&["a"], [1, 0], 4, 0)),
        (&wrong_pin, observed(&["a"], [2, 0], 3, 0)),
        (&lands, observed(&["a", "b"], [2, 0], 3, 0)),
        (&found, observed(&["a", "b"], [1, 0], 3, 0)),
    ] {
        assert_eq!(changed(&before, &after, expected), Ok(()), "{expected:?}");
    }
    for (expected, after) in [
        // A refusal that stored, that reached a host, that the firewall did not make.
        (&refusal, observed(&["a", "b"], [1, 0], 4, 0)),
        (&refusal, observed(&["a"], [1, 1], 4, 0)),
        (&refusal, observed(&["a"], [1, 0], 3, 1)),
        // A wrong pin whose bytes were stored, or were never asked for.
        (&wrong_pin, observed(&["a", "b"], [2, 0], 3, 0)),
        (&wrong_pin, observed(&["a"], [1, 0], 3, 0)),
        // A download that stored nothing, that lost a key, or that was made twice.
        (&lands, observed(&["a"], [2, 0], 3, 0)),
        (&lands, observed(&["b", "c"], [2, 0], 3, 0)),
        (&lands, observed(&["a", "b"], [3, 0], 3, 0)),
        // A stored download that was asked for again: a connection made, or one refused.
        (&found, observed(&["a", "b"], [2, 0], 3, 0)),
        (&found, observed(&["a", "b"], [1, 0], 4, 0)),
        (&found, observed(&["a", "b"], [1, 0], 3, 1)),
    ] {
        assert!(changed(&before, &after, expected).is_err(), "{after:?}");
    }
}

/// Asserts that every difference is named in one line, with what was seen before and after.
#[test]
fn a_changes_differences_are_all_named() {
    let (before, after) = (observed(&[], [0, 0], 0, 0), observed(&["a"], [1, 0], 1, 0));
    let nothing = Change {
        stores: false,
        connects: None,
        refuses: false,
    };
    assert_eq!(
        changed(&before, &after, &nothing),
        Err("the store lists {\"a\"} after {}, and the job was to store nothing; \
             the hosts have taken {\"admitted\": 1, \"unlisted\": 0} connections, not {\"admitted\": 0, \"unlisted\": 0}; \
             the firewall's refusals are {\"default-reject\": 1, \"input\": 0} after {\"default-reject\": 0, \"input\": 0}, and it was to refuse nothing"
            .to_owned())
    );
    let everything = Change {
        stores: true,
        connects: Some("unlisted"),
        refuses: true,
    };
    assert_eq!(
        changed(&before, &before, &everything),
        Err("the store lists {} after {}, and the job was to store more; \
             the hosts have taken {\"admitted\": 0, \"unlisted\": 0} connections, not {\"admitted\": 0, \"unlisted\": 1}; \
             the firewall's refusals are {\"default-reject\": 0, \"input\": 0} after {\"default-reject\": 0, \"input\": 0}, and it was to refuse the download"
            .to_owned())
    );
}
