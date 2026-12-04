//! The farm's command line as the server's configuration file, for the scenario that needs
//! one (Q1): a client's priority class is set only by the `class` of a `[[client]]` table, and
//! a server started with `--config` refuses every other flag. So the farm's flags
//! (`farm/js-server.args` of js-blackbox, rendered) are written as the keys that take their
//! places ([`docs/design/configuration.md`]), and the classed clients are added.
//!
//! The mapping: `--listen` serves the agents, so it is `server.agent_listen`, and
//! `server.listen` (the lease routes, which must be another address) is given; `--token-file`
//! is `server.client_token_file`; each `--agent-pool-config` is a `[[pool]]` of kind `joined`
//! holding the pool file's keys; each `--client-token NAME[:ROLE]=PATH` is a `[[client]]`;
//! `--cold-cpu-millis-on` and `--cold-memory-bytes-on` (`OS=N`) are tables of `server`;
//! `--agent-token-file` is dropped (the server ignores it, and its key with it); a flag with no
//! value is `true`; every other flag is the `server` key of its name with `_` for `-`, a whole
//! number as an integer and anything else as a string.
//!
//! [`docs/design/configuration.md`]: https://github.com/komira-ai/jobscheduler/blob/main/docs/design/configuration.md

use std::collections::BTreeMap;

use toml::{Table, Value};

use crate::order::Class;

/// Why the command line cannot be written as a configuration file.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ConfigError {
    /// A word stood where a flag was expected.
    #[error("`{0}` stands where a flag of the server's command line was expected")]
    NotAFlag(String),
    /// A flag whose value must be `NAME=VALUE` had another.
    #[error("`{flag} {value}`: the value is not NAME=VALUE")]
    NotAPair {
        /// The flag.
        flag: String,
        /// Its value.
        value: String,
    },
    /// A flag whose value must hold a whole number had another.
    #[error("`{flag} {value}`: the value does not end in a whole number")]
    NotANumber {
        /// The flag.
        flag: String,
        /// Its value.
        value: String,
    },
    /// A pool file the command line names was not given.
    #[error("the pool file {0} was not given")]
    NoPoolFile(String),
    /// A pool file is not TOML.
    #[error("the pool file {path} is not TOML: {why}")]
    PoolFile {
        /// Its path.
        path: String,
        /// What the parser said.
        why: String,
    },
}

/// A client the configuration file adds, of a priority class.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClassedClient {
    /// Its name.
    pub name: String,
    /// The path of its token's file.
    pub token_file: String,
    /// Its class.
    pub class: Class,
}

/// The `server` key of the flag `name` (without its `--`).
fn key(name: &str) -> String {
    name.replace('-', "_")
}

/// `value` as `(NAME, VALUE)`.
fn pair<'a>(flag: &str, value: &'a str) -> Result<(&'a str, &'a str), ConfigError> {
    value.split_once('=').ok_or_else(|| ConfigError::NotAPair {
        flag: flag.to_owned(),
        value: value.to_owned(),
    })
}

/// The `[[pool]]` of the pool file `path`.
fn pool(pools: &BTreeMap<String, String>, path: &str) -> Result<Value, ConfigError> {
    let text = pools
        .get(path)
        .ok_or_else(|| ConfigError::NoPoolFile(path.to_owned()))?;
    let mut table: Table = toml::from_str(text).map_err(|e| ConfigError::PoolFile {
        path: path.to_owned(),
        why: e.to_string(),
    })?;
    table.insert("kind".to_owned(), Value::String("joined".to_owned()));
    Ok(Value::Table(table))
}

/// The `[[client]]` of `--client-token NAME[:ROLE]=PATH`.
fn client(flag: &str, value: &str) -> Result<Value, ConfigError> {
    let (who, path) = pair(flag, value)?;
    let mut table = Table::new();
    let (name, role) = who.split_once(':').unwrap_or((who, ""));
    table.insert("name".to_owned(), Value::String(name.to_owned()));
    if !role.is_empty() {
        table.insert("role".to_owned(), Value::String(role.to_owned()));
    }
    table.insert("token_file".to_owned(), Value::String(path.to_owned()));
    Ok(Value::Table(table))
}

/// A flag's value: a whole number as an integer, anything else as a string.
fn scalar(value: &str) -> Value {
    value
        .parse::<i64>()
        .map_or_else(|_| Value::String(value.to_owned()), Value::Integer)
}

/// The configuration file of the server command line `argv` (the flags alone, without the
/// program): `pools` holds the text of each pool file it names, by path, `listen` is the
/// address of `server.listen`, and `clients` are added as `[[client]]` tables after those of
/// the command line.
///
/// # Errors
///
/// [`ConfigError`], naming the flag or file that cannot be written.
pub fn config_file(
    argv: &[String],
    pools: &BTreeMap<String, String>,
    listen: &str,
    clients: &[ClassedClient],
) -> Result<String, ConfigError> {
    let mut server = Table::new();
    let mut per_os: BTreeMap<String, Table> = BTreeMap::new();
    let mut pool_tables = Vec::new();
    let mut client_tables = Vec::new();
    let mut args = argv.iter().peekable();
    while let Some(flag) = args.next() {
        let name = flag
            .strip_prefix("--")
            .ok_or_else(|| ConfigError::NotAFlag(flag.clone()))?;
        let Some(value) = args.next_if(|next| !next.starts_with("--")) else {
            server.insert(key(name), Value::Boolean(true));
            continue;
        };
        match name {
            "listen" => {
                server.insert("agent_listen".to_owned(), Value::String(value.clone()));
                server.insert("listen".to_owned(), Value::String(listen.to_owned()));
            }
            "token-file" => {
                server.insert("client_token_file".to_owned(), Value::String(value.clone()));
            }
            "agent-token-file" => {}
            "agent-pool-config" => pool_tables.push(pool(pools, value)?),
            "client-token" => client_tables.push(client(flag, value)?),
            "cold-cpu-millis-on" | "cold-memory-bytes-on" => {
                let (os, amount) = pair(flag, value)?;
                let amount = amount.parse::<i64>().map_err(|_| ConfigError::NotANumber {
                    flag: flag.clone(),
                    value: value.clone(),
                })?;
                let table = per_os.entry(key(name)).or_default();
                table.insert(os.to_owned(), Value::Integer(amount));
            }
            _ => {
                server.insert(key(name), scalar(value));
            }
        }
    }
    for (name, table) in per_os {
        server.insert(name, Value::Table(table));
    }
    for added in clients {
        let mut table = Table::new();
        table.insert("name".to_owned(), Value::String(added.name.clone()));
        table.insert(
            "token_file".to_owned(),
            Value::String(added.token_file.clone()),
        );
        table.insert(
            "class".to_owned(),
            Value::String(added.class.name().to_owned()),
        );
        client_tables.push(Value::Table(table));
    }
    let mut root = Table::new();
    root.insert("server".to_owned(), Value::Table(server));
    if !pool_tables.is_empty() {
        root.insert("pool".to_owned(), Value::Array(pool_tables));
    }
    if !client_tables.is_empty() {
        root.insert("client".to_owned(), Value::Array(client_tables));
    }
    Ok(root.to_string())
}
