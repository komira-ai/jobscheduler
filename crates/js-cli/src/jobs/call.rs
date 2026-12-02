//! `js call` and `--request`: a call of the job service whose whole request is one JSON
//! object in proto3 JSON, read from a file or from standard input.
//!
//! `js call PACKAGE.SERVICE/METHOD --request PATH` names a call by its full name
//! (`jobscheduler.v1.JobService/GetJob`), reads its request from the file, or from standard
//! input when the path is `-`, sends it through the client, the connection and the
//! credentials every job command uses, and prints each answer in proto3 JSON, one object on
//! one line, and nothing else on stdout. The request is sent as it was read: `js` draws no
//! id for it. A name the job service does not have, and a request that is not JSON or not
//! the call's request message, are usage errors (exit 2); any other failure is a job
//! command's (exit 1, 3, 4 or 9).
//!
//! Every command of the generated table, and `job run`, takes `--request PATH` too, in place
//! of its own flags: the request is read the same way. Of the command's flags only its retry
//! key's (`--id` of `job submit`) may be given with it, and replaces the request's id; a
//! retry key neither gives is drawn and printed as when its flag is not given.

use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use clap::{Arg, ArgMatches};
use prost_reflect::{DynamicMessage, MessageDescriptor};
use serde_json::Value as Json;

use super::{
    Command, Connection, FLAG_ORDER, Key, generated, message, pool, print, runtime, surface,
    unanswered,
};
use crate::Services;
use crate::failure::{Failure, exit};
use crate::render::Render;

/// The id of `--request`.
pub(crate) const REQUEST: &str = "request";

/// The id of `js call`'s method.
const METHOD: &str = "method";

/// Help for `--request`.
const REQUEST_HELP: &str = "The whole request, one JSON object in proto3 JSON, read from this file, or from standard input when it is `-`. No other flag of the command may be given with it";

/// Help for `--request` on a command with a retry key (`job submit`, `job run`).
const KEYED_REQUEST_HELP: &str = "The whole request, one JSON object in proto3 JSON, read from this file, or from standard input when it is `-`. No other flag of the command may be given with it but --id, whose value replaces the request's id";

/// Help for `js call`'s `--request`.
const CALL_REQUEST_HELP: &str = "The request, one JSON object in proto3 JSON, read from this file, or from standard input when it is `-`, and sent as read. Required";

/// Help for `js call`'s method.
const METHOD_HELP: &str =
    "The call, by its full name: PACKAGE.SERVICE/METHOD, such as jobscheduler.v1.JobService/GetJob";

/// The summary of `js call`.
const ABOUT: &str = "Makes one call of the job service, named in full, with its request in proto3 JSON, and prints the answer in proto3 JSON.";

/// The long help of `js call`.
const LONG_ABOUT: &str = "Makes one call of the job service, named in full, with its request in proto3 JSON, and prints the answer in proto3 JSON. The request is one JSON object, read from the file --request names, or from standard input when it is `-`, and sent as read (no id is drawn for it). Each answer is printed on stdout as one JSON object on one line, with or without --json, and nothing else is printed there; --json makes a failure a JSON object on stderr. A name the job service does not have, or a request that is not JSON or not the call's request message, is exit 2; any other failure exits as a job command's (1, 3, 4, or 9 when the request was sent and no answer was read).";

/// `--request` on the command `command` of the table: it may not be given with any of the
/// command's own flags but its retry key's, whose value replaces the request's (so the
/// command a lost answer names, the same one with `--id <id>`, can be run).
pub(crate) fn request_arg(command: &'static Command) -> Arg {
    let others = command
        .flags
        .iter()
        .filter(|flag| Some(flag.field) != command.retry_key);
    let help = match command.retry_key {
        Some(_) => KEYED_REQUEST_HELP,
        None => REQUEST_HELP,
    };
    request_flag()
        .help(help)
        .conflicts_with_all(others.map(|flag| flag.name))
}

/// `--request`: a path, `-` for standard input. It stands after the global flags and before
/// a command's own.
fn request_flag() -> Arg {
    Arg::new(REQUEST)
        .long(REQUEST)
        .value_name("PATH")
        .display_order(FLAG_ORDER - 1)
        .value_parser(clap::value_parser!(PathBuf))
}

/// The command line of `js call`.
pub(crate) fn command() -> clap::Command {
    clap::Command::new("call")
        .about(ABOUT)
        .long_about(LONG_ABOUT)
        .arg(
            Arg::new(METHOD)
                .value_name("METHOD")
                .required(true)
                .help(METHOD_HELP)
                .value_parser(clap::value_parser!(String)),
        )
        .arg(request_flag().required(true).help(CALL_REQUEST_HELP))
}

/// Runs `js call`: finds the call, reads its request, sends it and prints each answer as
/// proto3 JSON.
pub(crate) fn run(
    globals: &ArgMatches,
    args: &ArgMatches,
    out: &mut dyn Write,
    services: &mut Services,
) -> Result<u8, Failure> {
    let name = args.get_one::<String>(METHOD).map_or("", String::as_str);
    let command = method(name)?;
    let connection = Connection::of(globals, &services.dialer)?;
    let pool = pool()?;
    let request = message(&pool, command.request)?;
    let sent = given(&request, args, &mut *services.stdin)?
        .ok_or(Failure::flag("--request", "is required"))?;
    let encoded = prost::Message::encode_to_vec(&sent);
    send(&connection, command, &encoded, None, Render::new(true), out)
}

/// The command of the call `name` names in full (`jobscheduler.v1.JobService/GetJob`), or the
/// usage failure that says how a call is named.
fn method(name: &str) -> Result<&'static Command, Failure> {
    let pool = pool()?;
    let (service, rpc) = name.split_once('/').unwrap_or_default();
    let found = pool
        .get_service_by_name(service)
        .and_then(|service| service.methods().find(|method| method.name() == rpc));
    let input = found.map(|method| method.input().full_name().to_owned());
    let refused = Failure::Usage(format!(
        "{name:?} is not a call of the job service: name one as PACKAGE.SERVICE/METHOD, such as jobscheduler.v1.JobService/GetJob"
    ));
    surface()
        .iter()
        .find(|command| command.rpc == rpc && Some(command.request) == input.as_deref())
        .ok_or(refused)
}

/// The whole request `--request` names in `args`, as the message `request`, or `None` when
/// the flag is not given.
pub(crate) fn given(
    request: &MessageDescriptor,
    args: &ArgMatches,
    stdin: &mut dyn Read,
) -> Result<Option<DynamicMessage>, Failure> {
    let path = args.get_one::<PathBuf>(REQUEST);
    path.map(|path| read(request, path, stdin)).transpose()
}

/// The message `request` read from the file `path`, or from `stdin` when `path` is `-`; a
/// failure names the source and what is wrong with it.
fn read(
    request: &MessageDescriptor,
    path: &Path,
    stdin: &mut dyn Read,
) -> Result<DynamicMessage, Failure> {
    let from_stdin = path == Path::new("-");
    let source = match from_stdin {
        true => "standard input".to_owned(),
        false => path.display().to_string(),
    };
    let refuse = |why: String| Failure::Usage(format!("--request: {source}: {why}"));
    let text = match from_stdin {
        true => {
            let mut text = String::new();
            stdin.read_to_string(&mut text).map(|_| text)
        }
        false => std::fs::read_to_string(path),
    };
    let text = text.map_err(|why| refuse(why.to_string()))?;
    let json: Json =
        serde_json::from_str(&text).map_err(|why| refuse(format!("is not JSON: {why}")))?;
    DynamicMessage::deserialize(request.clone(), json)
        .map_err(|why| refuse(format!("is not a {}: {why}", request.full_name())))
}

/// The text at the field `path` of `message`, through nested messages: an unset field's is
/// empty.
pub(crate) fn text_at(message: &DynamicMessage, path: &[&str]) -> Option<String> {
    let (first, rest) = path.split_first()?;
    let value = message.get_field_by_name(first)?;
    match rest {
        [] => value.as_str().map(str::to_owned),
        _ => text_at(value.as_message()?, rest),
    }
}

/// Sends the encoded request of `command` over `connection` and prints each answer on `out`
/// as `render` says. An answer lost after the request was sent says what [`unanswered`] says
/// of `command` with `key`.
pub(crate) fn send(
    connection: &Connection<'_>,
    command: &'static Command,
    encoded: &[u8],
    key: Option<&Key>,
    render: Render,
    out: &mut dyn Write,
) -> Result<u8, Failure> {
    let pool = pool()?;
    let response = message(&pool, command.response)?;
    let mut sink = |answer: &[u8]| print(&response, answer, render, out);
    let sent = runtime()?.block_on(async {
        let mut client = connection.client().await?;
        generated::dispatch(&mut client, command.rpc, encoded, &mut sink).await
    });
    sent.map_err(|failure| unanswered(failure, command, key))?;
    Ok(exit::OK)
}
