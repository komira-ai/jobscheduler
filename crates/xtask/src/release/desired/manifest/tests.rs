//! The manifests `release desired` sends, held to the rules hostkeeper's daemon refuses an `apt`
//! entry's manifest by, as `manifest_invalid`, before it orders the package. The coordinator then
//! orders that version to the host no more, so a manifest that breaks one must fail here, not on
//! the hosts. The rules, in the daemon's order and with its words (komira-ai/hostkeeper): the
//! receipt check's fields of the installer and its hook rules (`hostkeeper-release`,
//! `manifest::check_for` and `check_hook_of`), then the order's (`hostkeeper-install`,
//! `repository::Order::from_entry`). The grammar rules of `manifest::check` (paths, units, params,
//! the health URL) are not repeated here.

use serde_json::{Value, json};

use super::super::tests::{AMD64, ARM64, golden};
use super::*;

/// The most run units hostkeeper takes in one manifest.
const MOST_RUN_UNITS: usize = 64;

/// The first of the rules above that `manifest`, the manifest of an `apt` entry, breaks, worded
/// as the daemon words it; `None` when it breaks none.
fn daemon_refusal(manifest: &Value) -> Option<String> {
    // Each field by its name in the JSON and in hostkeeper's errors (its proto name).
    for (field, name) in [
        ("hook", "hook"),
        ("installerBounds", "installer_bounds"),
        ("package", "package"),
    ] {
        if manifest.get(field).is_none() {
            return Some(format!("the manifest of the apt entry needs {name}"));
        }
    }
    for field in ["place", "containers"] {
        if manifest
            .get(field)
            .and_then(Value::as_array)
            .is_some_and(|list| !list.is_empty())
        {
            return Some(format!(
                "the manifest of the apt entry may not have {field}"
            ));
        }
    }
    let hook = &manifest["hook"];
    let program = hook["command"]
        .as_array()
        .and_then(|command| command.first())
        .and_then(Value::as_str);
    let stepless = ["boot", "drain", "resume"]
        .into_iter()
        .find_map(|field| Some((field, hook.get(field)?)))
        .filter(|_| program.is_none());
    if let Some((field, name)) = stepless {
        return Some(format!(
            "hook.{field} {name} needs a hook.command; the built-in steps have no {field} step"
        ));
    }
    if let Some(program) = program.filter(|program| !program.starts_with('/')) {
        return Some(format!(
            "the manifest's hook.command names {program:?}, not an absolute path"
        ));
    }
    let least = usize::from(program.is_none());
    let count = manifest["run"].as_array().map_or(0, Vec::len);
    if !(least..=MOST_RUN_UNITS).contains(&count) {
        let note = if count == 0 {
            " and no hook command"
        } else {
            ""
        };
        return Some(format!(
            "the manifest has {count} run units{note}, not {least} to {MOST_RUN_UNITS}"
        ));
    }
    let bound = |name: &str| {
        manifest["installerBounds"][name]
            .as_str()
            .and_then(|secs| secs.parse::<u64>().ok())
            .is_some_and(|secs| secs > 0)
    };
    if !["stageSecs", "activateSecs", "removeSecs"]
        .into_iter()
        .all(bound)
    {
        return Some("the manifest has no installer bounds above 0".to_owned());
    }
    None
}

/// The manifest js-vm-payload 0.1.656 was offered with, as the release run's `check` printed
/// it: a package of files, with hook bounds and no hook command, no run unit and no params.
fn vm_payload_0_1_656() -> Value {
    json!({
        "hook": {
            "cleanupRetries": 3,
            "timeoutSecs": {
                "cleanup": "120",
                "cutover": "300",
                "prepare": "300",
                "rollback": "300",
                "verify": "300"
            },
            "verifyDeadlineSecs": "600"
        },
        "installerBounds": {"activateSecs": "300", "removeSecs": "300", "stageSecs": "600"},
        "minHostkeeper": "0.1.225",
        "package": "js-vm-payload"
    })
}

/// js-agent's Linux manifest with `change` applied to it.
fn changed(change: impl FnOnce(&mut Value)) -> Value {
    let mut manifest = manifest();
    change(&mut manifest);
    manifest
}

/// Asserts that every entry the release sends breaks none of the daemon's rules: both Linux
/// platforms' entries, the Mac entry, and the written targets the release's own test holds
/// equal to the verb's output. The Mac entry's installer is `macos-pkg`, and it is held to the
/// same rules, which it meets as the Linux entries do. It catches a manifest that the hosts would refuse as
/// `manifest_invalid`, such as one whose hook command or run unit was taken away.
#[test]
fn every_entry_the_release_sends_passes_the_daemons_manifest_rules() {
    let linux = targets(
        "1.2.3",
        &[
            (Platform::LinuxX86_64, AMD64.to_owned()),
            (Platform::LinuxArm64, ARM64.to_owned()),
        ],
    );
    let all = with_mac(linux, mac_entry("1.2.3", AMD64, 1));
    let written: Value = serde_json::from_str(&golden()).expect("golden");
    let mut entries = 0;
    for targets in [&all, &written] {
        for platform in targets.as_object().expect("platforms").values() {
            for entry in platform["entries"].as_array().expect("entries") {
                assert_eq!(daemon_refusal(&entry["manifest"]), None, "{entry}");
                entries += 1;
            }
        }
    }
    assert_eq!(entries, 5);
}

/// Asserts that the manifest js-vm-payload 0.1.656 was sent with is refused, with the words
/// hostkeeper's daemon refused it in on the hosts: a package with no hook command must run a
/// unit. It catches the defect that made that version fail on every host it was ordered to.
#[test]
fn the_vm_payload_manifest_of_0_1_656_is_refused_for_no_command_and_no_unit() {
    assert_eq!(
        daemon_refusal(&vm_payload_0_1_656()).as_deref(),
        Some("the manifest has 0 run units and no hook command, not 1 to 64")
    );
}

/// Asserts each rule the check holds a manifest to, on js-agent's manifest with one thing
/// changed: what is missing, refused or out of bounds is named, and the bounds of the run
/// units are taken at both ends, with a hook command and without one.
#[test]
fn each_rule_names_what_the_manifest_breaks() {
    let units = |n: usize| json!((0..n).map(|i| format!("u{i}.service")).collect::<Vec<_>>());
    let cases: [(Value, Option<&str>); 18] = [
        (
            changed(|m| {
                m.as_object_mut().expect("object").remove("hook");
            }),
            Some("the manifest of the apt entry needs hook"),
        ),
        (
            changed(|m| {
                m.as_object_mut().expect("object").remove("installerBounds");
            }),
            Some("the manifest of the apt entry needs installer_bounds"),
        ),
        (
            changed(|m| m["installerBounds"]["removeSecs"] = json!("0")),
            Some("the manifest has no installer bounds above 0"),
        ),
        (
            changed(|m| m["installerBounds"]["stageSecs"] = json!(600)),
            Some("the manifest has no installer bounds above 0"),
        ),
        (
            changed(|m| {
                m.as_object_mut().expect("object").remove("package");
            }),
            Some("the manifest of the apt entry needs package"),
        ),
        (
            changed(|m| m["place"] = json!([{"path": "/etc/x"}])),
            Some("the manifest of the apt entry may not have place"),
        ),
        (
            changed(|m| m["containers"] = json!([{"image": "x"}])),
            Some("the manifest of the apt entry may not have containers"),
        ),
        (changed(|m| m["place"] = json!([])), None),
        (
            changed(|m| m["hook"]["command"] = json!(["usr/bin/js-agent", "update-hook"])),
            Some("the manifest's hook.command names \"usr/bin/js-agent\", not an absolute path"),
        ),
        (
            changed(|m| m["hook"]["command"] = json!([])),
            Some(
                "hook.drain \"drain\" needs a hook.command; the built-in steps have no drain step",
            ),
        ),
        (
            changed(|m| {
                let hook = m["hook"].as_object_mut().expect("hook");
                hook.remove("command");
                hook.remove("drain");
            }),
            Some(
                "hook.resume \"resume\" needs a hook.command; the built-in steps have no resume step",
            ),
        ),
        (
            changed(|m| {
                let hook = m["hook"].as_object_mut().expect("hook");
                for field in ["command", "drain", "resume"] {
                    hook.remove(field);
                }
                hook.insert("boot".to_owned(), json!("boot"));
            }),
            Some("hook.boot \"boot\" needs a hook.command; the built-in steps have no boot step"),
        ),
        (
            changed(|m| {
                let hook = m["hook"].as_object_mut().expect("hook");
                for field in ["command", "drain", "resume"] {
                    hook.remove(field);
                }
            }),
            None,
        ),
        (changed(|m| m["run"] = json!([])), None),
        (changed(|m| m["run"] = units(MOST_RUN_UNITS)), None),
        (
            changed(|m| m["run"] = units(MOST_RUN_UNITS + 1)),
            Some("the manifest has 65 run units, not 0 to 64"),
        ),
        (
            changed(|m| {
                let hook = m["hook"].as_object_mut().expect("hook");
                for field in ["command", "drain", "resume"] {
                    hook.remove(field);
                }
                m["run"] = units(MOST_RUN_UNITS + 1);
            }),
            Some("the manifest has 65 run units, not 1 to 64"),
        ),
    ];
    for (manifest, want) in cases {
        assert_eq!(daemon_refusal(&manifest).as_deref(), want, "{manifest}");
    }
}
