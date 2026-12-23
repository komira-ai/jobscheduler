//! The port-probe check: no Rust file of the workspace binds a socket to port 0 only to read the
//! port the kernel gave it and let the socket go. The number such a probe hands on is free only
//! until something else binds it: a program the test starts later to bind it may find another
//! program there first, and fail with "Address already in use". A test lets the program it starts
//! bind port 0 itself and read where it listens from what it says, holds the socket it binds for
//! as long as the port must stay its own, or takes `js_testkit::port::dead_addr` for a port no
//! one listens on. The check is the test `cargo test -p xtask --test port_probes`, which runs it
//! on this tree.
//!
//! **Which files.** Every `.rs` file under `crates/`, but under a directory named `target`,
//! parsed with `syn`; one that does not parse fails the check, naming it. Comments, doc comments
//! and string literals are not code and are not read.
//!
//! **What is a probe.** A bind to port 0 is a call of a function or method named `bind` whose
//! last argument names port 0: a string that ends in `:0`, the integer `0`, or a tuple, a call
//! or a reference whose last part names port 0 (`("127.0.0.1", 0)`, `SocketAddr::from(([127, 0,
//! 0, 1], 0))`, `&addr(0)`), seen through `?`, `.await`, parentheses, `.unwrap()`, `.expect(..)`
//! and `.map_err(..)`. A probe ([`Probe`]) is either
//! - `.local_addr()` called on such a bind (`bind("127.0.0.1:0")?.local_addr()`), or
//!   `.and_then(..)` or `.map(..)` on it with a closure that calls `.local_addr()`: the socket is
//!   a temporary, gone at the end of the statement; or
//! - `let name = <a bind to port 0>` in a block where the rest of the block uses `name` only to
//!   call `name.local_addr()` (at least once) and `drop(name)`, and either drops it before the
//!   block's last statement or reads its address in the block's last expression: the socket is
//!   gone before anything is given its port. A drop in the last statement lets the socket go
//!   once the block has used its port, so it holds the port like the end of the block. Any other
//!   use of `name` is a use, so a socket that is held, accepted on or moved is
//!   not a probe. A macro's arguments are read as code when they are expressions separated by
//!   commas (`format!("{}", name.local_addr()?)`), and a `{name}` or `{name:..}` its strings
//!   capture is a use; in a macro whose arguments are not, any mention of `name` is a use.
//!
//! **What it does not see.** A bind by another name (`TcpListener::bind` brought in as
//! `use ... as listen`), a port 0 the bind's argument does not show (a variable that holds it),
//! a `let` with a type or a pattern (`let l: TcpListener = ..`), and a socket kept in a variable
//! whose scope ends without a `drop` or a read at its end.

use std::fmt;
use std::io;
use std::path::{Path, PathBuf};

use proc_macro2::{TokenStream, TokenTree};
use syn::punctuated::Punctuated;
use syn::visit::{self, Visit};
use syn::{Block, Expr, Pat, Stmt, Token};

/// A probe: where a socket bound to port 0 is let go once its port is read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Probe {
    /// The file, from the repository root.
    pub file: PathBuf,
    /// Its line, from 1: of the `.local_addr()` call of a temporary, or of the `let` of a
    /// variable.
    pub line: usize,
}

impl fmt::Display for Probe {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "{}:{}: a socket bound to port 0 only for its port number",
            self.file.display(),
            self.line
        )
    }
}

/// Why the check could not read the tree.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// A directory or file could not be read.
    #[error("{}: {source}", path.display())]
    Read {
        /// The directory or file, from the repository root.
        path: PathBuf,
        /// The reason.
        source: io::Error,
    },
    /// A file is not Rust that `syn` parses.
    #[error("{}: does not parse: {message}", path.display())]
    Parse {
        /// The file, from the repository root.
        path: PathBuf,
        /// `syn`'s reason, with its line.
        message: String,
    },
}

/// The lines of the probes in `source`, the text of one Rust file, in order.
///
/// # Errors
///
/// `syn`'s error when `source` is not a Rust file.
pub fn probes_in(source: &str) -> Result<Vec<usize>, syn::Error> {
    let file = syn::parse_file(source)?;
    let mut finder = Finder::default();
    finder.visit_file(&file);
    finder.lines.sort_unstable();
    Ok(finder.lines)
}

/// Every probe of the `.rs` files under `root/crates`, in file and line order.
///
/// # Errors
///
/// [`Error::Read`] when a directory or file cannot be read, [`Error::Parse`] when a file does
/// not parse.
pub fn check(root: &Path) -> Result<Vec<Probe>, Error> {
    let mut files = Vec::new();
    rust_files(root, &root.join("crates"), &mut files)?;
    let mut probes = Vec::new();
    for file in files {
        let source = std::fs::read_to_string(root.join(&file)).map_err(|source| Error::Read {
            path: file.clone(),
            source,
        })?;
        let lines = probes_in(&source).map_err(|e| Error::Parse {
            path: file.clone(),
            message: format!("line {}: {e}", e.span().start().line),
        })?;
        probes.extend(lines.into_iter().map(|line| Probe {
            file: file.clone(),
            line,
        }));
    }
    Ok(probes)
}

/// Adds every `.rs` file under `dir`, from `root`, to `into`, in name order, but those under a
/// directory named `target`.
fn rust_files(root: &Path, dir: &Path, into: &mut Vec<PathBuf>) -> Result<(), Error> {
    let relative = |path: &Path| path.strip_prefix(root).unwrap_or(path).to_path_buf();
    let unread = |source| Error::Read {
        path: relative(dir),
        source,
    };
    let mut entries = Vec::new();
    for entry in std::fs::read_dir(dir).map_err(unread)? {
        entries.push(entry.map_err(unread)?.path());
    }
    entries.sort();
    for path in entries {
        if path.is_dir() {
            if !path.ends_with("target") {
                rust_files(root, &path, into)?;
            }
        } else if path.extension().is_some_and(|ext| ext == "rs") {
            into.push(relative(&path));
        }
    }
    Ok(())
}

/// The visitor that finds the probes of a file.
#[derive(Default)]
struct Finder {
    lines: Vec<usize>,
}

impl<'ast> Visit<'ast> for Finder {
    fn visit_expr_method_call(&mut self, call: &'ast syn::ExprMethodCall) {
        let reads = match call.method.to_string().as_str() {
            "local_addr" => true,
            "and_then" | "map" => call.args.iter().any(closure_reads),
            _ => false,
        };
        if reads && port_zero_bind(&call.receiver) {
            self.lines.push(call.method.span().start().line);
        }
        visit::visit_expr_method_call(self, call);
    }

    fn visit_block(&mut self, block: &'ast Block) {
        for (at, stmt) in block.stmts.iter().enumerate() {
            let Stmt::Local(local) = stmt else { continue };
            let (Pat::Ident(name), Some(init)) = (&local.pat, &local.init) else {
                continue;
            };
            if !port_zero_bind(&init.expr) {
                continue;
            }
            let rest = &block.stmts[at + 1..];
            let mut uses = Uses::of(&name.ident);
            for later in rest {
                uses.visit_stmt(later);
            }
            // The drops before the last statement, and the reads of the last expression.
            let (mut before, mut last) = (Uses::of(&name.ident), Uses::of(&name.ident));
            if let Some((end, body)) = rest.split_last() {
                for earlier in body {
                    before.visit_stmt(earlier);
                }
                if let Stmt::Expr(tail, None) = end {
                    last.visit_expr(tail);
                }
            }
            if uses.other == 0 && uses.reads > 0 && (before.drops > 0 || last.reads > 0) {
                self.lines.push(local.let_token.span.start().line);
            }
        }
        visit::visit_block(self, block);
    }
}

/// Whether `arg` is a closure whose body, seen through what [`peel`] sees through, calls
/// `.local_addr()`.
fn closure_reads(arg: &Expr) -> bool {
    matches!(arg, Expr::Closure(closure)
        if matches!(peel(&closure.body), Expr::MethodCall(call) if call.method == "local_addr"))
}

/// `expr` without the `?`, `.await`, parentheses, `.unwrap()`, `.expect(..)` and `.map_err(..)`
/// around it.
fn peel(mut expr: &Expr) -> &Expr {
    loop {
        expr = match expr {
            Expr::Try(inner) => &inner.expr,
            Expr::Await(inner) => &inner.base,
            Expr::Paren(inner) => &inner.expr,
            Expr::MethodCall(call)
                if ["unwrap", "expect", "map_err"]
                    .iter()
                    .any(|m| call.method == m) =>
            {
                &call.receiver
            }
            other => return other,
        };
    }
}

/// Whether `expr`, seen through what [`peel`] sees through, binds to port 0.
fn port_zero_bind(expr: &Expr) -> bool {
    match peel(expr) {
        Expr::Call(call) => {
            matches!(&*call.func, Expr::Path(func)
                if func.path.segments.last().is_some_and(|s| s.ident == "bind"))
                && call.args.last().is_some_and(names_port_zero)
        }
        Expr::MethodCall(call) => {
            call.method == "bind" && call.args.last().is_some_and(names_port_zero)
        }
        _ => false,
    }
}

/// Whether `expr` names port 0: a string that ends in `:0`, the integer `0`, or a tuple, a call
/// or a reference whose last part does.
fn names_port_zero(expr: &Expr) -> bool {
    match expr {
        Expr::Lit(lit) => match &lit.lit {
            syn::Lit::Str(text) => text.value().ends_with(":0"),
            syn::Lit::Int(int) => int.base10_digits() == "0",
            _ => false,
        },
        Expr::Tuple(tuple) => tuple.elems.last().is_some_and(names_port_zero),
        Expr::Call(call) => call.args.last().is_some_and(names_port_zero),
        Expr::Reference(reference) => names_port_zero(&reference.expr),
        _ => false,
    }
}

/// The uses of one variable in the statements after its `let`.
struct Uses<'a> {
    name: &'a syn::Ident,
    /// `name.local_addr()` calls.
    reads: usize,
    /// `drop(name)` calls.
    drops: usize,
    /// Every other use, a mention in a macro's tokens included.
    other: usize,
}

impl<'a> Uses<'a> {
    fn of(name: &'a syn::Ident) -> Uses<'a> {
        Uses {
            name,
            reads: 0,
            drops: 0,
            other: 0,
        }
    }

    /// Whether `expr` is the variable alone.
    fn is_name(&self, expr: &Expr) -> bool {
        matches!(expr, Expr::Path(path) if path.qself.is_none() && path.path.is_ident(self.name))
    }
}

impl<'ast> Visit<'ast> for Uses<'_> {
    fn visit_expr_method_call(&mut self, call: &'ast syn::ExprMethodCall) {
        if call.method == "local_addr" && self.is_name(&call.receiver) {
            self.reads += 1;
            return;
        }
        visit::visit_expr_method_call(self, call);
    }

    fn visit_expr_call(&mut self, call: &'ast syn::ExprCall) {
        let dropped = matches!(&*call.func, Expr::Path(func) if func.path.is_ident("drop"))
            && call.args.len() == 1
            && call.args.first().is_some_and(|arg| self.is_name(arg));
        if dropped {
            self.drops += 1;
            return;
        }
        visit::visit_expr_call(self, call);
    }

    fn visit_expr_path(&mut self, path: &'ast syn::ExprPath) {
        if path.qself.is_none() && path.path.is_ident(self.name) {
            self.other += 1;
        }
    }

    fn visit_macro(&mut self, mac: &'ast syn::Macro) {
        match mac.parse_body_with(Punctuated::<Expr, Token![,]>::parse_terminated) {
            Ok(args) => {
                let mut inner = Uses::of(self.name);
                for arg in &args {
                    inner.visit_expr(arg);
                }
                let captured = usize::from(mentions(mac.tokens.clone(), self.name, false));
                self.reads += inner.reads;
                self.drops += inner.drops;
                self.other += inner.other + captured;
            }
            Err(_) => self.other += usize::from(mentions(mac.tokens.clone(), self.name, true)),
        }
    }
}

/// Whether `tokens`, groups included, capture `name` in a string (`{name}`, `{name:..}`), or,
/// with `idents`, hold the identifier `name`.
fn mentions(tokens: TokenStream, name: &syn::Ident, idents: bool) -> bool {
    tokens.into_iter().any(|token| match token {
        TokenTree::Ident(ident) => idents && ident == *name,
        TokenTree::Group(group) => mentions(group.stream(), name, idents),
        TokenTree::Literal(literal) => {
            let text = literal.to_string();
            text.contains(&format!("{{{name}}}")) || text.contains(&format!("{{{name}:"))
        }
        TokenTree::Punct(_) => false,
    })
}
