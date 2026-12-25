//! A pool with no machine cap (`PoolConfig::uncapped`): bounded by what its hosts report, it
//! refuses no new host for the number of hosts it holds, its cap reads as none, it takes
//! whole-node settings bounded by the hosts that joined it, and a lost host of it is
//! forgotten as in a capped pool.

mod support;

use js_registry::{
    Binding, ConfigError, Credential, PoolConfig, Refusal, Registry, SequentialSessions,
    WholeNodeConfig,
};
use js_types::{Admission, ClassId, Dims, ProviderId, ResourceClass};
use support::*;

/// The pool `builders` of [`config`], with no machine cap.
fn uncapped() -> PoolConfig {
    let name = ProviderId::new("builders").unwrap();
    PoolConfig::uncapped(name, class(), pool_shape())
}

/// Asserts that a pool with no machine cap admits a seventh, an eighth and a ninth new host at
/// epoch 1 each, every one of them listed with the shape its own hello reported, while the same
/// pool capped at six refuses the seventh `pool-full`. It catches an absent cap read as zero
/// (every hello refused) or as some fixed count, and a pool bounded by a count it was never
/// given.
#[test]
fn a_pool_with_no_cap_admits_every_new_host_and_a_capped_one_does_not() {
    let fx = fixture_of(uncapped());
    for n in 1..=9 {
        assert_eq!(fx.join(&format!("host-{n}"), "t"), 1, "host-{n}");
    }
    let listed = fx.registry.hosts();
    assert_eq!(listed.len(), 9);
    for listed in &listed {
        assert_eq!(listed.shape.resources().cpu_millis(), 8000, "{}", listed.id);
    }
    let capped = fixture(6);
    for n in 1..=6 {
        capped.join(&format!("host-{n}"), "t");
    }
    let seventh = capped.registry.hello(&hello("host-7"), &cred("t"));
    assert_eq!(seventh.unwrap_err(), Refusal::PoolFull);
}

/// Asserts that hosts put back after a restart (awaiting, which count toward a cap) do not fill
/// a pool with no cap: with three put back, a new host is still admitted. It catches a count of
/// awaiting hosts held against a cap of zero.
#[test]
fn hosts_put_back_after_a_restart_do_not_fill_a_pool_with_no_cap() {
    let fx = fixture_of(uncapped());
    let taint = js_agent_wire::Taint {
        reason: "residue".into(),
        run_id: None,
        check: None,
    };
    for name in ["old-1", "old-2", "old-3"] {
        let binding = Binding::new(Credential::of_token("t"), None);
        fx.registry
            .restore_tainted(&host(name), binding.with_taint(Some(taint.clone())));
    }
    assert_eq!(fx.join("new", "t"), 1);
    assert_eq!(fx.registry.hosts().len(), 4);
}

/// Asserts that the cap of a pool with no machine cap is none, beside a capped pool whose cap
/// is its count, in either order of the two pools. It catches an absent cap reported as a
/// number (which the server's count over the job store's rows would then refuse by), and a cap
/// read from the other pool.
#[test]
fn the_cap_of_a_pool_with_no_cap_is_none_beside_a_capped_pool() {
    let farm = || {
        let name = ProviderId::new("farm").unwrap();
        PoolConfig::uncapped(name, class(), pool_shape())
    };
    for (first, more) in [(config(3), farm()), (farm(), config(3))] {
        let fx = fixture(3);
        let pools = (first, vec![more]);
        let registry = Registry::with_pools(
            pools,
            fx.clock.clone(),
            SequentialSessions::new(),
            fx.placer.clone(),
        );
        let registry = registry.unwrap();
        assert_eq!(registry.pool_cap("builders"), Some(3));
        assert_eq!(registry.pool_cap("farm"), None);
        assert_eq!(registry.pool_cap("elsewhere"), None);
    }
}

/// Asserts that a pool with no machine cap takes whole-node settings, dedicated or mixed, with
/// no machine count to check `max_whole_node` against: the dedicated defaults with no count,
/// and counts that would be refused above a cap of four (five whole hosts, or three plus two
/// kept). It still refuses a zero count by name and a dedicated pool that keeps hosts for
/// ordinary work, and has no whole-node surplus. It catches the old refusal of an uncapped
/// pool, and a check against a cap the pool does not have.
#[test]
fn a_pool_with_no_cap_takes_whole_node_settings_with_no_count_to_check() {
    let name = || ProviderId::new("whole").unwrap();
    let whole = ResourceClass::whole_node();
    let mixed = ResourceClass::new(
        ClassId::new("mixed").unwrap(),
        Admission::Book(Dims::new()),
        0,
    );
    let five = WholeNodeConfig {
        max_whole_node: Some(5),
        ..WholeNodeConfig::dedicated(None)
    };
    let kept = WholeNodeConfig {
        keep_for_ordinary: 2,
        ..WholeNodeConfig::mixed(3)
    };
    let settings = [
        (whole.clone(), WholeNodeConfig::dedicated(None), None),
        (whole.clone(), five, Some(ConfigError::WholeAboveMachines)),
        (mixed.clone(), kept, Some(ConfigError::WholeCeiling)),
    ];
    for (class, rules, over_four) in settings {
        let open = PoolConfig::uncapped(name(), class.clone(), pool_shape());
        let taken = open.with_whole_node(rules.clone()).unwrap();
        assert_eq!(taken.whole_node(), Some(&rules));
        assert_eq!(taken.whole_surplus(), 0);
        let capped = PoolConfig::new(name(), class, pool_shape(), 4);
        let capped = capped.with_whole_node(rules);
        match over_four {
            Some(refusal) => assert_eq!(capped.unwrap_err(), refusal),
            None => assert_eq!(capped.unwrap().whole_surplus(), 0),
        }
    }
    let open = || PoolConfig::uncapped(name(), whole.clone(), pool_shape());
    let zero = WholeNodeConfig {
        max_whole_node: Some(0),
        ..WholeNodeConfig::dedicated(None)
    };
    let refused = open().with_whole_node(zero).unwrap_err();
    assert_eq!(refused, ConfigError::WholeZero("max_whole_node"));
    let keeping = WholeNodeConfig {
        keep_for_ordinary: 1,
        ..WholeNodeConfig::dedicated(None)
    };
    let refused = open().with_whole_node(keeping).unwrap_err();
    assert_eq!(refused, ConfigError::DedicatedKeep);
}

/// Asserts that a lost host of a pool with no machine cap is forgotten (`forget_host`, the
/// registry's part of an operator's retirement of a host id), leaving the listing and the
/// bindings, while a live one is kept, and that a repeat forgets nothing. It catches a
/// retirement that needs a cap to count the host out of.
#[test]
fn a_lost_host_of_a_pool_with_no_cap_is_forgotten() {
    let fx = fixture_of(uncapped());
    fx.join("old", "t");
    let old = host("old");
    assert!(!fx.registry.forget_host(&old), "a live host was forgotten");
    fx.pass_grace();
    assert!(fx.registry.forget_host(&old), "a lost host was kept");
    assert!(fx.registry.hosts().is_empty());
    assert!(!fx.registry.bindings().contains_key(&old));
    assert!(!fx.registry.forget_host(&old), "a repeat forgot");
}
