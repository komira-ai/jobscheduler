//! `gen-gateway-page --root <dir> [--check]`: the generated blocks of the gateway's page,
//! [`DOC_FILE`]: its route table and the paragraph that says which calls the server serves.
//! Each block stands between two marker lines, `<!-- gen-gateway-page <name> begin -->` and
//! `<!-- gen-gateway-page <name> end -->`, and the verb replaces what is between them and
//! nothing else, so the prose around them stays hand-written.
//!
//! - `routes`: one row per route of `js_api_gateway::ROUTES` (its build reads them from the
//!   `google.api.http` options of the job service), in the order of the service definition:
//!   the verb and template, the method, the status of a success.
//! - `served`: the calls of `js_lease_server::SERVED_CALLS`, which a test of the server holds
//!   to what the service it builds serves, and the calls that answer `UNIMPLEMENTED`, both in
//!   the order of the route table.
//!
//! The verb writes the blocks into the page under `--root` (the repository root), or with
//! `--check` writes nothing and fails when the page is not what it renders; the test
//! `gateway_page_is_current` (`cargo test -p xtask --test gateway_page`) runs it so. A page
//! whose markers are missing, doubled or out of order is refused by name either way.

use std::path::{Path, PathBuf};

use js_api_gateway::{Route, Rpc};

/// The gateway's page, from the repository root: hand-written but for its generated blocks.
pub const DOC_FILE: &str = "docs/http-gateway.md";

/// The name of the route table's block.
const ROUTES_BLOCK: &str = "routes";

/// The name of the served paragraph's block.
const SERVED_BLOCK: &str = "served";

/// Why the page could not be rendered, written or matched.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// The page could not be read or written.
    #[error("{}: {source}", path.display())]
    File {
        /// The page.
        path: PathBuf,
        /// Why.
        source: std::io::Error,
    },
    /// The markers of a block are missing, doubled or out of order.
    #[error("{}: {why}", path.display())]
    Markers {
        /// The page.
        path: PathBuf,
        /// What is wrong with its markers.
        why: String,
    },
    /// `--check`: the page's blocks are not what the verb renders.
    #[error(
        "{DOC_FILE} is not what `cargo xtask gen-gateway-page --root .` renders from the gateway's routes and the served calls"
    )]
    Stale,
}

/// The flags of `gen-gateway-page`.
#[derive(Debug, clap::Args)]
pub struct Args {
    /// The repository root the page is under.
    #[arg(long)]
    pub root: PathBuf,
    /// Write nothing: fail when the page's blocks differ from what the verb renders.
    #[arg(long)]
    pub check: bool,
}

/// Runs the verb: the line to print when it passed.
///
/// # Errors
///
/// [`Error::File`] for a page that cannot be read or written, [`Error::Markers`] for wrong
/// markers and, with `--check`, [`Error::Stale`].
pub fn run(args: &Args) -> Result<String, Error> {
    let path = args.root.join(DOC_FILE);
    let text = std::fs::read_to_string(&path).map_err(file(&path))?;
    let rendered = page(&text).map_err(|why| Error::Markers {
        path: path.clone(),
        why,
    })?;
    match (rendered == text, args.check) {
        (true, _) => Ok(format!("{DOC_FILE} is current")),
        (false, true) => Err(Error::Stale),
        (false, false) => {
            std::fs::write(&path, rendered).map_err(file(&path))?;
            Ok(format!("wrote the generated blocks of {DOC_FILE}"))
        }
    }
}

/// The error of the page `path` that could not be read or written.
fn file(path: &Path) -> impl FnOnce(std::io::Error) -> Error + '_ {
    move |source| Error::File {
        path: path.to_path_buf(),
        source,
    }
}

/// The page `text` with both blocks rendered from the gateway's routes and the server's
/// served calls.
///
/// # Errors
///
/// What is wrong with the markers of a block, as [`splice`] says it.
fn page(text: &str) -> Result<String, String> {
    page_with(text, js_api_gateway::ROUTES, &js_lease_server::SERVED_CALLS)
}

/// The page `text` with both blocks rendered from `routes` and `served`.
///
/// # Errors
///
/// What is wrong with the markers of a block, as [`splice`] says it.
fn page_with(text: &str, routes: &[Route], served: &[Rpc]) -> Result<String, String> {
    let text = splice(text, ROUTES_BLOCK, &route_table(routes))?;
    splice(&text, SERVED_BLOCK, &served_paragraph(routes, served))
}

/// The route table: a header and one row per route.
#[must_use]
fn route_table(routes: &[Route]) -> String {
    let mut table = String::from("| route | method of `JobService` | success |\n|---|---|---|\n");
    for route in routes {
        table.push_str(&format!(
            "| `{} {}` | `{}` | {} |\n",
            route.verb.as_str(),
            route.template,
            route.rpc.name(),
            route.status
        ));
    }
    table
}

/// The paragraph that says which calls of `routes` the server serves (those in `served`) and
/// which answer `UNIMPLEMENTED`.
#[must_use]
fn served_paragraph(routes: &[Route], served: &[Rpc]) -> String {
    let (yes, no): (Vec<&str>, Vec<&str>) = routes
        .iter()
        .map(|route| route.rpc.name())
        .partition(|name| served.iter().any(|rpc| rpc.name() == *name));
    let source = "(`js_lease_server::SERVED_CALLS`)";
    let unimplemented = "answers `UNIMPLEMENTED` (over the gateway, 501 `unimplemented`)";
    let text = match (yes.is_empty(), no.is_empty()) {
        (true, _) => format!("The server serves no call yet {source}: every call {unimplemented}."),
        (false, true) => format!("The server serves every call of the service {source}."),
        (false, false) => format!(
            "The server serves {} {source}. Every other call {unimplemented} until the server \
             serves it: {}.",
            listed(&yes),
            listed(&no)
        ),
    };
    text + "\n"
}

/// `names` in backticks, joined by commas and a last `and`.
fn listed(names: &[&str]) -> String {
    let quoted: Vec<String> = names.iter().map(|name| format!("`{name}`")).collect();
    match quoted.split_last() {
        Some((last, rest)) if !rest.is_empty() => format!("{} and {last}", rest.join(", ")),
        _ => quoted.concat(),
    }
}

/// `text` with the lines between the block `name`'s begin and end markers replaced by
/// `block`.
///
/// # Errors
///
/// A marker line that is missing or there more than once, or an end before its begin.
fn splice(text: &str, name: &str, block: &str) -> Result<String, String> {
    let begin = format!("<!-- gen-gateway-page {name} begin -->");
    let end = format!("<!-- gen-gateway-page {name} end -->");
    let lines: Vec<&str> = text.split_inclusive('\n').collect();
    let first = marker(&lines, &begin)?;
    let last = marker(&lines, &end)?;
    if last < first {
        return Err(format!("the line {end} comes before {begin}"));
    }
    let mut spliced: String = lines[..=first].concat();
    spliced.push_str(block);
    spliced.push_str(&lines[last..].concat());
    Ok(spliced)
}

/// The index of the one line of `lines` that is `marker`.
fn marker(lines: &[&str], marker: &str) -> Result<usize, String> {
    let at: Vec<usize> = (0..lines.len())
        .filter(|index| lines[*index].trim_end() == marker)
        .collect();
    match at.as_slice() {
        [one] => Ok(*one),
        [] => Err(format!("has no line {marker}")),
        _ => Err(format!("has the line {marker} more than once")),
    }
}

#[cfg(test)]
mod tests {
    use super::{page_with, route_table, served_paragraph, splice};

    /// A page with both blocks' markers around `routes` and `served` (each block's old text).
    fn marked(routes: &str, served: &str) -> String {
        format!(
            "# Page\n\n<!-- gen-gateway-page routes begin -->\n{routes}<!-- gen-gateway-page routes end -->\n\nText.\n\n<!-- gen-gateway-page served begin -->\n{served}<!-- gen-gateway-page served end -->\n\nEnd.\n"
        )
    }

    /// Asserts that the route table is a header and one row per route of the gateway, in its
    /// order, with the verb, the template, the method and the success status (201 for a
    /// submit), and that a page's blocks are replaced by the table and the paragraph while the
    /// text around them is kept byte for byte.
    #[test]
    fn the_blocks_are_rendered_between_their_markers() {
        let routes = &js_api_gateway::ROUTES[..2];
        assert_eq!(
            route_table(routes),
            "| route | method of `JobService` | success |\n|---|---|---|\n| `POST /v1/jobs` | `SubmitJob` | 201 |\n| `GET /v1/jobs/{job_id}` | `GetJob` | 200 |\n"
        );
        let served = [js_api_gateway::Rpc::GetJob];
        let page = page_with(&marked("stale\n", "old\nlines\n"), routes, &served);
        assert_eq!(
            page,
            Ok(marked(
                &route_table(routes),
                "The server serves `GetJob` (`js_lease_server::SERVED_CALLS`). Every other call answers `UNIMPLEMENTED` (over the gateway, 501 `unimplemented`) until the server serves it: `SubmitJob`.\n"
            ))
        );
        let again = page_with(&page.clone().unwrap_or_default(), routes, &served);
        assert_eq!(again, page, "rendering a current page changes nothing");
    }

    /// Asserts that the served paragraph names exactly the calls of the served list, in the
    /// order of the routes, and every other call as unimplemented: the server's list, which holds
    /// every call, says every call is served; a copy without `GetUsage` names the other thirteen and
    /// `GetUsage` as unimplemented; a copy without `ListHosts` and `GetUsage` names both, in the
    /// order of the routes; and an empty list says no call is served.
    #[test]
    fn the_served_paragraph_follows_the_served_list() {
        use js_api_gateway::Rpc;
        let routes = js_api_gateway::ROUTES;
        assert_eq!(
            served_paragraph(routes, &js_lease_server::SERVED_CALLS),
            "The server serves every call of the service (`js_lease_server::SERVED_CALLS`).\n"
        );
        let without = |left_out: &[Rpc]| -> Vec<Rpc> {
            js_lease_server::SERVED_CALLS
                .into_iter()
                .filter(|rpc| !left_out.contains(rpc))
                .collect()
        };
        assert_eq!(
            served_paragraph(routes, &without(&[Rpc::GetUsage])),
            "The server serves `SubmitJob`, `GetJob`, `ListJobs`, `CancelJob`, `GetResult`, `GetLogs`, `ListHosts`, `CordonHost`, `UncordonHost`, `ClearHostTaint`, `RetireHost`, `ListPools` and `ListProviders` (`js_lease_server::SERVED_CALLS`). Every other call answers `UNIMPLEMENTED` (over the gateway, 501 `unimplemented`) until the server serves it: `GetUsage`.\n"
        );
        assert_eq!(
            served_paragraph(routes, &without(&[Rpc::GetUsage, Rpc::ListHosts])),
            "The server serves `SubmitJob`, `GetJob`, `ListJobs`, `CancelJob`, `GetResult`, `GetLogs`, `CordonHost`, `UncordonHost`, `ClearHostTaint`, `RetireHost`, `ListPools` and `ListProviders` (`js_lease_server::SERVED_CALLS`). Every other call answers `UNIMPLEMENTED` (over the gateway, 501 `unimplemented`) until the server serves it: `ListHosts` and `GetUsage`.\n"
        );
        assert_eq!(
            served_paragraph(routes, &[]),
            "The server serves no call yet (`js_lease_server::SERVED_CALLS`): every call answers `UNIMPLEMENTED` (over the gateway, 501 `unimplemented`).\n"
        );
    }

    /// Asserts each refusal of the markers by its exact text: a begin or an end line missing, a
    /// marker there twice, and an end before its begin; none of them returns a page.
    #[test]
    fn wrong_markers_are_refused_by_name() {
        let begin = "<!-- gen-gateway-page routes begin -->\n";
        let end = "<!-- gen-gateway-page routes end -->\n";
        let cases = [
            (
                format!("a\n{end}"),
                "has no line <!-- gen-gateway-page routes begin -->",
            ),
            (
                format!("{begin}a\n"),
                "has no line <!-- gen-gateway-page routes end -->",
            ),
            (
                format!("{begin}{begin}{end}"),
                "has the line <!-- gen-gateway-page routes begin --> more than once",
            ),
            (
                format!("{end}a\n{begin}"),
                "the line <!-- gen-gateway-page routes end --> comes before <!-- gen-gateway-page routes begin -->",
            ),
        ];
        for (text, why) in cases {
            assert_eq!(
                splice(&text, "routes", "x\n"),
                Err(why.to_owned()),
                "{text}"
            );
        }
        assert_eq!(
            splice(&format!("{begin}old\n{end}tail"), "routes", "new\n"),
            Ok(format!("{begin}new\n{end}tail"))
        );
    }
}
