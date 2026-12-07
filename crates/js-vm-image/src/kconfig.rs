//! The kernel's configuration: Firecracker's published guest config with the image's fragment
//! put over it ([`merge`]), and the check that a built kernel's `.config` holds every option of
//! the fragment ([`unmet`]).
//!
//! A config is Kconfig's text: `CONFIG_<NAME>=<value>` sets an option, `# CONFIG_<NAME> is not
//! set` sets it to `n`, and every other line is a comment or blank. A fragment is the same text
//! with only `CONFIG_<NAME>=<value>` lines: it names what the image needs, and an option it names
//! must come out of the kernel's own resolution of dependencies (`make olddefconfig`) with
//! exactly that value. An option the resolution turned off, or built as a module where the
//! fragment says `y`, is unmet.

use std::collections::BTreeMap;

use crate::Error;

/// One option a config sets, and the line it is set on (1-based).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Setting {
    /// The option's name, `CONFIG_` included.
    pub name: String,
    /// Its value as written: `y`, `m`, a number or a quoted string; `n` for "is not set".
    pub value: String,
}

/// The option a line sets, if it sets one.
fn setting(line: &str) -> Option<Setting> {
    if let Some(rest) = line.strip_prefix("# ") {
        let name = rest.strip_suffix(" is not set")?;
        return is_name(name).then(|| Setting {
            name: name.to_owned(),
            value: "n".to_owned(),
        });
    }
    let (name, value) = line.split_once('=')?;
    is_name(name).then(|| Setting {
        name: name.to_owned(),
        value: value.to_owned(),
    })
}

/// Whether `name` is an option's name: `CONFIG_` and then upper-case letters, digits and `_`.
fn is_name(name: &str) -> bool {
    name.strip_prefix("CONFIG_").is_some_and(|rest| {
        !rest.is_empty()
            && rest
                .bytes()
                .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_')
    })
}

/// The settings of a config, by name; a name set twice keeps its last value, as Kconfig does.
#[must_use]
pub fn settings(config: &str) -> BTreeMap<String, String> {
    config
        .lines()
        .filter_map(setting)
        .map(|s| (s.name, s.value))
        .collect()
}

/// The settings of a fragment, in its order.
///
/// # Errors
///
/// [`Error::Malformed`] naming the line of `fragment` (called `what`) that is neither blank, a
/// comment nor `CONFIG_<NAME>=<value>`, that says "is not set", or that names an option a
/// second time.
pub fn fragment(what: &str, fragment: &str) -> Result<Vec<Setting>, Error> {
    let mut out: Vec<Setting> = Vec::new();
    for (n, line) in fragment.lines().enumerate() {
        let trimmed = line.trim();
        let bad = |why: &str| Error::Malformed {
            what: format!("{what}, line {}", n + 1),
            why: format!("{why}: {line:?}"),
        };
        if trimmed.is_empty() || (trimmed.starts_with('#') && setting(trimmed).is_none()) {
            continue;
        }
        let set = setting(trimmed).ok_or_else(|| bad("not CONFIG_<NAME>=<value>"))?;
        if set.value == "n" {
            return Err(bad(
                "a fragment sets what the image needs; it never turns an option off",
            ));
        }
        if out.iter().any(|s| s.name == set.name) {
            return Err(bad("the option is named twice"));
        }
        out.push(set);
    }
    Ok(out)
}

/// `base` with every option of `fragment` set to the fragment's value: on the line where `base`
/// sets it, or after the last line when `base` does not name it.
#[must_use]
pub fn merge(base: &str, fragment: &[Setting]) -> String {
    let mut out = String::with_capacity(base.len());
    let mut placed = Vec::new();
    for line in base.lines() {
        let over = setting(line).and_then(|s| fragment.iter().find(|f| f.name == s.name));
        match over {
            Some(f) => {
                out.push_str(&format!("{}={}\n", f.name, f.value));
                placed.push(f.name.clone());
            }
            None => {
                out.push_str(line);
                out.push('\n');
            }
        }
    }
    for f in fragment.iter().filter(|f| !placed.contains(&f.name)) {
        out.push_str(&format!("{}={}\n", f.name, f.value));
    }
    out
}

/// The options of `fragment` that `built` does not set to the fragment's value, each as
/// `CONFIG_<NAME>: wanted <value>, built <value or "absent">`, in the fragment's order. Empty
/// when the built config holds the whole fragment.
#[must_use]
pub fn unmet(fragment: &[Setting], built: &str) -> Vec<String> {
    let built = settings(built);
    fragment
        .iter()
        .filter_map(|f| match built.get(&f.name) {
            Some(v) if *v == f.value => None,
            got => Some(format!(
                "{}: wanted {}, built {}",
                f.name,
                f.value,
                got.map_or("absent", String::as_str)
            )),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn set(name: &str, value: &str) -> Setting {
        Setting {
            name: name.to_owned(),
            value: value.to_owned(),
        }
    }

    /// Catches a reader that takes a comment, a malformed name or a lower-case name for an
    /// option, or that loses the `n` of "is not set".
    #[test]
    fn settings_reads_set_and_not_set_lines_and_nothing_else() {
        let text = "#\n# Linux/x86_64 6.18 Kernel Configuration\n#\nCONFIG_A=y\n# CONFIG_B is not set\n\
                    CONFIG_S=\"quiet\"\nCONFIG_=y\nconfig_c=y\nCONFIG_d=y\nCONFIG_X-Y=y\nCONFIG_9P_FS=y\n# CONFIG_E is set\n# CONFIG_ is not set\n\
                    CONFIG_A=m\nnot a line\n";
        let got = settings(text);
        let want: BTreeMap<String, String> = [
            ("CONFIG_9P_FS", "y"),
            ("CONFIG_A", "m"),
            ("CONFIG_B", "n"),
            ("CONFIG_S", "\"quiet\""),
        ]
        .into_iter()
        .map(|(k, v)| (k.to_owned(), v.to_owned()))
        .collect();
        assert_eq!(got, want);
    }

    /// Catches a fragment reader that drops a setting, keeps a comment, or lets a line through
    /// that is not a setting.
    #[test]
    fn a_fragment_is_its_settings_in_order() {
        let got = fragment(
            "f",
            "# why\n\nCONFIG_B=y\n  CONFIG_A=\"x y\"  \n#CONFIG_C=y\n",
        )
        .expect("fragment");
        assert_eq!(got, vec![set("CONFIG_B", "y"), set("CONFIG_A", "\"x y\"")]);
    }

    /// Catches a fragment that says nothing about the line that is wrong, one that turns an
    /// option off, and one that names an option twice (the second would win silently).
    #[test]
    fn a_fragment_refuses_a_line_that_is_not_a_setting_an_off_and_a_repeat() {
        let cases = [
            (
                "CONFIG_A=y\nCONFIG_B y\n",
                "f, line 2: not CONFIG_<NAME>=<value>: \"CONFIG_B y\"",
            ),
            (
                "# CONFIG_A is not set\n",
                "f, line 1: a fragment sets what the image needs; it never turns an option off: \"# CONFIG_A is not set\"",
            ),
            (
                "CONFIG_A=n\n",
                "f, line 1: a fragment sets what the image needs; it never turns an option off: \"CONFIG_A=n\"",
            ),
            (
                "CONFIG_A=y\nCONFIG_A=m\n",
                "f, line 2: the option is named twice: \"CONFIG_A=m\"",
            ),
        ];
        for (text, want) in cases {
            let err = fragment("f", text).expect_err(text);
            assert_eq!(err.to_string(), want);
        }
    }

    /// Catches a merge that leaves the base's value where the fragment names the option (set or
    /// not set), loses a base line, or drops an option the base does not name.
    #[test]
    fn merge_puts_the_fragment_over_the_base() {
        let base = "# head\nCONFIG_A=m\n# CONFIG_B is not set\nCONFIG_C=y\n";
        let frag = [
            set("CONFIG_B", "y"),
            set("CONFIG_D", "\"quiet\""),
            set("CONFIG_A", "y"),
        ];
        assert_eq!(
            merge(base, &frag),
            "# head\nCONFIG_A=y\nCONFIG_B=y\nCONFIG_C=y\nCONFIG_D=\"quiet\"\n"
        );
    }

    /// Catches a check that passes an option the build turned off, built as a module, or left
    /// out, or that fails one the build set as asked.
    #[test]
    fn unmet_names_each_option_the_build_did_not_set_as_asked() {
        let frag = [
            set("CONFIG_OK", "y"),
            set("CONFIG_MOD", "y"),
            set("CONFIG_OFF", "y"),
            set("CONFIG_GONE", "y"),
            set("CONFIG_STR", "\"quiet\""),
        ];
        let built = "CONFIG_OK=y\nCONFIG_MOD=m\n# CONFIG_OFF is not set\nCONFIG_STR=\"quiet\"\n";
        assert_eq!(
            unmet(&frag, built),
            vec![
                "CONFIG_MOD: wanted y, built m".to_owned(),
                "CONFIG_OFF: wanted y, built n".to_owned(),
                "CONFIG_GONE: wanted y, built absent".to_owned(),
            ]
        );
        assert!(unmet(&frag[..1], built).is_empty());
    }
}
