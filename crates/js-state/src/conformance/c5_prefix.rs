//! C5 prefix edges: a prefix scan returns exactly the live keys that start with the prefix,
//! in key order, at the edges of the byte order a backend may bound its scan with: the
//! empty prefix, a prefix whose last character has no successor (`char::MAX`), one of only
//! `char::MAX`, one whose last character's successor lies across the surrogate gap, and
//! prefixes of two, three and four bytes a character, whose successors cross from one
//! UTF-8 length to the next.

use std::collections::BTreeSet;
use std::sync::Arc;

use super::{Backend, run};
use crate::clock::ManualClock;
use crate::store::Store;
use crate::types::{Cond, Txn};

/// Each edge prefix and the keys of [`C5_PREFIX_KEYS`] under it, in key order. The
/// prefix's neighbours in [`C5_PREFIX_KEYS`] sort just before it and just after
/// everything under it.
pub const C5_PREFIX_EDGES: &[(&str, &[&str])] = &[
    // ASCII: `.` sorts before `/` and `0` after it.
    ("p/", &["p/", "p/a", "p/z\u{10ffff}"]),
    // No key: the neighbours on both sides stay out.
    ("o/", &[]),
    // The last character has no successor: the bound is `q0`, past the character before.
    (
        "q/\u{10ffff}",
        &["q/\u{10ffff}", "q/\u{10ffff}a", "q/\u{10ffff}\u{10ffff}"],
    ),
    // Only `char::MAX`: no string follows every key under it.
    (
        "\u{10ffff}",
        &["\u{10ffff}", "\u{10ffff}a", "\u{10ffff}\u{10ffff}"],
    ),
    ("\u{10ffff}\u{10ffff}", &["\u{10ffff}\u{10ffff}"]),
    // U+D7FF's successor is U+E000, past the surrogates.
    ("s\u{d7ff}", &["s\u{d7ff}", "s\u{d7ff}\u{10ffff}"]),
    // Two, three and four bytes a character.
    ("m\u{e9}", &["m\u{e9}", "m\u{e9}/x"]),
    ("j\u{65e5}", &["j\u{65e5}\u{672c}"]),
    ("e\u{1f600}", &["e\u{1f600}x"]),
    // The successor is one byte longer than the character: one to two, two to three and
    // three to four bytes.
    ("w\u{7f}", &["w\u{7f}", "w\u{7f}a"]),
    ("w\u{7ff}", &["w\u{7ff}", "w\u{7ff}a"]),
    ("w\u{ffff}", &["w\u{ffff}", "w\u{ffff}a"]),
];

/// The keys the clause stores: those under each prefix of [`C5_PREFIX_EDGES`] and their
/// neighbours outside it.
pub const C5_PREFIX_KEYS: &[&str] = &[
    "n.",
    "n0",
    "p",
    "p.z",
    "p/",
    "p/a",
    "p/z\u{10ffff}",
    "p0",
    "q/\u{10fffe}\u{10ffff}",
    "q/\u{10ffff}",
    "q/\u{10ffff}a",
    "q/\u{10ffff}\u{10ffff}",
    "q0",
    "\u{10fffe}",
    "\u{10fffe}\u{10ffff}",
    "\u{10ffff}",
    "\u{10ffff}a",
    "\u{10ffff}\u{10ffff}",
    "s\u{d7fe}\u{10ffff}",
    "s\u{d7ff}",
    "s\u{d7ff}\u{10ffff}",
    "s\u{e000}",
    "m\u{e8}\u{10ffff}",
    "m\u{e9}",
    "m\u{e9}/x",
    "m\u{ea}",
    "j\u{65e4}\u{10ffff}",
    "j\u{65e5}\u{672c}",
    "j\u{65e6}",
    "e\u{1f5ff}\u{10ffff}",
    "e\u{1f600}x",
    "e\u{1f601}",
    "w\u{7f}",
    "w\u{7f}a",
    "w\u{80}",
    "w\u{7ff}",
    "w\u{7ff}a",
    "w\u{800}",
    "w\u{ffff}",
    "w\u{ffff}a",
    "w\u{10000}",
];

/// C5 prefix edges: stores [`C5_PREFIX_KEYS`], then scans each prefix of
/// [`C5_PREFIX_EDGES`] and the empty prefix. Each scan returns the keys under its prefix, in
/// key order, and nothing else; the empty prefix returns every key.
pub fn c5_prefix_edges<B: Backend>(backend: &B) {
    let store = backend.open(Arc::new(ManualClock::default()));
    let mut seed = Txn::new();
    for key in C5_PREFIX_KEYS {
        seed = seed.put(*key, *key, Cond::Absent);
    }
    run(&store, seed).expect("the C5 prefix keys commit");

    for &(prefix, under) in C5_PREFIX_EDGES {
        assert_eq!(
            scanned(&store, prefix),
            under,
            "C5 prefix edges: a scan of {prefix:?} returns the keys under it, in key order, and nothing else"
        );
    }
    let every: BTreeSet<&str> = C5_PREFIX_KEYS.iter().copied().collect();
    assert_eq!(
        scanned(&store, ""),
        every.into_iter().collect::<Vec<_>>(),
        "C5 prefix edges: a scan of the empty prefix returns every key, in key order"
    );
}

fn scanned<S: Store>(store: &S, prefix: &str) -> Vec<String> {
    store
        .scan_prefix(prefix)
        .expect("the store is reachable")
        .into_iter()
        .map(|(key, _)| key)
        .collect()
}
