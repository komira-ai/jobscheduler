//! The serde form of an [`Allow`]: what a process hands another that pulls for it, so
//! that the other pulls under the same entry, flags and credentials.
//!
//! The form is the entry as [`Allow::parse`] reads it (`HOST[:PORT]/PREFIX`), the three
//! flags, and the credentials as the header value they send. Reading the form parses the
//! entry again and checks the credentials again ([`Credentials::from_header`]), so a form
//! cannot make an entry that [`Allow::parse`] and the builders could not.
//!
//! The form carries the credentials in the clear: it is for a pipe between two processes
//! of one program, never for a file, a log or a command line.

use serde::{Deserialize, Serialize};

use super::Allow;
use crate::{Credentials, Error};

/// An [`Allow`] as serde writes and reads it.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct AllowForm {
    entry: String,
    private: bool,
    loopback: bool,
    plain_http: bool,
    credentials: Option<String>,
}

impl From<Allow> for AllowForm {
    fn from(allow: Allow) -> Self {
        let host = allow.authority.host();
        let host = if host.contains(':') {
            format!("[{host}]")
        } else {
            host.to_owned()
        };
        let port = if allow.port_named {
            format!(":{}", allow.authority.port())
        } else {
            String::new()
        };
        Self {
            entry: format!("{host}{port}/{}", allow.prefix),
            private: allow.private,
            loopback: allow.loopback,
            plain_http: allow.plain_http,
            credentials: allow.credentials.map(|c| c.header().to_owned()),
        }
    }
}

impl TryFrom<AllowForm> for Allow {
    type Error = Error;

    fn try_from(form: AllowForm) -> Result<Self, Error> {
        let mut allow = Allow::parse(&form.entry)?;
        allow.private = form.private;
        allow.loopback = form.loopback;
        allow.plain_http = form.plain_http;
        allow.credentials = form
            .credentials
            .as_deref()
            .map(Credentials::from_header)
            .transpose()?;
        Ok(allow)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn round_trip(allow: &Allow) -> Allow {
        let text = serde_json::to_string(allow).expect("written");
        serde_json::from_str(&text).expect("read back")
    }

    /// Catches a form that loses part of an entry: the host's case and brackets, a port
    /// named or left to the default, the prefix, each flag and the credentials all come
    /// back equal.
    #[test]
    fn every_part_of_an_entry_comes_back_equal() {
        // Made when the test runs, with a colon in it: a password is never a literal here.
        let password = format!("tok:{}", std::process::id());
        let credentials = Credentials::new("puller", &password).expect("credentials");
        let entries = [
            Allow::parse("ghcr.io/komira-ai/").expect("entry"),
            Allow::parse("Registry.Example:5000/team/app").expect("entry"),
            Allow::parse("registry.example:443/team").expect("entry"),
            Allow::parse("[::1]:5000/ns").expect("entry"),
            Allow::parse("[fd00::1]/ns").expect("entry").private(),
            Allow::parse("127.0.0.1:5000/ns")
                .expect("entry")
                .loopback()
                .plain_http_loopback(),
            Allow::parse("ghcr.io/team")
                .expect("entry")
                .with_credentials(credentials),
        ];
        for allow in &entries {
            assert_eq!(&round_trip(allow), allow, "{allow:?}");
        }
    }

    /// Catches a form read without the checks of [`Allow::parse`] or of the credentials:
    /// a bare host, credentials that are not basic auth, an unknown field and a missing
    /// one are each refused.
    #[test]
    fn a_form_that_names_no_entry_or_bad_credentials_is_refused() {
        let form = |entry: &str, credentials: &str| {
            format!(
                r#"{{"entry":"{entry}","private":false,"loopback":false,"plain_http":false,"credentials":{credentials}}}"#
            )
        };
        for (text, want) in [
            (
                form("ghcr.io", "null"),
                "not a well formed registry reference",
            ),
            (
                form("ghcr.io/team", r#""Bearer abc""#),
                "registry credentials",
            ),
            (
                form("ghcr.io/team", r#""Basic !!!""#),
                "registry credentials",
            ),
            (
                form("ghcr.io/team", r#""Basic dXNlcg==""#),
                "registry credentials",
            ),
            (
                form("ghcr.io/team", "null").replace('}', r#","extra":1}"#),
                "unknown field",
            ),
            (r#"{"entry":"ghcr.io/team"}"#.to_owned(), "missing field"),
        ] {
            let err = serde_json::from_str::<Allow>(&text).expect_err("refused");
            assert!(err.to_string().contains(want), "{text}: {err}");
        }
    }

    /// Catches a `Debug` of the form's input that would print the credentials: the
    /// entry read back from a form prints them redacted, as one made by the builders.
    #[test]
    fn an_entry_read_from_a_form_prints_no_credentials() {
        let password = format!("run-{}", std::process::id());
        let credentials = Credentials::new("puller", &password).expect("credentials");
        let allow = Allow::parse("ghcr.io/team")
            .expect("entry")
            .with_credentials(credentials);
        let shown = format!("{:?}", round_trip(&allow));
        assert!(shown.contains("Credentials(<redacted>)"), "{shown}");
        assert!(!shown.contains(&password), "{shown}");
        assert!(!shown.contains("Basic"), "{shown}");
    }
}
