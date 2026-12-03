//! The gateway's page, `docs/http-gateway.md`, is hand-written. These tests hold the route
//! list of its `## Routes` section to the gateway's routes (`js_api_gateway::ROUTES`, which
//! the build reads from the `google.api.http` options of the job service) and write nothing:
//! the page names every route, and names no route the gateway does not have. Each also runs
//! on a fixture page it must refuse.
//!
//! A route is named as a code span of its method and its template as the option spells
//! them, such as `` `POST /v1/jobs/{job_id}:cancel` ``. Only the `## Routes` section is read:
//! the rest of the page also names the lease server's own routes, which `cargo test -p xtask
//! --test doc_refs` holds to the server.

use js_api_gateway::{ROUTES, Route, Verb};

/// The page, as checked in.
const PAGE: &str = include_str!("../../../docs/http-gateway.md");

/// A fixture page: a route section that names two routes of the gateway (one under a deeper
/// heading), one route it does not have and a path outside `/v1/`, and route spans before
/// and after the section that the checks must not read.
const FIXTURE: &str = "# Page\n\n`GET /v1/before`\n\n## Routes\n\n- `GET /v1/pools` lists the pools.\n- `POST /v1/leases` takes a lease.\n- `GET /healthz` is the server's.\n\n### Detail\n\n`GET /v1/providers` lists the providers.\n\n## Requests\n\n`GET /v1/after`\n";

/// The text of the page's `## Routes` section, up to the next heading of its level (a deeper
/// heading stays in it), or to the end; empty when the page has no such section.
fn section(page: &str) -> &str {
    let Some((_, rest)) = page.split_once("\n## Routes\n") else {
        return "";
    };
    rest.split_once("\n## ")
        .map_or(rest, |(section, _)| section)
}

/// The route spans of `section`: each code span that is a method the gateway serves, a space
/// and a path under `/v1/`.
fn named(section: &str) -> Vec<&str> {
    let verbs = [Verb::Get.as_str(), Verb::Post.as_str()];
    section
        .split('`')
        .skip(1)
        .step_by(2)
        .filter(|span| {
            span.split_once(' ')
                .is_some_and(|(verb, path)| verbs.contains(&verb) && path.starts_with("/v1/"))
        })
        .collect()
}

/// A route as the page names it: its method, a space and its template.
fn spelled(route: &Route) -> String {
    format!("{} {}", route.verb.as_str(), route.template)
}

/// The routes of `routes` that the `## Routes` section of `page` does not name, in their order.
fn unnamed(page: &str, routes: &[Route]) -> Vec<String> {
    let named = named(section(page));
    routes
        .iter()
        .map(spelled)
        .filter(|route| !named.contains(&route.as_str()))
        .collect()
}

/// The route spans of the `## Routes` section of `page` that are no route of `routes`, in the
/// order of the page.
fn removed<'a>(page: &'a str, routes: &[Route]) -> Vec<&'a str> {
    let spelled: Vec<String> = routes.iter().map(spelled).collect();
    named(section(page))
        .into_iter()
        .filter(|span| !spelled.iter().any(|route| route == span))
        .collect()
}

/// Asserts that the page's `## Routes` section names every route of the gateway, by its
/// method and template. On fixtures: the page with the cancel route's name taken out is
/// refused naming that route and only it; a page with no `## Routes` section is refused naming
/// every route; and of a short page only the route its section names counts as named, not
/// the routes before the section or after it, while a deeper heading inside the section stays
/// in it.
#[test]
fn gateway_page_names_every_route() {
    assert_eq!(unnamed(PAGE, ROUTES), Vec::<String>::new());

    let cancel = "`POST /v1/jobs/{job_id}:cancel`";
    assert!(PAGE.contains(cancel));
    let without = PAGE.replace(cancel, "the cancel route");
    assert_eq!(unnamed(&without, ROUTES), ["POST /v1/jobs/{job_id}:cancel"]);

    let every: Vec<String> = ROUTES.iter().map(spelled).collect();
    assert_eq!(unnamed("# Page\n\n`GET /v1/pools`\n", ROUTES), every);

    let pools_and_providers: Vec<Route> = ROUTES
        .iter()
        .filter(|route| ["ListPools", "ListProviders"].contains(&route.rpc.name()))
        .copied()
        .collect();
    assert_eq!(pools_and_providers.len(), 2);
    assert_eq!(unnamed(FIXTURE, &pools_and_providers), Vec::<String>::new());
    let mut with_usage = pools_and_providers;
    with_usage.extend(ROUTES.iter().filter(|route| route.rpc.name() == "GetUsage"));
    assert_eq!(unnamed(FIXTURE, &with_usage), ["GET /v1/usage"]);
}

/// Asserts that every route the page's `## Routes` section names is a route of the gateway,
/// so a route taken out of the options cannot stay on the page. On fixtures: a section that
/// names `POST /v1/leases`, which the gateway does not have, is refused naming it and only it
/// (the spans before and after the section are not read); and the page, checked against the
/// gateway's routes without `GetUsage`, is refused naming `GET /v1/usage`, as it would be
/// once that route is removed.
#[test]
fn gateway_page_names_no_removed_route() {
    assert_eq!(removed(PAGE, ROUTES), Vec::<&str>::new());

    assert_eq!(removed(FIXTURE, ROUTES), ["POST /v1/leases"]);

    let without_usage: Vec<Route> = ROUTES
        .iter()
        .filter(|route| route.rpc.name() != "GetUsage")
        .copied()
        .collect();
    assert_eq!(without_usage.len() + 1, ROUTES.len());
    assert_eq!(removed(PAGE, &without_usage), ["GET /v1/usage"]);
    assert_eq!(removed("# Page\n", ROUTES), Vec::<&str>::new());
}
