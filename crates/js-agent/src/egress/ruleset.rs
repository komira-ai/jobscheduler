//! The firewall of the ceiling (`allow-list` or `open`), as nftables text, and the comparison
//! that tells whether what the kernel holds is still what the agent loaded.
//!
//! Two tables, both the agent's alone, both loaded in one `nft -f` transaction that first
//! removes any earlier copy and, in the same transaction, puts back the set members and the
//! forwards of the runs whose interfaces are still there (see [`super::host`]):
//!
//! - `inet js_crun_egress`: the `forward` chain (a filter hook at priority -10, ahead of the
//!   distribution's own forward rules at 0) holds, in order, the acceptance of replies to a
//!   job, the refusal of new traffic to a job, the drop of everything IPv6 from a job, the
//!   refusal of a source address that does not route back through the interface it came in
//!   on (`fib saddr . iif oif missing`: a job's own address and nothing else), the refusal of
//!   `169.254.0.0/16`, one acceptance per resolver (UDP and TCP, port 53) and per
//!   endpoint (a new TCP connection) for an interface in the set `jobifs`, when the
//!   configuration has `--egress-target-allow` entries one acceptance per resolver (commented
//!   `target-dns-<proto>-<n>`) and per target endpoint (`target-allow-<n>`) for an interface in
//!   the set `targetifs`, under the ceiling `open` one acceptance of IPv4 to any address for an
//!   interface in the set `openifs`, and the refusal of everything else from an interface named
//!   `jsv*`. After the metadata refusal it accepts the replies a job sends on a connection
//!   that reached it through a declared port's forward (`forward-reply`: `ct direction reply
//!   ct status dnat`; no connection a job opens is DNATed, so this accepts nothing a job
//!   starts). The `input` chain refuses every packet a job sends to the host itself. Every
//!   rule counts and carries a comment, so a refusal can be told to be the rule's doing.
//! - `ip js_crun_egress_nat`: the chain `prerouting` (a NAT hook at priority `dstnat`), empty
//!   here, which holds the DNAT rules of the declared ports while their jobs run, and the
//!   masquerade of the pool's addresses toward anything outside the pool, so that an endpoint
//!   on another host answers to the host and not to an address only the host knows.
//!
//! The forwards of the declared ports ([`super::forward`]) are two rules each, one in
//! `prerouting` and one at the head of `forward` (before the `inbound` refusal), both
//! commented `fwd-<host port>`; the prefix `fwd-` is theirs alone, and no rule here carries
//! it. They are added and removed with their jobs, so they are not in the text below.
//!
//! The set `jobifs` holds the names of the interfaces of the `allow-list` runs that are wired
//! now (those of no class), `targetifs` (rendered only when the configuration has target
//! endpoints) those of the `allow-list` runs of the class `target`, and `openifs` (rendered
//! under the ceiling `open` only) those of the `open` runs; the only rules that accept a new
//! connection match one of the sets, so an interface named `jsv*` that the agent did not
//! register reaches nothing, and neither does a class `target` run when there are no target
//! endpoints (it is in no set). Every refusal comes before the `open` acceptance, so an
//! `open` job still cannot reach the metadata range, send IPv6 or a spoofed source, reach
//! another job (`inbound`) or the host (`input`). Under the ceiling `allow-list`, with no
//! target endpoint, the text is what it was before `open` and the class `target` existed.
//!
//! `ruleset.nft`, beside this file, is the text with every part rendered, and a forward's two
//! rules after it. A test holds it to what [`render`] writes, and the VM guest image's test
//! (`//images/vm-guest:test`) reads from it what the guest's kernel must have built in.
//!
//! Every rule sits in the host's initial network namespace, which a job cannot reach: the
//! job's own namespace has its end of a veth pair and no firewall at all.

use std::fmt::Write as _;

use serde_json::Value;

use super::allow::Allow;
use super::config::{Config, Mode};

/// The table of the filter rules.
pub const TABLE: &str = "js_crun_egress";

/// The table of the masquerade rule.
pub const NAT_TABLE: &str = "js_crun_egress_nat";

/// The set of the wired interfaces of `allow-list` runs.
pub const IFACE_SET: &str = "jobifs";

/// The set of the wired interfaces of `open` runs; only the ceiling `open` has it.
pub const OPEN_SET: &str = "openifs";

/// The set of the wired interfaces of the `allow-list` runs of the class `target`; only a
/// configuration with `--egress-target-allow` entries has it.
pub const TARGET_SET: &str = "targetifs";

/// The name every host end of a run's veth pair starts with (the rules match `jsv*`).
pub const IF_PREFIX: &str = "jsv";

/// The priority of the filter chains: before the distribution's forward chains at 0.
const PRIORITY: i32 = -10;

/// The text `nft -f` loads for `config`: the two tables, replacing any earlier copy.
#[must_use]
pub fn render(config: &Config) -> String {
    let pool = config.pool().text();
    let mut out = String::new();
    // `add` then `delete` makes the replacement work whether or not the table exists.
    let _ = write!(
        out,
        "add table inet {TABLE}\ndelete table inet {TABLE}\n\
         add table ip {NAT_TABLE}\ndelete table ip {NAT_TABLE}\n"
    );
    let open = config.mode() == Mode::Open;
    let target = !config.target_allow().is_empty();
    let _ = write!(
        out,
        "table inet {TABLE} {{\n\tset {IFACE_SET} {{\n\t\ttype ifname\n\t}}\n"
    );
    if target {
        let _ = writeln!(out, "\tset {TARGET_SET} {{\n\t\ttype ifname\n\t}}");
    }
    if open {
        let _ = writeln!(out, "\tset {OPEN_SET} {{\n\t\ttype ifname\n\t}}");
    }
    let _ = write!(
        out,
        "\tchain forward {{\n\
         \t\ttype filter hook forward priority {PRIORITY}; policy accept;\n\
         \t\toifname \"{IF_PREFIX}*\" ct state established,related counter accept comment \"reply\"\n\
         \t\toifname \"{IF_PREFIX}*\" counter drop comment \"inbound\"\n\
         \t\tiifname \"{IF_PREFIX}*\" meta nfproto ipv6 counter drop comment \"ipv6\"\n\
         \t\tiifname \"{IF_PREFIX}*\" meta nfproto ipv4 fib saddr . iif oif missing counter drop comment \"spoof\"\n\
         \t\tiifname \"{IF_PREFIX}*\" ip daddr 169.254.0.0/16 counter reject with icmp type admin-prohibited comment \"metadata\"\n\
         \t\tiifname \"{IF_PREFIX}*\" ct direction reply ct status dnat counter accept comment \"forward-reply\"\n"
    );
    for (n, server) in config.dns().iter().enumerate() {
        for proto in ["udp", "tcp"] {
            let _ = writeln!(
                out,
                "\t\tiifname @{IFACE_SET} ip daddr {server} {proto} dport 53 counter accept comment \"dns-{proto}-{n}\""
            );
        }
    }
    for (n, allow) in config.allow().iter().enumerate() {
        let _ = writeln!(
            out,
            "\t\tiifname @{IFACE_SET} ip daddr {} tcp dport {} counter accept comment \"allow-{n}\"",
            net_of(allow),
            allow.port()
        );
    }
    if target {
        target_rules(&mut out, config);
    }
    if open {
        let _ = writeln!(
            out,
            "\t\tiifname @{OPEN_SET} meta nfproto ipv4 counter accept comment \"open\""
        );
    }
    let _ = write!(
        out,
        "\t\tiifname \"{IF_PREFIX}*\" meta nfproto ipv4 counter reject with icmp type admin-prohibited comment \"default-reject\"\n\
         \t\tiifname \"{IF_PREFIX}*\" counter drop comment \"default-drop\"\n\
         \t}}\n\
         \tchain input {{\n\
         \t\ttype filter hook input priority {PRIORITY}; policy accept;\n\
         \t\tiifname \"{IF_PREFIX}*\" meta nfproto ipv4 counter reject with icmp type admin-prohibited comment \"input\"\n\
         \t\tiifname \"{IF_PREFIX}*\" counter drop comment \"input-other\"\n\
         \t}}\n}}\n\
         table ip {NAT_TABLE} {{\n\
         \tchain prerouting {{\n\
         \t\ttype nat hook prerouting priority dstnat; policy accept;\n\
         \t}}\n\
         \tchain postrouting {{\n\
         \t\ttype nat hook postrouting priority srcnat; policy accept;\n\
         \t\tip saddr {pool} ip daddr != {pool} counter masquerade comment \"masquerade\"\n\
         \t}}\n}}\n"
    );
    out
}

/// The rules of the set `targetifs` (see [`TARGET_SET`]), appended to `out`: one acceptance
/// per resolver (UDP and TCP, port 53) and one per target endpoint (a new TCP connection).
fn target_rules(out: &mut String, config: &Config) {
    for (n, server) in config.dns().iter().enumerate() {
        for proto in ["udp", "tcp"] {
            let _ = writeln!(
                out,
                "\t\tiifname @{TARGET_SET} ip daddr {server} {proto} dport 53 counter accept comment \"target-dns-{proto}-{n}\""
            );
        }
    }
    for (n, allow) in config.target_allow().iter().enumerate() {
        let _ = writeln!(
            out,
            "\t\tiifname @{TARGET_SET} ip daddr {} tcp dport {} counter accept comment \"target-allow-{n}\"",
            net_of(allow),
            allow.port()
        );
    }
}

/// `allow`'s address, with its prefix length unless it is a single address.
fn net_of(allow: &Allow) -> String {
    match allow.prefix_len() {
        32 => allow.addr().to_string(),
        len => format!("{}/{len}", allow.addr()),
    }
}

/// What `nft -j list table ...` printed, reduced to what must not change: the structure of
/// the tables, chains and rules. Handles, the version line, the packet and byte counts and
/// the members of the sets `jobifs`, `targetifs` and `openifs` (they change with every run) are
/// left out.
///
/// # Errors
///
/// `json` is not what `nft -j` prints.
pub fn normalize(json: &str) -> Result<Value, String> {
    let mut value: Value =
        serde_json::from_str(json).map_err(|why| format!("unreadable nft output: {why}"))?;
    let items = value
        .get_mut("nftables")
        .and_then(Value::as_array_mut)
        .ok_or_else(|| "nft output has no nftables list".to_owned())?;
    items.retain(|item| item.get("metainfo").is_none());
    for item in items.iter_mut() {
        if let Some(set) = item.get_mut("set").and_then(Value::as_object_mut) {
            set.remove("elem");
        }
        strip(item);
    }
    Ok(Value::Array(std::mem::take(items)))
}

/// Removes handles and zeroes counters, all the way down.
fn strip(value: &mut Value) {
    match value {
        Value::Object(map) => {
            map.remove("handle");
            if let Some(counter) = map.get_mut("counter").and_then(Value::as_object_mut) {
                for field in ["packets", "bytes"] {
                    if counter.contains_key(field) {
                        counter.insert(field.to_owned(), Value::from(0));
                    }
                }
            }
            map.values_mut().for_each(strip);
        }
        Value::Array(list) => list.iter_mut().for_each(strip),
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(target_os = "linux")]
    use crate::egress::Flags;

    #[cfg(target_os = "linux")]
    fn config() -> Config {
        let allow = [
            "192.0.2.10:9300".to_owned(),
            "203.0.113.0/24:443".to_owned(),
        ];
        let dns = ["192.0.2.53".to_owned()];
        Config::from_flags(&Flags {
            mode: Some("allow-list"),
            allow: &allow,
            dns: &dns,
            pool: Some("198.18.0.0/16"),
            ip: Some("/usr/bin/true"),
            nft: Some("/usr/bin/true"),
            ..Flags::default()
        })
        .expect("a sound configuration")
    }

    /// Catches a ruleset that lacks what the egress modes promise: the order of the rules
    /// (replies and the refusal of inbound first, IPv6 and the metadata range before any
    /// allowance, the default refusal last), one allowance for each endpoint and resolver
    /// and nothing for a name the configuration did not give, the input refusal, the
    /// masquerade of the pool, and the replacement of an earlier copy.
    #[cfg(target_os = "linux")]
    #[test]
    fn the_ruleset_holds_each_rule_in_its_place() {
        let text = render(&config());
        let at = |needle: &str| text.find(needle).expect(needle);
        assert!(at("delete table inet js_crun_egress") < at("table inet js_crun_egress {"));
        assert!(at("delete table ip js_crun_egress_nat") < at("table ip js_crun_egress_nat {"));
        let order = [
            "comment \"reply\"",
            "comment \"inbound\"",
            "comment \"ipv6\"",
            "comment \"spoof\"",
            "comment \"metadata\"",
            "comment \"forward-reply\"",
            "comment \"dns-udp-0\"",
            "comment \"dns-tcp-0\"",
            "comment \"allow-0\"",
            "comment \"allow-1\"",
            "comment \"default-reject\"",
            "comment \"default-drop\"",
            "comment \"input\"",
            "comment \"masquerade\"",
        ];
        let places: Vec<usize> = order.iter().map(|rule| at(rule)).collect();
        assert!(places.windows(2).all(|pair| pair[0] < pair[1]), "{text}");
        assert!(text.contains("ip daddr 192.0.2.10 tcp dport 9300 counter accept"));
        assert!(text.contains("ip daddr 203.0.113.0/24 tcp dport 443 counter accept"));
        assert!(text.contains("ip daddr 192.0.2.53 udp dport 53 counter accept"));
        assert!(
            text.contains("ip saddr 198.18.0.0/16 ip daddr != 198.18.0.0/16 counter masquerade")
        );
        assert_eq!(text.matches("counter accept").count(), 6, "{text}");
        // Every accepting rule of a new connection is for a registered interface.
        for line in text
            .lines()
            .filter(|l| l.contains("dport") && l.contains("accept"))
        {
            assert!(line.contains("iifname @jobifs"), "{line}");
        }
    }

    /// The allow-list of [`config`]: the text the ceiling `open` does not change.
    #[cfg(target_os = "linux")]
    const ALLOW_LIST_TEXT: &str = "add table inet js_crun_egress\n\
        delete table inet js_crun_egress\n\
        add table ip js_crun_egress_nat\n\
        delete table ip js_crun_egress_nat\n\
        table inet js_crun_egress {\n\
        \tset jobifs {\n\
        \t\ttype ifname\n\
        \t}\n\
        \tchain forward {\n\
        \t\ttype filter hook forward priority -10; policy accept;\n\
        \t\toifname \"jsv*\" ct state established,related counter accept comment \"reply\"\n\
        \t\toifname \"jsv*\" counter drop comment \"inbound\"\n\
        \t\tiifname \"jsv*\" meta nfproto ipv6 counter drop comment \"ipv6\"\n\
        \t\tiifname \"jsv*\" meta nfproto ipv4 fib saddr . iif oif missing counter drop comment \"spoof\"\n\
        \t\tiifname \"jsv*\" ip daddr 169.254.0.0/16 counter reject with icmp type admin-prohibited comment \"metadata\"\n\
        \t\tiifname \"jsv*\" ct direction reply ct status dnat counter accept comment \"forward-reply\"\n\
        \t\tiifname @jobifs ip daddr 192.0.2.53 udp dport 53 counter accept comment \"dns-udp-0\"\n\
        \t\tiifname @jobifs ip daddr 192.0.2.53 tcp dport 53 counter accept comment \"dns-tcp-0\"\n\
        \t\tiifname @jobifs ip daddr 192.0.2.10 tcp dport 9300 counter accept comment \"allow-0\"\n\
        \t\tiifname @jobifs ip daddr 203.0.113.0/24 tcp dport 443 counter accept comment \"allow-1\"\n\
        \t\tiifname \"jsv*\" meta nfproto ipv4 counter reject with icmp type admin-prohibited comment \"default-reject\"\n\
        \t\tiifname \"jsv*\" counter drop comment \"default-drop\"\n\
        \t}\n\
        \tchain input {\n\
        \t\ttype filter hook input priority -10; policy accept;\n\
        \t\tiifname \"jsv*\" meta nfproto ipv4 counter reject with icmp type admin-prohibited comment \"input\"\n\
        \t\tiifname \"jsv*\" counter drop comment \"input-other\"\n\
        \t}\n\
        }\n\
        table ip js_crun_egress_nat {\n\
        \tchain prerouting {\n\
        \t\ttype nat hook prerouting priority dstnat; policy accept;\n\
        \t}\n\
        \tchain postrouting {\n\
        \t\ttype nat hook postrouting priority srcnat; policy accept;\n\
        \t\tip saddr 198.18.0.0/16 ip daddr != 198.18.0.0/16 counter masquerade comment \"masquerade\"\n\
        \t}\n\
        }\n";

    /// Catches a ceiling `allow-list` whose firewall a change for another ceiling or for the
    /// forwards reaches: the text is byte for byte the allow-list's, with no `openifs` set,
    /// no `open` rule, an empty `prerouting` chain and no rule of a forward (`fwd-`).
    #[cfg(target_os = "linux")]
    #[test]
    fn an_allow_list_ruleset_is_the_text_it_was() {
        let text = render(&config());
        assert_eq!(text, ALLOW_LIST_TEXT);
        assert!(!text.contains(OPEN_SET));
        assert!(!text.contains(crate::egress::forward::PREFIX));
    }

    /// The set the target endpoints of [`target_endpoints_have_a_set_and_rules_of_their_own`]
    /// add to the allow-list of [`config`].
    #[cfg(target_os = "linux")]
    const TARGET_SET_TEXT: &str = "\tset targetifs {\n\t\ttype ifname\n\t}\n";

    /// The rules those target endpoints and the resolver add, after the host list's.
    #[cfg(target_os = "linux")]
    const TARGET_RULES: &str = "\
        \t\tiifname @targetifs ip daddr 192.0.2.53 udp dport 53 counter accept comment \"target-dns-udp-0\"\n\
        \t\tiifname @targetifs ip daddr 192.0.2.53 tcp dport 53 counter accept comment \"target-dns-tcp-0\"\n\
        \t\tiifname @targetifs ip daddr 192.0.2.20 tcp dport 9300 counter accept comment \"target-allow-0\"\n\
        \t\tiifname @targetifs ip daddr 198.51.100.0/24 tcp dport 8443 counter accept comment \"target-allow-1\"\n";

    /// Catches target endpoints that are not enforced as a list of their own, or that change
    /// what the host's list is: with `--egress-target-allow` entries the set `targetifs` is
    /// declared right after `jobifs`, and one acceptance per resolver and per target endpoint
    /// (sorted, numbered from 0 under `target-dns-` and `target-allow-`) matches only that set,
    /// placed right after the host list's rules and before the default refusal; removing the set
    /// and those rules gives the host's allow-list text byte for byte; under `open` they come
    /// before the acceptance of `openifs`, whose set is declared after `targetifs`; and with no
    /// target endpoint the text has no `targetifs` at all.
    #[cfg(target_os = "linux")]
    #[test]
    fn target_endpoints_have_a_set_and_rules_of_their_own() {
        let stand_in = crate::egress::stand_in::StandIn::new("ruleset-target");
        let program = stand_in.path();
        let allow = [
            "192.0.2.10:9300".to_owned(),
            "203.0.113.0/24:443".to_owned(),
        ];
        let target = [
            "198.51.100.0/24:8443".to_owned(),
            "192.0.2.20:9300".to_owned(),
        ];
        let dns = ["192.0.2.53".to_owned()];
        let with = |mode: &'static str, target_allow: &[String]| {
            Config::from_flags(&Flags {
                mode: Some(mode),
                allow: &allow,
                target_allow,
                dns: &dns,
                pool: Some("198.18.0.0/16"),
                ip: Some(&program),
                nft: Some(&program),
                nsenter: Some(&program),
                ..Flags::default()
            })
            .expect("a sound configuration")
        };
        let text = render(&with("allow-list", &target));
        let jobs = "\tset jobifs {\n\t\ttype ifname\n\t}\n";
        let head = format!("{jobs}{TARGET_SET_TEXT}\tchain forward {{");
        assert!(text.contains(&head), "{text}");
        let after_host = format!(
            "comment \"allow-1\"\n{TARGET_RULES}\t\tiifname \"jsv*\" meta nfproto ipv4 counter reject"
        );
        assert!(text.contains(&after_host), "{text}");
        let without: String = text
            .replace(TARGET_SET_TEXT, "")
            .split_inclusive('\n')
            .filter(|line| !line.contains("@targetifs"))
            .collect();
        assert_eq!(without, ALLOW_LIST_TEXT);

        let text = render(&with("open", &target));
        let at = |needle: &str| text.find(needle).expect(needle);
        assert!(at("set targetifs {") < at("set openifs {"));
        assert!(at("comment \"target-allow-1\"") < at("comment \"open\""));
        assert_eq!(text.matches("@targetifs").count(), 4, "{text}");

        let text = render(&with("allow-list", &[]));
        assert_eq!(text, ALLOW_LIST_TEXT);
        assert!(!text.contains(TARGET_SET));
        assert_eq!(TARGET_SET, "targetifs");
    }

    /// Catches a forward that would have no chain to go in, or a reply of a forwarded
    /// connection refused on its way out: the NAT table holds the chain `prerouting`, hooked
    /// at `dstnat` and empty, ahead of the masquerade; and the replies of DNATed connections
    /// (and nothing else) are accepted from a job's interface after every refusal of what a
    /// job sends (IPv6, a spoofed source, the metadata range) and before the default refusal.
    #[cfg(target_os = "linux")]
    #[test]
    fn the_nat_table_holds_an_empty_prerouting_chain_and_replies_leave() {
        let text = render(&config());
        let nat = text
            .split("table ip js_crun_egress_nat {")
            .nth(1)
            .expect("the NAT table");
        assert!(
            nat.starts_with(
                "\n\tchain prerouting {\n\t\ttype nat hook prerouting priority dstnat; policy accept;\n\t}\n\tchain postrouting {"
            ),
            "{nat}"
        );
        let reply = text
            .lines()
            .find(|line| line.contains("comment \"forward-reply\""))
            .expect("the reply rule");
        assert_eq!(
            reply.trim(),
            "iifname \"jsv*\" ct direction reply ct status dnat counter accept comment \"forward-reply\""
        );
        let at = |needle: &str| text.find(needle).expect(needle);
        assert!(at("comment \"spoof\"") < at("comment \"forward-reply\""));
        assert!(at("comment \"metadata\"") < at("comment \"forward-reply\""));
        assert!(at("comment \"forward-reply\"") < at("comment \"default-reject\""));
    }

    /// Catches an `open` ceiling whose acceptance comes before a refusal, one that lets IPv6
    /// through, and one that lets an open job reach the host or another job: the `openifs`
    /// set is declared, its one acceptance is of IPv4 from that set to any address, after the
    /// replies, the inbound refusal (another job's address), the IPv6 drop, the spoof refusal,
    /// the metadata refusal and the allow-list's acceptances, and before the default refusal;
    /// the `input` chain (the host itself) and the masquerade are still there; and an
    /// allow-list job under it still has its acceptances for `jobifs`.
    #[cfg(target_os = "linux")]
    #[test]
    fn open_allows_any_address_except_the_always_denied_ranges() {
        let stand_in = crate::egress::stand_in::StandIn::new("ruleset-open");
        let program = stand_in.path();
        let allow = ["192.0.2.10:9300".to_owned()];
        let dns = ["192.0.2.53".to_owned()];
        let open = Config::from_flags(&Flags {
            mode: Some("open"),
            allow: &allow,
            dns: &dns,
            ip: Some(&program),
            nft: Some(&program),
            nsenter: Some(&program),
            ..Flags::default()
        })
        .expect("a sound configuration");
        let text = render(&open);
        let at = |needle: &str| text.find(needle).expect(needle);
        assert!(at("set jobifs {") < at("set openifs {"));
        assert!(at("set openifs {") < at("chain forward {"));
        let order = [
            "comment \"reply\"",
            "comment \"inbound\"",
            "comment \"ipv6\"",
            "comment \"spoof\"",
            "comment \"metadata\"",
            "comment \"forward-reply\"",
            "comment \"dns-udp-0\"",
            "comment \"allow-0\"",
            "comment \"open\"",
            "comment \"default-reject\"",
            "comment \"default-drop\"",
            "comment \"input\"",
            "comment \"input-other\"",
            "comment \"masquerade\"",
        ];
        let places: Vec<usize> = order.iter().map(|rule| at(rule)).collect();
        assert!(places.windows(2).all(|pair| pair[0] < pair[1]), "{text}");
        let accept = text
            .lines()
            .find(|line| line.contains("comment \"open\""))
            .expect("the open rule");
        assert_eq!(
            accept.trim(),
            "iifname @openifs meta nfproto ipv4 counter accept comment \"open\""
        );
        assert_eq!(text.matches("@openifs").count(), 1, "{text}");
        assert!(text.contains("iifname @jobifs ip daddr 192.0.2.10 tcp dport 9300"));
        // Only the open rule differs from the allow-list of the same flags.
        let listed = Config::from_flags(&Flags {
            mode: Some("allow-list"),
            allow: &allow,
            dns: &dns,
            ip: Some(&program),
            nft: Some(&program),
            nsenter: Some(&program),
            ..Flags::default()
        })
        .expect("a sound configuration");
        let without: Vec<&str> = text
            .lines()
            .filter(|line| !line.contains("openifs") && !line.contains("comment \"open\""))
            .collect();
        let lines = render(&listed);
        let listed_lines: Vec<&str> = lines.lines().collect();
        // The set's own two closing lines (`type ifname`, `}`) are the only other extra.
        assert_eq!(without.len(), listed_lines.len() + 2, "{text}");
    }

    /// Catches a ruleset or a forward that changed while `ruleset.nft`, from which the VM guest
    /// image's test reads what its kernel needs, did not: the file is, byte for byte, the text
    /// of a configuration that renders every part (the ceiling `open`, a resolver, a host and a
    /// target endpoint) and the two rules of a forward.
    #[cfg(target_os = "linux")]
    #[test]
    fn the_file_the_guest_image_reads_is_every_part_of_the_text() {
        let stand_in = crate::egress::stand_in::StandIn::new("ruleset-file");
        let program = stand_in.path();
        let every = Config::from_flags(&Flags {
            mode: Some("open"),
            allow: &["203.0.113.0/24:443".to_owned()],
            target_allow: &["192.0.2.20:9300".to_owned()],
            dns: &["192.0.2.53".to_owned()],
            pool: Some("198.18.0.0/16"),
            ip: Some(&program),
            nft: Some(&program),
            nsenter: Some(&program),
            ..Flags::default()
        })
        .expect("a sound configuration");
        let forward = crate::egress::forward::Forward {
            host: 8080,
            job: std::net::Ipv4Addr::new(198, 18, 0, 2),
            container: 80,
            iface: "jsv0".to_owned(),
        };
        let text = render(&every) + &crate::egress::forward::transaction(&[forward]);
        assert_eq!(text, include_str!("ruleset.nft"));
    }

    /// Catches a listing compared with counters, handles or the members of the set in it:
    /// the same table read twice, with other counts, other handles and another member, is
    /// the same; a rule that changed is not.
    #[test]
    fn the_comparison_ignores_counts_handles_and_members_and_nothing_else() {
        let listing = |packets: u64, handle: u64, member: &str, port: u64| {
            serde_json::json!({"nftables": [
                {"metainfo": {"version": "1.0.9"}},
                {"table": {"family": "inet", "name": "js_crun_egress", "handle": handle}},
                {"set": {"name": "jobifs", "type": "ifname", "elem": [member], "handle": 2}},
                {"set": {"name": "openifs", "type": "ifname", "elem": [member], "handle": 3}},
                {"rule": {"chain": "forward", "handle": handle + 1, "expr": [
                    {"match": {"op": "==", "left": {"meta": {"key": "l4proto"}}, "right": "tcp"}},
                    {"match": {"op": "==", "left": {"payload": {"protocol": "tcp", "field": "dport"}}, "right": port}},
                    {"counter": {"packets": packets, "bytes": packets * 60}},
                    {"counter": {"packets": packets}},
                    {"accept": null}]}},
            ]})
            .to_string()
        };
        let base = normalize(&listing(0, 1, "jsv0", 443)).expect("listing");
        assert_eq!(
            base,
            normalize(&listing(9, 40, "jsv7", 443)).expect("listing")
        );
        assert_ne!(
            base,
            normalize(&listing(0, 1, "jsv0", 444)).expect("listing")
        );
        assert!(base.to_string().contains("\"packets\":0"));
        assert!(!base.to_string().contains("jsv0"));
        assert!(normalize("not json").is_err());
        assert!(normalize("{}").is_err());
    }
}
