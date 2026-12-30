# =============================================================================
# test_differential.mojo: random trees of directories, files and symlinks
# (targets from a small alphabet that includes `..`) go through the extractor,
# and the kernel judges the answer: every symlink of an admitted tree that
# resolves at all resolves inside the root.
#
# Ports `every_admitted_symlink_resolves_inside_the_root` of
# crates/js-bundle/tests/differential.rs.
#
# What differs from Rust: Mojo has no `canonicalize`, so the kernel's judge is
# `openat2` with `BENEATH` on each link (a stronger check: a link that climbs
# above the root and comes back is an escape too). `openat2` needs Linux 5.6;
# where the kernel answers ENOSYS (older Linux, macOS) the test says so and
# asserts only the admitted-and-refused counts.
# The generator is xorshift64 from a fixed seed and the count of archives is
# fixed (5000), so a failure replays and nothing here depends on a clock.
# =============================================================================

from std.testing import assert_true

from js_bundle._testing import (
    JUDGE_ESCAPES,
    JUDGE_UNSUPPORTED,
    Rng,
    SEEN_LINK,
    Tar,
    extract,
    judge_link,
    snapshot,
)

comptime SEED: UInt64 = 0x2545F4914F6CDD1D
comptime ARCHIVES: Int = 5000


def _names() -> List[String]:
    return ["a", "b", "c", "l"]


def _parts() -> List[String]:
    return ["a", "b", "c", "l", "m", "..", "."]


def _slashes(path: String) -> Int:
    var n = 0
    for c in path.as_bytes():
        if c == UInt8(ord("/")):
            n += 1
    return n


def random_tar(mut rng: Rng) -> List[UInt8]:
    """A random archive: entries in parent-first order, no path twice."""
    var tar = Tar()
    var dirs = List[String]()
    dirs.append("")
    var taken = List[String]()
    var names = _names()
    var parts = _parts()
    var count = 4 + rng.below(10)
    for _ in range(count):
        var parent = dirs[rng.below(len(dirs))]
        var name = names[rng.below(len(names))]
        var path = name if parent.byte_length() == 0 else parent + "/" + name
        var seen = False
        for t in taken:
            if t == path:
                seen = True
        if seen or _slashes(path) > 3:
            continue
        taken.append(path)
        var what = rng.below(3)
        if what == 0:
            tar.dir(path)
            dirs.append(path)
        elif what == 1:
            tar.file(path, "x")
        else:
            var target = String("")
            var steps = 1 + rng.below(4)
            for k in range(steps):
                if k > 0:
                    target += "/"
                target += parts[rng.below(len(parts))]
            tar.symlink(path, target)
    return tar.end()


def test_every_admitted_symlink_resolves_inside_the_root() raises:
    var rng = Rng(SEED)
    var admitted = 0
    var refused = 0
    var climbing = 0
    var unsupported = False
    for _ in range(ARCHIVES):
        var run = extract(random_tar(rng))
        if not run.is_ok():
            refused += 1
            continue
        admitted += 1
        var seen = snapshot(run.root())
        for i in range(len(seen)):
            if seen[i].kind != SEEN_LINK:
                continue
            if ".." in seen[i].link:
                climbing += 1
            var verdict = judge_link(run.scratch.root_raw(), seen[i].path)
            if verdict == JUDGE_UNSUPPORTED:
                unsupported = True
            assert_true(verdict != JUDGE_ESCAPES, seen[i].path + " -> " + seen[i].link)
        run.scratch.assert_contained()
    # the walker admits some trees with `..` links and refuses others
    assert_true(admitted > 200 and refused > 200 and climbing > 20, String(admitted) + " " + String(refused) + " " + String(climbing))
    if unsupported:
        print("test_differential: the kernel has no openat2 here; the links were not judged by it")


def main() raises:
    test_every_admitted_symlink_resolves_inside_the_root()
    print("test_differential: PASS")
