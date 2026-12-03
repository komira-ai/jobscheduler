//! The list of `--egress-target-allow`: a list of its own beside `--egress-allow`, checked the
//! same way, and what an allow-list needs of the two.

use super::*;
use crate::egress::stand_in::StandIn;

fn strings(items: &[&str]) -> Vec<String> {
    items.iter().map(|item| (*item).to_owned()).collect()
}

/// Flags for `mode` with the host list, the target list and `program` for the three programs.
fn flags<'a>(
    mode: &'a str,
    (allow, target_allow): (&'a [String], &'a [String]),
    program: &'a str,
) -> Flags<'a> {
    Flags {
        mode: Some(mode),
        allow,
        target_allow,
        ip: Some(program),
        nft: Some(program),
        nsenter: Some(program),
        ..Flags::default()
    }
}

/// The endpoints of `list` as the configuration prints them.
fn shown(list: &[Allow]) -> Vec<String> {
    list.iter().map(ToString::to_string).collect()
}

/// Asserts that the target list is held apart from the host list and read like it: target
/// endpoints alone satisfy an allow-list (no `--egress-allow` needed) and an `open` ceiling,
/// each list keeps its own entries sorted and once, a configuration with no target endpoint has
/// none, and the resolvers stay one list. Catches a target endpoint that lands in the host's
/// list (every job would reach it), one dropped, and an allow-list that still demands a host
/// endpoint.
#[test]
fn target_endpoints_are_a_list_of_their_own_that_an_allow_list_may_hold_alone() {
    let stand_in = StandIn::new("config-target-lists");
    let program = stand_in.path();
    let target = strings(&["203.0.113.0/24:443", "192.0.2.20:9300", "192.0.2.20:9300"]);
    let host = strings(&["192.0.2.10:443"]);
    let dns = strings(&["192.0.2.53"]);

    let alone = Config::from_flags(&flags("allow-list", (&[], &target), &program)).expect("alone");
    assert!(alone.allow().is_empty());
    assert_eq!(
        shown(alone.target_allow()),
        ["192.0.2.20:9300", "203.0.113.0/24:443"]
    );
    assert_eq!(alone.mode(), Mode::AllowList);

    let both = Config::from_flags(&flags("allow-list", (&host, &target), &program)).expect("both");
    assert_eq!(shown(both.allow()), ["192.0.2.10:443"]);
    assert_eq!(both.target_allow().len(), 2);

    let open = Config::from_flags(&flags("open", (&[], &target), &program)).expect("open");
    assert_eq!(open.mode(), Mode::Open);
    assert_eq!(open.target_allow().len(), 2);

    let without = Config::from_flags(&flags("allow-list", (&host, &[]), &program)).expect("host");
    assert!(without.target_allow().is_empty());
    assert!(Config::none().target_allow().is_empty());

    let named = Flags {
        dns: &dns,
        ..flags("allow-list", (&[], &target), &program)
    };
    let with_dns = Config::from_flags(&named).expect("target endpoints and a resolver");
    assert_eq!(with_dns.dns(), [Ipv4Addr::new(192, 0, 2, 53)]);
}

/// Asserts each refusal of the target list names its own flag: an allow-list with neither list
/// is `Empty` (the text names both flags), an entry that is not `IP:PORT` or `CIDR:PORT` outside
/// the metadata range is `TargetAllow`, 17 entries are `TargetAllowMany` (16 are accepted), an
/// entry inside the pool is `InPool` naming `--egress-target-allow`, and mode none with a target
/// entry names the flag. Catches a target entry that is checked less than a host entry (a
/// metadata address or an address of a job's own block allowed), and a refusal that names the
/// wrong flag.
#[test]
fn a_target_endpoint_is_refused_naming_its_flag() {
    let stand_in = StandIn::new("config-target-refused");
    let program = stand_in.path();
    let refused = |mode: &str, target: &[String]| {
        Config::from_flags(&flags(mode, (&[], target), &program)).expect_err("refused")
    };
    let empty = Config::from_flags(&flags("allow-list", (&[], &[]), &program));
    assert_eq!(empty, Err(ConfigError::Empty));
    assert_eq!(
        ConfigError::Empty.to_string(),
        "--egress allow-list: needs at least one --egress-allow or --egress-target-allow"
    );
    for bad in [
        "192.0.2.10",
        "192.0.2.10:0",
        "192.0.2.0/16:443",
        "169.254.169.254:80",
        "[::1]:80",
        "x:80",
    ] {
        let bad = strings(&[bad]);
        assert_eq!(refused("allow-list", &bad), ConfigError::TargetAllow);
        assert_eq!(refused("open", &bad), ConfigError::TargetAllow);
    }
    assert_eq!(
        ConfigError::TargetAllow.to_string(),
        "--egress-target-allow: not <ipv4>[/24-32]:<port> outside 169.254.0.0/16"
    );
    let many: Vec<String> = (1..=17).map(|n| format!("192.0.2.{n}:443")).collect();
    assert_eq!(refused("allow-list", &many), ConfigError::TargetAllowMany);
    assert_eq!(
        ConfigError::TargetAllowMany.to_string(),
        "--egress-target-allow: at most 16 entries"
    );
    let config = Config::from_flags(&flags("allow-list", (&[], &many[..16]), &program));
    assert_eq!(config.expect("16").target_allow().len(), 16);
    let inside = strings(&["198.18.5.0/24:443"]);
    let said = refused("allow-list", &inside);
    assert_eq!(said, ConfigError::InPool("--egress-target-allow"));
    assert_eq!(
        said.to_string(),
        "--egress-target-allow: lies in the --egress-pool, which is the jobs' own address space"
    );

    let one = strings(&["192.0.2.20:443"]);
    let none = Flags {
        target_allow: &one,
        ..Flags::default()
    };
    assert_eq!(
        Config::from_flags(&none),
        Err(ConfigError::NeedsNetwork("--egress-target-allow"))
    );
    let bad_host = strings(&["x:80"]);
    let both_bad = flags("allow-list", (&bad_host, &one), &program);
    assert_eq!(Config::from_flags(&both_bad), Err(ConfigError::Allow));
}
