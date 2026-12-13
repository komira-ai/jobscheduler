//! The `toml` blocks of the pages hold only keys the loaders know: the configuration file of
//! `--config` and the pool file of `--agent-pool-config`.
//!
//! **Which pages.** `README.md` and every `.md` file under `docs/` at any depth, but
//! `docs/agents/` (the shared core of `AGENTS.md`, not a page): the page set of `docs/docs.toml`.
//!
//! **Which blocks.** A fenced block whose info string is exactly `toml`. A block with attributes
//! (`toml ignore (a reason)`) is the page's own statement that it is a sketch, and is not read.
//!
//! **What a block is.** The block is parsed as one TOML document; the first rule that fits
//! decides:
//! 1. it is not TOML: skipped (docblocks, which reads every `toml` block, refuses it);
//! 2. it has a top-level key of the configuration file ([`ROOT_KEYS`]: `server`, `client`,
//!    `pool`, `budget`, `machine_provider`, `platform`, `logs`): a configuration file;
//! 3. it has both a `name` and a `class` at the top: a pool file;
//! 4. anything else (a `Cargo.toml` fragment, the file of another program, the fragment of a
//!    table): skipped.
//!
//! **What is checked.** A configuration file is walked table by table with the key sets the
//! loader refuses an unknown field with (`ROOT_KEYS`, `SERVER_KEYS`, ... in this module's
//! parent and its children), nested tables, arrays of tables (`[[pool]]`) and the tables of a
//! table (`[pool.agent.x86_64]`) as the loader reads them; a refusal reads as the loader's own
//! (`pool.max_instancs: unknown field; known: ...`), with the page and the line of the key. A
//! `[[pool]]` that has a `kind` is a joined pool and is read with the joined pool's keys, as the
//! loader reads it. The tables whose keys another crate owns are not walked: a provider's own
//! table (`[pool.provider]`, `[[machine_provider]]`), and the tables of per-OS numbers of the
//! server. A pool file is read by [`agent_pool::parse`], whose structures refuse an unknown
//! field; only that refusal is reported here, since whether a file loads is the loader's own
//! tests' business.

use std::path::{Path, PathBuf};

use super::budget::TOTAL_KEYS;
use super::clients::CLIENT_KEYS;
use super::joined::{KEYS as JOINED_KEYS, SHAPE_KEYS};
use super::limits::KEYS as LIMIT_KEYS;
use super::logs::LOGS_KEYS;
use super::pins::ARTIFACT_KEYS;
use super::platform::PLATFORM_KEYS;
use super::server::SERVER_KEYS;
use super::{POOL_KEYS, ROOT_KEYS, TAILSCALE_KEYS};
use crate::agent_pool;

/// The keys of one kind of table, and the tables inside it that are walked.
struct Spec {
    keys: &'static [&'static str],
    children: &'static [(&'static str, Child)],
}

/// How the value of a key that holds tables is walked.
enum Child {
    /// A table, or an array of tables, each read with the spec.
    Table(&'static Spec),
    /// A table whose every value is a table read with the spec (`[pool.agent.x86_64]`).
    Each(&'static Spec),
    /// A table, or an array of tables, each a joined pool when it has a `kind` and an elastic
    /// pool when it has none.
    Pool,
}

static ARTIFACT: Spec = Spec {
    keys: ARTIFACT_KEYS,
    children: &[],
};

static NETWORK: Spec = Spec {
    keys: TAILSCALE_KEYS,
    children: &[("binary", Child::Table(&ARTIFACT))],
};

static LIMITS: Spec = Spec {
    keys: LIMIT_KEYS,
    children: &[],
};

static TOTALS: Spec = Spec {
    keys: TOTAL_KEYS,
    children: &[],
};

static SHAPE: Spec = Spec {
    keys: SHAPE_KEYS,
    children: &[],
};

static JOINED: Spec = Spec {
    keys: JOINED_KEYS,
    children: &[("shape", Child::Table(&SHAPE))],
};

static POOL: Spec = Spec {
    keys: POOL_KEYS,
    children: &[
        ("network", Child::Table(&NETWORK)),
        ("agent", Child::Each(&ARTIFACT)),
        ("provider_limits", Child::Each(&LIMITS)),
    ],
};

static SERVER: Spec = Spec {
    keys: SERVER_KEYS,
    children: &[],
};

static CLIENT: Spec = Spec {
    keys: CLIENT_KEYS,
    children: &[],
};

static PLATFORM: Spec = Spec {
    keys: PLATFORM_KEYS,
    children: &[],
};

static LOGS: Spec = Spec {
    keys: LOGS_KEYS,
    children: &[],
};

static ROOT: Spec = Spec {
    keys: ROOT_KEYS,
    children: &[
        ("server", Child::Table(&SERVER)),
        ("client", Child::Table(&CLIENT)),
        ("pool", Child::Pool),
        ("budget", Child::Each(&TOTALS)),
        ("platform", Child::Table(&PLATFORM)),
        ("logs", Child::Table(&LOGS)),
    ],
};

/// A key a table does not know.
struct Unknown {
    /// The key, as the table spells it.
    key: String,
    /// The key with the tables that lead to it, as the loader names it.
    path: String,
    /// The keys the table knows.
    known: String,
}

/// The tables a value holds: itself when it is one, the tables among its items when it is an
/// array, and none otherwise.
fn tables_of(value: &toml::Value) -> Vec<&toml::Table> {
    match value {
        toml::Value::Table(table) => vec![table],
        toml::Value::Array(items) => items.iter().filter_map(toml::Value::as_table).collect(),
        _ => Vec::new(),
    }
}

/// Collects into `found` every key of `table` that `spec` does not know, and walks the tables
/// of the keys it does; `head` is the path of `table`, ending in `.` unless it is the root.
fn walk(table: &toml::Table, spec: &Spec, head: &str, found: &mut Vec<Unknown>) {
    for (key, value) in table {
        if !spec.keys.contains(&key.as_str()) {
            found.push(Unknown {
                key: key.clone(),
                path: format!("{head}{key}"),
                known: spec.keys.join(", "),
            });
            continue;
        }
        let Some((_, child)) = spec.children.iter().find(|(name, _)| *name == key.as_str()) else {
            continue;
        };
        for inner in tables_of(value) {
            match child {
                Child::Table(spec) => walk(inner, spec, &format!("{head}{key}."), found),
                Child::Each(spec) => {
                    for (name, entry) in inner {
                        for entry in tables_of(entry) {
                            walk(entry, spec, &format!("{head}{key}.{name}."), found);
                        }
                    }
                }
                Child::Pool => {
                    let spec = match inner.contains_key("kind") {
                        true => &JOINED,
                        false => &POOL,
                    };
                    walk(inner, spec, &format!("{head}{key}."), found);
                }
            }
        }
    }
}

/// What a `toml` block is.
#[derive(Debug, PartialEq)]
enum Kind {
    /// A configuration file of `--config`.
    Server,
    /// A pool file of `--agent-pool-config`.
    Pool,
    /// Neither.
    Other,
}

/// What `table` is, by the rules of the module's documentation.
fn classify(table: &toml::Table) -> Kind {
    if ROOT_KEYS.iter().any(|key| table.contains_key(*key)) {
        Kind::Server
    } else if table.contains_key("name") && table.contains_key("class") {
        Kind::Pool
    } else {
        Kind::Other
    }
}

/// A fenced block of a page.
struct Block {
    /// The line of the opening fence, from 1.
    line: usize,
    /// The info string of the opening fence: its language and attributes.
    info: String,
    /// The lines between the fences.
    body: Vec<String>,
}

impl Block {
    /// The line of the page where the block spells `key`: the first line that starts with it
    /// (as a key, `key = 1`, or as the table `[key]` or `[[key]]`), else the first that holds it
    /// (the key of an inline table, a table `[pool.key]`); the block's first line when none
    /// does.
    fn line_of(&self, key: &str) -> usize {
        let starts = self.body.iter().position(|line| first_word(line) == key);
        let holds = || self.body.iter().position(|line| line.contains(key));
        self.line + 1 + starts.or_else(holds).unwrap_or(0)
    }
}

/// The first word of a line of a block: its key, or the first name of its table header.
fn first_word(line: &str) -> &str {
    let line = line.trim_start().trim_start_matches('[');
    line.split([' ', '\t', '=', ']', '.']).next().unwrap_or("")
}

/// The fenced blocks of `text`: from a line that starts (after its indentation) with three
/// backticks to the next such line. A block that is not closed is left out.
fn blocks(text: &str) -> Vec<Block> {
    let mut found = Vec::new();
    let mut open: Option<Block> = None;
    for (index, line) in text.lines().enumerate() {
        let Some(info) = line.trim_start().strip_prefix("```") else {
            if let Some(block) = open.as_mut() {
                block.body.push(line.to_owned());
            }
            continue;
        };
        match open.take() {
            Some(block) => found.push(block),
            None => {
                open = Some(Block {
                    line: index + 1,
                    info: info.trim().to_owned(),
                    body: Vec::new(),
                });
            }
        }
    }
    found
}

/// How many blocks of each kind a page, or all the pages, hold.
#[derive(Debug, Default, PartialEq)]
struct Tally {
    /// Configuration files.
    server: usize,
    /// Pool files.
    pool: usize,
    /// Blocks that are neither, or are not TOML.
    skipped: usize,
}

/// The tally of the `toml` blocks of the page `file` (its path from the repository root) whose
/// text is `text`, and what is wrong with their keys, each as `file:line: key: reason`.
fn check_page(file: &str, text: &str) -> (Tally, Vec<String>) {
    let mut tally = Tally::default();
    let mut failures = Vec::new();
    for block in blocks(text).iter().filter(|block| block.info == "toml") {
        let body = block.body.join("\n");
        let Ok(table) = body.parse::<toml::Table>() else {
            tally.skipped += 1;
            continue;
        };
        match classify(&table) {
            Kind::Server => {
                tally.server += 1;
                let mut unknown = Vec::new();
                walk(&table, &ROOT, "", &mut unknown);
                let mut found: Vec<(usize, String)> = Vec::new();
                for Unknown { key, path, known } in unknown {
                    let line = block.line_of(&key);
                    found.push((
                        line,
                        format!("{file}:{line}: {path}: unknown field; known: {known}"),
                    ));
                }
                found.sort();
                failures.extend(found.into_iter().map(|(_, failure)| failure));
            }
            Kind::Pool => {
                tally.pool += 1;
                if let Err(message) = agent_pool::parse(&body)
                    && let Some((_, rest)) = message.split_once("unknown field `")
                {
                    let key = rest.split('`').next().unwrap_or_default();
                    let line = block.line_of(key);
                    failures.push(format!(
                        "{file}:{line}: {key}: unknown field of a pool file"
                    ));
                }
            }
            Kind::Other => tally.skipped += 1,
        }
    }
    (tally, failures)
}

/// The pages under `root`: `README.md` and the `.md` files under `docs/` but those under
/// `docs/agents/`, in path order.
fn pages(root: &Path) -> Vec<PathBuf> {
    let mut found = vec![root.join("README.md")];
    let agents = root.join("docs").join("agents");
    let mut dirs = vec![root.join("docs")];
    while let Some(dir) = dirs.pop() {
        for entry in std::fs::read_dir(&dir)
            .expect("a directory of pages")
            .flatten()
        {
            let path = entry.path();
            if path == agents {
                continue;
            }
            if path.is_dir() {
                dirs.push(path);
            } else if path.extension().is_some_and(|extension| extension == "md") {
                found.push(path);
            }
        }
    }
    found.sort();
    found
}

/// Asserts that every `toml` block of the pages that is a configuration file or a pool file
/// holds only keys the loaders know; on a failure it lists each as `file:line: key: reason`.
/// The guards: the pages hold at least 8 configuration files and 2 pool files among their bare
/// `toml` blocks. The numbers are about half of what this scan counted on the pages when it was
/// written (16 and 4: the design page of the configuration, the pool and client examples of the
/// gateway's, the state database's and the install page's), and the pages that other tests read
/// by heading and index (`config_migration`, `config_logs`, `config_support`) keep that many
/// as bare `toml`. An empty scan, or a scan that classifies nothing, cannot pass.
#[test]
fn the_toml_blocks_of_the_pages_hold_only_keys_the_loaders_know() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut total = Tally::default();
    let mut failures = Vec::new();
    for path in pages(&root) {
        let text = std::fs::read_to_string(&path).expect("a page reads");
        let name = path
            .strip_prefix(&root)
            .unwrap_or(&path)
            .display()
            .to_string();
        let (tally, mut found) = check_page(&name, &text);
        total.server += tally.server;
        total.pool += tally.pool;
        total.skipped += tally.skipped;
        failures.append(&mut found);
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
    assert!(total.server >= 8, "{total:?}");
    assert!(total.pool >= 2, "{total:?}");
}

/// Asserts which pages the scan reads: the front page and the pages under `docs/` at any
/// depth, not those of `docs/agents/`, not a file that is not `.md`, in path order; on the
/// repository's own pages the front page and a page of each kind of directory.
#[test]
fn the_pages_are_the_front_page_and_the_docs_but_those_of_agents() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let found = pages(&root);
    let named = |name: &str| found.contains(&root.join(name));
    assert!(named("README.md"));
    assert!(named("docs/design/configuration.md"));
    assert!(named("docs/runbooks/first-live-launch.md"));
    assert!(!named("docs/agents/shared-core.md"));
    assert!(
        found
            .iter()
            .all(|path| !path.starts_with(root.join("docs/agents")))
    );
    assert!(
        found
            .iter()
            .all(|path| path.extension().is_some_and(|ext| ext == "md"))
    );
    assert!(found.is_sorted());
}

/// The text of a page that holds `blocks`, each a body between `toml` fences.
fn page(blocks: &[&str]) -> String {
    let mut text = "# Page\n\n".to_owned();
    for block in blocks {
        text.push_str(&format!("```toml\n{block}```\n\n"));
    }
    text
}

/// The loader's reason for a key a table with the keys `known` does not know.
fn unknown(path: &str, known: &[&str]) -> String {
    format!("{path}: unknown field; known: {}", known.join(", "))
}

/// Asserts that a configuration file with an unknown key at the top, inside `[server]`, inside a
/// `[[client]]` and inside `[logs]` fails naming the page, the line of the key and the loader's
/// own reason, and that the same keys spelt right pass.
#[test]
fn an_unknown_key_of_a_server_file_is_named_with_its_page_and_line() {
    let top = page(&["[server]\nlisten = \"127.0.0.1:7300\"\n\n[bogus]\nx = 1\n"]);
    let (tally, failures) = check_page("docs/a.md", &top);
    assert_eq!(
        tally,
        Tally {
            server: 1,
            pool: 0,
            skipped: 0
        }
    );
    assert_eq!(
        failures,
        [format!("docs/a.md:7: {}", unknown("bogus", ROOT_KEYS))]
    );
    let server = page(&["[server]\nlisten = \"127.0.0.1:7300\"\nlistn = \"b\"\n"]);
    assert_eq!(
        check_page("docs/b.md", &server).1,
        [format!(
            "docs/b.md:6: {}",
            unknown("server.listn", SERVER_KEYS)
        )]
    );
    let client = page(&["[[client]]\nname = \"a\"\n\n[[client]]\nname = \"b\"\ntoken = \"c\"\n"]);
    assert_eq!(
        check_page("docs/c.md", &client).1,
        [format!(
            "docs/c.md:9: {}",
            unknown("client.token", CLIENT_KEYS)
        )]
    );
    let logs = page(&["[logs]\nsink = \"none\"\nsinks = 1\n"]);
    assert_eq!(
        check_page("docs/d.md", &logs).1,
        [format!("docs/d.md:6: {}", unknown("logs.sinks", LOGS_KEYS))]
    );
    let right = page(&[
        "[server]\nlisten = \"127.0.0.1:7300\"\ntick = \"5s\"\n\n[[client]]\nname = \"a\"\n\n[logs]\nsink = \"none\"\n",
    ]);
    assert_eq!(check_page("docs/e.md", &right).1, Vec::<String>::new());
}

/// Asserts that an unknown key of a pool table of a configuration file is named: inside a
/// `[[pool]]` that launches, inside its `[pool.network]`, `[pool.network.binary]`,
/// `[pool.agent.<arch>]` and `[pool.provider_limits.<provider>]` tables (tables of tables), inside
/// a joined pool (a `kind`) and its `[pool.shape]`; that a pool's own `[pool.provider]` table, a
/// budget table, a platform and a key of the tables that another crate reads are not walked or
/// are; and the key of an inline table is found on its line.
#[test]
fn an_unknown_key_of_a_pool_table_is_named_with_its_page_and_line() {
    let pool = page(&[concat!(
        "[[pool]]\nname = \"a\"\nmax_instancs = 3\n\n",
        "[pool.provider]\nkind = \"x\"\nanything = 1\n\n",
        "[pool.network]\nkind = \"tailscale\"\ntagg = \"t\"\n\n",
        "[pool.network.binary]\nurl = \"u\"\nsha = \"s\"\n\n",
        "[pool.agent.x86_64]\nurl = \"u\"\nhash = \"h\"\n\n",
        "[pool.provider_limits.aws]\nmax_machine = 1\n",
    )]);
    assert_eq!(
        check_page("docs/a.md", &pool).1,
        [
            format!("docs/a.md:6: {}", unknown("pool.max_instancs", POOL_KEYS)),
            format!(
                "docs/a.md:14: {}",
                unknown("pool.network.tagg", TAILSCALE_KEYS)
            ),
            format!(
                "docs/a.md:18: {}",
                unknown("pool.network.binary.sha", ARTIFACT_KEYS)
            ),
            format!(
                "docs/a.md:22: {}",
                unknown("pool.agent.x86_64.hash", ARTIFACT_KEYS)
            ),
            format!(
                "docs/a.md:25: {}",
                unknown("pool.provider_limits.aws.max_machine", LIMIT_KEYS)
            ),
        ]
    );
    let joined = page(&[concat!(
        "[[pool]]\nkind = \"joined\"\nname = \"j\"\nmax_instances = 1\n\n",
        "[pool.shape]\ncpu_millis = 1\nmemory = 2\n",
    )]);
    assert_eq!(
        check_page("docs/b.md", &joined).1,
        [
            format!(
                "docs/b.md:7: {}",
                unknown("pool.max_instances", JOINED_KEYS)
            ),
            format!("docs/b.md:11: {}", unknown("pool.shape.memory", SHAPE_KEYS)),
        ]
    );
    let inline = page(&["[[pool]]\nname = \"a\"\nnetwork = { kind = \"default\", tagg = 1 }\n"]);
    assert_eq!(
        check_page("docs/c.md", &inline).1,
        [format!(
            "docs/c.md:6: {}",
            unknown("pool.network.tagg", TAILSCALE_KEYS)
        )]
    );
    let others = page(&[concat!(
        "[budget.aws]\nmax_spend_per_day_total = \"1.00\"\nmax_spend = \"2\"\n\n",
        "[[platform]]\nname = \"p\"\nkind = \"k\"\nmachine_provider = []\n\n",
        "[[machine_provider]]\nname = \"m\"\nkind = \"aws\"\nregion = \"anywhere\"\n",
    )]);
    assert_eq!(
        check_page("docs/d.md", &others).1,
        [
            format!(
                "docs/d.md:6: {}",
                unknown("budget.aws.max_spend", TOTAL_KEYS)
            ),
            format!(
                "docs/d.md:11: {}",
                unknown("platform.machine_provider", PLATFORM_KEYS)
            ),
        ]
    );
}

/// Asserts that a pool file with an unknown key at the top and one inside `[shape]` fails naming
/// the key and its line, that a file that is wrong in another way (a missing field) is not
/// reported here, and that the right file passes.
#[test]
fn an_unknown_key_of_a_pool_file_is_named_with_its_page_and_line() {
    let top = page(&[concat!(
        "name = \"gpu\"\nclass = \"whole-node\"\nmax_machines = 2\nbogus = 1\n\n",
        "[shape]\ncpu_millis = 1\nmemory_bytes = 1\n",
    )]);
    let (tally, failures) = check_page("docs/a.md", &top);
    assert_eq!(
        tally,
        Tally {
            server: 0,
            pool: 1,
            skipped: 0
        }
    );
    assert_eq!(
        failures,
        ["docs/a.md:7: bogus: unknown field of a pool file"]
    );
    let shape = page(&[concat!(
        "name = \"gpu\"\nclass = \"whole-node\"\nmax_machines = 2\n\n",
        "[shape]\ncpu_millis = 1\nmemory_bytes = 1\ncores = 3\n",
    )]);
    assert_eq!(
        check_page("docs/b.md", &shape).1,
        ["docs/b.md:11: cores: unknown field of a pool file"]
    );
    let incomplete = page(&["name = \"gpu\"\nclass = \"whole-node\"\n"]);
    assert_eq!(check_page("docs/c.md", &incomplete).1, Vec::<String>::new());
    let right = page(&[concat!(
        "name = \"gpu\"\nclass = \"whole-node\"\nmax_machines = 2\n\n",
        "[shape]\ncpu_millis = 1000\nmemory_bytes = 1073741824\n",
    )]);
    assert_eq!(check_page("docs/d.md", &right).1, Vec::<String>::new());
}

/// Asserts which blocks are read and how they are classified: a bare `toml` block is a
/// configuration file (a root key), a pool file (a `name` and a `class`) or neither (a
/// `Cargo.toml` fragment, a block with only a `name`); a block that is not TOML is skipped; a
/// block with attributes, another language and a block that never closes are not read as a
/// `toml` block, and an indented fence (a block in a list item) is; a value that holds no table where the loader reads one is left
/// to the loader.
#[test]
fn the_blocks_are_classified_by_their_top_level_keys() {
    let text = [
        "# Page",
        "```toml",
        "[server]",
        "bogus = 1",
        "```",
        "```toml ignore (a sketch with an unknown key)",
        "[server]",
        "bogus = 1",
        "```",
        "```json",
        "{ \"server\": 1 }",
        "```",
        "  ```toml",
        "  name = \"a\"",
        "  class = \"b\"",
        "  ```",
        "```toml",
        "[dependencies]",
        "js-types = \"1\"",
        "```",
        "```toml",
        "name = \"only a name\"",
        "```",
        "```toml",
        "this is not toml",
        "```",
        "```toml",
        "server = 1",
        "pool = [1]",
        "budget = { aws = 1 }",
        "```",
        "```toml",
        "[server]",
        "bogus = 1",
        "",
    ]
    .join("\n");
    let (tally, failures) = check_page("docs/a.md", &text);
    assert_eq!(
        tally,
        Tally {
            server: 2,
            pool: 1,
            skipped: 3
        }
    );
    assert_eq!(
        failures,
        [format!(
            "docs/a.md:4: {}",
            unknown("server.bogus", SERVER_KEYS)
        )]
    );
    assert_eq!(classify(&toml::Table::new()), Kind::Other);
}
