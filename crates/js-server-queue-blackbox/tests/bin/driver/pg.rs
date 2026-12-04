//! The Postgres server of the run: buildrules' pinned Postgres, started by its `pg_run` with no
//! TCP, on a Unix socket alone, for the driver's whole run. Each scenario gets a database of its
//! own, holding the state schema as the installer puts it into the farm's database, and with
//! `synchronous_commit` on, as the server requires (pg_run starts the server with it off).

use js_state::postgres::{PostgresConfig, schema};
use postgres::config::Host;
use postgres::{Client, Config, NoTls};

/// Where the Postgres package puts `pg_run`, under the root.
pub const PG_RUN: &str = "usr/lib/js-server-queue-blackbox/pg_run";

/// Where the Postgres package puts the Postgres tree `pg_run` runs, under the root.
pub const PREFIX: &str = "usr/lib/js-server-queue-blackbox/postgres";

/// The run's Postgres server.
pub struct Pg {
    /// The directory of its Unix socket.
    socket_dir: String,
}

impl Pg {
    /// The server `url` names (`pg_run`'s: `postgresql://postgres@<socket dir>:5432/postgres`,
    /// the directory percent-encoded).
    pub fn from_url(url: &str) -> Result<Pg, String> {
        let config: Config = url
            .parse()
            .map_err(|e| format!("pg_run's URL does not parse: {e}"))?;
        let socket_dir = config
            .get_hosts()
            .iter()
            .find_map(|host| match host {
                Host::Unix(dir) => Some(dir.display().to_string()),
                _ => None,
            })
            .ok_or("pg_run's URL names no Unix socket")?;
        Ok(Pg { socket_dir })
    }

    /// The URL of the database `name`, as the server's store file holds it.
    pub fn url(&self, name: &str) -> String {
        format!("postgres:///{name}?host={}&user=postgres", self.socket_dir)
    }

    /// Makes the database `name`, with `synchronous_commit` on and the state schema in it, and
    /// returns its URL.
    pub fn database(&self, name: &str) -> Result<String, String> {
        let mut admin = Client::connect(&self.url("postgres"), NoTls)
            .map_err(|e| format!("cannot reach the Postgres server: {e}"))?;
        // Two calls: CREATE DATABASE refuses to run in the transaction a multi-statement call
        // makes.
        for statement in [
            format!("CREATE DATABASE {name}"),
            format!("ALTER DATABASE {name} SET synchronous_commit = on"),
        ] {
            admin
                .batch_execute(&statement)
                .map_err(|e| format!("cannot make the database {name}: {e}"))?;
        }
        drop(admin);
        let url = self.url(name);
        let config = PostgresConfig::parse(&url)
            .map_err(|e| format!("the store URL of {name} does not parse: {e}"))?;
        let set = schema::embedded();
        schema::apply(&config, &set, schema::latest_of(&set))
            .map_err(|e| format!("the state schema cannot be put into {name}: {e}"))?;
        Ok(url)
    }
}
