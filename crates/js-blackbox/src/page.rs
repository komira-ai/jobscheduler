//! The install page's blocks as a test runs them: a fenced block found by its first line, its
//! commands split into words, and a word moved from the page's example paths and ports to a
//! test's own.
//!
//! A command the test runs is plain words: no quote, no expansion, no redirection, no second
//! command on its line. A block the test runs whole (the certificates' recipe) is given to a
//! shell as it is, and is not split here.

/// What a plain command's word never holds: a quote, an expansion, a glob or an operator of the
/// shell.
const SHELL: &[char] = &[
    '\'', '"', '`', '$', '~', '*', '?', '[', '|', '&', ';', '<', '>', '(', ')', '{', '}',
];

/// The lines of the one fenced block of `page` whose first line starts with `first` (after the
/// block's indentation), without the fences, each without the indentation of the block's opening
/// fence. A block's closing fence is the next line that is ```` ``` ```` alone, indented or not.
///
/// # Errors
///
/// One line naming `first` when no block starts with it or more than one does, and naming the
/// line of an opening fence that is never closed.
pub fn block<'a>(page: &'a str, first: &str) -> Result<Vec<&'a str>, String> {
    let lines: Vec<&str> = page.lines().collect();
    let mut found = Vec::new();
    let mut at = 0;
    while at < lines.len() {
        let open = lines[at];
        let fence = open.trim_start();
        if !fence.starts_with("```") {
            at += 1;
            continue;
        }
        let indent = &open[..open.len() - fence.len()];
        let body = &lines[at + 1..];
        let end = body
            .iter()
            .position(|l| l.trim() == "```")
            .ok_or_else(|| format!("the block opened at line {} is never closed", at + 1))?;
        let text: Vec<&str> = body[..end]
            .iter()
            .map(|l| l.strip_prefix(indent).unwrap_or(l))
            .collect();
        if text.first().is_some_and(|l| l.starts_with(first)) {
            found.push(text);
        }
        at += end + 2;
    }
    match found.len() {
        1 => Ok(found.remove(0)),
        0 => Err(format!("no block starts with {first:?}")),
        n => Err(format!("{n} blocks start with {first:?}")),
    }
}

/// The commands of `lines`, each its words: a line that ends with `\` goes on on the next, and a
/// line that is empty or starts with `#` outside a command is skipped.
///
/// # Errors
///
/// One line naming a word that is not plain (it holds a character of [`SHELL`]), or saying that
/// the last line goes on to a line that is not there.
pub fn commands(lines: &[&str]) -> Result<Vec<Vec<String>>, String> {
    let mut all = Vec::new();
    let mut words: Vec<String> = Vec::new();
    for line in lines {
        let line = line.trim();
        if words.is_empty() && (line.is_empty() || line.starts_with('#')) {
            continue;
        }
        let (text, goes_on) = match line.strip_suffix('\\') {
            Some(text) => (text, true),
            None => (line, false),
        };
        for word in text.split_whitespace() {
            if let Some(c) = word.chars().find(|c| SHELL.contains(c)) {
                return Err(format!(
                    "the word {word:?} holds {c:?}: it is not a plain word"
                ));
            }
            words.push(word.to_owned());
        }
        if !goes_on {
            all.push(std::mem::take(&mut words));
        }
    }
    if words.is_empty() {
        Ok(all)
    } else {
        Err("the last line goes on to a line that is not there".to_owned())
    }
}

/// `word` with the first of `moves` (an example's text, and the test's in its place) that it
/// holds replaced, once, at its first place; `word` itself when it holds none.
#[must_use]
pub fn relocate(word: &str, moves: &[(&str, &str)]) -> String {
    moves
        .iter()
        .find(|(from, _)| word.contains(from))
        .map_or_else(|| word.to_owned(), |(from, to)| word.replacen(from, to, 1))
}
