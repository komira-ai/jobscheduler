//! One server process as the example starts it: `<bin>/<command> <args>... <more>...`, with an
//! environment of `HOME` and `PATH` alone (and what a case adds), its stdin a pipe the case
//! writes lines to, each reply read as the next line of its stdout. Everything it prints is kept
//! in the setup's record, which `no_secret_in_any_output` reads.

use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::process::{Child, ChildStdin, ChildStdout, Command, ExitStatus, Stdio};
use std::thread::JoinHandle;

use serde_json::{Value, json};

use crate::setup::Setup;

/// A protocol revision no server serves: a request naming it is refused with the revisions the
/// server does serve.
pub const UNSERVED_REVISION: &str = "2099-12-31";

/// The MCP revisions the server serves, newest first, as it names them itself: the `supported` list
/// of its -32022 refusal of a request of [`UNSERVED_REVISION`] (MCP's versioning page, "Protocol
/// Version Negotiation"). The first is the modern revision, the two after it the legacy ones; no
/// source file of the test spells them.
pub fn served_revisions(setup: &Setup) -> Result<[String; 3], String> {
    let mut server = Server::start(setup, &[], &[])?;
    let reply = server.ask(&json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/list",
        "params": {"_meta": {
            "io.modelcontextprotocol/protocolVersion": UNSERVED_REVISION,
            "io.modelcontextprotocol/clientCapabilities": {}
        }}
    }))?;
    let supported: Vec<String> = reply["error"]["data"]["supported"]
        .as_array()
        .map(|list| {
            list.iter()
                .filter_map(|revision| revision.as_str().map(str::to_owned))
                .collect()
        })
        .unwrap_or_default();
    let ended = server.finish()?;
    if !ended.status.success() {
        return Err(format!(
            "the server ended with {}: {}",
            ended.status, ended.stderr
        ));
    }
    <[String; 3]>::try_from(supported)
        .map_err(|_| format!("the server does not name three revisions it serves: {reply}"))
}

/// A running server.
pub struct Server<'a> {
    setup: &'a Setup,
    child: Child,
    stdin: Option<ChildStdin>,
    stdout: BufReader<ChildStdout>,
    stderr: Option<JoinHandle<String>>,
}

/// How a server ended: its exit status and what it wrote to stderr.
pub struct Ended {
    pub status: ExitStatus,
    pub stderr: String,
}

impl<'a> Server<'a> {
    /// The example's server with `more` after its arguments, its environment `HOME`, `PATH` and
    /// `env`.
    pub fn start(
        setup: &'a Setup,
        more: &[&str],
        env: &[(&str, &str)],
    ) -> Result<Server<'a>, String> {
        Server::start_with(setup, &setup.args, more, env)
    }

    /// The example's server with `args` in place of the example's arguments.
    pub fn start_with(
        setup: &'a Setup,
        args: &[String],
        more: &[&str],
        env: &[(&str, &str)],
    ) -> Result<Server<'a>, String> {
        let program = setup.bin.join(&setup.command);
        let mut child = Command::new(&program)
            .args(args)
            .args(more)
            .env_clear()
            .env("HOME", &setup.home)
            .env("PATH", &setup.bin)
            .envs(env.iter().copied())
            .current_dir(&setup.root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| format!("cannot start {}: {e}", program.display()))?;
        let stdin = child.stdin.take();
        let stdout = child.stdout.take().ok_or("the server has no stdout")?;
        let mut stderr = child.stderr.take().ok_or("the server has no stderr")?;
        let stderr = std::thread::spawn(move || {
            let mut text = String::new();
            let _ = stderr.read_to_string(&mut text);
            text
        });
        Ok(Server {
            setup,
            child,
            stdin,
            stdout: BufReader::new(stdout),
            stderr: Some(stderr),
        })
    }

    /// Writes `line` and a newline to the server's stdin.
    pub fn send(&mut self, line: &str) -> Result<(), String> {
        let stdin = self.stdin.as_mut().ok_or("the server's stdin is closed")?;
        stdin
            .write_all(format!("{line}\n").as_bytes())
            .and_then(|()| stdin.flush())
            .map_err(|e| format!("cannot write to the server: {e}"))
    }

    /// The next line the server writes, parsed.
    pub fn read(&mut self) -> Result<Value, String> {
        let mut line = String::new();
        let n = self
            .stdout
            .read_line(&mut line)
            .map_err(|e| format!("cannot read the server's stdout: {e}"))?;
        self.setup.printed.borrow_mut().push(line.clone());
        if n == 0 {
            return Err("the server's stdout ended before a reply".to_owned());
        }
        serde_json::from_str(line.trim_end())
            .map_err(|e| format!("a reply that is not JSON ({e}): {line}"))
    }

    /// Writes `request` and reads the reply to it.
    pub fn ask(&mut self, request: &Value) -> Result<Value, String> {
        self.send(&request.to_string())?;
        self.read()
    }

    /// Opens a session of the newest legacy revision: `initialize`, then
    /// `notifications/initialized`. Returns the reply to `initialize`.
    pub fn initialize(&mut self) -> Result<Value, String> {
        let [_, november, _] = self.setup.revisions()?;
        let reply = self.ask(&json!({
            "jsonrpc": "2.0",
            "id": 0,
            "method": "initialize",
            "params": {
                "protocolVersion": november,
                "capabilities": {},
                "clientInfo": {"name": "js-docs-mcp", "version": "1.0.0"}
            }
        }))?;
        self.send(&json!({"jsonrpc": "2.0", "method": "notifications/initialized"}).to_string())?;
        Ok(reply)
    }

    /// `tools/list`: the names of the tools listed.
    pub fn list(&mut self, id: i64) -> Result<Vec<String>, String> {
        let reply =
            self.ask(&json!({"jsonrpc": "2.0", "id": id, "method": "tools/list", "params": {}}))?;
        reply["result"]["tools"]
            .as_array()
            .ok_or_else(|| format!("tools/list has no tools: {reply}"))?
            .iter()
            .map(|tool| tool["name"].as_str().map(str::to_owned))
            .collect::<Option<Vec<_>>>()
            .ok_or_else(|| format!("a tool listed has no name: {reply}"))
    }

    /// `tools/call` of `name` with `arguments`: the whole reply.
    pub fn call(&mut self, id: i64, name: &str, arguments: Value) -> Result<Value, String> {
        self.ask(&json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": "tools/call",
            "params": {"name": name, "arguments": arguments}
        }))
    }

    /// Closes stdin, reads what is left of stdout, and waits for the server to end.
    pub fn finish(mut self) -> Result<Ended, String> {
        drop(self.stdin.take());
        let mut rest = String::new();
        let _ = self.stdout.read_to_string(&mut rest);
        let status = self
            .child
            .wait()
            .map_err(|e| format!("cannot wait for the server: {e}"))?;
        let stderr = self
            .stderr
            .take()
            .and_then(|reader| reader.join().ok())
            .unwrap_or_default();
        let mut printed = self.setup.printed.borrow_mut();
        printed.push(rest.clone());
        printed.push(stderr.clone());
        drop(printed);
        if !rest.is_empty() {
            return Err(format!("the server printed more than its replies: {rest}"));
        }
        Ok(Ended { status, stderr })
    }
}

impl Drop for Server<'_> {
    /// A case that stopped early leaves no server behind.
    fn drop(&mut self) {
        if self.stderr.is_some() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}
