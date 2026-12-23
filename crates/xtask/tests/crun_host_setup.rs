//! `packaging/js-agent/crun_host_setup.sh`, the setup of a Linux host whose `js-agent` runs the
//! crun runtime, run against a fake root with a `PATH` of recording stand-ins (`host-shim`) for every
//! program that reads or changes the host. Nothing here runs a real `systemctl`, `mount`,
//! `useradd` or `apt-get`: the harness refuses to start if one could be reached, or if it runs as
//! root, and a stand-in nobody configured fails the call (exit 97) and is logged.
//! (Linux only: the script is.)
#![cfg(target_os = "linux")]

use std::process::Command;

mod crun_host;

use crun_host::*;

/// The stand-ins really are the programs the script finds, and the harness knows its own mutating
/// calls: a defence against a test that passes because nothing was looked at.
#[test]
fn the_harness_reaches_only_stand_ins_and_names_the_calls_that_change_the_host() {
    let rig = Rig::new("harness");
    let dirs = [rig.shim.as_path(), rig.tools.as_path()];
    for name in GUARDED {
        assert_eq!(resolve(name, &dirs), Some(rig.shim.join(name)), "{name}");
    }
    for call in [
        "apt-get install x",
        "systemctl daemon-reload",
        "systemctl stop a",
        "systemctl start a",
        "usermod x",
        "mount a",
        "umount a",
        "systemd-tmpfiles --create a",
    ] {
        assert!(mutating(call), "{call}");
    }
    for call in [
        "systemctl show -p ActiveState",
        "systemctl --version",
        "findmnt -n",
        "getent passwd",
        "fuser -m",
    ] {
        assert!(!mutating(call), "{call}");
    }
    // A stand-in nobody configured fails closed and says so.
    std::fs::write(rig.shim.join("answers"), "").expect("answers");
    let out = Command::new(rig.shim.join("systemctl"))
        .arg("poweroff")
        .env_clear()
        .env("HOST_SHIM_DIR", &rig.shim)
        .envs(profile_env())
        .output()
        .expect("run");
    assert_eq!(out.status.code(), Some(97));
    assert_eq!(rig.calls(), ["UNCONFIGURED systemctl poweroff"]);
    // So does one run with no directory at all.
    let out = Command::new(rig.shim.join("systemctl"))
        .env_clear()
        .envs(profile_env())
        .output()
        .expect("run");
    assert_eq!(out.status.code(), Some(97));
    // The escapes of an answer: a tab, a backslash, a backslash before any other character, and a
    // backslash that ends the text.
    std::fs::write(
        rig.shim.join("answers"),
        rule("uname", "-s", 0, r"a\tb\\c\zd\", &[]) + "\n",
    )
    .expect("answers");
    let out = Command::new(rig.shim.join("uname"))
        .arg("-s")
        .env_clear()
        .env("HOST_SHIM_DIR", &rig.shim)
        .envs(profile_env())
        .output()
        .expect("run");
    assert_eq!(String::from_utf8_lossy(&out.stdout), "a\tb\\czd\\");
}

/// The default is a dry run: it prints the plan, including the scratch filesystem's quota, reads
/// the host, and changes neither the root nor the host.
#[test]
fn a_dry_run_prints_the_plan_and_changes_nothing() {
    let rig = Rig::new("dry-run");
    let before = rig.snapshot();
    let mut args = vec![
        "--server".to_owned(),
        SERVER.to_owned(),
        "--pool".into(),
        "farm".into(),
    ];
    args.extend(rig.file_args());
    let out = rig.run(&args.iter().map(String::as_str).collect::<Vec<_>>());
    assert_eq!(out.code, 0, "{}", out.text);
    for want in [
        "would: apt-get install crun uidmap",
        "would: useradd",
        "would: usermod --add-subuids 200000-265535 jsjob",
        "prjquota",
        "dry run: nothing changed",
    ] {
        assert!(out.text.contains(want), "{want}: {}", out.text);
    }
    assert_untouched(&rig, &before);
    assert!(!rig.calls().is_empty(), "the host was not read");
}

/// An apply on a host with nothing of the setup makes every piece, in an order that works: the
/// packages before the user, the unit's edit and a reload before the unmount and mount, the mount
/// check after it.
#[test]
fn an_apply_on_a_fresh_root_sets_the_host_up() {
    let rig = Rig::new("apply-fresh");
    let out = rig.apply();
    assert_eq!(out.code, 0, "{}", out.text);
    assert_eq!(rig.text("etc/subuid"), "jsjob:200000:65536\n");
    assert_eq!(rig.text("etc/subgid"), "jsjob:200000:65536\n");
    assert!(rig.text("etc/passwd").contains("jsjob:"));
    for (dir, want) in [
        ("etc/js-agent", 0o700),
        ("var/lib/js-agent", 0o711),
        ("var/lib/js-agent/state", 0o700),
        ("var/lib/js-agent/scratch", 0o711),
        ("var/lib/js-agent/scratch/runs", 0o711),
    ] {
        assert_eq!(mode(&rig, dir), want, "{dir}");
    }
    assert_eq!(
        rig.text("etc/systemd/system/js-agent-crun.service"),
        rendered_unit()
    );
    assert_eq!(
        rig.text("etc/tmpfiles.d/js-agent-crun.conf"),
        read(TMPFILES)
    );
    assert_eq!(
        rig.text("etc/systemd/system/js-agent-crun-gpu.service"),
        read(GPU_UNIT),
        "the GPU oneshot is installed as it is in the release"
    );
    assert_eq!(
        rig.text(&format!("etc/systemd/system/{MOUNT}")),
        mount_unit("loop,prjquota"),
        "the existing option is kept and prjquota added"
    );
    assert_eq!(
        rig.text(&format!("etc/systemd/system/{MOUNT}")),
        js_agent::crun_scratch::hand_unit(std::path::Path::new("/var/lib/js-agent-scratch.img")),
        "the unit the script leaves is the text the scratch oneshot of the package takes over"
    );
    assert_eq!(MOUNT, js_agent::crun_scratch::MOUNT_UNIT);
    let calls = rig.calls();
    assert!(
        !calls.iter().any(|c| c.starts_with("UNCONFIGURED")),
        "{calls:?}"
    );
    assert!(
        !calls
            .iter()
            .any(|c| c.starts_with("mount ") || c.starts_with("umount ")),
        "{calls:?}"
    );
    let stop = index(&calls, &format!("systemctl stop {MOUNT}"));
    let start = index(&calls, &format!("systemctl start {MOUNT}"));
    let reload = index(&calls, "systemctl daemon-reload");
    let check = calls
        .iter()
        .rposition(|c| c == &format!("findmnt -n -o OPTIONS --mountpoint {SCRATCH}"))
        .expect("the mount options were read");
    assert!(reload < stop && stop < start && start < check, "{calls:?}");
    // What systemd loaded is read after the reload and before the unmount.
    let loaded = index(
        &calls,
        &format!("systemctl show -p FragmentPath,DropInPaths -- {MOUNT}"),
    );
    let text = index(&calls, &format!("systemctl cat -- {MOUNT}"));
    assert!(reload < loaded && loaded < text && text < stop, "{calls:?}");
    // The tmpfiles file is applied after the reload and before the verify: the unit's program is
    // reached through the release link that file makes.
    let tmpfiles = index(
        &calls,
        &format!(
            "systemd-tmpfiles --create {}",
            rig.path("etc/tmpfiles.d/js-agent-crun.conf").display()
        ),
    );
    let verify = calls
        .iter()
        .position(|c| c.starts_with("systemd-analyze verify "))
        .expect("the unit was verified");
    assert!(reload < tmpfiles && tmpfiles < verify, "{calls:?}");
    // Both units are verified, so a GPU unit systemd cannot load fails the apply.
    assert_eq!(
        calls[verify],
        format!(
            "systemd-analyze verify {} {}",
            rig.path("etc/systemd/system/js-agent-crun.service")
                .display(),
            rig.path("etc/systemd/system/js-agent-crun-gpu.service")
                .display()
        )
    );
    assert!(
        index(
            &calls,
            "apt-get install -y --no-install-recommends crun uidmap"
        ) < index(&calls, "usermod --add-subuids 200000-265535 jsjob")
    );
    let manifest = rig.text("var/lib/js-crun-host-setup/manifest");
    for line in [
        "pkg\tcrun",
        "pkg\tuidmap",
        "user\tjsjob\t998",
        "subuid\tjsjob\t200000\t65536",
        "mount-options\t",
    ] {
        assert!(manifest.contains(line), "{line}: {manifest}");
    }
    assert!(
        manifest
            .lines()
            .any(|l| l.starts_with("file\t") && l.contains("/js-agent-crun-gpu.service\t")),
        "{manifest}"
    );
    assert!(out.text.contains("runtimes: docker crun"), "{}", out.text);
}

/// A second run on a host that is set up changes nothing and says so (exit 3), whether it is a
/// dry run or an apply: the root is the same bytes and no call changes the host.
#[test]
fn a_rerun_on_a_host_that_is_set_up_changes_nothing() {
    let rig = Rig::new("rerun");
    let first = rig.apply();
    assert_eq!(first.code, 0, "{}", first.text);
    let before = rig.snapshot();
    let mark = rig.calls().len();
    let second = rig.apply();
    assert_eq!(second.code, 3, "{}", second.text);
    assert!(second.text.contains("nothing to do"), "{}", second.text);
    let all = rig.calls();
    assert!(!all[mark..].is_empty(), "the second run read nothing");
    assert!(
        mutations(&all[mark..]).is_empty(),
        "{:?}",
        mutations(&all[mark..])
    );
    assert!(rig.snapshot() == before, "the root changed");
    let mut args = vec![
        "--server".to_owned(),
        SERVER.to_owned(),
        "--pool".into(),
        "farm".into(),
    ];
    args.extend(rig.file_args());
    let dry = rig.run(&args.iter().map(String::as_str).collect::<Vec<_>>());
    assert_eq!(dry.code, 3, "{}", dry.text);
    assert!(rig.snapshot() == before, "the dry run changed the root");
    assert!(mutations(&rig.calls()[mark..]).is_empty());
}

/// Where the mount unit already has prjquota and the mount shows it, the unit is not edited and
/// the filesystem is not unmounted: the rest of the setup goes on.
#[test]
fn prjquota_already_present_is_left_alone() {
    let rig = Rig::new("quota-present");
    rig.write(
        &format!("etc/systemd/system/{MOUNT}"),
        &mount_unit("loop,prjquota"),
    );
    rig.write("mount-options", "rw,relatime,attr2,inode64,prjquota\n");
    let out = rig.apply();
    assert_eq!(out.code, 0, "{}", out.text);
    assert_eq!(
        rig.text(&format!("etc/systemd/system/{MOUNT}")),
        mount_unit("loop,prjquota")
    );
    let calls = rig.calls();
    assert!(
        !calls.contains(&format!("systemctl stop {MOUNT}")),
        "{calls:?}"
    );
    assert!(
        !calls.contains(&format!("systemctl start {MOUNT}")),
        "{calls:?}"
    );
    assert!(!calls.iter().any(|c| c.starts_with("fuser ")), "{calls:?}");
    assert!(out.text.contains("prjquota"), "{}", out.text);
}

/// Where the unit has prjquota but the running mount does not (an interrupted earlier run), the
/// unit is not edited again and the mount is made again.
#[test]
fn a_unit_with_prjquota_and_a_mount_without_it_is_mounted_again() {
    let rig = Rig::new("quota-unit-only");
    rig.write(
        &format!("etc/systemd/system/{MOUNT}"),
        &mount_unit("loop,prjquota"),
    );
    let out = rig.apply();
    assert_eq!(out.code, 0, "{}", out.text);
    assert_eq!(
        rig.text(&format!("etc/systemd/system/{MOUNT}")),
        mount_unit("loop,prjquota")
    );
    let calls = rig.calls();
    assert!(
        index(&calls, &format!("systemctl stop {MOUNT}"))
            < index(&calls, &format!("systemctl start {MOUNT}"))
    );
}

/// For a mounted unit systemd's `show -p Options` gives the live mount's options (the stand-in
/// does too), which lack prjquota until the remount: the apply checks what systemd loaded instead
/// (`FragmentPath`, `DropInPaths`, `systemctl cat`), so it unmounts, mounts again and finds
/// prjquota active.
#[test]
fn a_mounted_unit_without_prjquota_is_mounted_again_though_systemd_shows_the_live_options() {
    let rig = Rig::new("quota-live-options");
    let mut answers = psmisc_fuser();
    answers.extend(rig.defaults());
    std::fs::write(rig.shim.join("answers"), answers.join("\n") + "\n").expect("answers");
    let shown = std::process::Command::new(rig.shim.join("systemctl"))
        .args(["show", "-p", "Options", "--value", "--", MOUNT])
        .env_clear()
        .env("HOST_SHIM_DIR", &rig.shim)
        .envs(profile_env())
        .output()
        .expect("run");
    assert_eq!(
        String::from_utf8_lossy(&shown.stdout),
        "rw,relatime,attr2,inode64,logbufs=8,logbsize=32k,noquota\n",
        "the stand-in answers with the live mount, as systemd does"
    );
    std::fs::remove_file(rig.shim.join("calls")).expect("clear the calls");
    let out = rig.apply();
    assert_eq!(out.code, 0, "{}", out.text);
    assert!(!out.text.contains("FAILED"), "{}", out.text);
    assert!(
        out.text
            .lines()
            .any(|l| l == format!("  findmnt: prjquota is active on {SCRATCH}: ok")),
        "{}",
        out.text
    );
    let calls = rig.calls();
    assert!(
        !calls
            .iter()
            .any(|c| c.starts_with("systemctl show -p Options ")),
        "{calls:?}"
    );
    let text = index(&calls, &format!("systemctl cat -- {MOUNT}"));
    let stop = index(&calls, &format!("systemctl stop {MOUNT}"));
    let start = index(&calls, &format!("systemctl start {MOUNT}"));
    assert!(text < stop && stop < start, "{calls:?}");
}

/// A unit that is not mounted now is edited and its loaded text checked, and it is not unmounted
/// or started: the option applies at its next mount.
#[test]
fn a_unit_that_is_not_mounted_is_edited_and_checked_without_a_remount() {
    let rig = Rig::new("quota-unmounted");
    rig.write("mount-options", "");
    let out = rig.apply();
    assert_eq!(out.code, 0, "{}", out.text);
    assert!(
        out.text.contains(&format!(
            "{SCRATCH} is not mounted: the option applies at its next mount"
        )),
        "{}",
        out.text
    );
    assert_eq!(
        rig.text(&format!("etc/systemd/system/{MOUNT}")),
        mount_unit("loop,prjquota")
    );
    let calls = rig.calls();
    let reload = index(&calls, "systemctl daemon-reload");
    assert!(
        reload < index(&calls, &format!("systemctl cat -- {MOUNT}")),
        "{calls:?}"
    );
    for call in [
        format!("systemctl stop {MOUNT}"),
        format!("systemctl start {MOUNT}"),
    ] {
        assert!(!calls.contains(&call), "{call}: {calls:?}");
    }
    assert!(!calls.iter().any(|c| c.starts_with("fuser ")), "{calls:?}");
}

/// A rerun on a host left as the old check left it (the user, the subids and the edit of the unit
/// done and recorded, then `incomplete 1 step_scratch_quota`; the filesystem still mounted
/// without prjquota) resumes: no new user, block or edit, then the remount and its findmnt check,
/// then the rest of the setup; the manifest keeps its lines and gains the new ones.
#[test]
fn a_rerun_after_the_scratch_step_stopped_resumes_with_the_remount() {
    let rig = Rig::new("quota-resume");
    rig.install_crun();
    let unit = format!("etc/systemd/system/{MOUNT}");
    let edited = mount_unit("loop,prjquota");
    rig.write(&unit, &edited);
    rig.write(
        "etc/passwd",
        "root:x:0:0:root:/root:/bin/bash\njsjob:x:998:998::/nonexistent:/usr/sbin/nologin\n",
    );
    rig.write("etc/group", "root:x:0:\njsjob:x:998:\n");
    rig.write("etc/subuid", "jsjob:200000:65536\n");
    rig.write("etc/subgid", "jsjob:200000:65536\n");
    let earlier = format!(
        "user\tjsjob\t998\nsubuid\tjsjob\t200000\t65536\nsubgid\tjsjob\t200000\t65536\nmount-options\t{}\tloop\t{}\nincomplete\t1\tstep_scratch_quota\n",
        rig.path(&unit).display(),
        sha(&edited)
    );
    let state = rig.path("var/lib/js-crun-host-setup");
    std::fs::create_dir_all(&state).expect("directory");
    std::fs::set_permissions(&state, std::os::unix::fs::PermissionsExt::from_mode(0o700))
        .expect("mode");
    rig.write("var/lib/js-crun-host-setup/manifest", &earlier);
    let out = rig.apply();
    assert_eq!(out.code, 0, "{}", out.text);
    assert!(
        out.text
            .lines()
            .any(|l| l == "  Options=loop,prjquota already has prjquota"),
        "{}",
        out.text
    );
    assert!(!out.text.contains("set Options="), "{}", out.text);
    assert_eq!(rig.text(&unit), edited);
    let calls = rig.calls();
    for absent in ["apt-get ", "useradd ", "usermod "] {
        assert!(
            !calls.iter().any(|c| c.starts_with(absent)),
            "{absent}: {calls:?}"
        );
    }
    let reload = index(&calls, "systemctl daemon-reload");
    let text = index(&calls, &format!("systemctl cat -- {MOUNT}"));
    let stop = index(&calls, &format!("systemctl stop {MOUNT}"));
    let start = index(&calls, &format!("systemctl start {MOUNT}"));
    let check = calls
        .iter()
        .rposition(|c| c == &format!("findmnt -n -o OPTIONS --mountpoint {SCRATCH}"))
        .expect("the mount options were read");
    assert!(
        reload < text && text < stop && stop < start && start < check,
        "{calls:?}"
    );
    assert!(
        out.text
            .lines()
            .any(|l| l == format!("  findmnt: prjquota is active on {SCRATCH}: ok")),
        "{}",
        out.text
    );
    assert_eq!(mode(&rig, "var/lib/js-agent/scratch/runs"), 0o711);
    let manifest = rig.text("var/lib/js-crun-host-setup/manifest");
    let added = manifest
        .strip_prefix(&earlier)
        .unwrap_or_else(|| panic!("the earlier lines changed: {manifest}"));
    assert!(
        added.lines().any(|l| l.starts_with("dir-created\t")),
        "{manifest}"
    );
    assert!(
        !added
            .lines()
            .any(|l| l.starts_with("mount-options\t") || l.starts_with("incomplete\t")),
        "{manifest}"
    );
}

/// Something holds the scratch mount open: the run is refused before any change, in a dry run
/// and an apply.
#[test]
fn a_mount_that_something_holds_open_is_refused() {
    let mut rig = Rig::new("held");
    rig.rule(rule("fuser", &format!("-m {SCRATCH}"), 0, " 4242\\n", &[]));
    let before = rig.snapshot();
    let out = rig.apply();
    assert_eq!(out.code, 2, "{}", out.text);
    assert!(
        out.text.contains("REFUSE") && out.text.contains("holds"),
        "{}",
        out.text
    );
    assert_untouched(&rig, &before);
    let dry = rig.run(&[]);
    assert_eq!(dry.code, 2, "{}", dry.text);
}

/// The agent runs (either unit, in any state but inactive or failed): refused before any change.
#[test]
fn a_running_agent_is_refused() {
    for (name, unit, state) in [
        ("running-engine-unit", "js-agent.service", "active"),
        ("running-crun-unit", "js-agent-crun.service", "activating"),
    ] {
        let mut rig = Rig::new(name);
        rig.rule(rule(
            "systemctl",
            &format!("show -p ActiveState --value -- {unit}"),
            0,
            &format!("{state}\\n"),
            &[],
        ));
        let before = rig.snapshot();
        let out = rig.apply();
        assert_eq!(out.code, 2, "{}", out.text);
        assert!(
            out.text.contains(unit) && out.text.contains(state),
            "{}",
            out.text
        );
        assert_untouched(&rig, &before);
    }
}

/// The mount comes back without prjquota: the run fails (exit 1), says why, and does not report
/// the host as set up.
#[test]
fn a_remount_that_does_not_show_prjquota_fails() {
    let mut rig = Rig::new("quota-not-active");
    rig.rule(rule(
        "systemctl",
        &format!("start {MOUNT}"),
        0,
        "",
        &[format!(
            "write={}=rw,noquota\\n",
            rig.path("mount-options").display()
        )],
    ));
    let out = rig.apply();
    assert_eq!(out.code, 1, "{}", out.text);
    assert!(out.text.contains("prjquota is not active"), "{}", out.text);
    assert!(!out.text.contains("done."), "{}", out.text);
}

/// A mount unit with no `Options=` line cannot have its options kept, and a missing unit file
/// cannot be edited: both are refused before any change, and `--skip-scratch-quota` leaves the
/// scratch filesystem out.
#[test]
fn a_mount_unit_that_cannot_be_edited_is_refused() {
    let rig = Rig::new("quota-no-options");
    rig.write(
        &format!("etc/systemd/system/{MOUNT}"),
        &mount_unit("loop").replace("Options=loop\n", ""),
    );
    let before = rig.snapshot();
    let out = rig.apply();
    assert_eq!(out.code, 2, "{}", out.text);
    assert!(out.text.contains("Options="), "{}", out.text);
    assert_untouched(&rig, &before);

    let missing = Rig::new("quota-no-unit");
    std::fs::remove_file(missing.path(&format!("etc/systemd/system/{MOUNT}"))).expect("remove");
    let before = missing.snapshot();
    let out = missing.apply();
    assert_eq!(out.code, 2, "{}", out.text);
    assert_untouched(&missing, &before);

    let mut args = missing.apply_args();
    args.push("--skip-scratch-quota".into());
    let out = missing.run(&args.iter().map(String::as_str).collect::<Vec<_>>());
    assert_eq!(out.code, 0, "{}", out.text);
    assert!(!missing.calls().iter().any(|c| c.contains(".mount")));
}

/// An apply needs root, the server and pool for the unit, and a unit that is the pinned file; each
/// missing piece is a refusal before any change.
#[test]
fn an_apply_without_what_it_needs_is_refused_before_any_change() {
    let mut rig = Rig::new("refusals");
    let before = rig.snapshot();
    // Not root.
    rig.rule(rule("id", "-u", 0, "1000\\n", &[]));
    let out = rig.apply();
    assert_eq!(out.code, 2, "{}", out.text);
    assert!(out.text.contains("not root"), "{}", out.text);
    assert_untouched(&rig, &before);
    rig.front.clear();
    // No server and pool.
    let mut args: Vec<String> = vec!["--apply".into()];
    args.extend(rig.file_args());
    let out = rig.run(&args.iter().map(String::as_str).collect::<Vec<_>>());
    assert_eq!(out.code, 2, "{}", out.text);
    assert!(out.text.contains("--server and --pool"), "{}", out.text);
    assert_untouched(&rig, &before);
    // A unit that is not the pinned file.
    let mut args = rig.apply_args();
    let at = args
        .iter()
        .position(|a| a == "--unit-sha256")
        .expect("flag")
        + 1;
    args[at] = "0".repeat(64);
    let out = rig.run(&args.iter().map(String::as_str).collect::<Vec<_>>());
    assert_eq!(out.code, 2, "{}", out.text);
    assert!(out.text.contains("sha256"), "{}", out.text);
    assert_untouched(&rig, &before);
    // A GPU unit that is not the pinned file, and an apply without the GPU unit.
    let mut args = rig.apply_args();
    let at = args
        .iter()
        .position(|a| a == "--gpu-unit-sha256")
        .expect("flag")
        + 1;
    args[at] = "0".repeat(64);
    let out = rig.run(&args.iter().map(String::as_str).collect::<Vec<_>>());
    assert_eq!(out.code, 2, "{}", out.text);
    assert!(
        out.text.contains("gpu-unit: ") && out.text.contains("does not have sha256"),
        "{}",
        out.text
    );
    assert_untouched(&rig, &before);
    let mut args = rig.apply_args();
    let at = args.iter().position(|a| a == "--gpu-unit").expect("flag");
    args.drain(at..at + 4);
    let out = rig.run(&args.iter().map(String::as_str).collect::<Vec<_>>());
    assert_eq!(out.code, 2, "{}", out.text);
    assert!(
        out.text
            .contains("gpu-unit: --gpu-unit FILE and --gpu-unit-sha256 are needed"),
        "{}",
        out.text
    );
    assert_untouched(&rig, &before);
    // A flag the script does not know.
    let out = rig.run(&["--bogus"]);
    assert_eq!(out.code, 2, "{}", out.text);
    assert!(out.text.contains("--bogus"), "{}", out.text);
    assert_untouched(&rig, &before);
}

/// `--help` prints every flag the script takes and changes nothing; the tests above use them all.
#[test]
fn help_lists_the_flags() {
    let rig = Rig::new("help");
    let before = rig.snapshot();
    let out = rig.run(&["--help"]);
    assert_eq!(out.code, 0, "{}", out.text);
    for flag in [
        "--apply",
        "--root",
        "--job-user",
        "--subid-start",
        "--unit",
        "--unit-sha256",
        "--gpu-unit",
        "--gpu-unit-sha256",
        "--tmpfiles",
        "--tmpfiles-sha256",
        "--server",
        "--pool",
        "--scratch-mount-unit",
        "--skip-scratch-quota",
        "--dependents-limit",
    ] {
        assert!(out.text.contains(flag), "{flag}: {}", out.text);
    }
    assert_untouched(&rig, &before);
    assert!(rig.calls().is_empty(), "--help ran a program");
}

/// A write that fails (here: a unit bigger than the 2 KiB a full disk would take) is a failed step:
/// exit 1, the file is not installed, no half-written copy is left, and the manifest does not
/// record a file that was not written.
#[test]
fn a_write_that_fails_installs_nothing_and_records_nothing() {
    let rig = Rig::new("write-fails");
    let args = rig.apply_args();
    let out = rig.run_with(&args.iter().map(String::as_str).collect::<Vec<_>>(), true);
    assert_eq!(out.code, 1, "{}", out.text);
    assert!(out.text.contains("FAILED"), "{}", out.text);
    assert!(
        !rig.path("etc/systemd/system/js-agent-crun.service")
            .exists(),
        "a unit was installed"
    );
    let left: Vec<String> = rig
        .snapshot()
        .into_keys()
        .filter(|p| p.contains(".new."))
        .collect();
    assert!(left.is_empty(), "{left:?}");
    let manifest = rig.text("var/lib/js-crun-host-setup/manifest");
    assert!(
        !manifest
            .lines()
            .any(|l| l.starts_with("file\t") && l.contains("js-agent-crun.service")),
        "{manifest}"
    );
    // The run says which command failed first.
    let last = manifest.lines().last().expect("a line");
    assert!(
        last.starts_with("incomplete\t1\tinstall ") && last.contains("js-agent-crun.service"),
        "{manifest}"
    );
    assert!(!rig.calls().iter().any(|c| c.starts_with("UNCONFIGURED")));
}

/// The mount does not start after it was stopped: the remaining steps do not run (the scratch
/// directories are not made on the root filesystem under the mount point), the run exits 1, the
/// manifest keeps the unit edit, and the output says how to start the mount again, with the unit
/// in single quotes.
#[test]
fn a_mount_that_does_not_start_again_aborts_the_run_and_says_how_to_recover() {
    let mut rig = Rig::new("start-fails");
    rig.rule(rule("systemctl", &format!("start {MOUNT}"), 1, "", &[]));
    let out = rig.apply();
    assert_eq!(out.code, 1, "{}", out.text);
    assert!(
        out.text
            .contains(&format!("  Recover: systemctl start '{MOUNT}'   (then")),
        "{}",
        out.text
    );
    assert!(out.text.contains("unmounted"), "{}", out.text);
    assert!(
        !rig.path("var/lib/js-agent").exists(),
        "directories were made"
    );
    assert!(
        !rig.path("etc/systemd/system/js-agent-crun.service")
            .exists(),
        "the unit was installed"
    );
    let manifest = rig.text("var/lib/js-crun-host-setup/manifest");
    assert!(manifest.contains("mount-options\t"), "{manifest}");
    let calls = rig.calls();
    assert!(
        calls.contains(&format!("systemctl stop {MOUNT}")),
        "{calls:?}"
    );
}

/// The words a shell makes of `line`, for the little of the shell the printed command lines use:
/// blanks between words, single quotes (their text taken as it is), and a backslash outside them
/// (dropped, the character after it taken as it is). Any other character the shell would treat
/// specially fails the test, so a command line is never passed because the tokenizer did not
/// model it.
fn shell_words(line: &str) -> Vec<String> {
    let mut words = Vec::new();
    let mut word: Option<String> = None;
    let mut chars = line.chars();
    while let Some(c) = chars.next() {
        match c {
            ' ' | '\t' => {
                if let Some(done) = word.take() {
                    words.push(done);
                }
            }
            '\'' => {
                let into = word.get_or_insert_with(String::new);
                loop {
                    match chars.next() {
                        Some('\'') => break,
                        Some(other) => into.push(other),
                        None => panic!("an unterminated single quote in {line:?}"),
                    }
                }
            }
            '\\' => {
                let next = chars
                    .next()
                    .unwrap_or_else(|| panic!("a backslash ends {line:?}"));
                word.get_or_insert_with(String::new).push(next);
            }
            '"' | '$' | '`' | ';' | '&' | '|' | '<' | '>' | '(' | ')' | '*' | '?' | '[' | ']'
            | '#' | '~' | '{' | '}' | '\n' => {
                panic!("{c:?} is not modelled, in {line:?}")
            }
            other => word.get_or_insert_with(String::new).push(other),
        }
    }
    words.extend(word);
    words
}

/// The tokenizer the next tests read the output with is the shell's reading of what they use: an
/// unquoted backslash is dropped (the old Recover line's unit came out as
/// `var-lib-jsx2dagent-scratch.mount`), a single-quoted one is kept, and `'\''` puts a single
/// quote inside a quoted word.
#[test]
fn shell_words_reads_quotes_and_backslashes_as_a_shell_does() {
    assert_eq!(
        shell_words(r"systemctl start var-lib-js\x2dagent-scratch.mount"),
        ["systemctl", "start", "var-lib-jsx2dagent-scratch.mount"]
    );
    assert_eq!(
        shell_words(r"  systemctl  start 'var-lib-js\x2dagent-scratch.mount' "),
        ["systemctl", "start", r"var-lib-js\x2dagent-scratch.mount"]
    );
    assert_eq!(
        shell_words(r"systemctl start 'it'\''s.mount' ''"),
        ["systemctl", "start", "it's.mount", ""]
    );
}

/// The command lines the scratch step prints that name the mount unit: the parenthesised
/// `systemctl stop`/`start` of each `would:`, `doing:` and `FAILED:` line, and the Recover line
/// up to its note. Each is read as a shell reads a pasted line.
fn printed_unit_commands(text: &str) -> Vec<(String, Vec<String>)> {
    let mut found = Vec::new();
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix("  Recover: ") {
            let (command, _) = rest
                .split_once("   (then")
                .unwrap_or_else(|| panic!("no note after the command: {line:?}"));
            found.push((line.to_owned(), shell_words(command)));
        } else if let Some(at) = line
            .find("(systemctl stop ")
            .or_else(|| line.find("(systemctl start "))
        {
            let command = line[at + 1..]
                .strip_suffix(')')
                .unwrap_or_else(|| panic!("the command does not end the line: {line:?}"));
            found.push((line.to_owned(), shell_words(command)));
        }
    }
    found
}

/// Each printed command line that names the mount unit, pasted into a shell, gives `systemctl`
/// exactly `unit` after its verb; `want` is the lines expected, by their start.
fn assert_unit_commands(out: &Out, unit: &str, want: &[&str]) {
    let found = printed_unit_commands(&out.text);
    let starts: Vec<&str> = found
        .iter()
        .map(|(line, _)| {
            want.iter()
                .copied()
                .find(|w| line.starts_with(w))
                .unwrap_or_else(|| panic!("an unexpected command line {line:?}: {}", out.text))
        })
        .collect();
    assert_eq!(starts, want, "{}", out.text);
    for (line, words) in &found {
        let verb = if line.contains("systemctl stop ") {
            "stop"
        } else {
            "start"
        };
        assert_eq!(words, &["systemctl", verb, unit], "{line}");
    }
}

/// A mount unit called `unit` in place of the default: its file, and the answers about it.
fn with_mount_unit(rig: &mut Rig, unit: &str, start_code: u8) {
    rig.write(&format!("etc/systemd/system/{unit}"), &mount_unit("loop"));
    let r = |rel: &str| rig.path(rel).display().to_string();
    let rules = [
        rule(
            "systemctl",
            &format!("show -p FragmentPath,DropInPaths -- {unit}"),
            0,
            &esc(&format!(
                "FragmentPath=/etc/systemd/system/{unit}\nDropInPaths=\n"
            )),
            &[],
        ),
        rule(
            "systemctl",
            &format!("cat -- {unit}"),
            0,
            &format!("@{}", r(&format!("etc/systemd/system/{unit}"))),
            &[],
        ),
        rule(
            "systemctl",
            &format!("stop {unit}"),
            0,
            "",
            &[format!("write={}=", r("mount-options"))],
        ),
        rule("systemctl", &format!("start {unit}"), start_code, "", &[]),
    ];
    for one in rules {
        rig.rule(one);
    }
}

const DRY_LINES: [&str; 2] = ["  would: unmount ", "  would: mount it again "];
/// An apply prints the plan first, then what it does.
const APPLY_LINES: [&str; 6] = [
    "  would: unmount ",
    "  would: mount it again ",
    "  doing: unmount ",
    "  doing: mount it again ",
    "  FAILED: mount it again ",
    "  Recover: ",
];

/// The mount does not start again: the Recover line, and every command line the dry run and the
/// apply print with the unit, pasted into a shell, start (or stop) exactly the unit: the default
/// one, whose `\x2d` a shell would turn into `x2d` unquoted, and one named with
/// `--scratch-mount-unit` that holds a single quote and a backslash. The unit the script itself
/// ran is that name too, and the manifest's last line names the same pasteable command.
#[test]
fn the_printed_command_lines_start_the_mount_unit_they_name_when_pasted() {
    for (name, unit) in [
        ("recover-default", MOUNT),
        ("recover-quoted", r"js-agent's-scratch\x2dfs.mount"),
    ] {
        let mut rig = Rig::new(name);
        if unit != MOUNT {
            with_mount_unit(&mut rig, unit, 1);
        } else {
            rig.rule(rule("systemctl", &format!("start {MOUNT}"), 1, "", &[]));
        }
        let mut dry: Vec<String> = ["--server", SERVER, "--pool", "farm"]
            .map(str::to_owned)
            .to_vec();
        dry.extend(rig.file_args());
        let mut apply = rig.apply_args();
        if unit != MOUNT {
            for args in [&mut dry, &mut apply] {
                args.extend(["--scratch-mount-unit".to_owned(), unit.to_owned()]);
            }
        }
        let out = rig.run(&dry.iter().map(String::as_str).collect::<Vec<_>>());
        assert_eq!(out.code, 0, "{}", out.text);
        assert_unit_commands(&out, unit, &DRY_LINES);

        let out = rig.run(&apply.iter().map(String::as_str).collect::<Vec<_>>());
        assert_eq!(out.code, 1, "{}", out.text);
        assert_unit_commands(&out, unit, &APPLY_LINES);
        let calls = rig.calls();
        assert!(
            calls.contains(&format!("systemctl stop {unit}"))
                && calls.contains(&format!("systemctl start {unit}")),
            "{calls:?}"
        );
        let manifest = rig.text("var/lib/js-crun-host-setup/manifest");
        let last = manifest.lines().last().expect("a line");
        let failed = last
            .strip_prefix("incomplete\t1\tmount it again with prjquota (")
            .and_then(|l| l.strip_suffix(')'))
            .unwrap_or_else(|| panic!("{manifest}"));
        assert_eq!(shell_words(failed), ["systemctl", "start", unit], "{last}");
    }
}
