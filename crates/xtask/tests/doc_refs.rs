//! The documentation check (`xtask::doc_refs`): the pages (README.md and everything under docs/
//! but docs/agents/) name only commands and flags of `js`, `js-agent` and `js-lease-server`, and
//! (in the runbooks and the gateway's page) `/v1/` routes, that exist; and the check's own rules,
//! each on a small tree, text or source directory made here.

use std::path::Path;

use clap::{Arg, ArgAction, Command, CommandFactory as _};
use js_testkit::dir::TestDir;
use xtask::doc_refs::{
    DocError, Mention, Program, Stale, check, commands, documents, names_routes, resolve,
    resolve_program, route_exists, routes, server_routes,
};

/// The repository root.
const ROOT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../..");

/// The first words `js-agent` answers before it parses a flag, which no parser reachable from a
/// test reads (the others are the constants the crates export), each with the source file that
/// holds the word as `const VERB: &str = "<word>";`. `crun-start-refused` and `image-pull` have
/// an exported constant, but only on Linux; the pages are the same on every platform.
const AGENT_WORDS: [(&str, &str); 5] = [
    ("clear-taint", "crates/js-agent/src/clear_taint/mod.rs"),
    ("crun-start-refused", "crates/js-agent/src/start_refused.rs"),
    ("crun-gpu-dropin", "crates/js-agent/src/gpu_dropin.rs"),
    ("image-pull", "crates/js-agent/src/image/pull.rs"),
    ("__image-fetch", "crates/js-agent/src/image/fetch.rs"),
];

/// The first word `js-lease-server` answers before it parses a flag, which is private to the
/// crate, with its source file as in [`AGENT_WORDS`].
const SERVER_WORDS: [(&str, &str); 1] = [("job-store", "crates/js-lease-server/src/cutover.rs")];

/// The programs the pages show, as the real parsers read them: `js`; `js-agent` with `cordon`
/// read by its own parser and every other verb accepted by name; and `js-lease-server` with its
/// verbs accepted by name.
fn programs() -> Vec<Program> {
    let mut agent = Program::new("js-agent", js_agent::Cli::command())
        .verb(
            js_agent::cordon::VERB,
            Some(js_agent::cordon::Args::command()),
        )
        .verb(js_agent::update_hook::VERB, None)
        .verb(js_agent::update_hook::config::VERB, None)
        .verb(js_agent::mac_supervisor::VERB, None)
        .verb(js_agent::mac_accounts::cycle::VERB, None)
        .verb(js_mac_provision::daemon::PF_ANCHOR_VERB, None);
    for (word, _) in AGENT_WORDS {
        agent = agent.verb(word, None);
    }
    let mut server = Program::new("js-lease-server", js_lease_server::Cli::command())
        .verb(js_lease_server::update_hook::VERB, None);
    for (word, _) in SERVER_WORDS {
        server = server.verb(word, None);
    }
    vec![Program::new("js", js_cli::command()), agent, server]
}

/// A scratch directory under the target directory, removed when the test ends.
fn scratch(name: &str) -> TestDir {
    TestDir::under(
        Path::new(env!("CARGO_TARGET_TMPDIR")).join("doc-refs"),
        name,
    )
}

/// Writes `text` to `path` under `dir`, making its directory.
fn put(dir: &TestDir, path: &str, text: &str) {
    let path = dir.path().join(path);
    std::fs::create_dir_all(path.parent().expect("a parent")).expect("the directory");
    std::fs::write(path, text).expect("the file");
}

/// The templates of the gateway's routes.
fn gateway() -> Vec<&'static str> {
    js_api_gateway::ROUTES
        .iter()
        .map(|route| route.template)
        .collect()
}

/// Asserts that every command of `js`, `js-agent` and `js-lease-server` the pages show
/// resolves against the parser of the program, and every `/v1/` route the runbooks and
/// `docs/http-gateway.md` name is a route of the gateway or of the lease server, or the start of
/// one. On a failure it lists each place as `file:line: token: why`.
#[test]
fn the_pages_name_only_commands_flags_and_routes_that_exist() {
    let stale = check(Path::new(ROOT), &programs(), &gateway()).expect("the check runs");
    let shown: Vec<String> = stale.iter().map(Stale::to_string).collect();
    assert!(shown.is_empty(), "{}", shown.join("\n"));
}

/// Asserts that the check reads the pages of the repository (the front page first, a runbook,
/// a design page, the gateway's page and the skill's text, no page of `docs/agents/`, and more than a hundred
/// pages: `find docs -name '*.md' -not -path 'docs/agents/*'` gave 110 when this was written,
/// and README.md is one more), in name order, and that the server's own routes it reads hold
/// the agent, host, pool and usage routes.
#[test]
fn the_check_reads_the_repositorys_documents_and_routes() {
    let read = documents(Path::new(ROOT)).expect("the pages are listed");
    for file in [
        "README.md",
        "docs/index.md",
        "docs/runbooks/cordon-a-node.md",
        "docs/runbooks/first-live-launch.md",
        "docs/design/configuration.md",
        "docs/http-gateway.md",
        "skills/jobscheduler/skill.md",
    ] {
        assert!(read.iter().any(|name| name == file), "{file}: {read:?}");
    }
    assert_eq!(read.first().map(String::as_str), Some("README.md"));
    assert!(read.is_sorted(), "{read:?}");
    assert!(
        read.iter().all(|name| !name.starts_with("docs/agents")),
        "{read:?}"
    );
    assert!(read.len() > 100, "{}", read.len());
    let server = server_routes(&Path::new(ROOT).join("crates/js-lease-server/src"))
        .expect("the server's source reads");
    for route in [
        "/v1/agent/hello",
        "/v1/hosts/{target}",
        "/v1/pools/{pool}/brake/reset",
        "/v1/usage/nodes/{*id}",
    ] {
        assert!(
            server.iter().any(|known| known == route),
            "{route}: {server:?}"
        );
    }
}

/// Asserts that each first word the check accepts by name is still the program's: the source
/// file of [`AGENT_WORDS`] and [`SERVER_WORDS`] holds `const VERB: &str = "<word>";`. Catches a
/// verb that is renamed while the pages, and this table, keep the old word.
#[test]
fn the_verbs_accepted_by_name_are_the_programs_verbs() {
    for (word, file) in AGENT_WORDS.into_iter().chain(SERVER_WORDS) {
        let source = std::fs::read_to_string(Path::new(ROOT).join(file)).expect("the source");
        let declared = format!("const VERB: &str = \"{word}\";");
        assert!(source.contains(&declared), "{file}: {declared}");
    }
}

/// Asserts the real programs as the pages meet them: the flags of `js-agent` (also a hidden
/// one), of its `cordon` verb and of `js-lease-server` are accepted, and a flag that is not
/// one of the program is refused with the program's name in the message.
#[test]
fn the_programs_are_the_real_parsers() {
    let programs = programs();
    let run = |program: usize, command: &str| resolve_program(&programs[program], command);
    assert_eq!(
        run(
            1,
            "js-agent --server https://x --pool p --label a=b --capability c=d --version"
        ),
        Ok(())
    );
    assert_eq!(run(1, "js-agent --token-file f"), Ok(()));
    assert_eq!(
        run(
            1,
            "js-agent cordon --server u --state-root d --for 2h --take-over"
        ),
        Ok(())
    );
    assert_eq!(
        run(
            2,
            "js-lease-server --listen 127.0.0.1:1 --boot initialise --agent-pool-config p"
        ),
        Ok(())
    );
    assert_eq!(run(0, "js --json job list --states failed"), Ok(()));
    assert_eq!(
        run(1, "js-agent --cap c=d"),
        Err((
            "--cap".to_owned(),
            "`js-agent` has no flag --cap".to_owned()
        ))
    );
    assert_eq!(
        run(1, "js-agent cordon --cap c=d"),
        Err((
            "--cap".to_owned(),
            "`js-agent cordon` has no flag --cap".to_owned()
        ))
    );
}

/// A small `js`: the global `--server` (with a value) and `--json`, `lease acquire
/// --probe-host HOST` and `lease list`, `job get --job-id ID` and `job logs ID`.
fn tree() -> Command {
    let global = |name: &'static str, action: ArgAction| {
        Arg::new(name).long(name).global(true).action(action)
    };
    let mut tree = Command::new("js")
        .arg(global("server", ArgAction::Set))
        .arg(global("json", ArgAction::SetTrue))
        .subcommand(
            Command::new("lease")
                .subcommand(Command::new("acquire").arg(Arg::new("probe-host").long("probe-host")))
                .subcommand(Command::new("list")),
        )
        .subcommand(
            Command::new("job")
                .subcommand(Command::new("get").arg(Arg::new("job-id").long("job-id")))
                .subcommand(Command::new("logs").arg(Arg::new("id"))),
        );
    tree.build();
    tree
}

/// Asserts the words `resolve` accepts: global flags before and after the words, a flag with
/// its value given after `=` or as the next word (which is then not read as a command), a
/// flag without a value, a placeholder with a space in it, a group named alone, an argument
/// after a command without subcommands, white space at the end, and every word after `--`,
/// `...` or a shell operator; and the synopsis marks of a page: an optional part (`[--json]`,
/// `[--server <u>]...`, a `[` or `]` alone) and an elision that closes one (`...]`).
#[test]
fn a_command_of_the_tree_resolves() {
    let tree = tree();
    for command in [
        "js --server <url with spaces> --json lease list",
        "js lease list --server=https://x --json",
        "js --server job job get --job-id 'a b'",
        "js lease acquire --probe-host host",
        "js lease",
        "js job logs some-id more",
        "js lease list -- nvidia-smi --not-a-flag",
        "js lease list ... --anything",
        "js lease list | jq --no-such",
        "js lease list || true",
        "js lease list && frob",
        "js lease list ; frob",
        "js lease list > out --x",
        "js lease list 2>/dev/null --x",
        "js lease list # --x",
        "js lease list   ",
        "js lease list [--json]",
        "js lease list [--server <url>]... [--json]...",
        "js lease [ ] list",
        "js lease list [...]",
        "js lease list [--json ...] --nope",
        "js lease list ...] --nope",
    ] {
        assert_eq!(resolve(&tree, command), Ok(()), "{command}");
    }
}

/// Asserts that `resolve` refuses, naming the word and what is missing: a group or command
/// that does not exist (also a placeholder where a command is due), a flag the command does
/// not have (a lease flag on a job command, a misspelt global), a flag given with `=`, and a
/// quoted word, which is read with its quotes.
#[test]
fn a_command_that_is_not_in_the_tree_is_refused_by_its_word() {
    let tree = tree();
    let refused = |command: &str| resolve(&tree, command).expect_err(command);
    let pair = |word: &str, why: &str| (word.to_owned(), why.to_owned());
    assert_eq!(
        refused("js host list"),
        pair("host", "`js` has no command host")
    );
    assert_eq!(
        refused("js \"lease\" list"),
        pair("\"lease\"", "`js` has no command \"lease\"")
    );
    assert_eq!(
        refused("js lease release <id>"),
        pair("release", "`js lease` has no command release")
    );
    assert_eq!(
        refused("js job <verb>"),
        pair("<verb>", "`js job` has no command <verb>")
    );
    assert_eq!(
        refused("js job get --probe-host h"),
        pair("--probe-host", "`js job get` has no flag --probe-host")
    );
    assert_eq!(
        refused("js --sever x lease list"),
        pair("--sever", "`js` has no flag --sever")
    );
    assert_eq!(
        refused("js lease acquire --probe=h"),
        pair("--probe=h", "`js lease acquire` has no flag --probe")
    );
    assert_eq!(
        refused("js job get [--probe-host h]"),
        pair("--probe-host", "`js job get` has no flag --probe-host")
    );
}

/// Asserts which text `commands` reads as a command of one program, with its line, on a page
/// that is not a design page: a fenced line starting `js ` (also indented, after a `$ ` prompt,
/// and joined across `\` continuations, at its first line, also when a fence closes it, in a
/// fence of any language but `output`, `diagram`, `toml` and `json`, with attributes after the
/// language or none) and an inline span starting `js `; and which it does not: a fenced line
/// of another program, `js-agent`, a span that is not a command, text outside a span, a fence's
/// own lines, and the lines of the four languages that hold no command.
#[test]
fn commands_are_read_from_fences_and_spans() {
    let text = "Run `js lease list` or `js-agent cordon`, not js job get.\n\
                ```sh\n\
                \x20  js --server x \\\n\
                \x20     lease acquire --probe-host h\n\
                $ js job get --job-id a\n\
                js-agent cordon --for 2h\n\
                curl /v1/pools\n\
                ```\n\
                `js` and `jsx` and `js job logs a` here.\n\
                ```\n\
                js lease list --json \\\n\
                ```\n\
                ```sh ignore (a reason here)\n\
                js job get --job-id b\n\
                ```\n\
                ```output\n\
                js nonsense\n\
                ```\n\
                ```text\n\
                js lease list\n\
                ```\n\
                ```diagram\n\
                js diagram\n\
                ```\n\
                ```toml\n\
                js toml\n\
                ```\n\
                ```json\n\
                js json\n\
                ```\n";
    let mention = |line: usize, text: &str| Mention {
        line,
        text: text.to_owned(),
    };
    assert_eq!(
        commands(text, false, "js"),
        [
            mention(1, "js lease list"),
            mention(3, "js --server x        lease acquire --probe-host h"),
            mention(5, "js job get --job-id a"),
            mention(9, "js job logs a"),
            mention(11, "js lease list --json"),
            mention(14, "js job get --job-id b"),
            mention(20, "js lease list"),
        ]
    );
    assert_eq!(
        commands(text, false, "js-agent"),
        [
            mention(1, "js-agent cordon"),
            mention(6, "js-agent cordon --for 2h")
        ]
    );
    assert!(commands(text, false, "js-lease-server").is_empty());
}

/// Asserts which text `commands` reads on a design page, which describes proposals: only the
/// lines of `sh` fences (also `sh` with attributes, joined across continuations), not the
/// spans, nor the fences of another language (`text`, a bare fence, `bash`, `output`).
#[test]
fn a_design_page_is_read_in_its_sh_fences_only() {
    let text = "A span `js-agent --span` and\n\
                ```text\n\
                js-agent --in-text\n\
                ```\n\
                ```\n\
                js-agent --in-a-bare-fence\n\
                ```\n\
                ```bash\n\
                js-agent --in-bash\n\
                ```\n\
                ```sh\n\
                js-agent --in-sh \\\n\
                \x20 --continued\n\
                ```\n\
                ```sh ignore (a sketch of a proposal)\n\
                js-agent --in-an-ignored-sh\n\
                ```\n";
    let found: Vec<(usize, String)> = commands(text, true, "js-agent")
        .into_iter()
        .map(|mention| (mention.line, mention.text))
        .collect();
    assert_eq!(
        found,
        [
            (12, "js-agent --in-sh    --continued".to_owned()),
            (16, "js-agent --in-an-ignored-sh".to_owned()),
        ]
    );
}

/// Asserts which text `routes` reads as a route, with its line: in a URL, in code and in
/// prose, several on one line, up to the first character that cannot be in a template (a
/// space, a backtick, `?`, `)`), without a final `.`, `:` or `,`, custom verbs and
/// wildcards kept; and that `/v1` without a slash is no route.
#[test]
fn routes_are_read_anywhere_in_the_text() {
    let text = "curl https://h:7300/v1/pools?x=1 and `/v1/hosts/{id}:cordon`.\n\
                Under /v1/, (/v1/hosts/{*rest}) and /v1/leases...\n\
                Ends /v1/jobs: then /v1/usage, /v1 alone.\n";
    let named: Vec<(usize, String)> = routes(text)
        .into_iter()
        .map(|mention| (mention.line, mention.text))
        .collect();
    let want = [
        (1, "/v1/pools"),
        (1, "/v1/hosts/{id}:cordon"),
        (2, "/v1/"),
        (2, "/v1/hosts/{*rest}"),
        (2, "/v1/leases"),
        (3, "/v1/jobs"),
        (3, "/v1/usage"),
    ];
    let want: Vec<(usize, String)> = want
        .into_iter()
        .map(|(line, route)| (line, route.to_owned()))
        .collect();
    assert_eq!(named, want);
}

/// Asserts how a named route meets the templates: a literal path, a value in a variable's
/// place (also empty, a percent escape, or a placeholder), a custom verb only on a template
/// with that verb (a whole variable takes `a:stop` as a value), a wildcard in the template or in the name, the start of a route, and a
/// final `/`; and that a different literal, a missing or wrong verb, a literal where the
/// template has a verb on a literal, and a path longer than every template are refused.
#[test]
fn a_route_is_matched_segment_by_segment() {
    let known: Vec<String> = [
        "/v1/jobs/{job_id}",
        "/v1/jobs/{job_id}/result",
        "/v1/jobs/{job_id}:cancel",
        "/v1/pools:reset",
        "/v1/usage/nodes/{*id}",
        "/v1/agent/hello",
    ]
    .iter()
    .map(|route| (*route).to_owned())
    .collect();
    for route in [
        "/v1/jobs/a",
        "/v1/jobs/%61",
        "/v1/jobs/{id}",
        "/v1/jobs//result",
        "/v1/jobs/x:cancel",
        "/v1/jobs/{id}:cancel",
        "/v1/pools:reset",
        "/v1/usage/nodes/a/b/c",
        "/v1/usage/{*rest}",
        "/v1/agent",
        "/v1/",
        "/v1/jobs/",
    ] {
        assert!(route_exists(route, &known), "{route}");
    }
    for route in [
        "/v1/leases",
        "/v1/pools:other",
        "/v1/other:reset",
        "/v1/pools",
        "/v1/agent/hello/again",
        "/v1/jobs/a/logs",
    ] {
        assert!(!route_exists(route, &known), "{route}");
    }
}

/// A source tree of a server: modules in a file of their own (`a.rs`, with a child in
/// `a/` and a `#[path]` one beside it), in a directory (`b/mod.rs`, with a child `b/c.rs`),
/// at a `#[path]` (whose own child is beside it), and inline (with a child and a `#[path]`
/// one in the inline module's directory); modules under `cfg(not(test))` (kept);
/// modules under a `cfg` that names `test` (left out: their files do not exist); and calls
/// of `route` with a `/v1/` literal, another literal, a constant, and `/v1/` literals given
/// to another method, in a function or `impl` under `cfg(test)` and in `#[test]` functions
/// (left out), and in a method of a plain `impl` (kept).
fn server(dir: &TestDir) {
    put(
        dir,
        "lib.rs",
        r#"
        mod a;
        mod b;
        #[path = "elsewhere/d.rs"]
        mod d;
        #[cfg(test)]
        mod tests;
        #[cfg(all(unix, test))]
        mod more_tests;
        #[cfg(feature = "x")]
        #[allow(dead_code)]
        #[doc = "a module"]
        #[path = 3]
        #[automatically_derived]
        mod e;
        #[cfg(not(test))]
        mod f;
        #[cfg(any(not(test), unix))]
        mod g;
        mod inline {
            mod nested;
            #[path = "p.rs"]
            mod pathed;
            fn f(r: R) { r.route("/v1/inline", x).route(NAME, y).route("/healthz", z); }
        }
        fn g(r: R) { r.other("/v1/not-a-route"); }
        #[cfg(test)]
        fn t(r: R) { r.route("/v1/test-fn", x); }
        #[test]
        fn u(r: R) { r.route("/v1/test-attr", x); }
        #[cfg(test)]
        impl Y { fn q(r: R) { r.route("/v1/test-impl", x); } }
        impl X {
            #[test]
            fn m(r: R) { r.route("/v1/test-method", x); }
            #[inline]
            fn p(r: R) { r.route("/v1/method", x); }
        }
        "#,
    );
    put(
        dir,
        "a.rs",
        "mod child;\n#[path = \"sib.rs\"]\nmod sib;\nfn f(r: R) { r.route(\"/v1/a\", x); }\n",
    );
    put(dir, "sib.rs", "fn f(r: R) { r.route(\"/v1/sib\", x); }\n");
    put(
        dir,
        "a/child.rs",
        "fn f(r: R) { r.route(\"/v1/a/child\", x); }\n",
    );
    put(dir, "b/mod.rs", "mod c;\n");
    put(
        dir,
        "b/c.rs",
        "fn f(r: R) { r.route(\"/v1/c\", x).route(\"/v1/a\", y); }\n",
    );
    put(
        dir,
        "elsewhere/d.rs",
        "mod deep;\nfn f(r: R) { r.route(\"/v1/d\", x); }\n",
    );
    put(
        dir,
        "elsewhere/deep.rs",
        "fn f(r: R) { r.route(\"/v1/deep\", x); }\n",
    );
    put(dir, "e.rs", "fn f(r: R) { r.route(\"/v1/e\", x); }\n");
    put(dir, "f.rs", "fn f(r: R) { r.route(\"/v1/f\", x); }\n");
    put(dir, "g.rs", "fn f(r: R) { r.route(\"/v1/g\", x); }\n");
    put(
        dir,
        "inline/nested.rs",
        "fn f(r: R) { r.route(\"/v1/nested\", x); }\n",
    );
    put(
        dir,
        "inline/p.rs",
        "fn f(r: R) { r.route(\"/v1/pathed\", x); }\n",
    );
}

/// Asserts that `server_routes` gives each `/v1/` literal of a `route` call once, in order,
/// from every production module however it is declared, and nothing from a module under a
/// test `cfg`, test code inside a production file, a non-`/v1/` or non-literal route, or
/// another method.
#[test]
fn the_servers_routes_are_read_from_its_production_modules() {
    let dir = scratch("server");
    server(&dir);
    assert_eq!(
        server_routes(dir.path()).expect("the tree reads"),
        [
            "/v1/a",
            "/v1/a/child",
            "/v1/c",
            "/v1/d",
            "/v1/deep",
            "/v1/e",
            "/v1/f",
            "/v1/g",
            "/v1/inline",
            "/v1/method",
            "/v1/nested",
            "/v1/pathed",
            "/v1/sib"
        ]
    );
}

/// Asserts that `server_routes` fails naming a module whose file is missing and a file that
/// does not parse.
#[test]
fn a_server_source_that_cannot_be_read_is_named() {
    let dir = scratch("broken");
    put(&dir, "lib.rs", "mod gone;\n");
    let said = server_routes(dir.path())
        .expect_err("a missing module")
        .to_string();
    let gone = dir.path().join("gone").join("mod.rs");
    assert!(
        said.starts_with(&format!("cannot read {}: ", gone.display())),
        "{said}"
    );
    put(&dir, "lib.rs", "fn (\n");
    let said = server_routes(dir.path()).expect_err("Rust that does not parse");
    assert!(matches!(said, DocError::Parse { .. }), "{said}");
    let lib = dir.path().join("lib.rs");
    assert!(
        said.to_string()
            .starts_with(&format!("cannot parse {}: ", lib.display()))
    );
}

/// Asserts the whole check on a repository made here: every stale place of every page (the
/// front page, then the pages in name order: the gateway's, then the runbooks, a file that is
/// not `.md` and a page of `docs/agents/` left out), each page's places in line order with the
/// file, line, word and reason, as the test prints them; the routes read in the runbooks and
/// the gateway's page only; and that a repository without a source for the server, without
/// `docs/` or without a page it lists is refused naming what cannot be read.
#[test]
fn the_check_names_each_stale_place_by_file_and_line() {
    let dir = scratch("repo");
    let src = dir.path().join("crates/js-lease-server/src");
    std::fs::create_dir_all(&src).expect("the source directory");
    std::fs::write(
        src.join("lib.rs"),
        "fn f(r: R) { r.route(\"/v1/leases\", x); }\n",
    )
    .expect("lib.rs");
    put(&dir, "README.md", "Try `js frob` and /v1/readme.\n");
    put(
        &dir,
        "docs/runbooks/b.md",
        "Use `js host list` on /v1/hosts.\nThen `js lease list`.\n",
    );
    put(
        &dir,
        "docs/runbooks/a.md",
        "```\njs lease acquire --probe-host h\njs lease acquire --class x\n```\nSee /v1/leases.\n",
    );
    put(&dir, "docs/runbooks/notes.txt", "`js nothing`\n");
    put(&dir, "docs/agents/core.md", "`js nothing`\n");
    put(
        &dir,
        "docs/http-gateway.md",
        "Routes /v1/jobs and /v1/frob.\n",
    );
    put(&dir, "docs/guide/page.md", "`js lease nothing` /v1/guide\n");
    let tree = Program::new("js", tree());
    let stale = check(
        dir.path(),
        std::slice::from_ref(&tree),
        &["/v1/jobs/{job_id}"],
    )
    .expect("the check runs");
    let shown: Vec<String> = stale.iter().map(Stale::to_string).collect();
    assert_eq!(
        shown,
        [
            "README.md:1: frob: `js` has no command frob",
            "docs/guide/page.md:1: nothing: `js lease` has no command nothing",
            "docs/http-gateway.md:1: /v1/frob: no route of the gateway or of the server starts so",
            "docs/runbooks/a.md:3: --class: `js lease acquire` has no flag --class",
            "docs/runbooks/b.md:1: /v1/hosts: no route of the gateway or of the server starts so",
            "docs/runbooks/b.md:1: host: `js` has no command host",
        ]
    );
    let bare = scratch("bare");
    let said = check(bare.path(), std::slice::from_ref(&tree), &[])
        .expect_err("no source")
        .to_string();
    assert!(said.starts_with("cannot read "), "{said}");
    std::fs::create_dir_all(bare.path().join("crates/js-lease-server/src")).expect("src");
    std::fs::write(bare.path().join("crates/js-lease-server/src/lib.rs"), "").expect("lib.rs");
    let said = check(bare.path(), std::slice::from_ref(&tree), &[])
        .expect_err("no docs")
        .to_string();
    let docs = bare.path().join("docs");
    assert!(
        said.starts_with(&format!("cannot read {}: ", docs.display())),
        "{said}"
    );
    put(&bare, "docs/a.md", "");
    let said = check(bare.path(), &[tree], &[])
        .expect_err("no front page")
        .to_string();
    let page = bare.path().join("README.md");
    assert!(
        said.starts_with(&format!("cannot read {}: ", page.display())),
        "{said}"
    );
}

/// Asserts that `documents` lists the front page and every `.md` file under `docs/` at any
/// depth in name order, leaving out `docs/agents/` and what is under it, and files that are not
/// `.md` (also one in a directory named like a page's file); and no skill text in a tree that
/// has none.
#[test]
fn the_documents_are_the_front_page_and_the_pages_but_those_of_agents() {
    let dir = scratch("documents");
    for path in [
        "README.md",
        "docs/index.md",
        "docs/b/c.md",
        "docs/design/d.md",
        "docs/design/diagram.svg",
        "docs/agents/core.md",
        "docs/agents/deep/more.md",
        "docs/notes.txt",
        "docs/agentsy.md",
    ] {
        put(&dir, path, "");
    }
    assert_eq!(
        documents(dir.path()).expect("the pages are listed"),
        [
            "README.md",
            "docs/agentsy.md",
            "docs/b/c.md",
            "docs/design/d.md",
            "docs/index.md"
        ]
    );
}

/// Asserts which pages the routes are read in: the runbooks (not a file named like the
/// directory) and the gateway's page.
#[test]
fn routes_are_read_in_the_runbooks_and_the_gateways_page() {
    for file in [
        "docs/runbooks/a.md",
        "docs/runbooks/x/b.md",
        "docs/http-gateway.md",
    ] {
        assert!(names_routes(file), "{file}");
    }
    for file in [
        "README.md",
        "docs/design/a.md",
        "docs/runbooks.md",
        "docs/runbooks",
        "docs/http-gateway.md.bak",
    ] {
        assert!(!names_routes(file), "{file}");
    }
}

/// The places the check finds in the pages `pages` (path, text) of a repository made here, as
/// the test prints them.
fn stale_in(name: &str, pages: &[(&str, &str)]) -> Vec<String> {
    let dir = scratch(name);
    put(&dir, "crates/js-lease-server/src/lib.rs", "");
    put(&dir, "README.md", "");
    for (path, text) in pages {
        put(&dir, path, text);
    }
    let stale = check(dir.path(), &programs(), &gateway()).expect("the check runs");
    stale.iter().map(Stale::to_string).collect()
}

/// Asserts that a flag `js-agent` does not have is refused in an `sh` fence (also one with
/// attributes after the language, and in a bare fence and a `text` fence of a page that is not
/// a design page), in an inline span, after a `$ ` prompt and across a `\` continuation; that
/// the flags before it are read as the program reads them (`--server` takes its value); and
/// that a flag it has is accepted.
#[test]
fn a_flag_js_agent_does_not_have_is_refused() {
    let page = "# Page\n\n\
                ```sh\n\
                js-agent --server https://x --no-such-flag\n\
                ```\n\
                Run `js-agent --pool p --no-such-span` or `js-agent --pool p`.\n\
                ```sh ignore (a reason here)\n\
                $ js-agent --pool p \\\n\
                \x20   --bogus-continued\n\
                ```\n\
                ```\n\
                js-agent --bare-fence\n\
                ```\n\
                ```text\n\
                js-agent --text-fence\n\
                ```\n";
    assert_eq!(
        stale_in("agent-flags", &[("docs/page.md", page)]),
        [
            "docs/page.md:4: --no-such-flag: `js-agent` has no flag --no-such-flag",
            "docs/page.md:6: --no-such-span: `js-agent` has no flag --no-such-span",
            "docs/page.md:8: --bogus-continued: `js-agent` has no flag --bogus-continued",
            "docs/page.md:12: --bare-fence: `js-agent` has no flag --bare-fence",
            "docs/page.md:15: --text-fence: `js-agent` has no flag --text-fence",
        ]
    );
}

/// Asserts that a flag `js-lease-server` does not have is refused, after flags it has (one
/// with its value after `=`, one with it as the next word), and that the words of its verbs
/// are not read (`job-store` and `update-hook` have parsers the check cannot reach).
#[test]
fn a_flag_js_lease_server_does_not_have_is_refused() {
    let page = "```sh\n\
                js-lease-server --listen=127.0.0.1:1 --boot initialise --not-a-flag\n\
                js-lease-server job-store copy --from a --store b --not-read\n\
                js-lease-server update-hook [--name=value ...] <prepare|cutover> --params <file>\n\
                ```\n";
    assert_eq!(
        stale_in("server-flags", &[("docs/page.md", page)]),
        ["docs/page.md:2: --not-a-flag: `js-lease-server` has no flag --not-a-flag"]
    );
}

/// Asserts that a flag the `cordon` verb of `js-agent` does not have is refused naming the
/// verb, after flags it has; that a flag of the agent itself is not the verb's (`--pool`); and
/// that the other verbs of the agent are accepted by name with their words unread.
#[test]
fn a_flag_after_js_agent_cordon_is_read_against_the_verb() {
    let page = "```sh\n\
                js-agent cordon --for 1h --bogus\n\
                js-agent cordon --server u --pool p\n\
                js-agent clear-taint --by me --whatever\n\
                js-agent update-hook --whatever\n\
                js-agent __pf-anchor --flags-file f\n\
                ```\n";
    assert_eq!(
        stale_in("cordon-flags", &[("docs/page.md", page)]),
        [
            "docs/page.md:2: --bogus: `js-agent cordon` has no flag --bogus",
            "docs/page.md:3: --pool: `js-agent cordon` has no flag --pool",
        ]
    );
}

/// Asserts that a `js` subcommand that does not exist is refused naming the group, in a fence
/// and in a span, and that a `js` command that does is accepted with the global flags.
#[test]
fn a_js_subcommand_that_does_not_exist_is_refused() {
    let page = "```sh\n\
                js --json job frobnicate\n\
                js --json job list\n\
                ```\n\
                Or `js frobnicate`.\n";
    assert_eq!(
        stale_in("js-commands", &[("docs/page.md", page)]),
        [
            "docs/page.md:2: frobnicate: `js job` has no command frobnicate",
            "docs/page.md:5: frobnicate: `js` has no command frobnicate",
        ]
    );
}

/// Asserts that the fences that hold no command are not scanned (`output`, `output stderr`,
/// `diagram`, `toml`, `json`), and that the synopsis marks of a page are read (`[--pool
/// <name>]...` is the flag `--pool`; an unknown flag in brackets is refused by its name).
#[test]
fn output_and_file_fences_are_not_scanned_and_synopsis_marks_are_read() {
    let page = "```output\n\
                js nonsense\n\
                js-agent --nonsense\n\
                ```\n\
                ```output stderr\n\
                js-lease-server --nonsense\n\
                ```\n\
                ```diagram\n\
                js-agent --nonsense\n\
                ```\n\
                ```toml\n\
                js-agent --nonsense\n\
                ```\n\
                ```json\n\
                js-agent --nonsense\n\
                ```\n\
                ```text\n\
                js-agent --server <url> [--pool <name>] [--label <key=value>]... ...\n\
                js-agent [--no-such <value>]\n\
                ```\n";
    assert_eq!(
        stale_in("quiet-fences", &[("docs/page.md", page)]),
        ["docs/page.md:19: --no-such: `js-agent` has no flag --no-such"]
    );
}

/// Asserts that a design page, which describes proposals, is read in its `sh` fences only: a
/// `text` fence and a span with a flag the program does not have yet are not scanned, the same
/// line in an `sh` fence (also one with attributes) is refused; while a page that is not a
/// design page (`docs/design.md`, which is no page of the directory) is read in both.
#[test]
fn a_design_page_is_scanned_in_its_sh_fences_but_not_in_its_text_fences() {
    let page = "A span: `js-agent --proposed-span`.\n\
                ```text\n\
                js-agent --proposed-flag\n\
                ```\n\
                ```sh ignore (a sketch of a proposal)\n\
                js-agent --proposed-flag\n\
                ```\n";
    assert_eq!(
        stale_in(
            "design",
            &[("docs/design/proposal.md", page), ("docs/design.md", page)]
        ),
        [
            "docs/design.md:1: --proposed-span: `js-agent` has no flag --proposed-span",
            "docs/design.md:3: --proposed-flag: `js-agent` has no flag --proposed-flag",
            "docs/design.md:6: --proposed-flag: `js-agent` has no flag --proposed-flag",
            "docs/design/proposal.md:6: --proposed-flag: `js-agent` has no flag --proposed-flag",
        ]
    );
}
