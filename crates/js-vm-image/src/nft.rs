//! What a kernel must have built in to load an nftables ruleset ([`needs`]), and the check that a
//! built `.config` has it ([`unmet`]).
//!
//! The guest loads no modules, so an expression whose option is not `y` does not exist there, and
//! `nft -f` of a ruleset that uses it fails whole. The options are read from the ruleset's text:
//! each word that nf_tables itself does not implement is mapped to the option that builds the
//! object registering it for the table's family (Linux 6.18, `net/netfilter/Makefile` and the
//! `nft_*.c` files it names). What such an option depends on is not repeated here: Kconfig does
//! not set an option whose dependencies are off.
//!
//! The reader knows the words of the job agent's egress ruleset
//! (`crates/js-agent/src/egress/ruleset.nft`) and refuses any other, so a ruleset that gains an
//! expression fails the image's test until its option is named here.

use std::collections::BTreeMap;

use crate::{Error, kconfig};

/// The words nf_tables implements itself (`nf_tables-objs`), and the names and values that go
/// with them.
const CORE: [&str; 39] = [
    "accept",
    "add",
    "admin-prohibited",
    "comment",
    "counter",
    "daddr",
    "delete",
    "dport",
    "drop",
    "dstnat",
    "filter",
    "forward",
    "hook",
    "icmp",
    "ifname",
    "iif",
    "iifname",
    "input",
    "insert",
    "ip",
    "ipv4",
    "ipv6",
    "local",
    "meta",
    "missing",
    "nfproto",
    "oif",
    "oifname",
    "policy",
    "postrouting",
    "prerouting",
    "priority",
    "saddr",
    "srcnat",
    "tcp",
    "to",
    "type",
    "udp",
    "with",
];

/// A table's family.
#[derive(Clone, Copy)]
enum Family {
    Inet,
    Ip,
}

/// Whether `word` is a value and not a name nft gives a meaning: a number, an address, a quoted
/// string, a reference to a set, or punctuation.
fn is_value(word: &str) -> bool {
    let number = word.strip_prefix('-').unwrap_or(word);
    number.starts_with(|c: char| c.is_ascii_digit())
        || word.starts_with('@')
        || (word.len() > 1 && word.starts_with('"') && word.ends_with('"'))
        || ["{", "}", "!=", ".", ""].contains(&word)
}

/// The options the ruleset `text` (called `what`) needs set to `y`, each with the first line that
/// needs it.
///
/// # Errors
///
/// [`Error::Malformed`] naming the line of a word this reader does not know, or saying that the
/// text has no table: it asks nothing of a kernel, so it is not the ruleset.
pub fn needs(what: &str, text: &str) -> Result<BTreeMap<&'static str, String>, Error> {
    let mut out = BTreeMap::new();
    let mut family = Family::Inet;
    for (n, line) in text.lines().enumerate() {
        let bad = |word: &str| Error::Malformed {
            what: format!("{what}, line {}", n + 1),
            why: format!(
                "{word:?} is not a word whose kernel option is known (js-vm-image, src/nft.rs): {:?}",
                line.trim()
            ),
        };
        let family_of = |word: Option<&str>| match word {
            Some("inet") => Ok(Family::Inet),
            Some("ip") => Ok(Family::Ip),
            other => Err(bad(other.unwrap_or_default())),
        };
        let mut words = line.split_whitespace().map(|w| w.trim_end_matches(';'));
        while let Some(word) = words.next() {
            let options: &[&'static str] = match word {
                // `table <family> <name>`
                "table" => {
                    family = family_of(words.next())?;
                    words.next();
                    match family {
                        Family::Inet => &["CONFIG_NF_TABLES", "CONFIG_NF_TABLES_INET"],
                        Family::Ip => &["CONFIG_NF_TABLES", "CONFIG_NF_TABLES_IPV4"],
                    }
                }
                // `rule <family> <table> <chain>`
                "rule" => {
                    family = family_of(words.next())?;
                    words.nth(1);
                    &[]
                }
                // `chain <name>`, `set <name>`
                "chain" | "set" => {
                    words.next();
                    &[]
                }
                // `ct <key> <value>`
                "ct" => {
                    words.nth(1);
                    &["CONFIG_NFT_CT"]
                }
                "fib" => match family {
                    Family::Inet => &["CONFIG_NFT_FIB_INET"],
                    Family::Ip => &["CONFIG_NFT_FIB_IPV4"],
                },
                "reject" => match family {
                    Family::Inet => &["CONFIG_NFT_REJECT_INET"],
                    Family::Ip => &["CONFIG_NFT_REJECT_IPV4"],
                },
                // The statement `dnat to`, and the chain type `nat` (nft_chain_nat.o).
                "dnat" | "nat" => &["CONFIG_NFT_NAT"],
                "masquerade" => &["CONFIG_NFT_MASQ"],
                _ if is_value(word) || CORE.contains(&word) => &[],
                _ => return Err(bad(word)),
            };
            for option in options {
                out.entry(*option).or_insert_with(|| line.trim().to_owned());
            }
        }
    }
    if out.is_empty() {
        return Err(Error::Malformed {
            what: what.to_owned(),
            why: "it has no table".to_owned(),
        });
    }
    Ok(out)
}

/// The options of `needs` that the config `built` does not set to `y`, each with what it sets and
/// the line of the ruleset that needs it, sorted by option.
#[must_use]
pub fn unmet(needs: &BTreeMap<&'static str, String>, built: &str) -> Vec<String> {
    let built = kconfig::settings(built);
    needs
        .iter()
        .filter_map(|(option, line)| match built.get(*option) {
            Some(value) if value == "y" => None,
            got => Some(format!(
                "{option}: wanted y, built {}, for `{line}`",
                got.map_or("absent", String::as_str)
            )),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn options(text: &str) -> Vec<&'static str> {
        needs("r", text).expect(text).into_keys().collect()
    }

    /// Catches an expression whose option is not asked for, one asked for in the wrong family,
    /// and a match, a verdict, a set or a comment taken for an expression with an option.
    #[test]
    fn each_expression_needs_the_option_that_registers_it_in_its_family() {
        let inet = ["CONFIG_NF_TABLES", "CONFIG_NF_TABLES_INET"];
        let ip = ["CONFIG_NF_TABLES", "CONFIG_NF_TABLES_IPV4"];
        let cases: [(&str, &str); 11] = [
            ("iifname \"jsv*\" meta nfproto ipv6 counter drop", ""),
            (
                "iifname != \"jsv*\" ip daddr 192.0.2.0/24 tcp dport 443 accept",
                "",
            ),
            ("iifname @jobifs counter accept comment \"masquerade\"", ""),
            ("type filter hook forward priority -10; policy accept;", ""),
            ("ct status dnat accept", "CONFIG_NFT_CT"),
            ("fib saddr . iif oif missing drop", "CONFIG_NFT_FIB_"),
            ("fib daddr type local accept", "CONFIG_NFT_FIB_"),
            (
                "reject with icmp type admin-prohibited",
                "CONFIG_NFT_REJECT_",
            ),
            (
                "type nat hook prerouting priority dstnat; policy accept;",
                "CONFIG_NFT_NAT",
            ),
            ("counter dnat to 198.18.0.2:80", "CONFIG_NFT_NAT"),
            ("counter masquerade", "CONFIG_NFT_MASQ"),
        ];
        for (rule, option) in cases {
            for (family, base, suffix) in [("inet", inet, "INET"), ("ip", ip, "IPV4")] {
                let own = match option {
                    "" => None,
                    o if o.ends_with('_') => Some(format!("{o}{suffix}")),
                    o => Some(o.to_owned()),
                };
                let mut want: Vec<String> = base.iter().map(|&o| o.to_owned()).collect();
                want.extend(own);
                want.sort();
                let block = format!("table {family} t {{\n\tchain c {{\n\t\t{rule}\n\t}}\n}}\n");
                assert_eq!(options(&block), want, "{block}");
            }
        }
    }

    /// Catches a rule added by a line of its own read in the family of the table before it.
    #[test]
    fn an_added_rule_is_of_the_family_it_names() {
        let text = "add table inet t\nadd rule ip u c fib daddr type local accept\n\
                    insert rule inet t c fib saddr . iif oif missing drop\n";
        let got = needs("r", text).expect("needs");
        assert_eq!(
            got["CONFIG_NFT_FIB_IPV4"],
            "add rule ip u c fib daddr type local accept"
        );
        assert_eq!(
            got["CONFIG_NFT_FIB_INET"],
            "insert rule inet t c fib saddr . iif oif missing drop"
        );
        assert_eq!(got["CONFIG_NF_TABLES"], "add table inet t");
    }

    /// Catches a ruleset passed over in silence: a word the reader does not know (a statement, a
    /// family, a family left out, half a quoted string) and a text without a table.
    #[test]
    fn an_unknown_word_and_a_text_without_a_table_are_refused() {
        let unknown = |line: usize, word: &str, text: &str| {
            format!(
                "r, line {line}: {word:?} is not a word whose kernel option is known (js-vm-image, src/nft.rs): {text:?}"
            )
        };
        let cases = [
            (
                "table inet t {\n\tchain c {\n\t\tcounter log\n",
                unknown(3, "log", "counter log"),
            ),
            (
                "add table bridge t\n",
                unknown(1, "bridge", "add table bridge t"),
            ),
            ("add rule\n", unknown(1, "", "add rule")),
            (
                "add rule ip t c comment \"a b\"\n",
                unknown(1, "\"a", "add rule ip t c comment \"a b\""),
            ),
            (
                "add rule ip t c comment \"\n",
                unknown(1, "\"", "add rule ip t c comment \""),
            ),
            ("", "r: it has no table".to_owned()),
        ];
        for (text, want) in cases {
            assert_eq!(needs("r", text).expect_err(text).to_string(), want);
        }
    }

    /// Catches a config passed with an option off, built as a module (the guest loads none) or
    /// not named, and an option that is on reported.
    #[test]
    fn unmet_names_each_option_not_built_in_and_the_line_that_needs_it() {
        let text = "table inet t {\n\tchain c {\n\t\tct state established reject\n\t\tmasquerade\n";
        let got = needs("r", text).expect("needs");
        let on = "CONFIG_NF_TABLES=y\nCONFIG_NF_TABLES_INET=y\n";
        let part = "CONFIG_NFT_CT=m\n# CONFIG_NFT_MASQ is not set\n";
        assert_eq!(
            unmet(&got, &format!("{on}{part}")),
            [
                "CONFIG_NFT_CT: wanted y, built m, for `ct state established reject`",
                "CONFIG_NFT_MASQ: wanted y, built n, for `masquerade`",
                "CONFIG_NFT_REJECT_INET: wanted y, built absent, for `ct state established reject`",
            ]
        );
        let rest = "CONFIG_NFT_CT=y\nCONFIG_NFT_MASQ=y\nCONFIG_NFT_REJECT_INET=y\n";
        assert!(unmet(&got, &format!("{on}{rest}")).is_empty());
    }
}
