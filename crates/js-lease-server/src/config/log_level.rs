//! `--log-level` and `server.log_level`: the least severe level of the lines the server writes
//! to its standard error, `info` unless given. Read once at start, where the log subscriber is
//! installed (`program`); a change takes a restart.

use clap::ValueEnum;
use tracing::level_filters::LevelFilter;

/// The least severe level of the lines the server writes: a level writes its own lines and
/// those of every more severe one. The names are the flag's and the key's values.
#[derive(Debug, Clone, Copy, PartialEq, Eq, ValueEnum)]
pub enum LogLevel {
    /// Errors only.
    Error,
    /// Warnings and errors.
    Warn,
    /// What the server did, and warnings and errors: the default.
    Info,
    /// Besides `info`, each job service read or submit that answered, each call answered
    /// `not-found`, each host's refusals of a pass, and each refusal.
    Debug,
    /// Every line.
    Trace,
}

/// The value of `--log-level` and `server.log_level` unless given.
pub(crate) const DEFAULT_LOG_LEVEL: &str = "info";

/// What `server.log_level` must be.
pub(crate) const LOG_LEVEL_MUST: &str = "must be error, warn, info, debug or trace";

impl LogLevel {
    /// The level `text` names, spelled as the flag takes it (lower case); `None` for any other
    /// text.
    pub(crate) fn named(text: &str) -> Option<Self> {
        <Self as ValueEnum>::from_str(text, false).ok()
    }

    /// The most verbose level the log subscriber writes.
    pub(crate) fn filter(self) -> LevelFilter {
        match self {
            Self::Error => LevelFilter::ERROR,
            Self::Warn => LevelFilter::WARN,
            Self::Info => LevelFilter::INFO,
            Self::Debug => LevelFilter::DEBUG,
            Self::Trace => LevelFilter::TRACE,
        }
    }
}

#[cfg(test)]
mod tests {
    use std::ffi::OsString;

    use super::*;
    use crate::config::clients_rig::ClientsRig;
    use crate::{Cli, Config, StartupError};

    /// Each of the five names is its level and its filter, the default is `info`, and a name
    /// in another case, an empty one or an unknown one names none. Catches a name that maps to
    /// a neighbouring filter, which would hide lines or flood the log.
    #[test]
    fn each_name_is_its_level_and_any_other_text_is_none() {
        let named = [
            ("error", LogLevel::Error, LevelFilter::ERROR),
            ("warn", LogLevel::Warn, LevelFilter::WARN),
            ("info", LogLevel::Info, LevelFilter::INFO),
            ("debug", LogLevel::Debug, LevelFilter::DEBUG),
            ("trace", LogLevel::Trace, LevelFilter::TRACE),
        ];
        for (text, level, filter) in named {
            assert_eq!(LogLevel::named(text), Some(level), "{text}");
            assert_eq!(level.filter(), filter, "{text}");
        }
        assert_eq!(LogLevel::named(DEFAULT_LOG_LEVEL), Some(LogLevel::Info));
        for text in ["INFO", "", "verbose", "off", "3"] {
            assert_eq!(LogLevel::named(text), None, "{text:?}");
        }
    }

    /// Asserts where the server's level comes from: `info` from a command line and from a file
    /// that leave it out; `debug` from `--log-level debug` and from `log_level = "debug"`; a
    /// value that names no level refused, the flag's by the usage error of an invalid value and
    /// the key's in full naming the key; a key that is not a string refused as every string key
    /// is; and `--log-level` beside `--config` refused naming the key that takes its place.
    /// Catches a flag or a key that never reaches the configuration (the server would always
    /// log at `info`), a default other than `info`, and an unknown value that starts a server.
    #[test]
    fn the_flag_and_the_key_each_set_the_level_and_refuse_any_other_value() {
        let rig = ClientsRig::new("log_level");
        let level = |config: Result<Config, StartupError>| config.ok().map(|c| c.log_level);
        assert_eq!(level(rig.config_of_flags(&[])), Some(LogLevel::Info));
        let debug: Vec<OsString> = vec!["--log-level".into(), "debug".into()];
        assert_eq!(level(rig.config_of_flags(&debug)), Some(LogLevel::Debug));
        let verbose: Vec<OsString> = vec!["--log-level".into(), "verbose".into()];
        let usage = Cli::try_parse_from(rig.flags(&verbose)).err();
        let kind = usage.map(|usage| usage.kind());
        assert_eq!(kind, Some(clap::error::ErrorKind::InvalidValue));
        assert_eq!(
            level(rig.config_of_file(&rig.file("", ""))),
            Some(LogLevel::Info)
        );
        let file = rig.file("log_level = \"debug\"", "");
        assert_eq!(level(rig.config_of_file(&file)), Some(LogLevel::Debug));
        let refusal = |server: &str| {
            let refused = rig.config_of_file(&rig.file(server, "")).err();
            refused.map(|refused| refused.to_string())
        };
        assert_eq!(
            refusal("log_level = \"verbose\"").as_deref(),
            Some("server.log_level: must be error, warn, info, debug or trace")
        );
        assert_eq!(
            refusal("log_level = 3").as_deref(),
            Some("server.log_level: must be a string")
        );
        let words = [
            "js-lease-server",
            "--config",
            "js.toml",
            "--log-level",
            "warn",
        ];
        let beside = Cli::try_parse_from(words).map(Config::from_cli);
        let refused = beside.ok().and_then(Result::err).map(|e| e.to_string());
        assert_eq!(
            refused.as_deref(),
            Some("--log-level: not allowed with --config; set server.log_level")
        );
    }
}
