//! The jobs' store: the released tierstore, its S3 front in the second namespace
//! (job_downloads/network.rs), and the driver's own look at what it holds, with the guest's curl,
//! which signs each request as the jobs do.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::Duration;

use js_blackbox::downloads::{BUCKET, STORE_CONFIG, listing, store_listens};
use js_blackbox::{Seen, render};

use crate::host::{directory, http_get, put, random_hex, watch};
use crate::network::{NAMESPACE, STORE};

/// The program, as the tierstore package installs it.
const TIERSTORE: &str = "/usr/libexec/tierstore/tierstore";

/// The id of the access key the jobs sign with.
const KEY_ID: &str = "BLACKBOXJOBS";

/// How long the store has, from its start, to say where it listens and that it is ready.
const READY_WITHIN: Duration = Duration::from_secs(60);

/// The running store, stopped when it is dropped.
pub struct Store {
    child: Child,
    /// Where its S3 front listens.
    pub at: SocketAddr,
    /// The access key, as `job-build --credentials-file` reads it: the id, then the secret.
    pub credentials: String,
    /// The driver's curl configuration, which holds the key.
    curl: PathBuf,
}

impl Store {
    /// Starts the store over empty directories below `dir`, and waits until it is ready.
    ///
    /// # Errors
    ///
    /// A line naming what failed, with the store's own output when it did not get ready.
    pub fn start(dir: &Path) -> Result<Store, String> {
        directory(dir, 0o700);
        let (hot, cold) = (dir.join("hot"), dir.join("cold"));
        directory(&hot, 0o700);
        directory(&cold, 0o700);
        let secret = random_hex();
        let credentials = format!("{KEY_ID}\n{secret}\n");
        let access_key = dir.join("access-key");
        put(&access_key, &credentials, 0o600);
        let curl = dir.join("curl");
        put(
            &curl,
            format!("user = \"{KEY_ID}:{secret}\"\naws-sigv4 = \"aws:amz:us-east-1:s3\"\n"),
            0o600,
        );
        let text = |p: &Path| p.display().to_string();
        let config = dir.join("tierstore.toml");
        let values = BTreeMap::from([
            ("address", STORE.to_string()),
            ("bucket", BUCKET.to_owned()),
            ("access_key", text(&access_key)),
            ("hot", text(&hot)),
            ("cold", text(&cold)),
        ]);
        put(&config, render(STORE_CONFIG, &values)?, 0o600);
        let log = dir.join("log");
        let file = File::create(&log).map_err(|e| format!("make {}: {e}", log.display()))?;
        let errors = file
            .try_clone()
            .map_err(|e| format!("{}: {e}", log.display()))?;
        // `ip netns exec` becomes the program, so the child is the store itself.
        let child = Command::new("ip")
            .args(["netns", "exec", NAMESPACE, TIERSTORE, "--config"])
            .arg(&config)
            .stdin(Stdio::null())
            .stdout(file)
            .stderr(errors)
            .spawn()
            .map_err(|e| format!("start {TIERSTORE}: {e}"))?;
        let mut store = Store {
            child,
            at: SocketAddr::from((STORE, 0)),
            credentials,
            curl,
        };
        store.ready(&log)?;
        Ok(store)
    }

    /// Waits for the store's line that names its address, and for its answer that it is ready.
    fn ready(&mut self, log: &Path) -> Result<(), String> {
        let said = || fs::read_to_string(log).unwrap_or_default();
        let mut at = None;
        let waited = watch(|w| {
            w.until(READY_WITHIN, &mut || {
                at = store_listens(&said());
                let Some(at) = at else {
                    return Seen::No("it has not said where it listens".to_owned());
                };
                match http_get(at, "/readyz") {
                    Ok((200, _)) => Seen::Yes,
                    Ok((status, body)) => Seen::No(format!("/readyz: {status} {body}")),
                    Err(why) => Seen::No(why),
                }
            })
        });
        waited
            .within("the store ready", READY_WITHIN)
            .map_err(|why| format!("{why}; it said: {}", said()))?;
        if let Some(at) = at {
            self.at = at;
        }
        Ok(())
    }

    /// The keys the store lists.
    ///
    /// # Errors
    ///
    /// A line, when it does not answer with a whole listing.
    pub fn keys(&self) -> Result<BTreeSet<String>, String> {
        listing(&String::from_utf8_lossy(&self.get("?list-type=2")?))
    }

    /// Every object the store lists, with its bytes.
    ///
    /// # Errors
    ///
    /// A line naming the object that could not be read.
    pub fn objects(&self) -> Result<BTreeMap<String, Vec<u8>>, String> {
        self.keys()?
            .into_iter()
            .map(|key| Ok((key.clone(), self.get(&format!("/{key}"))?)))
            .collect()
    }

    /// The body of a signed `GET` of the bucket's `path`, answered 200.
    fn get(&self, path: &str) -> Result<Vec<u8>, String> {
        let url = format!("http://{}/{BUCKET}{path}", self.at);
        let out = Command::new("curl")
            .args(["--silent", "--show-error", "--fail", "--max-time", "30"])
            .arg("--config")
            .arg(&self.curl)
            .arg(&url)
            .output()
            .map_err(|e| format!("curl {url}: {e}"))?;
        if !out.status.success() {
            return Err(format!(
                "GET {url}: {}: {}",
                out.status,
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
        Ok(out.stdout)
    }
}

impl Drop for Store {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
