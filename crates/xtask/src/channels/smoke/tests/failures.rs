//! Runs that fail: a step that cannot do its part ends the run there, names itself in the status
//! file, and says why.

use super::*;

#[test]
fn a_directory_left_closed_on_the_disk_fails_the_install_step() {
    // Catches: a host whose mount root or parent stays closed after boot's tmpfiles step (the
    // agent's start check would then refuse to run jobs) read as installed.
    let run = Run::new("disk-closed");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.reset = Some(("var/lib", 0o700));
    let paths = run.paths();
    let err = install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None)).unwrap_err();
    let why = format!(
        "{} has mode 0700 after the install: a job's ids cannot search it (others need x)",
        run.root().join("var/lib").display()
    );
    assert_eq!(err, Error::Failed(format!("install-smoke install: {why}")));
    assert_eq!(
        run.status_json(),
        status("linux-amd64", "1.2.3", "install", &why)
    );

    let run = Run::new("disk-missing");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.tmpfiles = false;
    let paths = run.paths();
    let Err(Error::Failed(why)) =
        install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None))
    else {
        panic!("failed");
    };
    // The mount point is made before the mount; nothing makes the scratch root.
    assert_eq!(
        why,
        format!(
            "install-smoke install: {}: No such file or directory (os error 2)",
            run.root().join("var/lib/js-agent/scratch/runs").display()
        )
    );
}

#[test]
fn a_program_of_the_install_that_fails_names_itself_and_ends_the_run() {
    // Catches: a failed mount or package install read as a pass, or reported without the command.
    let run = Run::new("refused");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.refuse = Some(("mount -o", "mount: /dev/loop0: not a block device"));
    let paths = run.paths();
    let err = install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None)).unwrap_err();
    let why = format!(
        "mount -o loop,prjquota {} {} failed: mount: /dev/loop0: not a block device",
        run.work().join("scratch.xfs").display(),
        run.root().join(SCRATCH).display()
    );
    assert_eq!(err, Error::Failed(format!("install-smoke install: {why}")));
    assert_eq!(machine.calls().len(), 4);

    // A runner image without a package the agent needs and the `.deb` does not bring.
    let run = Run::new("no-crun");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.refuse = Some(("dpkg-query", "dpkg-query: no packages found matching crun"));
    let paths = run.paths();
    let err = install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None)).unwrap_err();
    assert_eq!(
        err,
        Error::Failed(
            "install-smoke install: dpkg-query --show apparmor crun uidmap xfsprogs failed: dpkg-query: no packages found matching crun"
                .to_owned()
        )
    );
    assert_eq!(machine.calls().len(), 1);

    let run = Run::new("missing-dpkg");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.missing = Some("dpkg");
    let paths = run.paths();
    let err = install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None)).unwrap_err();
    assert_eq!(
        err,
        Error::Failed(
            "install-smoke install: dpkg: No such file or directory (os error 2)".to_owned()
        )
    );
}

#[test]
fn a_unit_or_a_server_that_cannot_be_started_ends_the_run_at_its_step() {
    // Catches: a run that goes on to wait for a host whose agent or server never started.
    let run = Run::new("no-unit");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.refuse = Some((
        "systemctl daemon-reload",
        "Unit js-agent-crun.service not found.",
    ));
    let paths = run.paths();
    let err = install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None)).unwrap_err();
    assert_eq!(
        err,
        Error::Failed(
            "install-smoke agent: systemctl daemon-reload failed: Unit js-agent-crun.service not found."
                .to_owned()
        )
    );

    let run = Run::new("unit-refused");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.refuse = Some(("systemctl start", "Job for js-agent-crun.service failed."));
    let paths = run.paths();
    let err = install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None)).unwrap_err();
    assert_eq!(
        err,
        Error::Failed(
            "install-smoke agent: systemctl start js-agent-crun.service failed: Job for js-agent-crun.service failed."
                .to_owned()
        )
    );

    let run = Run::new("no-mac-agent");
    run.macos_assets();
    let mut machine = Fake::new(&run.root());
    machine.missing = Some("js-agent");
    let paths = run.paths();
    let server = run.dir.join("built/js-lease-server");
    let Err(Error::Failed(why)) = install_smoke(
        &machine,
        &run.smoke(Platform::MacosArm64, &paths, Some(&server)),
    ) else {
        panic!("failed");
    };
    assert!(why.starts_with("install-smoke agent: "), "{why}");

    let run = Run::new("no-server");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.missing = Some("js-lease-server");
    let paths = run.paths();
    let Err(Error::Failed(why)) =
        install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None))
    else {
        panic!("failed");
    };
    assert!(why.starts_with("install-smoke server: "), "{why}");
    assert_eq!(run.status_json()["step"], "server");
}

#[test]
fn assets_that_do_not_hold_the_release_fail_the_first_step_and_still_write_the_status() {
    // Catches: a run that installs bytes the release's sums do not vouch for, or that leaves no
    // status for the recorder when it fails early.
    let run = Run::new("no-assets");
    let machine = Fake::new(&run.root());
    let paths = run.paths();
    let Err(Error::Failed(why)) =
        install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None))
    else {
        panic!("failed");
    };
    assert!(why.starts_with("install-smoke assets: read "), "{why}");
    assert_eq!(run.status_json()["version"], "");

    let run = Run::new("tampered");
    run.linux_assets(PACKAGED);
    let target = Platform::LinuxAmd64.target();
    std::fs::write(
        run.assets().join(format!("js-1.2.3-{target}.tar.gz")),
        b"other",
    )
    .expect("tamper");
    let machine = Fake::new(&run.root());
    let paths = run.paths();
    let Err(Error::Failed(why)) =
        install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None))
    else {
        panic!("failed");
    };
    assert!(
        why.starts_with(&format!(
            "install-smoke assets: js-1.2.3-{target}.tar.gz: sha256 "
        )),
        "{why}"
    );
    assert_eq!(run.status_json()["version"], "1.2.3");
    assert_eq!(machine.calls(), Vec::<String>::new());

    // An archive the sums vouch for that does not unpack.
    let run = Run::new("broken-archive");
    run.macos_assets();
    let client = format!("js-1.2.3-{}.tar.gz", Platform::MacosArm64.target());
    let agent = format!("js-agent-1.2.3-{}.tar.gz", Platform::MacosArm64.target());
    let agent_bytes = std::fs::read(run.assets().join(&agent)).expect("agent");
    write_assets(
        &run.assets(),
        &[(agent, agent_bytes), (client, b"not gzip".to_vec())],
        &[],
    );
    let machine = Fake::new(&run.root());
    let paths = run.paths();
    let server = run.dir.join("built/js-lease-server");
    let Err(Error::Failed(why)) = install_smoke(
        &machine,
        &run.smoke(Platform::MacosArm64, &paths, Some(&server)),
    ) else {
        panic!("failed");
    };
    assert!(why.starts_with("install-smoke unpack: unpack "), "{why}");
    assert!(machine.started.borrow().is_empty(), "nothing is started");

    // The macOS agent's archive, and the Linux server's, are unpacked in the same step.
    let run = Run::new("broken-agent");
    run.macos_assets();
    let client = format!("js-1.2.3-{}.tar.gz", Platform::MacosArm64.target());
    let agent = format!("js-agent-1.2.3-{}.tar.gz", Platform::MacosArm64.target());
    let client_bytes = std::fs::read(run.assets().join(&client)).expect("client");
    write_assets(
        &run.assets(),
        &[(agent, b"not gzip".to_vec()), (client, client_bytes)],
        &[],
    );
    let machine = Fake::new(&run.root());
    let paths = run.paths();
    let Err(Error::Failed(why)) = install_smoke(
        &machine,
        &run.smoke(Platform::MacosArm64, &paths, Some(&server)),
    ) else {
        panic!("failed");
    };
    assert!(why.starts_with("install-smoke unpack: unpack "), "{why}");
    assert!(machine.started.borrow().is_empty(), "nothing is started");

    let run = Run::new("broken-server");
    run.linux_assets(PACKAGED);
    let target = Platform::LinuxAmd64.target();
    let names = [
        "js-agent_1.2.3_amd64.deb".to_owned(),
        format!("js-1.2.3-{target}.tar.gz"),
    ];
    let mut files: Vec<(String, Vec<u8>)> = names
        .iter()
        .map(|n| {
            (
                n.clone(),
                std::fs::read(run.assets().join(n)).expect("asset"),
            )
        })
        .collect();
    files.push((
        format!("js-lease-server-1.2.3-{target}.tar.gz"),
        b"not gzip".to_vec(),
    ));
    write_assets(
        &run.assets(),
        &files,
        &[format!("js-agent-1.2.3-{target}.tar.gz")],
    );
    let machine = Fake::new(&run.root());
    let paths = run.paths();
    let Err(Error::Failed(why)) =
        install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None))
    else {
        panic!("failed");
    };
    assert!(why.starts_with("install-smoke unpack: unpack "), "{why}");
    assert_eq!(machine.calls(), Vec::<String>::new());
}

#[test]
fn a_status_file_that_cannot_be_written_is_an_error_of_its_own() {
    // Catches: a run that reports a pass the recorder never sees.
    let run = Run::new("no-status");
    run.macos_assets();
    std::fs::create_dir_all(run.status()).expect("a directory where the file goes");
    let machine = Fake::new(&run.root());
    let paths = run.paths();
    let server = run.dir.join("built/js-lease-server");
    let Err(Error::Spawn { what, .. }) = install_smoke(
        &machine,
        &run.smoke(Platform::MacosArm64, &paths, Some(&server)),
    ) else {
        panic!("a spawn error");
    };
    assert_eq!(what, format!("write {}", run.status().display()));
}
