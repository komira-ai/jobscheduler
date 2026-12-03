//! A run becoming a container, and a container's end read.

use std::collections::BTreeMap;
use std::os::unix::fs::PermissionsExt as _;

use js_agent::lifecycle::{Body, Exit, Prepared, RunHandle, RunSpec, Runtime, Status, label};
use js_agent_wire::{Isolation, JobUsage};
use js_agent_wire::{LogTail, RunFile};
use serde_json::{Value, json};

use crate::node::{LONG, Node, SUB_GID, SUB_UID, given};

fn read(path: &std::path::Path) -> String {
    std::fs::read_to_string(path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

/// Proves the steps of a start the runtime gives for its timeline: each step of the making
/// and of the start, in the order they are done, at the runtime's clock (5000 here), given
/// once; a container it does not hold has none. Catches a step left out or out of order, and
/// steps kept (and logged) again.
#[test]
fn a_start_gives_its_steps_once_in_the_order_they_were_done() {
    let node = Node::new("run-steps");
    let mut runtime = node.open();
    let id = runtime
        .create_and_start(&node.spec("r1-exit"))
        .expect("started");
    let steps = [
        "begin",
        "recorded",
        "image",
        "dirs",
        "cgroup",
        "bundle",
        "supervised",
        "running",
    ];
    let at_5000: Vec<(&str, u64)> = steps.iter().map(|step| (*step, 5_000)).collect();
    assert_eq!(runtime.start_steps(&id), at_5000);
    assert!(runtime.start_steps(&id).is_empty(), "given once");
    let other = RunHandle("js-node-1-r9".to_owned());
    assert!(runtime.start_steps(&other).is_empty());
    runtime.wait_ended(&id);
    runtime.remove(&id).expect("removed");
}

/// Proves the whole of a run the runtime makes and reads. A run becomes: the lease's
/// directories, given to the job user or to the job's id (first id of the subordinate range
/// plus 1000) in the order the layout says, then the job's temporary directory to the job
/// user with its `tmp` and `var-tmp` to the job's id, then the run's scratch directory to the
/// job's id, then the lease's cgroup and its four files to the job user; a cgroup made from
/// the booking (no `memory.max` and no `memory.swap.max`: the memory booking is no limit;
/// `cpu.weight` from the booked cores and no `cpu.max`: the CPU booking is a share, never a
/// ceiling; `memory.oom.group`); a bundle that runs the image's entrypoint with the run's arguments
/// in the image's environment with the scratch directory bound, and the temporary
/// directory's `tmp` and `var-tmp` bound at `/tmp` and `/var/tmp` (`noexec`). It lists with
/// the run's label, the agent's and the time it was made. The program's exit 3 polls as 3,
/// again as the same, and removing it leaves no directory (the temporary one included), no
/// cgroup and no listing, repeated without error. Catches a memory or swap limit written from
/// the booking (a job that needs more than it booked would stall at it), a CPU ceiling (a job held to 1.5 cores while the node's others are idle),
/// files the job cannot write or `crun` cannot use, a `/tmp` in memory or not bound, and a
/// removal that leaves a lease or a job's `/tmp` behind.
#[test]
fn a_run_is_made_started_read_and_removed() {
    let node = Node::new("run-life");
    let mut runtime = node.open();
    let before = given(&node.dir).len();
    let spec = node.spec("r1-exit");
    let id = runtime.create_and_start(&spec).expect("started");
    let name = id.0.clone();
    assert!(
        name.starts_with("js-") && name.ends_with("-r1-exit"),
        "{name}"
    );
    runtime.wait_ended(&id);
    let want = Status::Exited(Exit {
        code: 3,
        oom_killed: false,
    });
    assert_eq!(runtime.poll(&id), Ok(want));
    assert_eq!(runtime.poll(&id), Ok(want));

    let found = runtime.list_labelled().expect("lists");
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].id, id);
    assert_eq!(found[0].running_ms, 0);
    assert!(!found[0].never_started);
    let labels = BTreeMap::from([
        (label::AGENT.to_owned(), "node-1".to_owned()),
        (label::CREATED_MS.to_owned(), "5000".to_owned()),
        (label::NETWORK.to_owned(), "none".to_owned()),
        (label::RUN.to_owned(), "r1-exit".to_owned()),
    ]);
    assert_eq!(found[0].labels, labels);

    let (lease, cgroup) = (node.lease_of(&name), node.cgroup_of(&name));
    assert!(!cgroup.join("memory.max").exists(), "no memory limit");
    assert!(!cgroup.join("memory.swap.max").exists(), "no swap limit");
    assert_eq!(read(&cgroup.join("cpu.weight")), "150");
    assert!(!cgroup.join("cpu.max").exists(), "no CPU ceiling");
    assert_eq!(read(&cgroup.join("memory.oom.group")), "1");

    let bundle: Value =
        serde_json::from_str(&read(&lease.join("bundle/config.json"))).expect("a config");
    assert_eq!(
        bundle["process"]["args"],
        json!(["/dev/js-init", "--", "/bin/tool", "--go"])
    );
    assert!(
        bundle["process"]["env"]
            .as_array()
            .expect("env")
            .contains(&json!("A=1"))
    );
    let mounts = bundle["mounts"].as_array().expect("mounts");
    let scratch = mounts
        .iter()
        .find(|mount| mount["destination"] == "/scratch")
        .expect("a scratch mount");
    assert_eq!(scratch["source"], json!(spec.scratch));
    // The job's temporary directory, beside the lease's: its `tmp` and `var-tmp` bound at
    // `/tmp` and `/var/tmp`, read-write, no program run from them, on disk (no tmpfs).
    let tmp = lease.with_file_name(format!(
        ".tmp-{}",
        lease.file_name().unwrap().to_string_lossy()
    ));
    for (inside, at) in [("tmp", "/tmp"), ("var-tmp", "/var/tmp")] {
        let found: Vec<&Value> = mounts.iter().filter(|m| m["destination"] == at).collect();
        assert_eq!(found.len(), 1, "{at}");
        assert_eq!(found[0]["type"], "bind", "{at}");
        assert_eq!(found[0]["source"], json!(tmp.join(inside)), "{at}");
        assert_eq!(
            found[0]["options"],
            json!(["bind", "rw", "nosuid", "nodev", "noexec"]),
            "{at}"
        );
    }

    // The job's host ids: its slot's container user's.
    let id_of = 1000 + spec.slot;
    let (job, job_id) = ((node.uid, node.gid), (SUB_UID + id_of, SUB_GID + id_of));
    let own = |path: std::path::PathBuf, (uid, gid): (u32, u32)| (path, uid, gid);
    assert_eq!(
        given(&node.dir)[before..],
        [
            own(lease.clone(), job),
            own(lease.join("root"), job_id),
            own(lease.join("upper"), job_id),
            own(lease.join("work"), job_id),
            own(lease.join("rw"), job),
            own(lease.join("rw/home"), job_id),
            own(tmp.clone(), job),
            own(tmp.join("tmp"), job_id),
            own(tmp.join("var-tmp"), job_id),
            own(spec.scratch.clone(), job_id),
            own(cgroup.clone(), job),
            own(cgroup.join("cgroup.procs"), job),
            own(cgroup.join("cgroup.threads"), job),
            own(cgroup.join("cgroup.subtree_control"), job),
        ]
    );

    assert_eq!(runtime.remove(&id), Ok(()));
    assert!(!lease.exists() && !cgroup.exists() && !tmp.exists());
    assert_eq!(runtime.poll(&id), Ok(Status::Gone));
    assert!(runtime.list_labelled().expect("lists").is_empty());
    assert_eq!(runtime.remove(&id), Ok(()));
}

/// Proves a container that is created and not started lists as `never_started` (and
/// listing removes nothing), polls as running as the lifecycle's contract says, has no
/// control group, stops without a call to `crun`, starts once (a second start, and the
/// start of one that is not there, are refused) and is removed. Catches a staged lease that
/// is taken for a job that ran.
#[test]
fn a_staged_container_lists_as_never_started_and_starts_once() {
    let node = Node::new("run-staged");
    let mut runtime = node.open();
    let id = runtime.stage(&node.spec("r2-hold")).expect("staged");
    let found = runtime.list_labelled().expect("lists");
    assert!(found[0].never_started);
    assert_eq!(runtime.list_labelled().expect("lists").len(), 1);
    assert_eq!(runtime.poll(&id), Ok(Status::Running));
    assert_eq!(runtime.cgroup(&id), None);
    assert_eq!(runtime.stop(&id, LONG), Ok(()));
    runtime.wait_ended(&id);
    runtime.remove(&id).expect("removed");
    assert!(runtime.list_labelled().expect("lists").is_empty());

    let id = runtime.stage(&node.spec("r2-exit")).expect("staged");
    runtime.start_staged(&id).expect("started");
    let twice = runtime.start_staged(&id).expect_err("started once");
    assert!(twice.to_string().contains("was started"));
    let gone = runtime
        .start_staged(&RunHandle("js-none".to_owned()))
        .expect_err("not there");
    assert!(gone.to_string().contains("is gone"));
    runtime.wait_ended(&id);
    runtime.remove(&id).expect("removed");
    runtime.wait_ended(&id);
}

/// Proves an out-of-memory kill is told apart by whose limit it was: the kernel's killer
/// ran for the lease's own limit (`memory.events` counts `oom` and `max` in the lease), the
/// exit is 137 and flagged; it killed a process of a lease whose own limit did not make it
/// run (a node short of memory), the exit is 137 and not flagged, and the runtime says its
/// host's memory killed it (`host_memory_kill`), which no other end says: not the own-limit
/// kill, not a plain exit, not a run before its end is read, and not a run it does not hold.
/// Catches a flag set for every kill, or for none, and a host-memory kill the job's result
/// would report as a plain failure.
#[test]
fn a_kill_is_flagged_out_of_memory_only_at_the_leases_own_limit() {
    let node = Node::new("run-oom");
    let mut runtime = node.open();
    for (run, oom_killed) in [("r3-oom", true), ("r4-busy", false)] {
        let id = runtime.create_and_start(&node.spec(run)).expect("started");
        runtime.wait_ended(&id);
        assert!(
            !runtime.host_memory_kill(&id),
            "{run}: its end is not read yet"
        );
        let want = Status::Exited(Exit {
            code: 137,
            oom_killed,
        });
        assert_eq!(runtime.poll(&id), Ok(want), "{run}");
        assert_eq!(runtime.host_memory_kill(&id), !oom_killed, "{run}");
        runtime.remove(&id).expect("removed");
    }
    let id = runtime
        .create_and_start(&node.spec("r1-exit"))
        .expect("started");
    runtime.wait_ended(&id);
    assert_eq!(
        runtime.poll(&id),
        Ok(Status::Exited(Exit {
            code: 3,
            oom_killed: false,
        }))
    );
    assert!(!runtime.host_memory_kill(&id), "a plain exit");
    runtime.remove(&id).expect("removed");
    assert!(!runtime.host_memory_kill(&RunHandle("js-none".to_owned())));
}

/// Proves a container that did not run (crun's log has an error record) polls as exited
/// with code 126, not as the exit status of crun. Catches a failed start that reads as a
/// job that failed.
#[test]
fn a_container_that_did_not_run_exits_126() {
    let node = Node::new("run-fail");
    let mut runtime = node.open();
    let id = runtime
        .create_and_start(&node.spec("r5-fail"))
        .expect("started");
    runtime.wait_ended(&id);
    let want = Status::Exited(Exit {
        code: 126,
        oom_killed: false,
    });
    assert_eq!(runtime.poll(&id), Ok(want));
    runtime.remove(&id).expect("removed");
}

/// A native body: the crun runtime has no use for one.
fn native() -> js_agent_wire::NativeSpec {
    js_agent_wire::NativeSpec {
        program: "/usr/bin/true".to_owned(),
        args: Vec::new(),
        env: BTreeMap::new(),
        cwd: String::new(),
        inputs: Vec::new(),
        outputs: Vec::new(),
        network: js_agent_wire::NetworkLevel::Off,
        local_mounts: false,
        ports: Vec::new(),
    }
}

/// Proves each start the runtime cannot make is refused with its reason and creates nothing:
/// a host job, a native body, a GPU, an image that is not pinned, a run id that cannot name a container,
/// one that has a container, run files where there is no files directory, an image the
/// store lacks and cannot fetch, an image with no kept config that cannot be fetched again, and a hand-over that fails
/// (the scratch directory), which also removes the lease directory it made. Catches a
/// refusal that leaves a directory or a listing behind.
#[test]
fn a_start_the_runtime_cannot_make_is_refused_and_leaves_nothing() {
    let node = Node::new("run-declined-start");
    let mut runtime = node.open();
    let other = format!("registry.example/job@sha256:{}", "cd".repeat(32));
    let named = |image: &str| {
        let image = image.to_owned();
        move |s: &mut RunSpec| {
            s.body = Body::Container {
                image: image.clone(),
                args: Vec::new(),
            }
        }
    };
    let mut refused = |run: &str, mutate: &dyn Fn(&mut RunSpec)| {
        let mut spec = node.spec(run);
        mutate(&mut spec);
        runtime.create_and_start(&spec).expect_err(run).to_string()
    };
    assert!(
        refused("h1", &|s| s.isolation = Isolation::Host).contains("without --allow-host-jobs")
    );
    assert!(refused("g1", &|s| s.gpu_indices = vec![0]).contains("cannot use a GPU"));
    assert!(refused("n1", &|s| s.body = Body::Native(native())).contains("container jobs only"));
    assert!(refused("u1", &named("registry.example/job:1")).contains("not pinned"));
    assert!(refused("a/b", &|_| {}).contains("cannot name a container"));
    assert!(refused("f1", &|s| s.files = Some(s.scratch.clone())).contains("no run files"));
    assert!(refused("i1", &named(&other)).contains("no registry in this test"));
    std::fs::create_dir_all(
        node.scratch
            .join("oci-images")
            .join("cd".repeat(32))
            .join("rootfs"),
    )
    .expect("an image without a config");
    // An image with no kept config is fetched again, which this source cannot do.
    assert!(refused("c1", &named(&other)).contains("no registry in this test"));
    assert!(
        !node
            .scratch
            .join("oci-images")
            .join("cd".repeat(32))
            .exists()
    );
    let elsewhere = node.dir.join("refuse-scratch");
    std::fs::create_dir_all(&elsewhere).expect("scratch");
    let why = refused("s1-exit", &|s| s.scratch = elsewhere.clone());
    assert!(why.contains("scratch directory to the job"), "{why}");
    assert!(runtime.list_labelled().expect("lists").is_empty());
    let leftovers: Vec<String> = std::fs::read_dir(&node.scratch)
        .expect("store")
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|name| name.starts_with("js-"))
        .collect();
    assert!(leftovers.is_empty(), "{leftovers:?}");
}

/// Proves a run id that has a container is refused while that container exists, and is
/// accepted again once it is removed. Catches two containers under one name.
#[test]
fn a_run_id_with_a_container_is_refused_until_it_is_removed() {
    let node = Node::new("run-in-use");
    let mut runtime = node.open();
    let id = runtime
        .create_and_start(&node.spec("r6-exit"))
        .expect("started");
    let again = runtime
        .create_and_start(&node.spec("r6-exit"))
        .expect_err("in use");
    assert!(again.to_string().contains("exists"));
    runtime.wait_ended(&id);
    runtime.remove(&id).expect("removed");
    let id = runtime
        .create_and_start(&node.spec("r6-exit"))
        .expect("again");
    runtime.wait_ended(&id);
    runtime.remove(&id).expect("removed");
}

/// Proves a start whose `crun` cannot be started is taken apart: the error is the start's,
/// and no container, directory or listing is left. Catches a failed start that leaves a
/// lease to be adopted.
#[test]
fn a_start_that_cannot_run_crun_is_taken_apart() {
    let node = Node::new("run-start-fails");
    let mut runtime = node.open();
    let why = runtime
        .create_and_start(&node.spec("r7-exit"))
        .expect_err("not started");
    assert!(why.to_string().contains("start crun"), "{why}");
    assert!(runtime.list_labelled().expect("lists").is_empty());
}

/// Proves the run's files are given to the job: with a files root, the files of the run
/// are handed over (each file and the directory, through the same call as everything else
/// given away) before the container starts, and a run whose files directory is not there
/// is refused. Catches a job that cannot read its files.
#[test]
fn the_files_of_a_run_are_given_to_the_job() {
    let node = Node::new("run-files");
    let (files_dir, root) = node.files_root();
    let mut settings = node.settings("/root");
    settings.files = Some(root.clone());
    let hooks = Node::hooks(LONG, LONG);
    let mut runtime = js_agent::crun::CrunRuntime::open_with(
        settings,
        std::sync::Arc::new(crate::node::NoImages),
        hooks,
    )
    .expect("opens");
    let file = RunFile {
        name: "token".to_owned(),
        contents: "secret".to_owned(),
    };
    let dir = root.write("r8-exit", &[file]).expect("files");
    let mut spec = node.spec("r8-exit");
    spec.files = Some(dir.clone());
    let id = runtime.create_and_start(&spec).expect("started");
    let ids = (SUB_UID + 1000 + spec.slot, SUB_GID + 1000 + spec.slot);
    let given = given(&files_dir);
    assert!(given.contains(&(dir.join("token"), ids.0, ids.1)));
    assert!(given.contains(&(dir.clone(), ids.0, ids.1)));
    assert_eq!(
        std::fs::metadata(&dir).expect("dir").permissions().mode() & 0o777,
        0o500
    );
    runtime.wait_ended(&id);
    runtime.remove(&id).expect("removed");
    // Closed to its owner like the job's, it would stop the test directory's removal.
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).expect("mode");

    let mut spec = node.spec("r9-exit");
    spec.files = Some(root.of("r9-exit"));
    let why = runtime.create_and_start(&spec).expect_err("no files");
    assert!(why.to_string().contains("files to the job"), "{why}");
}

/// Proves a lease that fails to be made is taken apart whatever step failed: a directory
/// that cannot be given away, a cgroup that is already there, a cgroup file that cannot be
/// given to the job user, and a bundle that cannot be written each fail with their step's
/// words and leave no lease directory or listing (a cgroup directory with files in it is the kernel's
/// to remove, which a directory of files in a test is not). Catches a failed start
/// that leaves files for a sweep to find.
#[test]
fn a_lease_that_fails_to_be_made_is_taken_apart_at_every_step() {
    let node = Node::new("run-taken-apart");
    let mut runtime = node.open();
    // The name of a container of run `r1-exit` on host `node-1`: `js-<tag>-<run id>`, the
    // tag being the hash of the host id.
    std::fs::create_dir(node.cgroup_of("js-e696ecc2207879c3-r1-exit")).expect("a cgroup");
    for (run, step) in [
        ("refuse-exit", "make a lease directory"),
        ("r1-exit", "make the lease's cgroup"),
        (
            "unwritable-cgroup-exit",
            "give the lease's cgroup to the job user",
        ),
        ("no-bundle-exit", "write the bundle"),
    ] {
        let why = runtime
            .create_and_start(&node.spec(run))
            .expect_err(run)
            .to_string();
        assert!(why.contains(step), "{run}: {why}");
        assert!(runtime.list_labelled().expect("lists").is_empty());
    }
    let left: Vec<String> = std::fs::read_dir(&node.scratch)
        .expect("store")
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|name| name.starts_with("js-"))
        .collect();
    assert!(left.is_empty(), "{left:?}");
}

/// Proves the runtime's `log_tail` through its own state: an ended container gives what it
/// wrote to each stream apart (read twice, the same), one that did not run gives the report of its end (`exited 1`)
/// words after its (empty) standard error, a running one gives what it has written so far
/// (nothing), a staged one an empty tail, and a container that is not there none. Catches
/// a tail lost when the end is read, a failed start with nothing to read, and an error for
/// a container the lifecycle asks about before its end was read.
#[test]
fn the_log_tail_follows_the_state_of_the_container() {
    let node = Node::new("run-tail");
    let mut runtime = node.open();
    let id = runtime
        .create_and_start(&node.spec("r6-say"))
        .expect("started");
    runtime.wait_ended(&id);
    assert!(matches!(runtime.poll(&id), Ok(Status::Exited(_))));
    let want = LogTail {
        stdout: "to-stdout\n".to_owned(),
        stderr: "to-stderr\n".to_owned(),
        truncated: false,
    };
    assert_eq!(runtime.log_tail(&id), Ok(Some(want.clone())));
    assert_eq!(runtime.log_tail(&id), Ok(Some(want)));
    runtime.remove(&id).expect("removed");
    assert_eq!(runtime.log_tail(&id), Ok(None));

    let id = runtime
        .create_and_start(&node.spec("r7-fail"))
        .expect("started");
    runtime.wait_ended(&id);
    assert!(matches!(runtime.poll(&id), Ok(Status::Exited(_))));
    let tail = runtime.log_tail(&id).expect("reads").expect("a tail");
    assert_eq!(tail.stdout, "");
    assert_eq!(tail.stderr, "crun: exited 1\n");
    runtime.remove(&id).expect("removed");

    let id = runtime.stage(&node.spec("r8-hold")).expect("staged");
    assert_eq!(runtime.log_tail(&id), Ok(Some(LogTail::default())));
    node.pipe(&id.0);
    runtime.start_staged(&id).expect("started");
    node.up(&id);
    assert_eq!(runtime.log_tail(&id), Ok(Some(LogTail::default())));
    runtime.stop(&id, LONG).expect("stopped");
    runtime.wait_ended(&id);
    runtime.remove(&id).expect("removed");
}
/// Proves a create is bounded like a pull: an image the store lacks, with a source that never
/// answers, fails the create saying it took longer than the limit (given as zero), instead of
/// holding the lifecycle's worker. Catches an evicted image and a hung registry blocking
/// `create_and_start` for ever.
#[test]
fn a_create_that_must_pull_is_bounded_by_the_pull_limit() {
    let node = Node::new("run-bounded");
    let hooks = Node::hooks(LONG, std::time::Duration::ZERO);
    let mut runtime = node.open_with(hooks, std::sync::Arc::new(crate::node::Endless));
    let mut spec = node.spec("r1-exit");
    spec.body = Body::Container {
        image: format!("registry.example/job@sha256:{}", "cd".repeat(32)),
        args: Vec::new(),
    };
    let why = runtime.create_and_start(&spec).expect_err("bounded");
    assert!(why.to_string().contains("took longer"), "{why}");
    assert!(runtime.list_labelled().expect("lists").is_empty());
}

/// Proves an image an earlier daemon unpacked (in the store, with no config kept) is fetched
/// again once, by the source, which keeps the config this time, and then runs: the run is
/// made, not refused for ever. Catches an image that can never start a job.
#[test]
fn an_image_in_the_store_with_no_config_is_fetched_again_to_get_one() {
    let node = Node::new("run-backfill");
    let digest = format!("sha256:{}", "dd".repeat(32));
    std::fs::create_dir_all(
        node.scratch
            .join("oci-images")
            .join(&digest[7..])
            .join("rootfs"),
    )
    .expect("an old image");
    let source = std::sync::Arc::new(crate::node::Keeping {
        configs: js_agent::crun::config_dir(&node.scratch),
        fetched: std::sync::atomic::AtomicUsize::new(0),
    });
    let mut runtime = node.open_with(Node::hooks(LONG, LONG), source.clone());
    let image = format!("registry.example/job@{digest}");
    let fetched = || source.fetched.load(std::sync::atomic::Ordering::SeqCst);
    let run = |runtime: &mut js_agent::crun::CrunRuntime, name: &str| {
        let mut spec = node.spec(name);
        spec.body = Body::Container {
            image: image.clone(),
            args: vec!["--go".to_owned()],
        };
        let id = runtime.create_and_start(&spec).expect("started");
        runtime.wait_ended(&id);
        runtime.remove(&id).expect("removed");
    };
    assert_eq!(runtime.wait_prepared(&image), Prepared::Ready);
    run(&mut runtime, "r1-exit");
    assert_eq!(fetched(), 1);
    // The image was taken out of the store, so what was known of its pull was dropped: the
    // next call pulls it again.
    assert!(matches!(
        runtime.prepare(&image, None),
        Prepared::Pending(_)
    ));
    assert_eq!(runtime.wait_prepared(&image), Prepared::Ready);
    // With its config kept, the image runs without being fetched again.
    run(&mut runtime, "r2-exit");
    assert_eq!(fetched(), 1);
    // The config lost again, in the daemon that fetched the image: fetched once more.
    let kept = js_agent::image::config_path(&js_agent::crun::config_dir(&node.scratch), &digest);
    std::fs::remove_file(kept).expect("lose the config");
    run(&mut runtime, "r3-exit");
    assert_eq!(fetched(), 2);
}

/// Proves the runtime answers the usage of an ended container from its lease's cgroup files,
/// read before the container is removed: with `memory.peak`, `memory.swap.peak` and `cpu.stat`
/// written the way the kernel does, it gives their exact values, a peak of 2 GiB for a run that
/// booked 1 GiB among them (nothing is held at the booking); a lease whose group has no
/// `memory.peak` gives none; and once the container is removed there is nothing to read.
/// Catches a usage read from the wrong group, a peak clipped at the booking, a swap peak left
/// out, a zero given for an unread counter, and a read that waits until the group is gone.
#[test]
fn an_ended_containers_usage_is_read_from_its_lease_cgroup() {
    let node = Node::new("run-usage");
    let mut runtime = node.open();
    let id = runtime
        .create_and_start(&node.spec("r1-exit"))
        .expect("started");
    runtime.wait_ended(&id);
    assert!(matches!(runtime.poll(&id), Ok(Status::Exited(_))));
    let cgroup = node.cgroup_of(&id.0);
    assert_eq!(runtime.usage(&id), None);
    std::fs::write(cgroup.join("memory.peak"), "2147483648\n").expect("memory.peak");
    std::fs::write(cgroup.join("memory.swap.peak"), "268435456\n").expect("memory.swap.peak");
    std::fs::write(
        cgroup.join("cpu.stat"),
        "usage_usec 1234567\nuser_usec 1000000\nsystem_usec 234567\n",
    )
    .expect("cpu.stat");
    let want = JobUsage {
        peak_memory_bytes: 2_147_483_648,
        cpu_usage_usec: 1_234_567,
        cpu_throttle: None,
        cpu_pressure_some_usec: None,
        cpu_peak: None,
        peak_swap_bytes: Some(268_435_456),
    };
    assert_eq!(runtime.usage(&id), Some(want));
    runtime.remove(&id).expect("removed");
    assert_eq!(runtime.usage(&id), None);
}

/// Proves the operator's CPU ceiling (`--cpu-ceiling`) on a run: with a ceiling of 2, the lease
/// of a run that booked 1.5 cores is held to 3 (`cpu.max` `300000 100000`) beside its weight of
/// 150 (and no memory limit beside it), and the container's own cgroup repeats it in the
/// bundle, so the job reads 3 cores as its count. Without one (every other test here) there is no `cpu.max` at all. Catches a
/// ceiling the runtime was given and did not write, one written on the lease only (the job
/// would size itself to the node's CPUs and be throttled), and one that drops the weight.
#[test]
fn an_operators_ceiling_holds_the_lease_and_the_job_reads_it() {
    let node = Node::new("run-ceiling");
    let settings = js_agent::crun::CrunSettings {
        cpu_ceiling: Some("2".parse().expect("a ceiling")),
        ..node.settings("/root")
    };
    let mut runtime = js_agent::crun::CrunRuntime::open_with(
        settings,
        std::sync::Arc::new(crate::node::NoImages),
        Node::hooks(LONG, LONG),
    )
    .expect("opens");
    let spec = node.spec("r1-exit");
    let id = runtime.create_and_start(&spec).expect("started");
    runtime.wait_ended(&id);
    let (lease, cgroup) = (node.lease_of(&id.0), node.cgroup_of(&id.0));
    assert_eq!(read(&cgroup.join("cpu.max")), "300000 100000");
    assert_eq!(read(&cgroup.join("cpu.weight")), "150");
    assert!(
        !cgroup.join("memory.max").exists(),
        "no memory limit beside the ceiling"
    );
    let bundle: Value =
        serde_json::from_str(&read(&lease.join("bundle/config.json"))).expect("a config");
    assert_eq!(
        bundle["linux"]["resources"]["unified"]["cpu.max"],
        json!("300000 100000")
    );
}

/// The monotonic clock of [`a_running_jobs_cpu_peak_is_its_busiest_five_seconds`] alone: each
/// read is one second after the last.
fn ticking_mono_us() -> u64 {
    static TICKS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    (TICKS.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1) * 1_000_000
}

/// Proves a job's CPU peak comes from its lease's `cpu.stat` read while it runs: the runtime
/// takes the CPU it has used at each poll of the running job, at most once a second, and its
/// usage reports the largest rise over five seconds as millicores. A job that has used 20 CPU
/// seconds more at each of six polls a second apart reports 20 000 m over 5 s, though its mean
/// over its life is lower. Catches a peak read from the end alone (the mean), and one that is
/// not carried in the usage.
#[test]
fn a_running_jobs_cpu_peak_is_its_busiest_five_seconds() {
    let node = Node::new("run-peak");
    let hooks = js_agent::crun::Hooks {
        mono_us: ticking_mono_us,
        ..Node::hooks(LONG, LONG)
    };
    let mut runtime = node.open_with(hooks, std::sync::Arc::new(crate::node::NoImages));
    let id = crate::adopt::started(&node, &mut runtime, &node.spec("r9-hold"));
    let cgroup = node.cgroup_of(&id.0);
    for used in 1..=6_u64 {
        let stat = format!("usage_usec {}\n", used * 20_000_000);
        std::fs::write(cgroup.join("cpu.stat"), stat).expect("cpu.stat");
        assert_eq!(runtime.poll(&id), Ok(Status::Running));
    }
    runtime.stop(&id, LONG).expect("stopped");
    runtime.wait_ended(&id);
    std::fs::write(cgroup.join("memory.peak"), "1024\n").expect("memory.peak");
    let usage = runtime.usage(&id).expect("a usage");
    assert_eq!(usage.cpu_usage_usec, 120_000_000);
    assert_eq!(
        usage.cpu_peak,
        Some(js_agent_wire::CpuPeak {
            millicores: 20_000,
            window_usec: 5_000_000,
        })
    );
    runtime.remove(&id).expect("removed");
}
