//! What every case shares: the flags of `check`, the server of the `.mcp.json` example copied with
//! its catalog into a directory of its own beside `js`, the example's arguments with the address
//! and token file of the stand-in job service in place of its own, the token file, and the record of
//! everything a server printed.

use std::cell::{OnceCell, RefCell};
use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fs;
use std::os::unix::fs::{PermissionsExt as _, symlink};
use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::fake::Fake;
use crate::server::served_revisions;

/// The client token of the test: what the token file holds, the one bearer token the job service
/// may see, and a text no output may hold.
pub const TOKEN: &str = "js-mcp-client-token-of-the-test-0123456789";

/// The word of the example's arguments that hands `js` the job service's address.
const SERVER_ARG: &str = "--call-arg=--server=";

/// The word of the example's arguments that hands `js` the client token file.
const TOKEN_FILE_ARG: &str = "--call-arg=--token-file=";

/// The flags of `check`.
pub struct Flags {
    /// `--mcp-json`: the `.mcp.json` example of the docs.
    pub mcp_json: PathBuf,
    /// `--instructions`: the instructions page `[api.mcp]` of docs.toml names.
    pub instructions: PathBuf,
    /// `--catalog`: the server's catalog, which the test puts beside the server.
    pub catalog: PathBuf,
    /// `--docs-mcp-catalog`: the catalog buildrules' `:docs_mcp` wrote.
    pub docs_mcp_catalog: PathBuf,
    /// `--program NAME=PATH`, each: the file a name of the example stands for.
    pub programs: BTreeMap<String, PathBuf>,
}

impl Flags {
    /// The flags, from the arguments after `check`.
    pub fn parse(args: &[OsString]) -> Result<Flags, String> {
        let mut mcp_json = None;
        let mut instructions = None;
        let mut catalog = None;
        let mut docs_mcp_catalog = None;
        let mut programs = BTreeMap::new();
        let mut words = args.iter();
        while let Some(flag) = words.next() {
            let flag = flag.to_string_lossy();
            let value = words
                .next()
                .ok_or_else(|| format!("{flag} takes a value"))?;
            match flag.as_ref() {
                "--mcp-json" if mcp_json.is_none() => mcp_json = Some(PathBuf::from(value)),
                "--instructions" if instructions.is_none() => {
                    instructions = Some(PathBuf::from(value));
                }
                "--catalog" if catalog.is_none() => catalog = Some(PathBuf::from(value)),
                "--docs-mcp-catalog" if docs_mcp_catalog.is_none() => {
                    docs_mcp_catalog = Some(PathBuf::from(value));
                }
                "--program" => {
                    let value = value.to_string_lossy();
                    let (name, path) = value
                        .split_once('=')
                        .filter(|(name, path)| !name.is_empty() && !path.is_empty())
                        .ok_or_else(|| format!("--program {value}: not NAME=PATH"))?;
                    if programs
                        .insert(name.to_owned(), PathBuf::from(path))
                        .is_some()
                    {
                        return Err(format!("--program {name} is given twice"));
                    }
                }
                _ => return Err(format!("{flag}: an unknown flag, or one given twice")),
            }
        }
        Ok(Flags {
            mcp_json: mcp_json.ok_or("--mcp-json is missing")?,
            instructions: instructions.ok_or("--instructions is missing")?,
            catalog: catalog.ok_or("--catalog is missing")?,
            docs_mcp_catalog: docs_mcp_catalog.ok_or("--docs-mcp-catalog is missing")?,
            programs,
        })
    }
}

/// Everything a case starts a server with, and what the servers printed.
pub struct Setup {
    /// The directory of the test, under the system's temporary directory; removed on drop.
    pub root: PathBuf,
    /// The PATH of every server: the server and its catalog under the example's name, and `js`.
    pub bin: PathBuf,
    /// The HOME of every server, an empty directory of its own.
    pub home: PathBuf,
    /// The example's `command`, the file name of the server in `bin`.
    pub command: String,
    /// The example's `args`, with the stand-in job service's address and the token file in place of
    /// the example's own.
    pub args: Vec<String>,
    /// This program, the command a case runs in place of `js` to see what protomcp gives it.
    pub this: PathBuf,
    /// The server's catalog (`--catalog`), as the test put it beside the server, parsed.
    pub catalog: Value,
    /// The catalog's bytes, as text.
    pub catalog_text: String,
    /// `:docs_mcp`'s catalog, parsed.
    pub docs_mcp_catalog: Value,
    /// `:docs_mcp`'s catalog's bytes, as text.
    pub docs_mcp_catalog_text: String,
    /// The instructions page, as text.
    pub instructions: String,
    /// The stand-in job service the arguments point `js` at.
    pub service: Fake,
    /// Everything every server printed, on stdout and stderr, in the order the cases ran.
    pub printed: RefCell<Vec<String>>,
    /// The MCP revisions the server serves, newest first, once a server was asked.
    revisions: OnceCell<[String; 3]>,
}

impl Setup {
    /// Reads the example, copies the server and its catalog, starts the job service and writes the
    /// token file.
    pub fn new(flags: &Flags) -> Result<Setup, String> {
        let example = read_text(&flags.mcp_json)?;
        let (command, example_args) = server_of(&example)?;
        let call = call_of(&example_args)?;
        let program = |name: &str| -> Result<PathBuf, String> {
            let path = flags.programs.get(name).ok_or_else(|| {
                format!("the example names {name}, and no --program {name}=PATH is given")
            })?;
            fs::canonicalize(path).map_err(|e| format!("{}: {e}", path.display()))
        };
        let server = program(&command)?;
        let js = program(&call)?;
        let this = std::env::current_exe()
            .and_then(fs::canonicalize)
            .map_err(|e| format!("the path of this program: {e}"))?;

        // Named by this process's id, which no live process shares: a directory of that name is
        // the leftover of an ended run with the same id, removed before it is made again. Setup's
        // drop removes it at the end of the run.
        let root = std::env::temp_dir().join(format!("js-docs-mcp-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        make_dir(&root, 0o700)?;
        let bin = root.join("bin");
        make_dir(&bin, 0o755)?;
        // The server and its catalog side by side under the example's name: protomcp started
        // with no --catalog reads `<its own path>.catalog.json`. The catalog is a flag of its own,
        // not the file beside the server's given path, which a build action does not have.
        let catalog_from = flags.catalog.clone();
        let catalog_text = read_text(&catalog_from)?;
        let catalog = parse(&catalog_from, &catalog_text)?;
        copy(&server, &bin.join(&command), 0o755)?;
        copy(
            &catalog_from,
            &bin.join(format!("{command}.catalog.json")),
            0o644,
        )?;
        symlink(&js, bin.join(&call)).map_err(|e| format!("a link to {}: {e}", js.display()))?;
        let docs_mcp_catalog_text = read_text(&flags.docs_mcp_catalog)?;
        let docs_mcp_catalog = parse(&flags.docs_mcp_catalog, &docs_mcp_catalog_text)?;

        let service = Fake::start()?;
        let token = root.join("client-token");
        write(&token, TOKEN.as_bytes(), 0o600)?;
        let home = root.join("home");
        make_dir(&home, 0o700)?;
        let args = with_service(&example_args, &service.url(), &token)?;

        Ok(Setup {
            root,
            bin,
            home,
            command,
            args,
            this,
            catalog,
            catalog_text,
            docs_mcp_catalog,
            docs_mcp_catalog_text,
            instructions: read_text(&flags.instructions)?,
            service,
            printed: RefCell::new(Vec::new()),
            revisions: OnceCell::new(),
        })
    }

    /// The MCP revisions the server serves, newest first ([`served_revisions`]), asked of a server
    /// of their own the first time.
    pub fn revisions(&self) -> Result<[String; 3], String> {
        if let Some(revisions) = self.revisions.get() {
            return Ok(revisions.clone());
        }
        let revisions = served_revisions(self)?;
        Ok(self.revisions.get_or_init(|| revisions).clone())
    }

    /// The catalog's tools.
    pub fn tools(&self) -> Vec<&Value> {
        tools_of(&self.catalog)
    }

    /// The names of the catalog's tools of `access` (`read` or `write`), in the catalog's order.
    pub fn names_of(&self, access: &str) -> Vec<String> {
        self.tools()
            .into_iter()
            .filter(|tool| tool["access"] == access)
            .filter_map(|tool| tool["name"].as_str().map(str::to_owned))
            .collect()
    }

    /// The name of the catalog's tool of the method `method` (`<package>.<Service>/<Method>`).
    pub fn tool_of(&self, method: &str) -> Result<String, String> {
        self.tools()
            .into_iter()
            .find(|tool| tool["method"] == method)
            .and_then(|tool| tool["name"].as_str().map(str::to_owned))
            .ok_or_else(|| format!("the catalog has no tool of {method}"))
    }
}

/// The tools of `catalog`, empty when it has none.
pub fn tools_of(catalog: &Value) -> Vec<&Value> {
    catalog["tools"]
        .as_array()
        .map(|tools| tools.iter().collect())
        .unwrap_or_default()
}

/// The `command` and `args` of the example's one server, which names nothing else: no `env`, so
/// no setting reaches the server or `js` through the environment.
fn server_of(example: &str) -> Result<(String, Vec<String>), String> {
    let value: Value =
        serde_json::from_str(example).map_err(|e| format!("the example is not JSON: {e}"))?;
    let servers = value["mcpServers"]
        .as_object()
        .ok_or("the example has no object mcpServers")?;
    if servers.len() != 1 {
        return Err(format!(
            "the example names {} servers, not one",
            servers.len()
        ));
    }
    let server = servers
        .values()
        .next()
        .and_then(Value::as_object)
        .ok_or("the example's server is not an object")?;
    for (key, value) in server {
        match key.as_str() {
            "command" | "args" => {}
            "type" if value == "stdio" => {}
            _ => return Err(format!("the example's server has the key {key}: {value}")),
        }
    }
    let command = server
        .get("command")
        .and_then(Value::as_str)
        .ok_or("the example's server has no command")?
        .to_owned();
    let args = server
        .get("args")
        .and_then(Value::as_array)
        .ok_or("the example's server has no args")?
        .iter()
        .map(|word| word.as_str().map(str::to_owned))
        .collect::<Option<Vec<_>>>()
        .ok_or("an argument of the example is not a string")?;
    Ok((command, args))
}

/// The command line `--call` names in the example's arguments.
fn call_of(args: &[String]) -> Result<String, String> {
    args.iter()
        .position(|word| word == "--call")
        .and_then(|at| args.get(at + 1))
        .cloned()
        .ok_or_else(|| "the example's server is given no --call".to_owned())
}

/// The example's arguments with `url` and `token` in place of the address and the token file it
/// gives `js`: each is one word of the example, `--call-arg=--server=<address>` and
/// `--call-arg=--token-file=<file>`, and there must be exactly one of each.
fn with_service(args: &[String], url: &str, token: &Path) -> Result<Vec<String>, String> {
    let mut out = args.to_vec();
    for (prefix, value) in [
        (SERVER_ARG, url.to_owned()),
        (TOKEN_FILE_ARG, token.display().to_string()),
    ] {
        let at: Vec<usize> = (0..out.len())
            .filter(|&i| out[i].starts_with(prefix))
            .collect();
        let [at] = at.as_slice() else {
            return Err(format!(
                "the example has {} words {prefix}<value>, not one",
                at.len()
            ));
        };
        out[*at] = format!("{prefix}{value}");
    }
    Ok(out)
}

impl Drop for Setup {
    fn drop(&mut self) {
        // A directory that cannot be removed is left behind; the next run of the same id removes it.
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn parse(path: &Path, text: &str) -> Result<Value, String> {
    serde_json::from_str(text).map_err(|e| format!("{}: not JSON: {e}", path.display()))
}

fn read_text(path: &Path) -> Result<String, String> {
    fs::read_to_string(path).map_err(|e| format!("cannot read {}: {e}", path.display()))
}

fn make_dir(path: &Path, mode: u32) -> Result<(), String> {
    fs::create_dir(path).map_err(|e| format!("cannot make {}: {e}", path.display()))?;
    set_mode(path, mode)
}

fn write(path: &Path, bytes: &[u8], mode: u32) -> Result<(), String> {
    fs::write(path, bytes).map_err(|e| format!("cannot write {}: {e}", path.display()))?;
    set_mode(path, mode)
}

fn copy(from: &Path, to: &Path, mode: u32) -> Result<(), String> {
    fs::copy(from, to)
        .map_err(|e| format!("cannot copy {} to {}: {e}", from.display(), to.display()))?;
    set_mode(to, mode)
}

fn set_mode(path: &Path, mode: u32) -> Result<(), String> {
    fs::set_permissions(path, fs::Permissions::from_mode(mode))
        .map_err(|e| format!("cannot set the mode of {}: {e}", path.display()))
}
