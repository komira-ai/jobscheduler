//! A pool that places each host by what its hello reported (`PoolConfig::placing_by_hello`,
//! the lease server's elastic pools): its shape names no `arch`, every host is booked at
//! the numbers its hello reports and placed by the capabilities its agent reported on top
//! of the pool's,
//! and a request is placed by the capabilities the hosts reported. A pool without the
//! setting (an agent or joined pool) places every host on its own shape, as before, but for
//! the keys its agent reports in every pool: its accelerators, `os_version`, its memory cap,
//! a VM host's slots and guest image (`vm.slots`, `vm.image`) and whether it makes a VM job's
//! mounts (`vm-mounts`), and
//! a native job's Unix sockets and mounts (`unix-sockets`, `local-mounts`: the job API's
//! `spec.native`), so a job that asks for them is placed on a Mac of a joined pool, as the
//! farm's Macs are (`crates/js-blackbox/farm/pool-mac.toml`), whose agent reported both, and
//! not on one whose agent reported less, where the scheduler names each key the host misses.

mod support;

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use js_caps::{FLAG_SET, LOCAL_MOUNTS, UNIX_SOCKETS, VM_MOUNTS};
use js_registry::{Placer, PoolConfig, Registry};
use js_types::{ExecMode, HostId, ProviderId, Request, Resources, Shape};
use js_types::{ManualClock, Timestamp};
use support::*;

/// The floor of a pool whose hosts are launched from offers: 4 cores and 8 GiB, no
/// capability at all, as the lease server's elastic pool books it.
fn floor() -> Shape {
    Shape::new(
        Resources::new(4000, 8 << 30, 0, None).unwrap(),
        BTreeMap::new(),
    )
}

/// The shape a [`hello`] claims: 8 cores and 16 GiB, more than the [`floor`], no capability.
fn claimed() -> Shape {
    Shape::new(
        Resources::new(8000, 16 << 30, 0, None).unwrap(),
        BTreeMap::new(),
    )
}

/// A pool of up to four hosts of [`floor`] that places each host by its hello.
fn by_hello() -> PoolConfig {
    let name = ProviderId::new("builders").unwrap();
    PoolConfig::new(name, class(), floor(), 4).placing_by_hello()
}

/// [`hello`] of `host` reporting `arch` (and the `os` every [`hello`] reports).
fn hello_of(host: &str, arch: &str) -> js_agent_wire::Hello {
    let mut said = hello(host);
    said.capabilities.insert("arch".into(), arch.into());
    said
}

/// A request of the pool's class that requires `capabilities`.
fn needing(capabilities: &[(&str, &str)]) -> Request {
    Request {
        capabilities: map(capabilities),
        ..request()
    }
}

/// A placer that writes down each host it is told is up, with the capabilities of the shape
/// it is told.
#[derive(Default)]
struct Shapes {
    said: Mutex<Vec<String>>,
}

impl Shapes {
    fn said(&self) -> Vec<String> {
        std::mem::take(&mut *self.said.lock().unwrap())
    }
}

impl Placer for Shapes {
    fn host_up(&self, host: &HostId, shape: &Shape) {
        let caps: Vec<String> = shape
            .capabilities()
            .iter()
            .map(|(key, value)| format!("{key}={value}"))
            .collect();
        let cpu = shape.resources().cpu_millis();
        let line = format!("up {} {cpu} {}", host.as_str(), caps.join(","));
        self.said.lock().unwrap().push(line);
    }
}

/// A registry over `config` whose placer is `told` ([`Shapes`]), as the server sets a
/// registry up (each host's whole memory booked), and its clock.
fn told_by(config: PoolConfig, told: &Arc<Shapes>) -> (Registry, ManualClock) {
    let clock = ManualClock::new(Timestamp::from_millis(1_000_000));
    let registry = Registry::new(config.booking_whole_memory(), clock.clone(), told.clone());
    (registry, clock)
}

/// Says hello for `said` to `registry` with the credential every test uses.
fn say(registry: &Registry, said: &js_agent_wire::Hello) {
    registry.hello(said, &cred("t")).unwrap();
}

/// Catches: a placer told the pool's shape numbers in place of the host's claim (the host
/// claims 8 cores, more than the pool's 4), or told the reported capabilities in a pool that
/// does not place by hello. The host claims 8 cores and reports `arch`, `os` and `runtime`:
/// in a pool that places by hello the placer hears its 8 cores with all three; in a pool of
/// the same shape without the setting it hears its 8 cores and no capability, as an agent
/// or joined pool always told it.
#[test]
fn the_placer_is_told_the_capabilities_the_hello_reported_only_when_the_pool_places_by_them() {
    let mut said = hello_of("a", "arm64");
    said.capabilities
        .insert("runtime".into(), "container".into());
    let placed = |config: PoolConfig| {
        let told = Arc::new(Shapes::default());
        let (registry, _) = told_by(config, &told);
        say(&registry, &said);
        told.said()
    };
    assert_eq!(
        placed(by_hello()),
        ["up a 8000 arch=arm64,os=macos,runtime=container"]
    );
    let name = ProviderId::new("builders").unwrap();
    let plain = PoolConfig::new(name, class(), floor(), 4);
    assert_eq!(placed(plain), ["up a 8000 "]);
}

/// Asserts that the placer is told the `vm.slots` and `vm.image` a host's hello reported in a
/// pool that does not place by hello as well as in one that does. The host reports 2 slots and
/// one image. Catches a VM host of a joined pool told to the placer with no VM slot or image, so
/// that no VM job is ever placed on it.
#[test]
fn the_vm_slots_and_image_a_hello_reported_reach_the_placer_in_a_pool_that_does_not_place_by_hello()
{
    let image = format!("base@sha256:{}", "ab".repeat(32));
    let mut said = hello("a");
    said.capabilities.insert("vm.slots".into(), "2".into());
    said.capabilities.insert("vm.image".into(), image.clone());
    let name = ProviderId::new("builders").unwrap();
    let told = Arc::new(Shapes::default());
    let (registry, _) = told_by(PoolConfig::new(name, class(), floor(), 4), &told);
    say(&registry, &said);
    assert_eq!(
        told.said(),
        [format!("up a 8000 vm.image={image},vm.slots=2")]
    );

    let told = Arc::new(Shapes::default());
    let (registry, _) = told_by(by_hello(), &told);
    say(&registry, &said);
    let lines = told.said();
    assert_eq!(lines.len(), 1);
    assert!(
        lines[0].ends_with(&format!("vm.image={image},vm.slots=2")),
        "{lines:?}"
    );
}

/// Asserts that the placer is told the `vm-mounts` a host's hello reported, in a pool that does
/// not place by hello as well as in one that does, beside its VM slots and image. Catches a VM
/// host of a joined pool told to the placer without the key, so that no VM job with mounts is
/// ever placed on it.
#[test]
fn the_vm_mounts_a_hello_reported_reach_the_placer_in_a_pool_that_does_not_place_by_hello() {
    let image = format!("base@sha256:{}", "ab".repeat(32));
    let mut said = hello("a");
    said.capabilities.insert("vm.slots".into(), "2".into());
    said.capabilities.insert("vm.image".into(), image.clone());
    said.capabilities.insert(VM_MOUNTS.into(), FLAG_SET.into());
    let reported = format!("vm-mounts=true,vm.image={image},vm.slots=2");
    let name = ProviderId::new("builders").unwrap();
    let told = Arc::new(Shapes::default());
    let (registry, _) = told_by(PoolConfig::new(name, class(), floor(), 4), &told);
    say(&registry, &said);
    assert_eq!(told.said(), [format!("up a 8000 {reported}")]);

    let told = Arc::new(Shapes::default());
    let (registry, _) = told_by(by_hello(), &told);
    say(&registry, &said);
    let lines = told.said();
    assert_eq!(lines.len(), 1);
    assert!(lines[0].ends_with(&reported), "{lines:?}");
}

/// Catches: the reported value written over the pool's where both name a key (a pool that
/// promises `isa_level=x86-64-v2` would then book a host by a level it does not promise),
/// or a reported key that the pool names dropped. The pool names `os` and `isa_level`; the
/// host reports a higher level, its `arch` and the same `os`: the placer and the listing see
/// the pool's level and `os`, with the host's `arch`.
#[test]
fn the_pools_value_stays_where_the_pool_and_the_hello_both_name_a_key() {
    let name = ProviderId::new("builders").unwrap();
    let shape = Shape::new(
        floor().resources().clone(),
        map(&[("os", "macos"), ("isa_level", "x86-64-v2")]),
    );
    let config = PoolConfig::new(name, class(), shape, 4).placing_by_hello();
    let told = Arc::new(Shapes::default());
    let (registry, _) = told_by(config, &told);
    let mut said = hello_of("a", "x86_64");
    said.capabilities
        .insert("isa_level".into(), "x86-64-v3".into());
    say(&registry, &said);
    assert_eq!(
        told.said(),
        ["up a 8000 arch=x86_64,isa_level=x86-64-v2,os=macos"]
    );
    let placed = registry.hosts().remove(0).placement_shape();
    assert_eq!(
        placed.capabilities(),
        &map(&[
            ("arch", "x86_64"),
            ("isa_level", "x86-64-v2"),
            ("os", "macos")
        ])
    );
}

/// Catches: a host that says hello again kept on the shape it was listed with in a pool that
/// places by hello, and a placer told another shape than the listing shows. The host is
/// listed as `arm64`, goes silent and says hello again reporting `x86_64`: the listing places
/// it as `x86_64` and the placer is told `x86_64`.
#[test]
fn a_host_that_says_hello_again_is_placed_by_its_latest_hello() {
    let told = Arc::new(Shapes::default());
    let (registry, clock) = told_by(by_hello(), &told);
    say(&registry, &hello_of("a", "arm64"));
    told.said();
    clock.advance(std::time::Duration::from_millis(
        js_agent_wire::DEFAULT_GRACE_MS + 1,
    ));
    say(&registry, &hello_of("a", "x86_64"));
    assert_eq!(told.said(), ["up a 8000 arch=x86_64,os=macos"]);
    let placed = registry.hosts().remove(0).placement_shape();
    assert_eq!(
        placed.capabilities(),
        &map(&[("arch", "x86_64"), ("os", "macos")])
    );
}

/// Catches: a host of a pool that places by hello whose agent reports no `arch` placed by
/// js-sched as some architecture. Such a host is no node of the scheduler, as a host of any
/// shape the scheduler cannot describe is not: its placement shape has no `arch` and has no
/// scheduler form.
#[test]
fn a_host_that_reports_no_arch_is_no_node_of_the_scheduler() {
    let fx = fixture_of(by_hello());
    let mut said = hello("a");
    said.capabilities.remove("arch");
    fx.hello(&said, &cred("t")).unwrap();
    let placed = fx.registry.hosts().remove(0).placement_shape();
    assert!(!placed.capabilities().contains_key("arch"));
    assert!(js_sched_placer::map::host(&placed).is_err());
}

/// Catches: a pool that places by hello still holding a request to the whole floor (a request
/// that names `arch` would be turned away by a floor that names none, and no elastic host would
/// ever take work that needs an architecture). With an `arm64` host and an `x86_64` host
/// listed, a request that needs `x86_64` is placed on the `x86_64` host and not the `arm64`
/// one, one that needs `arm64` (written `aarch64`, the other spelling) on the `arm64` one and
/// not the other; one that names an `os` other than the floor's, and one that needs an
/// accelerator the floor has none of, are placed on neither.
#[test]
fn each_host_takes_the_requests_that_need_the_arch_it_reported() {
    let name = ProviderId::new("builders").unwrap();
    let shape = Shape::new(floor().resources().clone(), map(&[("os", "macos")]));
    let config = PoolConfig::new(name, class(), shape, 4).placing_by_hello();
    let fx = fixture_of(config);
    fx.hello(&hello_of("a", "arm64"), &cred("t")).unwrap();
    fx.hello(&hello_of("x", "x86_64"), &cred("t")).unwrap();
    let x86 = needing(&[("arch", "x86_64")]);
    assert!(placed_on(&fx, "x", &x86));
    assert!(!placed_on(&fx, "a", &x86));
    let arm = needing(&[("arch", "aarch64")]);
    assert!(placed_on(&fx, "a", &arm));
    assert!(!placed_on(&fx, "x", &arm));
    let linux = needing(&[("os", "linux"), ("arch", "x86_64")]);
    let gpu = needing(&[("accelerator.model", "nvidia-a100")]);
    for host in ["a", "x"] {
        assert!(!placed_on(&fx, host, &linux), "{host}");
        assert!(!placed_on(&fx, host, &gpu), "{host}");
    }
}

/// Catches: an elastic host handed work that needs an architecture it did not report (an
/// `x86_64` machine handed an `arm64` job). With one `x86_64` host listed, a request that
/// needs `arm64` is not placed on it; once an `arm64` host has said hello, the same request is
/// placed there. A request that names an architecture no host reported is placed on neither,
/// and the `x86_64` host still takes the request that needs it.
#[test]
fn a_host_takes_no_request_that_needs_an_arch_it_did_not_report() {
    let fx = fixture_of(by_hello());
    fx.hello(&hello_of("x", "x86_64"), &cred("t")).unwrap();
    let arm = needing(&[("arch", "arm64")]);
    assert!(!placed_on(&fx, "x", &arm));
    fx.hello(&hello_of("b", "arm64"), &cred("t")).unwrap();
    assert!(placed_on(&fx, "b", &arm));
    let riscv = needing(&[("arch", "riscv64")]);
    assert!(!placed_on(&fx, "x", &riscv));
    assert!(!placed_on(&fx, "b", &riscv));
    assert!(placed_on(&fx, "x", &needing(&[("arch", "x86_64")])));
}

/// Catches: admission reading a host's facts without the capabilities it is placed by (a
/// request for its `arch` would be judged as if no listed host could serve it), or reading
/// them in a pool that does not place by hello. In the host listing an `arm64` host of a
/// pool that places by hello is placed on the floor with `arch` and `os` from its hello;
/// the same host of a pool without the setting is placed on the floor alone, and both list
/// the floor as the shape the pool books.
#[test]
fn the_listing_places_a_host_by_its_hello_only_in_a_pool_that_places_by_it() {
    let view = |config: PoolConfig| {
        let fx = fixture_of(config);
        fx.hello(&hello_of("a", "arm64"), &cred("t")).unwrap();
        let shown = fx.registry.hosts().remove(0);
        assert_eq!(shown.shape, claimed());
        (shown.by_hello, shown.placement_shape())
    };
    let (by, placed) = view(by_hello());
    assert!(by);
    let caps = map(&[("arch", "arm64"), ("os", "macos")]);
    assert_eq!(placed, Shape::new(claimed().resources().clone(), caps));
    let name = ProviderId::new("builders").unwrap();
    let (by, placed) = view(PoolConfig::new(name, class(), floor(), 4));
    assert!(!by);
    assert_eq!(placed, claimed());
}

/// Catches: a placer told the pool floor's accelerator in place of the host's validated
/// one (a host of `nvidia-a100-sxm4-80gb` in a pool whose floor names the family
/// `nvidia-a100` would be a node of the family with no memory known, and js-sched would
/// place no request for the variant on it). In a pool that does not place by hello, the
/// placer is told exactly the shape the book lists: the host's claimed numbers and `os`, with the
/// accelerator facts of the hello, 80 GiB per device among them.
#[test]
fn the_placer_is_told_the_hosts_accelerator_facts_in_any_pool() {
    let gpu = Resources::new(4000, 8 << 30, 1, Some("nvidia-a100".into())).unwrap();
    let name = ProviderId::new("builders").unwrap();
    let shape = Shape::new(gpu, map(&[("os", "macos")]));
    let told = Arc::new(Shapes::default());
    let (registry, _) = told_by(PoolConfig::new(name, class(), shape, 4), &told);
    let a100_80 = "nvidia-a100-sxm4-80gb";
    let mut said = hello("gpu-1");
    said.shape.gpus = 1;
    said.shape.gpu_class = Some(a100_80.into());
    said.gpu_devices = vec![js_agent_wire::GpuDevice {
        index: 0,
        uuid: "GPU-1".into(),
        model: a100_80.into(),
        memory_bytes: 80 << 30,
    }];
    say(&registry, &said);
    let listed = registry.hosts().remove(0).placement_shape();
    let caps: Vec<String> = listed
        .capabilities()
        .iter()
        .map(|(key, value)| format!("{key}={value}"))
        .collect();
    assert!(
        caps.contains(&"accelerator.memory-gib=80".to_owned()),
        "{caps:?}"
    );
    assert_eq!(told.said(), [format!("up gpu-1 8000 {}", caps.join(","))]);
}

/// Catches: a Mac placed by the pool's least `os_version` in place of the one it runs (a job
/// that asks for macOS 27 would never be placed on a pool whose floor is 26, though its hosts
/// run 27), the pool's value dropped for a host that reports none, and a host whose version is
/// under the pool's least admitted. The joined pool names `os_version=26` and does not place
/// by hello: a host that reports 27 is placed as 27, one that reports none (an earlier agent)
/// is refused at its hello, and one that reports 15 is refused; a pool that names no version
/// places a host by the one it reports.
#[test]
fn a_host_is_placed_by_the_os_version_it_reports_in_every_pool() {
    let name = ProviderId::new("builders").unwrap();
    let floored = Shape::new(
        floor().resources().clone(),
        map(&[("os", "macos"), ("os_version", "26")]),
    );
    let mut said = hello("a");
    said.capabilities.insert("os_version".into(), "27".into());
    let told = Arc::new(Shapes::default());
    let (registry, _) = told_by(
        PoolConfig::new(name.clone(), class(), floored.clone(), 4),
        &told,
    );
    say(&registry, &said);
    assert_eq!(told.said(), ["up a 8000 os=macos,os_version=27"]);

    let mut older = hello("b");
    older.capabilities.insert("os_version".into(), "15".into());
    assert!(registry.hello(&older, &cred("t")).is_err());
    assert!(registry.hello(&hello("c"), &cred("t")).is_err());
    assert!(told.said().is_empty());

    let plain = PoolConfig::new(name, class(), floor(), 4);
    let told = Arc::new(Shapes::default());
    let (registry, _) = told_by(plain, &told);
    say(&registry, &said);
    assert_eq!(told.said(), ["up a 8000 os_version=27"]);
}

/// Catches: a host placed by a memory cap its agent no longer reports, or not by one it reports
/// since an update, while the server runs on; and a pool that does not place by hello dropping
/// the cap. In such a pool a host says hello reporting no `memory-cap-bytes` and the placer is
/// told none; it says hello again (its agent updated) reporting a cap of 16 GiB and the placer
/// is told it, as the listing places it; and again with none, and the placer is told none.
#[test]
fn a_host_is_placed_by_the_memory_cap_its_latest_hello_reports_in_every_pool() {
    let name = ProviderId::new("builders").unwrap();
    let told = Arc::new(Shapes::default());
    let (registry, clock) = told_by(PoolConfig::new(name, class(), floor(), 4), &told);
    let grace = std::time::Duration::from_millis(js_agent_wire::DEFAULT_GRACE_MS + 1);
    let cap = (16_u64 << 30).to_string();
    let mut capped = hello("a");
    capped
        .capabilities
        .insert("memory-cap-bytes".into(), cap.clone());
    for (said, expected) in [(hello("a"), None), (capped, Some(&cap)), (hello("a"), None)] {
        clock.advance(grace);
        say(&registry, &said);
        let line = match expected {
            Some(cap) => format!("up a 8000 memory-cap-bytes={cap}"),
            None => "up a 8000 ".to_owned(),
        };
        assert_eq!(told.said(), [line]);
        let placed = registry.hosts().remove(0).placement_shape();
        let listed = placed.capabilities().get("memory-cap-bytes");
        assert_eq!(listed, expected);
    }
}

/// Catches: a host placed by swap facts its agent no longer reports, or not by ones it reports
/// since an update, while the server runs on. A host says hello reporting neither swap size nor
/// zswap and the placer is told neither; it says hello again with 64 GiB of swap and zswap on and
/// the placer is told `swap-bytes` and `zswap`, as the listing places it; with swap and zswap off
/// it is told the size and no `zswap`; and again with neither field, and the placer is told none.
#[test]
fn a_host_is_placed_by_the_swap_facts_its_latest_hello_reports_in_every_pool() {
    let name = ProviderId::new("builders").unwrap();
    let told = Arc::new(Shapes::default());
    let (registry, clock) = told_by(PoolConfig::new(name, class(), floor(), 4), &told);
    let grace = std::time::Duration::from_millis(js_agent_wire::DEFAULT_GRACE_MS + 1);
    let with = |swap: u64, zswap: bool| {
        let mut said = hello("a");
        said.swap_bytes = Some(swap);
        said.zswap = Some(zswap);
        said
    };
    let cases = [
        (hello("a"), "up a 8000 ".to_owned(), None, None),
        (
            with(64 << 30, true),
            "up a 8000 swap-bytes=68719476736,zswap=true".to_owned(),
            Some("68719476736"),
            Some("true"),
        ),
        (
            with(64 << 30, false),
            "up a 8000 swap-bytes=68719476736".to_owned(),
            Some("68719476736"),
            None,
        ),
        (hello("a"), "up a 8000 ".to_owned(), None, None),
    ];
    for (said, line, swap, zswap) in cases {
        clock.advance(grace);
        say(&registry, &said);
        assert_eq!(told.said(), [line]);
        let placed = registry.hosts().remove(0).placement_shape();
        assert_eq!(
            placed.capabilities().get("swap-bytes").map(String::as_str),
            swap
        );
        assert_eq!(
            placed.capabilities().get("zswap").map(String::as_str),
            zswap
        );
    }
}

/// The farm's Mac pool: macOS hosts on [`ARCH`] that run jobs under `sandbox-exec`, joined
/// (each host placed on the pool's shape, not on its hello), its shape naming neither key.
fn mac_pool() -> Fixture {
    fixture_of(config(4).with_exec(ExecMode::SandboxExec))
}

/// The hello of a Mac whose agent runs native jobs and reports `keys` beside, each `true`.
fn mac(host: &str, keys: &[&str]) -> js_agent_wire::Hello {
    let mut hello = hello(host);
    let native = [("runtime", "sandbox-exec"), ("exec", "sandbox-exec")];
    hello.capabilities.extend(map(&native));
    for key in keys {
        hello
            .capabilities
            .insert((*key).to_owned(), FLAG_SET.to_owned());
    }
    hello
}

/// A native job's request asking for `keys`, each `true`, as the submit records a job whose
/// `spec.native` sets them.
fn asking(keys: &[&str]) -> Request {
    let mut asked = request();
    let capabilities = &mut asked.capabilities;
    capabilities.insert("exec".to_owned(), "sandbox-exec".to_owned());
    for key in keys {
        capabilities.insert((*key).to_owned(), FLAG_SET.to_owned());
    }
    asked
}

/// Each requirement of `request` that the registered host `name` misses, as the scheduler
/// compares them on the shape the registry places the host on, written as the scheduler's
/// reason ([`js_caps::Unmet`]). Empty: the host meets the request.
fn unmet(fx: &Fixture, name: &str, request: &Request) -> Vec<String> {
    let hosts = fx.registry.hosts();
    let host = hosts.iter().find(|host| host.id.as_str() == name).unwrap();
    let (_, node) = js_sched_placer::map::host(&host.placement_shape()).unwrap();
    let needs = js_sched_placer::map::needs_of(&request.capabilities, &request.resources);
    let needs = needs.unwrap();
    let unmet = needs.unmet(&node);
    unmet.iter().map(|miss| format!("{miss:?}")).collect()
}

/// The reason the scheduler gives for a host that does not report `key` as `true`.
fn missing(key: &str) -> String {
    format!("Exact {{ key: {key:?}, want: \"true\" }}")
}

/// Asserts that a job asking for both keys is placed on the Mac of a joined pool whose agent
/// reported both, and not on one whose agent reported only `local-mounts` (as an agent whose
/// `--native-network` ceiling is `off` does) or neither, each refusal naming exactly the keys
/// the host misses; that a job asking for one key is placed on every Mac that reported that
/// key; and that a job asking for neither is placed on all three. Catches a host of a joined
/// pool placed on the pool's capabilities alone, where a job that asks for either key is
/// placed on no Mac and waits until its deadline while every agent of the pool gives both.
#[test]
fn a_mac_of_a_joined_pool_takes_a_job_for_the_sockets_and_mounts_its_agent_reported() {
    let fx = mac_pool();
    fx.hello(&mac("both", &[UNIX_SOCKETS, LOCAL_MOUNTS]), &cred("t"))
        .unwrap();
    fx.hello(&mac("mounts", &[LOCAL_MOUNTS]), &cred("t"))
        .unwrap();
    fx.hello(&mac("neither", &[]), &cred("t")).unwrap();

    let both = asking(&[UNIX_SOCKETS, LOCAL_MOUNTS]);
    assert!(placed_on(&fx, "both", &both));
    assert_eq!(unmet(&fx, "both", &both), Vec::<String>::new());
    assert!(!placed_on(&fx, "mounts", &both));
    assert_eq!(unmet(&fx, "mounts", &both), [missing(UNIX_SOCKETS)]);
    assert!(!placed_on(&fx, "neither", &both));
    assert_eq!(
        unmet(&fx, "neither", &both),
        [missing(LOCAL_MOUNTS), missing(UNIX_SOCKETS)]
    );

    let mounts = asking(&[LOCAL_MOUNTS]);
    assert!(placed_on(&fx, "both", &mounts));
    assert!(placed_on(&fx, "mounts", &mounts));
    assert_eq!(unmet(&fx, "neither", &mounts), [missing(LOCAL_MOUNTS)]);
    let sockets = asking(&[UNIX_SOCKETS]);
    assert!(placed_on(&fx, "both", &sockets));
    assert_eq!(unmet(&fx, "mounts", &sockets), [missing(UNIX_SOCKETS)]);
    for host in ["both", "mounts", "neither"] {
        assert!(placed_on(&fx, host, &asking(&[])), "{host}");
    }
}

/// Asserts that a key the hello reports with another value than `true` is placed as that
/// value, so a job asking for `true` is not placed there and the reason names the key; and
/// that a pool whose shape names a key (`local-mounts = "true"`, as an operator may write it)
/// places a Mac by the value its hello reported, the same as a pool that names none. Catches
/// the pool's value kept over the agent's, and a reported value read as `true` whatever it says.
#[test]
fn a_mac_is_placed_by_the_value_its_agent_reported_whatever_the_pool_names() {
    let fx = mac_pool();
    let mut odd = mac("odd", &[LOCAL_MOUNTS]);
    odd.capabilities
        .insert(UNIX_SOCKETS.to_owned(), "false".to_owned());
    fx.hello(&odd, &cred("t")).unwrap();
    let both = asking(&[UNIX_SOCKETS, LOCAL_MOUNTS]);
    assert_eq!(unmet(&fx, "odd", &both), [missing(UNIX_SOCKETS)]);

    let mut named = pool_shape().capabilities().clone();
    named.insert(LOCAL_MOUNTS.to_owned(), FLAG_SET.to_owned());
    let shape = Shape::new(pool_shape().resources().clone(), named);
    let name = ProviderId::new("builders").unwrap();
    let naming = PoolConfig::new(name, class(), shape, 4).with_exec(ExecMode::SandboxExec);
    let naming = fixture_of(naming);
    let reported = mac("m", &[UNIX_SOCKETS, LOCAL_MOUNTS]);
    naming.hello(&reported, &cred("t")).unwrap();
    assert!(placed_on(
        &naming,
        "m",
        &asking(&[UNIX_SOCKETS, LOCAL_MOUNTS])
    ));
}

/// Asserts that the placer of a joined pool is told each Mac with the keys its hello reported:
/// both, `local-mounts` alone, and neither, beside the pool's own capabilities. Catches a
/// placer told the pool's shape alone, which then never offers such a Mac a job that asks.
#[test]
fn the_placer_of_a_joined_pool_is_told_the_keys_each_mac_reported() {
    let told = Arc::new(Shapes::default());
    let (registry, _) = told_by(config(4).with_exec(ExecMode::SandboxExec), &told);
    for said in [
        mac("a", &[UNIX_SOCKETS, LOCAL_MOUNTS]),
        mac("b", &[LOCAL_MOUNTS]),
        mac("c", &[]),
    ] {
        say(&registry, &said);
    }
    let pool = "arch=arm64,exec=sandbox-exec";
    assert_eq!(
        told.said(),
        [
            format!("up a 8000 {pool},local-mounts=true,os=macos,unix-sockets=true"),
            format!("up b 8000 {pool},local-mounts=true,os=macos"),
            format!("up c 8000 {pool},os=macos"),
        ]
    );
}
