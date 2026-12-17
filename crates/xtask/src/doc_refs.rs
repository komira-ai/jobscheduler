//! The documentation check: every command and flag of `js`, `js-agent` and `js-lease-server` the
//! pages show, and every `/v1/` route the runbooks and the gateway's page name, exists. It is used
//! by the `doc_refs` test rather than a verb: `cargo test -p xtask --test doc_refs`.
//!
//! **Which documents.** `README.md`, every `.md` file under `docs/`, at any depth, but
//! `docs/agents/` (the shared core of `AGENTS.md`, not a page), and the skill's text,
//! `skills/jobscheduler/skill.md`: the page set of `docs/docs.toml`, in name order
//! ([`documents`]). The routes are read from the runbooks and the gateway's page only
//! ([`names_routes`]): the other pages, the design pages above all, name routes that are
//! proposals.
//!
//! **What is a command.** A line of a fenced block (between two lines that start with three
//! backticks), joined with the lines after it while it ends with `\`, that starts with a program
//! name and a space once its indentation and a `$ ` prompt are dropped; and an inline code span
//! (between two backticks) outside a fenced block that starts so ([`commands`]). The programs are
//! those of [`Program`]. A fence's language is the first word of its info string (`sh`, and
//! `sh ignore (a reason)` too: the attributes follow it). Which fences are read depends on the
//! page. A page outside `docs/design/` is read as a page of what exists: every fence but
//! `output`, `diagram`, `toml` and `json` ones (which hold output, a picture or a file), and
//! every span. A page under `docs/design/` describes proposals: only the lines of `sh` fences are
//! read, no span, since a proposal's `text` fence and prose show flags the program does not have
//! yet. A continued line that a fence closes is read as it stands. A program name behind
//! `sudo`, a variable assignment or `$(` is not read, nor is one in a `~~~` fence: the pages
//! show none. `js-agent` is not `js`, and neither is `jsx`.
//!
//! **What a command must be** ([`resolve_program`]). Its words are read as the parser of the
//! program reads them, against the tree it parses with (built so that the global flags and
//! `--help` are on every command): a `--name` or `--name=value` must be a flag of the command
//! the words so far name (a flag that takes a value takes the next word when it has no `=`), and
//! while that command has subcommands the next other word must be one of them. A word after a
//! command without subcommands is its argument. A placeholder such as `<client token>` or
//! `'a b'` is one word. The synopsis marks of a page are read as the page means them: a word
//! leaves out the `[` that opens and the `]` and `...` that close an optional part
//! (`[--pool <name>]...`). The words end at `--` (the rest is the program a command runs), at a
//! word that starts `...` (the text leaves the rest out), and at a shell operator (`|`, `||`,
//! `&&`, `;`, an output redirect, a `#` comment). Flags are read by their long names only: a
//! word with one dash is read as a command word. Hidden flags count: the program accepts them.
//!
//! **Verbs outside the parser.** `js-agent` and `js-lease-server` answer some first words before
//! they parse a flag (`js-agent cordon`, `js-agent update-hook`, `js-lease-server job-store`).
//! A [`Verb`] of the program names one: with its own tree (`js-agent cordon` is
//! `js_agent::cordon::Args`) its flags are read as above, against that tree; without one the
//! verb is accepted by name and its words are not read, as no parser of it is reachable from
//! here (the hand-parsed `update-hook` of both programs, `js-agent clear-taint`,
//! `crun-start-refused`, `crun-gpu-dropin` and the hidden `__` verbs, `js-lease-server
//! job-store`). The test lists them with the source line that names each.
//!
//! **What is a route.** Every text that starts `/v1/`, anywhere in the document (in a URL,
//! code or prose), up to the first character that cannot be in a route template (a
//! letter, a digit, or one of `_-{}:.*%/`), without a final `.`, `:` or `,` ([`routes`]).
//!
//! **What a route must be** ([`route_exists`]). It names a route of the gateway or of the
//! server, or the start of one (`/v1/agent` is the start of `/v1/agent/hello`), segment by
//! segment: a literal segment equals the route's; a route's variable (`{job_id}`) takes any
//! segment, an empty one too, and a variable with a custom verb (`{job_id}:cancel`) one
//! with the same verb (a whole variable also takes `x:verb`, as the server's
//! `/v1/hosts/{target}` does); a wildcard (`{*rest}`) of either takes the rest. A final `/` names
//! the routes under the path. The gateway's routes are its route table
//! (`js_api_gateway::ROUTES`, which its build reads from the `google.api.http` options of
//! the job service); the server's are the literal first argument, when it starts `/v1/`, of
//! every `.route(...)` call in the production source of [`SERVER_SRC`] ([`server_routes`]):
//! not in a module, function or `impl` under a `#[cfg(...)]` that names `test` outside a
//! `not(...)`, nor in a `#[test]` function.

use std::path::{Path, PathBuf};

use proc_macro2::{TokenStream, TokenTree};
use syn::visit::Visit;
use syn::{
    Attribute, Expr, ExprLit, ExprMethodCall, ImplItemFn, ItemFn, ItemImpl, ItemMod, Lit, Meta,
};

/// The front page, from the repository root.
pub const README: &str = "README.md";

/// The directory of the pages, from the repository root.
pub const DOCS: &str = "docs";

/// The directory under [`DOCS`] that is no page: the shared core of `AGENTS.md`.
pub const AGENTS_DOCS: &str = "docs/agents";

/// The text of the skill (`[skill] text` of `docs/docs.toml`), from the repository root: the one
/// page outside [`DOCS`] but the front page.
pub const SKILL: &str = "skills/jobscheduler/skill.md";

/// The pages that describe proposals, as a path prefix from the repository root.
pub const DESIGN: &str = "docs/design/";

/// The runbooks, from the repository root.
pub const RUNBOOKS: &str = "docs/runbooks";

/// The gateway's page, from the repository root.
pub const GATEWAY_DOC: &str = "docs/http-gateway.md";

/// The source of the server whose own routes the documents may name, from the repository
/// root.
pub const SERVER_SRC: &str = "crates/js-lease-server/src";

/// Why the check could not run.
#[derive(Debug, thiserror::Error)]
pub enum DocError {
    /// A document, a directory or a source file could not be read.
    #[error("cannot read {}: {source}", path.display())]
    Read {
        /// The file or directory.
        path: PathBuf,
        /// Why.
        source: std::io::Error,
    },
    /// A source file of the server is not Rust that parses.
    #[error("cannot parse {}: {message}", path.display())]
    Parse {
        /// The file.
        path: PathBuf,
        /// The parser's message.
        message: String,
    },
}

/// A program the pages show, with the first words it answers before it parses a flag.
#[derive(Debug, Clone)]
pub struct Program {
    /// The name the pages write.
    pub name: &'static str,
    /// The parser of the program's flags, built.
    pub tree: clap::Command,
    /// The first words that the program answers before it parses its flags.
    pub verbs: Vec<Verb>,
}

/// A first word a program answers before it parses its flags (`js-agent cordon`).
#[derive(Debug, Clone)]
pub struct Verb {
    /// The word.
    pub name: &'static str,
    /// The parser of the words after it, built; none when no parser of it is reachable and
    /// the verb is accepted by name alone.
    pub tree: Option<clap::Command>,
}

impl Program {
    /// The program `name` whose flags `tree` parses, with no verb.
    #[must_use]
    pub fn new(name: &'static str, mut tree: clap::Command) -> Self {
        tree.build();
        Self {
            name,
            tree,
            verbs: Vec::new(),
        }
    }

    /// This program with the verb `name`, whose words `tree` parses (none: accepted by name).
    #[must_use]
    pub fn verb(mut self, name: &'static str, tree: Option<clap::Command>) -> Self {
        let tree = tree.map(|mut tree| {
            tree.build();
            tree
        });
        self.verbs.push(Verb { name, tree });
        self
    }
}

/// A place where a document names a command or a route that does not exist.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct Stale {
    /// The document, from the repository root.
    pub file: String,
    /// The line, from 1.
    pub line: usize,
    /// The word or the route that does not resolve.
    pub token: String,
    /// What is missing.
    pub why: String,
}

impl std::fmt::Display for Stale {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "{}:{}: {}: {}",
            self.file, self.line, self.token, self.why
        )
    }
}

/// A command or a route a document shows, and its line (from 1; a command's first line).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Mention {
    /// The line.
    pub line: usize,
    /// The text of the command or the route.
    pub text: String,
}

/// Every place under `root` where a document of [`documents`] names a command that its
/// program (one of `programs`) does not parse, or, in a document of [`names_routes`], a route
/// that is neither one of `gateway` (route templates) nor one the server's source routes; in
/// the order of the documents, then of their lines.
///
/// # Errors
///
/// [`DocError::Read`] for a document, a directory of the pages or a source file of the
/// server that cannot be read (a `mod` whose file is missing), and [`DocError::Parse`] for
/// a source file that does not parse.
pub fn check(root: &Path, programs: &[Program], gateway: &[&str]) -> Result<Vec<Stale>, DocError> {
    let mut known: Vec<String> = gateway.iter().map(|route| (*route).to_owned()).collect();
    known.extend(server_routes(&root.join(SERVER_SRC))?);
    let mut stale = Vec::new();
    for file in documents(root)? {
        let text = read(&root.join(&file))?;
        let design = file.starts_with(DESIGN);
        let mut found: Vec<Stale> = Vec::new();
        for program in programs {
            for mention in commands(&text, design, program.name) {
                if let Err((token, why)) = resolve_program(program, &mention.text) {
                    found.push(Stale {
                        file: file.clone(),
                        line: mention.line,
                        token,
                        why,
                    });
                }
            }
        }
        let named = match names_routes(&file) {
            true => routes(&text),
            false => Vec::new(),
        };
        for mention in named {
            if !route_exists(&mention.text, &known) {
                found.push(Stale {
                    file: file.clone(),
                    line: mention.line,
                    why: "no route of the gateway or of the server starts so".to_owned(),
                    token: mention.text,
                });
            }
        }
        found.sort();
        stale.extend(found);
    }
    Ok(stale)
}

/// The documents the check reads, from the repository root, in name order: [`README`], every
/// `.md` file under [`DOCS`] at any depth but those under [`AGENTS_DOCS`], and [`SKILL`] when it
/// is there.
///
/// # Errors
///
/// [`DocError::Read`] when [`DOCS`] or a directory under it cannot be listed.
pub fn documents(root: &Path) -> Result<Vec<String>, DocError> {
    let mut names = vec![README.to_owned()];
    if root.join(SKILL).is_file() {
        names.push(SKILL.to_owned());
    }
    let mut dirs = vec![DOCS.to_owned()];
    while let Some(dir) = dirs.pop() {
        let path = root.join(&dir);
        let entries = std::fs::read_dir(&path).map_err(|source| DocError::Read {
            path: path.clone(),
            source,
        })?;
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            let page = format!("{dir}/{name}");
            if page == AGENTS_DOCS {
                continue;
            }
            if entry.path().is_dir() {
                dirs.push(page);
            } else if name.ends_with(".md") {
                names.push(page);
            }
        }
    }
    names.sort();
    Ok(names)
}

/// Whether the check reads the `/v1/` routes of the document `file` (from the repository
/// root): the runbooks and [`GATEWAY_DOC`].
#[must_use]
pub fn names_routes(file: &str) -> bool {
    file.strip_prefix(RUNBOOKS)
        .is_some_and(|rest| rest.starts_with('/'))
        || file == GATEWAY_DOC
}

/// The commands of the program `program` that `text` shows: in its fenced blocks and, unless
/// the page is a `design` page, in its inline code spans. A command is a text that starts
/// with the program's name and a space.
#[must_use]
pub fn commands(text: &str, design: bool, program: &str) -> Vec<Mention> {
    let start = format!("{program} ");
    let mut found = Vec::new();
    // Outside a fenced block, none; inside one, whether its lines are read.
    let mut fence: Option<bool> = None;
    let mut joined: Option<Mention> = None;
    for (index, line) in text.lines().enumerate() {
        if let Some(info) = line.trim_start().strip_prefix("```") {
            found.extend(
                joined
                    .take()
                    .and_then(|logical| command_of(logical, &start)),
            );
            fence = match fence {
                Some(_) => None,
                None => Some(reads(info, design)),
            };
            continue;
        }
        match fence {
            None if design => {}
            None => {
                let spans = line.split('`').skip(1).step_by(2);
                let spans = spans.filter(|span| span.starts_with(start.as_str()));
                found.extend(spans.map(|span| Mention {
                    line: index + 1,
                    text: span.to_owned(),
                }));
            }
            Some(false) => {}
            Some(true) => {
                let mut logical = joined.take().unwrap_or(Mention {
                    line: index + 1,
                    text: String::new(),
                });
                let part = line.trim_end();
                logical
                    .text
                    .push_str(part.strip_suffix('\\').unwrap_or(part));
                logical.text.push(' ');
                if part.ends_with('\\') {
                    joined = Some(logical);
                } else {
                    found.extend(command_of(logical, &start));
                }
            }
        }
    }
    found
}

/// The languages of the fences a page outside `docs/design/` shows that hold no command: the
/// output of one, a picture, and files that docblocks reads itself.
const NOT_COMMANDS: [&str; 4] = ["output", "diagram", "toml", "json"];

/// Whether the lines of a fence whose info string is `info` are read as commands: the language
/// is its first word, the attributes after it do not matter.
fn reads(info: &str, design: bool) -> bool {
    let language = info.split_whitespace().next().unwrap_or("");
    match design {
        true => language == "sh",
        false => !NOT_COMMANDS.contains(&language),
    }
}

/// The command starting `start` that a fenced line (joined across continuations) shows, if
/// it shows one.
fn command_of(logical: Mention, start: &str) -> Option<Mention> {
    let shown = logical.text.trim_start();
    let shown = shown.strip_prefix("$ ").unwrap_or(shown);
    shown.starts_with(start).then(|| Mention {
        line: logical.line,
        text: shown.trim_end().to_owned(),
    })
}

/// The `/v1/` routes `text` names, each with its line.
#[must_use]
pub fn routes(text: &str) -> Vec<Mention> {
    let mut found = Vec::new();
    for (index, line) in text.lines().enumerate() {
        let mut rest = line;
        while let Some(at) = rest.find("/v1/") {
            let tail = &rest[at..];
            let end = tail.find(|c: char| !in_route(c)).unwrap_or(tail.len());
            let route = tail[..end].trim_end_matches(['.', ':', ',']);
            found.push(Mention {
                line: index + 1,
                text: route.to_owned(),
            });
            rest = &tail[end..];
        }
    }
    found
}

/// Whether `c` can be part of a route template.
fn in_route(c: char) -> bool {
    c.is_ascii_alphanumeric() || "_-{}:.*%/".contains(c)
}

/// Whether `command` (starting with the program's name) is a command of `tree` (a built
/// tree), the program being the one `tree` parses; when it is not, the first word that does not
/// resolve and what is missing.
///
/// # Errors
///
/// The word and the reason, for a flag the command so far does not have or a word that is
/// none of its subcommands.
pub fn resolve(tree: &clap::Command, command: &str) -> Result<(), (String, String)> {
    let words = split(command);
    walk(tree, vec![tree.get_name().to_owned()], words.iter().skip(1))
}

/// Whether `command` (starting with the name of `program`) is a command of it: its first
/// word is a verb of the program (then its words are read against the verb's tree, or not read
/// at all when it has none), or it is read against the program's own tree; when it is not, the
/// first word that does not resolve and what is missing.
///
/// # Errors
///
/// As [`resolve`].
pub fn resolve_program(program: &Program, command: &str) -> Result<(), (String, String)> {
    let words = split(command);
    let verb = words
        .get(1)
        .and_then(|word| program.verbs.iter().find(|verb| verb.name == word.as_str()));
    match verb {
        None => walk(
            &program.tree,
            vec![program.name.to_owned()],
            words.iter().skip(1),
        ),
        Some(Verb { tree: None, .. }) => Ok(()),
        Some(Verb {
            name,
            tree: Some(tree),
        }) => walk(
            tree,
            vec![program.name.to_owned(), (*name).to_owned()],
            words.iter().skip(2),
        ),
    }
}

/// Reads `rest` (words after the command's name, `path` the names that led to `at`) against
/// the tree `at`.
fn walk<'a>(
    mut at: &clap::Command,
    mut path: Vec<String>,
    mut rest: impl Iterator<Item = &'a String>,
) -> Result<(), (String, String)> {
    while let Some(word) = rest.next() {
        let word = word.trim_start_matches('[');
        if ends(word) {
            break;
        }
        let word = word.trim_end_matches(['.', ']']);
        if word.is_empty() {
            continue;
        }
        if let Some(long) = word.strip_prefix("--") {
            let (name, value) = long.split_once('=').unzip();
            let name = name.unwrap_or(long);
            let flag = at.get_arguments().find(|arg| arg.get_long() == Some(name));
            let missing = || {
                (
                    word.to_owned(),
                    format!("`{}` has no flag --{name}", path.join(" ")),
                )
            };
            let flag = flag.ok_or_else(missing)?;
            if flag.get_action().takes_values() && value.is_none() {
                rest.next();
            }
            continue;
        }
        if at.has_subcommands() {
            let missing = || {
                (
                    word.to_owned(),
                    format!("`{}` has no command {word}", path.join(" ")),
                )
            };
            at = at.find_subcommand(word).ok_or_else(missing)?;
            path.push(word.to_owned());
        }
    }
    Ok(())
}

/// Whether `word` (without the `[` that opens an optional part) ends the words of a command:
/// the program's own arguments, an elision, or a shell operator.
fn ends(word: &str) -> bool {
    ["--", "|", "||", "&&", ";"].contains(&word)
        || word.starts_with("...")
        || word.starts_with(['>', '#'])
        || word.starts_with("2>")
}

/// The words of `command`, split at white space except inside `<...>`, `'...'` and `"..."`.
fn split(command: &str) -> Vec<String> {
    let mut words = Vec::new();
    let mut word = String::new();
    let mut until: Option<char> = None;
    for c in command.chars() {
        match until {
            Some(close) => {
                word.push(c);
                until = (c != close).then_some(close);
            }
            None if c.is_whitespace() => {
                if !word.is_empty() {
                    words.push(std::mem::take(&mut word));
                }
            }
            None => {
                until = match c {
                    '<' => Some('>'),
                    '\'' | '"' => Some(c),
                    _ => None,
                };
                word.push(c);
            }
        }
    }
    if !word.is_empty() {
        words.push(word);
    }
    words
}

/// Whether `route` names one of `known` (route templates), or the start of one.
#[must_use]
pub fn route_exists(route: &str, known: &[String]) -> bool {
    let named = segments(route);
    known
        .iter()
        .any(|template| matches(&named, &segments(template)))
}

/// The segments of `path`, without its leading `/` and a final `/`.
fn segments(path: &str) -> Vec<&str> {
    let path = path.strip_prefix('/').unwrap_or(path);
    let path = path.strip_suffix('/').unwrap_or(path);
    path.split('/').collect()
}

/// Whether the segments `named` are the segments `template`, or their start.
fn matches(named: &[&str], template: &[&str]) -> bool {
    match (named.split_first(), template.split_first()) {
        (Some((one, _)), Some((other, _))) if one.starts_with("{*") || other.starts_with("{*") => {
            true
        }
        (Some((one, named)), Some((other, template))) => {
            segment_matches(one, other) && matches(named, template)
        }
        (Some(_), None) => false,
        (None, _) => true,
    }
}

/// Whether the segment `named` is the template's segment `template`.
fn segment_matches(named: &str, template: &str) -> bool {
    match template.rsplit_once(':') {
        Some((base, custom)) => {
            let (named_base, named_custom) = named.rsplit_once(':').unzip();
            named_custom == Some(custom) && (variable(base) || named_base == Some(base))
        }
        None => variable(template) || named == template,
    }
}

/// Whether `segment` is a whole variable, such as `{job_id}`.
fn variable(segment: &str) -> bool {
    segment.starts_with('{') && segment.ends_with('}')
}

/// The `/v1/` routes the production source under `src` gives: the literal first argument of
/// each `.route(...)` call, in the modules `lib.rs` declares (transitively), leaving out a
/// module, function or `impl` under a `#[cfg(...)]` that names `test` (outside a
/// `not(...)`) and a `#[test]` function. A `mod name;` is `name.rs` or `name/mod.rs` in the
/// directory of its parent's modules, below the inline modules it stands in; a
/// `#[path = "..."]` one is the file at that path from the directory of the declaring file
/// (below the inline modules it stands in), and its own modules are in its own directory.
///
/// # Errors
///
/// [`DocError::Read`] for a file that cannot be read (a module whose file is missing) and
/// [`DocError::Parse`] for one that does not parse.
pub fn server_routes(src: &Path) -> Result<Vec<String>, DocError> {
    let mut found = Vec::new();
    let mut files = vec![(src.join("lib.rs"), src.to_path_buf())];
    while let Some((file, dir)) = files.pop() {
        let text = read(&file)?;
        let parsed = syn::parse_file(&text).map_err(|error| DocError::Parse {
            path: file.clone(),
            message: error.to_string(),
        })?;
        let mut visit = Routes::default();
        visit.visit_file(&parsed);
        found.extend(visit.routes);
        for Declared { within, name, path } in visit.modules {
            let (child, child_dir) = match path {
                Some(path) => {
                    let base = file.parent().unwrap_or(&dir).to_path_buf();
                    let child = within
                        .iter()
                        .fold(base, |at, part| at.join(part))
                        .join(path);
                    let child_dir = child.parent().unwrap_or(&dir).to_path_buf();
                    (child, child_dir)
                }
                None => {
                    let dir = within.iter().fold(dir.clone(), |at, part| at.join(part));
                    let flat = dir.join(format!("{name}.rs"));
                    let child = match flat.exists() {
                        true => flat,
                        false => dir.join(&name).join("mod.rs"),
                    };
                    (child, dir.join(&name))
                }
            };
            files.push((child, child_dir));
        }
    }
    found.sort();
    found.dedup();
    Ok(found)
}

/// A module one source file declares in a file of its own: the inline modules it stands
/// in, its name, and its `#[path]` when it has one.
struct Declared {
    within: Vec<String>,
    name: String,
    path: Option<String>,
}

/// What one source file gives: its routes, and the modules it declares in files of their
/// own.
#[derive(Default)]
struct Routes {
    routes: Vec<String>,
    modules: Vec<Declared>,
    within: Vec<String>,
}

impl<'ast> Visit<'ast> for Routes {
    fn visit_item_mod(&mut self, module: &'ast ItemMod) {
        if module.attrs.iter().any(test_only) {
            return;
        }
        let name = module.ident.to_string();
        match module.content {
            Some(_) => {
                self.within.push(name);
                syn::visit::visit_item_mod(self, module);
                self.within.pop();
            }
            None => self.modules.push(Declared {
                within: self.within.clone(),
                name,
                path: module.attrs.iter().find_map(path_literal),
            }),
        }
    }

    fn visit_item_fn(&mut self, item: &'ast ItemFn) {
        if !item.attrs.iter().any(test_code) {
            syn::visit::visit_item_fn(self, item);
        }
    }

    fn visit_impl_item_fn(&mut self, item: &'ast ImplItemFn) {
        if !item.attrs.iter().any(test_code) {
            syn::visit::visit_impl_item_fn(self, item);
        }
    }

    fn visit_item_impl(&mut self, item: &'ast ItemImpl) {
        if !item.attrs.iter().any(test_only) {
            syn::visit::visit_item_impl(self, item);
        }
    }

    fn visit_expr_method_call(&mut self, call: &'ast ExprMethodCall) {
        if call.method == "route"
            && let Some(Expr::Lit(ExprLit {
                lit: Lit::Str(route),
                ..
            })) = call.args.first()
            && route.value().starts_with("/v1/")
        {
            self.routes.push(route.value());
        }
        syn::visit::visit_expr_method_call(self, call);
    }
}

/// Whether `attr` is a `#[cfg(...)]` that names `test` outside a `not(...)`.
fn test_only(attr: &Attribute) -> bool {
    match &attr.meta {
        Meta::List(list) if list.path.is_ident("cfg") => names_test(list.tokens.clone()),
        _ => false,
    }
}

/// Whether `attr` makes a function test code: [`test_only`], or `#[test]`.
fn test_code(attr: &Attribute) -> bool {
    attr.path().is_ident("test") || test_only(attr)
}

/// Whether `tokens` hold the word `test`, at any depth but inside a `not(...)`.
fn names_test(tokens: TokenStream) -> bool {
    let mut negated = false;
    tokens.into_iter().any(|token| {
        let after_not = std::mem::take(&mut negated);
        match token {
            TokenTree::Ident(ident) => {
                negated = ident == "not";
                ident == "test"
            }
            TokenTree::Group(group) => !after_not && names_test(group.stream()),
            _ => false,
        }
    })
}

/// The file a `#[path = "..."]` attribute names, if `attr` is one.
fn path_literal(attr: &Attribute) -> Option<String> {
    match &attr.meta {
        Meta::NameValue(pair) if pair.path.is_ident("path") => match &pair.value {
            Expr::Lit(ExprLit {
                lit: Lit::Str(path),
                ..
            }) => Some(path.value()),
            _ => None,
        },
        _ => None,
    }
}

/// The text of `path`.
fn read(path: &Path) -> Result<String, DocError> {
    std::fs::read_to_string(path).map_err(|source| DocError::Read {
        path: path.to_path_buf(),
        source,
    })
}
