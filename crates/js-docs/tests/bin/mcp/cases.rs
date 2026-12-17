//! The cases: each starts a server of its own as the example does (`js-mcp serve --call js` with the
//! address and token file of the stand-in job service, and the flags a case adds), talks MCP to it
//! over its stdio, and checks the replies, what the job service was asked, and what the server
//! printed.

use js_proto::v1::{CancelJobRequest, GetJobRequest};
use prost::Message as _;
use serde_json::{Value, json};

use crate::fake::{JOB_ID, MISSING_JOB_ID, Seen, cancel_job_answer, get_job_answer};
use crate::server::Server;
use crate::setup::{Setup, TOKEN, tools_of};

/// A case: `Ok` when it passed, else why it failed.
pub type Case = fn(&Setup) -> Result<(), String>;

/// The cases, in the order `check` runs them.
pub const CASES: &[(&str, Case)] = &[
    (
        "catalog_instructions_are_the_page",
        catalog_instructions_are_the_page,
    ),
    (
        "catalog_is_docs_mcp_catalog_in_call_form",
        catalog_is_docs_mcp_catalog_in_call_form,
    ),
    (
        "tools_list_has_read_tools_only",
        tools_list_has_read_tools_only,
    ),
    (
        "write_tool_listed_with_allow_writes",
        write_tool_listed_with_allow_writes,
    ),
    (
        "call_read_tool_returns_structured_content_equal_to_fake",
        call_read_tool_returns_structured_content_equal_to_fake,
    ),
    (
        "write_tool_refused_without_flag",
        write_tool_refused_without_flag,
    ),
    ("hidden_method_has_no_tool", hidden_method_has_no_tool),
    (
        "refused_call_is_fixed_text_with_no_output",
        refused_call_is_fixed_text_with_no_output,
    ),
    (
        "arguments_off_schema_run_nothing",
        arguments_off_schema_run_nothing,
    ),
    (
        "process_environment_of_child_is_HOME_only",
        process_environment_of_child_is_home_only,
    ),
];

/// The method of the read tool the cases call.
pub const GET_JOB: &str = "jobscheduler.v1.JobService/GetJob";

/// The method of the write tool the cases call.
const CANCEL_JOB: &str = "jobscheduler.v1.JobService/CancelJob";

/// The read tool's name, by the catalog's rule (`<service>_<method>` in snake case).
pub const GET_JOB_TOOL: &str = "job_service_get_job";

/// The write tool's name.
const CANCEL_JOB_TOOL: &str = "job_service_cancel_job";

/// The methods of `JobService` that are `ACCESS_HIDDEN` (crates/js-proto/tests/mcp_access.rs), and
/// the tool names they would have: none is a tool.
const HIDDEN: &[(&str, &str)] = &[
    (
        "jobscheduler.v1.JobService/ClearHostTaint",
        "job_service_clear_host_taint",
    ),
    ("jobscheduler.v1.JobService/GetLogs", "job_service_get_logs"),
    (
        "jobscheduler.v1.JobService/RetireHost",
        "job_service_retire_host",
    ),
    (
        "jobscheduler.v1.JobService/SubmitJob",
        "job_service_submit_job",
    ),
];

/// Credentials put into the server's own environment by
/// `process_environment_of_child_is_HOME_only`, which no command it runs may be given and no output
/// may hold.
const DECOYS: &[(&str, &str)] = &[
    (
        "AWS_SECRET_ACCESS_KEY",
        "decoy-aws-secret-in-the-environment-of-js-mcp",
    ),
    (
        "JS_CLIENT_TOKEN",
        "decoy-client-token-in-the-environment-of-js-mcp",
    ),
];

/// The text of a call `js` exits 3 on (a refusal by the job service), as protomcp words it.
const REFUSED_3: &str = "protomcp: the call was refused (exit status 3): the caller may not make \
                         it, or the server refused it";

/// Catches a catalog whose instructions are not the docs' instructions page: the catalog beside
/// the server holds the page whole, at most 4096 bytes, and `initialize` hands it to the client
/// with the server's name of docs.toml.
fn catalog_instructions_are_the_page(setup: &Setup) -> Result<(), String> {
    let instructions = setup.catalog["instructions"]
        .as_str()
        .ok_or("the catalog has no instructions")?;
    expect_eq(
        "the catalog's instructions",
        instructions,
        setup.instructions.as_str(),
    )?;
    if instructions.len() > 4096 {
        return Err(format!("the instructions are {} bytes", instructions.len()));
    }
    let mut server = Server::start(setup, &[], &[])?;
    let reply = server.initialize()?;
    expect_eq(
        "initialize's instructions",
        &reply["result"]["instructions"],
        &Value::String(setup.instructions.clone()),
    )?;
    expect_eq(
        "initialize's server name",
        &reply["result"]["serverInfo"]["name"],
        &json!("jobscheduler"),
    )?;
    ended_cleanly(server)?;
    expect_seen(setup, &[])
}

/// Catches the server's catalog drifting from the one buildrules' `:docs_mcp` makes from the same
/// docs.toml and descriptor set, and a tool whose command line `js` does not take: the two catalogs
/// are equal but for each tool's `argv`, which is `["call", <method>]` in the server's.
fn catalog_is_docs_mcp_catalog_in_call_form(setup: &Setup) -> Result<(), String> {
    let mut want = setup.docs_mcp_catalog.clone();
    let tools = want["tools"]
        .as_array_mut()
        .ok_or("`:docs_mcp`'s catalog has no tools")?;
    if tools.is_empty() {
        return Err("`:docs_mcp`'s catalog has no tools".to_owned());
    }
    for tool in tools {
        let method = tool["method"].clone();
        let tool = tool
            .as_object_mut()
            .ok_or("a tool of `:docs_mcp`'s catalog is not an object")?;
        tool.insert("argv".to_owned(), json!(["call", method]));
    }
    expect_eq("the server's catalog", &setup.catalog, &want)
}

/// Catches a server that lists a write tool when it was not started with `--allow-writes`: it says
/// so as it starts, and lists exactly the catalog's read tools, in its order, among them
/// `job_service_get_job`.
fn tools_list_has_read_tools_only(setup: &Setup) -> Result<(), String> {
    let reads = setup.names_of("read");
    if !reads.iter().any(|name| name == GET_JOB_TOOL) || setup.names_of("write").is_empty() {
        return Err(format!(
            "the catalog does not have both {GET_JOB_TOOL} and a write tool"
        ));
    }
    let mut server = Server::start(setup, &[], &[])?;
    server.initialize()?;
    expect_eq("the tools listed", &server.list(1)?, &reads)?;
    let stderr = ended_cleanly(server)?;
    expect_start_line(
        &stderr,
        &format!(
            "protomcp: serving jobscheduler: {} of {} tools listed, write tools left out (no --allow-writes)",
            reads.len(),
            setup.tools().len()
        ),
    )?;
    expect_seen(setup, &[])
}

/// Catches `--allow-writes` not serving the catalog's write tools, or a write call not reaching the
/// job service as it was given: it says it serves them as it starts, every tool of the catalog is
/// listed, and `job_service_cancel_job` makes one `CancelJob` of its arguments with the token of
/// the token file and hands back the answer.
fn write_tool_listed_with_allow_writes(setup: &Setup) -> Result<(), String> {
    expect_eq(
        "the tool of CancelJob",
        setup.tool_of(CANCEL_JOB)?.as_str(),
        CANCEL_JOB_TOOL,
    )?;
    let all: Vec<String> = setup
        .tools()
        .into_iter()
        .filter_map(|tool| tool["name"].as_str().map(str::to_owned))
        .collect();
    let mut server = Server::start(setup, &["--allow-writes"], &[])?;
    server.initialize()?;
    expect_eq("the tools listed", &server.list(1)?, &all)?;
    let reply = server.call(2, CANCEL_JOB_TOOL, json!({"jobId": JOB_ID}))?;
    expect_success(&reply, &cancel_job_answer())?;
    let stderr = ended_cleanly(server)?;
    expect_start_line(
        &stderr,
        &format!(
            "protomcp: serving jobscheduler: {0} of {0} tools listed, write tools served (--allow-writes)",
            all.len()
        ),
    )?;
    expect_seen(
        setup,
        &[seen(
            "CancelJob",
            CancelJobRequest {
                job_id: JOB_ID.to_owned(),
            }
            .encode_to_vec(),
        )],
    )
}

/// Catches a read tool whose call does not reach the job service through `js`, or whose answer is
/// not handed back whole: `job_service_get_job` with `{"jobId": ...}` makes one `GetJob` of that job
/// with the token of the token file, and the reply's `structuredContent` and its one text item are
/// the job service's answer in proto3 JSON, with `isError` false.
fn call_read_tool_returns_structured_content_equal_to_fake(setup: &Setup) -> Result<(), String> {
    expect_eq(
        "the tool of GetJob",
        setup.tool_of(GET_JOB)?.as_str(),
        GET_JOB_TOOL,
    )?;
    let mut server = Server::start(setup, &[], &[])?;
    server.initialize()?;
    let reply = server.call(1, GET_JOB_TOOL, json!({"jobId": JOB_ID}))?;
    expect_success(&reply, &get_job_answer())?;
    ended_cleanly(server)?;
    expect_seen(setup, &[get_job_seen(JOB_ID)])
}

/// Catches a write tool called by a server started without `--allow-writes`: the call of
/// `job_service_cancel_job` is the protocol error -32602 naming the flag, and the job service is
/// asked nothing.
fn write_tool_refused_without_flag(setup: &Setup) -> Result<(), String> {
    let mut server = Server::start(setup, &[], &[])?;
    server.initialize()?;
    let reply = server.call(1, CANCEL_JOB_TOOL, json!({"jobId": JOB_ID}))?;
    expect_eq(
        "the reply to a write tool",
        &reply,
        &json!({
            "jsonrpc": "2.0",
            "id": 1,
            "error": {
                "code": -32602,
                "message": format!(
                    "Tool {CANCEL_JOB_TOOL} changes state, and this server was started without --allow-writes"
                )
            }
        }),
    )?;
    ended_cleanly(server)?;
    expect_seen(setup, &[])
}

/// Catches a method classed `ACCESS_HIDDEN` becoming a tool: neither catalog has a tool of any such
/// method or name, a server with `--allow-writes` lists none, and a call of each name is the
/// protocol error -32602 `Unknown tool`, with the job service asked nothing.
fn hidden_method_has_no_tool(setup: &Setup) -> Result<(), String> {
    for catalog in [&setup.catalog, &setup.docs_mcp_catalog] {
        for tool in tools_of(catalog) {
            let method = tool["method"].as_str().unwrap_or_default();
            let name = tool["name"].as_str().unwrap_or_default();
            if HIDDEN.iter().any(|&(m, n)| m == method || n == name) {
                return Err(format!("a catalog has the tool {name} of {method}"));
            }
        }
    }
    let mut server = Server::start(setup, &["--allow-writes"], &[])?;
    server.initialize()?;
    let listed = server.list(1)?;
    if let Some(name) = listed
        .iter()
        .find(|name| HIDDEN.iter().any(|&(_, n)| n == name.as_str()))
    {
        return Err(format!("{name} is listed"));
    }
    for (id, (_, name)) in (2_i64..).zip(HIDDEN) {
        let reply = server.call(id, name, json!({}))?;
        expect_eq(
            &format!("the reply to {name}"),
            &reply,
            &json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": {"code": -32602, "message": format!("Unknown tool: {name}")}
            }),
        )?;
    }
    ended_cleanly(server)?;
    expect_seen(setup, &[])
}

/// Catches a refusal of the job service reaching the agent as anything but protomcp's fixed text:
/// `GetJob` of a job the service does not have is `NOT_FOUND`, which `js` exits 3 on, and the reply
/// is the text of exit 3 alone, with no `structuredContent` and none of `js`'s own output.
fn refused_call_is_fixed_text_with_no_output(setup: &Setup) -> Result<(), String> {
    let mut server = Server::start(setup, &[], &[])?;
    server.initialize()?;
    let reply = server.call(1, GET_JOB_TOOL, json!({"jobId": MISSING_JOB_ID}))?;
    expect_eq(
        "the reply",
        &reply,
        &json!({
            "jsonrpc": "2.0",
            "id": 1,
            "result": {"content": [{"type": "text", "text": REFUSED_3}], "isError": true}
        }),
    )?;
    ended_cleanly(server)?;
    expect_seen(setup, &[get_job_seen(MISSING_JOB_ID)])
}

/// Catches arguments that do not fit the tool's input schema (made from `GetJobRequest`) reaching
/// `js`: `{"jobId": 7}` is a result with `isError` and the one line that names the argument, and
/// the job service is asked nothing.
fn arguments_off_schema_run_nothing(setup: &Setup) -> Result<(), String> {
    let mut server = Server::start(setup, &[], &[])?;
    server.initialize()?;
    let reply = server.call(1, GET_JOB_TOOL, json!({"jobId": 7}))?;
    expect_eq(
        "the reply",
        &reply,
        &json!({
            "jsonrpc": "2.0",
            "id": 1,
            "result": {
                "content": [{"type": "text", "text": "argument jobId: expected string, got number"}],
                "isError": true
            }
        }),
    )?;
    ended_cleanly(server)?;
    expect_seen(setup, &[])
}

/// Catches a setting or credential of the server's own environment reaching the command a call
/// runs: with tokens in the server's environment, the command protomcp runs is given `HOME` alone,
/// the example's `--call-arg`s, the tool's words, `--request -` and `--json`, and the arguments on
/// its stdin; and `js`, run the same way, calls with the token of the token file, never one of the
/// environment.
fn process_environment_of_child_is_home_only(setup: &Setup) -> Result<(), String> {
    // The example's arguments with this program as `--call`, and `environment` its first word.
    let mut args = setup.args.clone();
    let at = args
        .iter()
        .position(|word| word == "--call")
        .ok_or("the example has no --call")?;
    args[at + 1] = setup.this.display().to_string();
    args.insert(at + 2, "--call-arg=environment".to_owned());
    let call_args: Vec<String> = setup
        .args
        .iter()
        .filter_map(|word| word.strip_prefix("--call-arg=").map(str::to_owned))
        .collect();
    let mut want_argv = vec!["environment".to_owned()];
    want_argv.extend(call_args);
    want_argv.extend(
        ["call", GET_JOB, "--request", "-", "--json"]
            .iter()
            .map(|word| (*word).to_owned()),
    );
    let mut server = Server::start_with(setup, &args, &[], DECOYS)?;
    server.initialize()?;
    let reply = server.call(1, GET_JOB_TOOL, json!({"jobId": JOB_ID}))?;
    expect_eq("isError", &reply["result"]["isError"], &json!(false))?;
    expect_eq(
        "what the command was given",
        &reply["result"]["structuredContent"],
        &json!({
            "argv": want_argv,
            "environment": {"HOME": setup.home.display().to_string()},
            "request": {"jobId": JOB_ID}
        }),
    )?;
    ended_cleanly(server)?;
    expect_seen(setup, &[])?;

    let mut server = Server::start(setup, &[], DECOYS)?;
    server.initialize()?;
    let reply = server.call(1, GET_JOB_TOOL, json!({"jobId": JOB_ID}))?;
    expect_success(&reply, &get_job_answer())?;
    ended_cleanly(server)?;
    expect_seen(setup, &[get_job_seen(JOB_ID)])
}

/// Catches a token or a credential printed: no line any server wrote, on stdout or stderr, in
/// every case and session before this, and no byte of either catalog, holds the client token or a
/// credential of the server's environment. Run last, by `check`.
pub fn no_secret_in_any_output(setup: &Setup) -> Result<(), String> {
    let printed = setup.printed.borrow();
    if printed.is_empty() {
        return Err("no server printed anything".to_owned());
    }
    // Each secret by a name for it, so that a failure does not print the secret again.
    let secrets = std::iter::once(("the client token", TOKEN)).chain(DECOYS.iter().copied());
    for (name, secret) in secrets {
        if printed.iter().any(|text| text.contains(secret)) {
            return Err(format!("a server printed {name}"));
        }
        if setup.catalog_text.contains(secret) || setup.docs_mcp_catalog_text.contains(secret) {
            return Err(format!("a catalog holds {name}"));
        }
    }
    Ok(())
}

/// What the job service records for `GetJob` of `job` with the token of the token file.
pub fn get_job_seen(job: &str) -> Seen {
    seen(
        "GetJob",
        GetJobRequest {
            job_id: job.to_owned(),
        }
        .encode_to_vec(),
    )
}

/// What the job service records for a call of `method` with `message` and the token of the token
/// file.
fn seen(method: &'static str, message: Vec<u8>) -> Seen {
    Seen {
        method,
        authorization: Some(format!("Bearer {TOKEN}")),
        message,
    }
}

/// A successful call's reply: one text item that parses to `answer`, `answer` as
/// `structuredContent`, and `isError` false.
fn expect_success(reply: &Value, answer: &Value) -> Result<(), String> {
    let result = &reply["result"];
    let text = result["content"][0]["text"]
        .as_str()
        .ok_or_else(|| format!("the result has no text item: {reply}"))?;
    let parsed: Value = serde_json::from_str(text)
        .map_err(|e| format!("the text item is not JSON ({e}): {text}"))?;
    expect_eq("the text item", &parsed, answer)?;
    expect_eq(
        "the result",
        result,
        &json!({
            "content": [{"type": "text", "text": text}],
            "structuredContent": answer,
            "isError": false
        }),
    )
}

/// The first line the server wrote to stderr, the one it starts with, is `want`.
fn expect_start_line(stderr: &str, want: &str) -> Result<(), String> {
    expect_eq(
        "the line the server started with",
        &stderr.lines().next(),
        &Some(want),
    )
}

/// The server ended with status 0 once its stdin was closed, having printed nothing but its
/// replies; returns its stderr.
pub fn ended_cleanly(server: Server<'_>) -> Result<String, String> {
    let ended = server.finish()?;
    if !ended.status.success() {
        return Err(format!(
            "the server ended with {}: {}",
            ended.status, ended.stderr
        ));
    }
    Ok(ended.stderr)
}

/// The job service was asked exactly `expected` since the last case, in that order.
pub fn expect_seen(setup: &Setup, expected: &[Seen]) -> Result<(), String> {
    expect_eq(
        "what the job service was asked",
        &setup.service.take(),
        &expected.to_vec(),
    )
}

/// `got` is `want`, or an error naming `what` with both.
fn expect_eq<T: PartialEq + std::fmt::Debug + ?Sized>(
    what: &str,
    got: &T,
    want: &T,
) -> Result<(), String> {
    if got == want {
        Ok(())
    } else {
        Err(format!("{what}: got {got:?}, want {want:?}"))
    }
}
