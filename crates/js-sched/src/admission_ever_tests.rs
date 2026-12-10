use std::collections::BTreeSet;

use js_elastic::{Offer, PriceUnit, ProviderCaps};
use js_types::{
    AcceleratorNeed, Capabilities, ExecMode, HostId, IsaLevel, JobNetwork, Model, Requirements,
    Resources, accelerator_of,
};

use super::*;

const GIB: u64 = 1 << 30;

/// Four cores, 16 GiB and one `nvidia-a10`, on Linux x86_64.
fn wanted() -> Requirements {
    let resources = Resources::new(4000, 16 * GIB, 1, Some("nvidia-a10".to_owned())).unwrap();
    Requirements {
        accelerator: AcceleratorNeed::booked(&resources),
        resources,
        disk_bytes: None,
        os: Some("linux".to_owned()),
        arch: Some("x86_64".to_owned()),
        isa_level: None,
        os_version: None,
        exec: None,
        network: JobNetwork::None,
        host_ports: Vec::new(),
        layered_rootfs: false,
        vm_mounts: false,
        mount_providers: Vec::new(),
    }
}

fn facts() -> Capabilities {
    [
        ("os", "linux"),
        ("arch", "x86_64"),
        ("disk-gib", "100"),
        ("isa_level", "x86-64-v3"),
        ("exec", "container"),
    ]
    .into_iter()
    .map(|(key, value)| (key.to_owned(), value.to_owned()))
    .collect()
}

/// A serving host of eight cores, 32 GiB and one `nvidia-a10`.
fn host(name: &str) -> HostView {
    HostView {
        id: HostId::new(name).unwrap(),
        state: HostState::Serving,
        draining: false,
        total: Resources::new(8000, 32 * GIB, 1, Some("nvidia-a10".to_owned())).unwrap(),
        facts: facts(),
    }
}

fn in_state(state: HostState) -> HostView {
    HostView {
        state,
        ..host("h1")
    }
}

/// An offer of eight cores, 32 GiB, 200 GiB of disk and one `nvidia-a10`, available, at
/// 100 cents an hour.
fn offer(id: &str) -> Offer {
    Offer {
        id: id.to_owned(),
        zone: Some("zone-a".to_owned()),
        cpu_millis: 8000,
        memory_bytes: 32 * GIB,
        disk_bytes: 200 * GIB,
        accelerator: Some(accelerator_of(
            &Model::parse("nvidia-a10").unwrap(),
            1,
            None,
        )),
        os: "linux".to_owned(),
        arch: "x86_64".to_owned(),
        isa_level: None,
        exec: ExecMode::Container,
        price_cents_per_hour: Some(100),
        price_unit: PriceUnit::UsCents,
        available: true,
        purchase: None,
        quota: None,
        block: None,
    }
}

fn caps() -> ProviderCaps {
    ProviderCaps {
        os: BTreeSet::from(["linux".to_owned()]),
        arch: BTreeSet::from(["x86_64".to_owned()]),
        accelerators: BTreeSet::from([Model::parse("nvidia-a10").unwrap()]),
        whole_host: true,
        host_ports: false,
    }
}

/// An enabled launching provider with a share of four, no limits, and `catalog`.
fn cloud(catalog: CatalogView) -> ProviderView {
    ProviderView {
        kind_is_static: false,
        enabled: true,
        share: 4,
        capabilities: caps(),
        catalog,
        limits: PoolLimits::default(),
    }
}

/// The `static` provider: it launches nothing. It is given a catalog that would admit,
/// so that a check that read it would be caught.
fn statics() -> ProviderView {
    ProviderView {
        kind_is_static: true,
        ..cloud(CatalogView::Offers(vec![offer("listed")]))
    }
}

const HOST: Admission = Admission::Accept(Path::CapableHost);
const OFFER: Admission = Admission::Accept(Path::MayOffer);

/// Asserts that a host that fits is capable whether it is serving, busy, lost or
/// cordoned: busy and lost hosts are unknown, not absent, and a cordon ends by intent.
/// Catches admission treating a busy or silent host as absent, which would refuse a request
/// that only has to wait.
#[test]
fn a_busy_capable_host_is_not_a_refusal() {
    for state in [
        HostState::Serving,
        HostState::Busy,
        HostState::Lost,
        HostState::Cordoned,
    ] {
        let hosts = [in_state(state)];
        assert_eq!(can_ever_serve(&wanted(), &hosts, &[]), HOST, "{state:?}");
    }
}

/// Asserts that a pool whose one fitting host is draining (leaving the pool) refuses, and
/// that a serving host beside the draining one admits. Catches a check that ignores the
/// drain, which would queue a request for a host that is going away.
#[test]
fn a_draining_only_pool_refuses() {
    let draining = HostView {
        draining: true,
        ..host("h1")
    };
    assert_eq!(
        can_ever_serve(&wanted(), std::slice::from_ref(&draining), &[]),
        Admission::Refuse
    );
    let beside = [draining, host("h2")];
    assert_eq!(can_ever_serve(&wanted(), &beside, &[]), HOST);
}

/// Asserts that a catalog that could not be read admits as may offer, and that a catalog
/// that was read and is empty refuses. Catches an unreadable catalog read as an empty one.
#[test]
fn an_unreadable_catalog_counts_as_may_offer() {
    let unread = [cloud(CatalogView::Unread)];
    assert_eq!(can_ever_serve(&wanted(), &[], &unread), OFFER);
    let empty = [cloud(CatalogView::Offers(Vec::new()))];
    assert_eq!(can_ever_serve(&wanted(), &[], &empty), Admission::Refuse);
}

/// Asserts that an offer that fits but is not available now admits. Catches admission
/// asking whether an offer is available, which is the acquire's question, not "ever".
#[test]
fn an_offer_unavailable_now_still_admits() {
    let gone = Offer {
        available: false,
        ..offer("a10")
    };
    let providers = [cloud(CatalogView::Offers(vec![gone]))];
    assert_eq!(can_ever_serve(&wanted(), &[], &providers), OFFER);
}

/// Asserts that a pool whose only provider is `static` refuses with no host, and with
/// only a host too small, and admits by its host when a capable one is busy. Catches a
/// static provider counted as may offer.
#[test]
fn a_static_only_pool_without_a_capable_host_refuses() {
    let only = [statics()];
    assert_eq!(can_ever_serve(&wanted(), &[], &only), Admission::Refuse);
    let small = HostView {
        total: Resources::new(2000, 32 * GIB, 1, Some("nvidia-a10".to_owned())).unwrap(),
        ..host("small")
    };
    assert_eq!(
        can_ever_serve(&wanted(), &[small], &only),
        Admission::Refuse
    );
    let busy = [in_state(HostState::Busy)];
    assert_eq!(can_ever_serve(&wanted(), &busy, &only), HOST);
    let unread = [ProviderView {
        catalog: CatalogView::Unread,
        ..statics()
    }];
    assert_eq!(can_ever_serve(&wanted(), &[], &unread), Admission::Refuse);
}

/// Asserts that a provider that is not enabled, and one with a share of zero, each with
/// a fitting offer, refuse, and that the same provider enabled with a share of one admits.
#[test]
fn a_disabled_or_zero_share_provider_does_not_count() {
    let fitting = || cloud(CatalogView::Offers(vec![offer("a10")]));
    let disabled = ProviderView {
        enabled: false,
        ..fitting()
    };
    let unshared = ProviderView {
        share: 0,
        ..fitting()
    };
    for provider in [disabled, unshared] {
        assert_eq!(
            can_ever_serve(&wanted(), &[], &[provider]),
            Admission::Refuse
        );
    }
    let one = ProviderView {
        share: 1,
        ..fitting()
    };
    assert_eq!(can_ever_serve(&wanted(), &[], &[one]), OFFER);
}

/// Asserts that a fitting offer whose instance type the pool does not allow refuses, as
/// does one above the maximum price; that one at the maximum price, and each with its limit
/// removed, admits.
#[test]
fn an_offer_outside_the_pool_limits_does_not_count() {
    let limited = |limits: PoolLimits| ProviderView {
        limits,
        ..cloud(CatalogView::Offers(vec![offer("a10")]))
    };
    let typed = PoolLimits {
        allowed_instance_types: Some(vec!["other".to_owned()]),
        max_price_cents_per_hour: None,
    };
    let cheap = PoolLimits {
        allowed_instance_types: None,
        max_price_cents_per_hour: Some(99),
    };
    for limits in [typed, cheap] {
        let refused = can_ever_serve(&wanted(), &[], &[limited(limits)]);
        assert_eq!(refused, Admission::Refuse);
    }
    let allowed = PoolLimits {
        allowed_instance_types: Some(vec!["other".to_owned(), "a10".to_owned()]),
        max_price_cents_per_hour: Some(100),
    };
    assert_eq!(can_ever_serve(&wanted(), &[], &[limited(allowed)]), OFFER);
    let none = limited(PoolLimits::default());
    assert_eq!(can_ever_serve(&wanted(), &[], &[none]), OFFER);
}

/// Asserts that a fitting offer with no price refuses under a price limit and admits
/// without one: the scaler never launches an unpriced offer under a limit.
#[test]
fn an_unpriced_offer_under_a_price_limit_does_not_count() {
    let unpriced = Offer {
        price_cents_per_hour: None,
        ..offer("a10")
    };
    let under = ProviderView {
        limits: PoolLimits {
            allowed_instance_types: None,
            max_price_cents_per_hour: Some(1_000_000),
        },
        ..cloud(CatalogView::Offers(vec![unpriced.clone()]))
    };
    assert_eq!(can_ever_serve(&wanted(), &[], &[under]), Admission::Refuse);
    let free = cloud(CatalogView::Offers(vec![unpriced]));
    assert_eq!(can_ever_serve(&wanted(), &[], &[free]), OFFER);
}

/// Asserts that a host is not capable when what the pool books of it is too small in any
/// dimension, or when its facts miss the request's `os`, `arch`, `disk-gib`, `isa_level` or
/// `exec`, and that it is when its facts meet each of them exactly.
#[test]
fn a_host_whose_shape_or_facts_miss_is_not_capable() {
    let exact = Requirements {
        disk_bytes: Some(99 * GIB + 1),
        isa_level: Some("x86-64-v3".parse::<IsaLevel>().unwrap()),
        exec: Some(ExecMode::Container),
        ..wanted()
    };
    assert_eq!(can_ever_serve(&exact, &[host("h1")], &[]), HOST);
    let misses = [
        Requirements {
            os: Some("macos".to_owned()),
            ..exact.clone()
        },
        Requirements {
            arch: Some("arm64".to_owned()),
            ..exact.clone()
        },
        Requirements {
            disk_bytes: Some(100 * GIB + 1),
            ..exact.clone()
        },
        Requirements {
            isa_level: Some("x86-64-v4".parse::<IsaLevel>().unwrap()),
            ..exact.clone()
        },
        Requirements {
            exec: Some(ExecMode::SandboxExec),
            ..exact.clone()
        },
        Requirements {
            resources: Resources::new(8001, GIB, 0, None).unwrap(),
            ..exact.clone()
        },
        Requirements {
            resources: Resources::new(1000, 32 * GIB + 1, 0, None).unwrap(),
            ..exact.clone()
        },
        Requirements {
            resources: Resources::new(1000, GIB, 2, Some("nvidia-a10".to_owned())).unwrap(),
            accelerator: AcceleratorNeed::booked(
                &Resources::new(1000, GIB, 2, Some("nvidia-a10".to_owned())).unwrap(),
            ),
            ..exact.clone()
        },
        Requirements {
            resources: Resources::new(1000, GIB, 1, Some("nvidia-h100".to_owned())).unwrap(),
            accelerator: AcceleratorNeed::booked(
                &Resources::new(1000, GIB, 1, Some("nvidia-h100".to_owned())).unwrap(),
            ),
            ..exact.clone()
        },
    ];
    for miss in misses {
        let refused = can_ever_serve(&miss, &[host("h1")], &[]);
        assert_eq!(refused, Admission::Refuse, "{miss:?}");
    }
}

/// Asserts that a provider never admits a request outside its capabilities, its catalog
/// read or not: another operating system, another architecture or another GPU class. A
/// request that names none of them is inside any provider's.
#[test]
fn a_request_outside_a_providers_capabilities_does_not_count() {
    let outside = [
        Requirements {
            os: Some("macos".to_owned()),
            ..wanted()
        },
        Requirements {
            arch: Some("arm64".to_owned()),
            ..wanted()
        },
        Requirements {
            resources: Resources::new(1000, GIB, 1, Some("nvidia-h100".to_owned())).unwrap(),
            accelerator: AcceleratorNeed::booked(
                &Resources::new(1000, GIB, 1, Some("nvidia-h100".to_owned())).unwrap(),
            ),
            ..wanted()
        },
    ];
    for req in outside {
        let unread = [cloud(CatalogView::Unread)];
        assert_eq!(
            can_ever_serve(&req, &[], &unread),
            Admission::Refuse,
            "{req:?}"
        );
    }
    let plain = Requirements {
        resources: Resources::new(1000, GIB, 0, None).unwrap(),
        os: None,
        arch: None,
        accelerator: None,
        ..wanted()
    };
    let bare = ProviderView {
        capabilities: ProviderCaps::default(),
        ..cloud(CatalogView::Unread)
    };
    assert_eq!(can_ever_serve(&plain, &[], &[bare]), OFFER);
}

/// Asserts that an offer too small for the request does not admit, and that one fitting
/// offer among several does.
#[test]
fn only_an_offer_that_fits_admits() {
    let small = Offer {
        cpu_millis: 2000,
        ..offer("small")
    };
    let alone = [cloud(CatalogView::Offers(vec![small.clone()]))];
    assert_eq!(can_ever_serve(&wanted(), &[], &alone), Admission::Refuse);
    let among = [cloud(CatalogView::Offers(vec![small, offer("a10")]))];
    assert_eq!(can_ever_serve(&wanted(), &[], &among), OFFER);
}

/// Asserts the order: a capable host admits as a capable host even when a provider may
/// offer too, and a later provider that may offer admits when an earlier one may not.
#[test]
fn a_capable_host_comes_before_a_provider() {
    let providers = [
        cloud(CatalogView::Offers(Vec::new())),
        cloud(CatalogView::Unread),
    ];
    assert_eq!(can_ever_serve(&wanted(), &[host("h1")], &providers), HOST);
    assert_eq!(can_ever_serve(&wanted(), &[], &providers), OFFER);
    assert_eq!(can_ever_serve(&wanted(), &[], &[]), Admission::Refuse);
}

/// A host that reports `pairs` beside the usual facts.
fn advertising(name: &str, pairs: &[(&str, &str)]) -> HostView {
    let mut view = host(name);
    for (key, value) in pairs {
        view.facts.insert((*key).to_owned(), (*value).to_owned());
    }
    view
}

/// `wanted()` declaring the host ports `ports` and asking for the network `network`.
fn networked(network: JobNetwork, ports: &[u16]) -> Requirements {
    Requirements {
        network,
        host_ports: ports.to_vec(),
        ..wanted()
    }
}

/// Asserts that a host whose advertised ports lack a port the job declares is not capable,
/// and that the pool admits through a second host that forwards it. Catches admission that
/// queues a job for a port no host forwards.
#[test]
fn a_host_whose_ceiling_lacks_the_port_is_not_capable() {
    let narrow = advertising("h1", &[("egress", "allow-list"), ("egress-ports", "9000")]);
    let req = networked(JobNetwork::AllowList, &[8080]);
    assert_eq!(
        can_ever_serve(&req, std::slice::from_ref(&narrow), &[]),
        Admission::Refuse
    );
    let wide = advertising(
        "h2",
        &[("egress", "allow-list"), ("egress-ports", "80,8000-8100")],
    );
    assert_eq!(can_ever_serve(&req, &[narrow, wide], &[]), HOST);
}

/// Asserts that a host whose network ceiling is below the job's level is not capable (none
/// and allow-list against open), and that a host at the level is. Catches admission that
/// ignores the level a host advertises.
#[test]
fn a_host_whose_network_ceiling_is_below_the_job_level_is_not_capable() {
    let req = networked(JobNetwork::Open, &[]);
    let none = advertising("h1", &[("egress", "none")]);
    let listed = advertising("h2", &[("egress", "allow-list")]);
    assert_eq!(
        can_ever_serve(&req, &[none.clone(), listed.clone()], &[]),
        Admission::Refuse
    );
    let open = advertising("h3", &[("egress", "open")]);
    assert_eq!(can_ever_serve(&req, &[none, listed, open], &[]), HOST);
}

/// Asserts that a host that advertised no ceiling (an agent from before the keys) is not
/// capable of a job that declares a port, and is of one that asks for no network and no
/// port. Catches an absent ceiling read as permissive.
#[test]
fn a_host_that_advertised_no_ports_is_not_capable_of_a_job_with_ports() {
    let hosts = [host("h1")];
    let with_port = networked(JobNetwork::None, &[8080]);
    assert_eq!(can_ever_serve(&with_port, &hosts, &[]), Admission::Refuse);
    let plain = networked(JobNetwork::None, &[]);
    assert_eq!(can_ever_serve(&plain, &hosts, &[]), HOST);
}

/// Asserts that with no capable host a provider without the host-port capability is passed
/// over for a job that declares a port, offers for one that declares none, and that a
/// provider with the capability offers for the job with a port. Catches a platform that
/// cannot forward ports admitted for a job that needs one.
#[test]
fn a_provider_without_host_ports_is_passed_over_for_a_job_with_ports() {
    let without = cloud(CatalogView::Unread);
    let with = ProviderView {
        capabilities: ProviderCaps {
            host_ports: true,
            ..caps()
        },
        ..cloud(CatalogView::Unread)
    };
    let with_port = networked(JobNetwork::None, &[8080]);
    let plain = networked(JobNetwork::None, &[]);
    assert_eq!(
        can_ever_serve(&with_port, &[], std::slice::from_ref(&without)),
        Admission::Refuse
    );
    assert_eq!(can_ever_serve(&plain, &[], &[without]), OFFER);
    assert_eq!(can_ever_serve(&with_port, &[], &[with]), OFFER);
}

/// Asserts that a job naming layers, mounts or host ports is capable only on a host that
/// reports `layered-rootfs=true`: a host that reports nothing, or another value, is not
/// capable, and a pool with one that reports it admits through that host; a job that names
/// none of them is capable on a host that does not report it. Catches admission that queues
/// a layered job no host can be sent.
#[test]
fn a_layered_job_is_capable_only_on_a_host_that_reports_layered_rootfs() {
    let layered = Requirements {
        layered_rootfs: true,
        ..wanted()
    };
    let silent = host("h1");
    let other = advertising("h2", &[("layered-rootfs", "false")]);
    let reporting = advertising("h3", &[("layered-rootfs", "true")]);
    assert_eq!(
        can_ever_serve(&layered, &[silent.clone(), other.clone()], &[]),
        Admission::Refuse
    );
    assert_eq!(
        can_ever_serve(&layered, &[silent.clone(), other, reporting], &[]),
        HOST
    );
    assert_eq!(can_ever_serve(&wanted(), &[silent], &[]), HOST);
}

/// Asserts that a VM job with mounts is capable only on a host that reports `vm-mounts=true`: a
/// host that reports nothing, another value, or only `layered-rootfs=true` is not capable, and
/// a pool with one that reports it admits through that host; a host that reports only
/// `vm-mounts` is not capable for a container job's layered root. Catches admission that queues a VM job with mounts no host can
/// be sent, and one key taken for the other.
#[test]
fn a_vm_job_with_mounts_is_capable_only_on_a_host_that_reports_vm_mounts() {
    let mounted = Requirements {
        vm_mounts: true,
        ..wanted()
    };
    let silent = host("h1");
    let other = advertising("h2", &[("vm-mounts", "false")]);
    let layered_only = advertising("h3", &[("layered-rootfs", "true")]);
    let reporting = advertising("h4", &[("vm-mounts", "true")]);
    let lacking = [silent, other, layered_only.clone()];
    assert_eq!(can_ever_serve(&mounted, &lacking, &[]), Admission::Refuse);
    let mut pool = lacking.to_vec();
    pool.push(reporting.clone());
    assert_eq!(can_ever_serve(&mounted, &pool, &[]), HOST);
    let layered = Requirements {
        layered_rootfs: true,
        ..wanted()
    };
    assert_eq!(
        can_ever_serve(&layered, std::slice::from_ref(&reporting), &[]),
        Admission::Refuse
    );
    assert_eq!(can_ever_serve(&layered, &[layered_only], &[]), HOST);
    assert!(required(&mounted).contains_key("vm-mounts"));
    assert!(!required(&mounted).contains_key("layered-rootfs"));
    assert!(!required(&wanted()).contains_key("vm-mounts"));
}

/// Asserts that a job naming mount providers is capable only on a host that reports
/// `mount-provider.<name>=true` for every name: a host with one of two, or with the key set
/// to another value, is not capable, and a pool with a host that reports both admits through
/// it. Catches admission that queues a job whose provider no host of the pool has, or that
/// treats one provider of two as enough.
#[test]
fn a_job_naming_providers_is_capable_only_on_a_host_that_reports_each() {
    let wants = Requirements {
        layered_rootfs: true,
        mount_providers: vec!["cache".to_owned(), "tierstore".to_owned()],
        ..wanted()
    };
    let layered = [("layered-rootfs", "true")];
    let silent = advertising("h1", &layered);
    let one = advertising("h2", &[layered[0], ("mount-provider.tierstore", "true")]);
    let other = advertising(
        "h3",
        &[
            layered[0],
            ("mount-provider.cache", "false"),
            ("mount-provider.tierstore", "true"),
        ],
    );
    assert_eq!(
        can_ever_serve(&wants, &[silent.clone(), one.clone(), other.clone()], &[]),
        Admission::Refuse
    );
    let both = advertising(
        "h4",
        &[
            layered[0],
            ("mount-provider.cache", "true"),
            ("mount-provider.tierstore", "true"),
        ],
    );
    assert_eq!(
        can_ever_serve(&wants, &[silent, one, other, both], &[]),
        HOST
    );
}

/// Asserts that a job asking for a least `os_version` can ever run on a host that reports
/// that major version or a later one, in the host's full version text too, and not on a
/// host that reports an earlier one or none. Catches a requirement that drops the version
/// from what the host must report, which would place a macOS 26 job on a macOS 15 host.
#[test]
fn a_host_is_capable_only_at_the_least_os_version() {
    let with_version = |version: Option<&str>| {
        let mut host = host("h1");
        if let Some(version) = version {
            host.facts
                .insert("os_version".to_owned(), version.to_owned());
        }
        host
    };
    let asks_26 = Requirements {
        os_version: Some(26),
        ..wanted()
    };
    for serves in ["26", "26.1", "27"] {
        let hosts = [with_version(Some(serves))];
        assert_eq!(can_ever_serve(&asks_26, &hosts, &[]), HOST, "{serves}");
    }
    for refuses in [Some("15"), Some("15.7.2"), Some("beta"), None] {
        let hosts = [with_version(refuses)];
        assert_eq!(
            can_ever_serve(&asks_26, &hosts, &[]),
            Admission::Refuse,
            "{refuses:?}"
        );
    }
    let asks_none = wanted();
    assert_eq!(can_ever_serve(&asks_none, &[with_version(None)], &[]), HOST);
}
