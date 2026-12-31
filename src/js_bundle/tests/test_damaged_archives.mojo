# =============================================================================
# test_damaged_archives.mojo: thousands of damaged copies of good archives go
# through the extractor from a fixed seed. None may create anything outside the
# target, and whatever is extracted contains no symlink that resolves outside
# it.
#
# Ports `damaged_archives_never_escape_or_panic` of
# crates/js-bundle/tests/mutations.rs (the other test of that file,
# `damaged_media_types_are_never_a_layer`, is ported in test_media.mojo). The
# fuzz targets of crates/js-bundle/fuzz are not ported: they run under cargo-fuzz
# and this seeded run is the in-tree form.
#
# The generator is xorshift64 from a fixed seed and the count of damaged
# archives is fixed, so a failure replays and nothing here depends on a clock.
# What differs from Rust: the kernel judges a link by `openat2` with `BENEATH`
# (Mojo has no `canonicalize`); where the kernel has no `openat2` the test says
# it checked only that nothing was created outside the target, and why.
# =============================================================================

from libc.dir_walk import list_dir
from std.testing import assert_equal, assert_true

from js_bundle import Limits, pack_tar, unpack_tar
from js_bundle._testing import (
    JUDGE_ESCAPES,
    JUDGE_UNSUPPORTED,
    Entry,
    Rng,
    SEEN_LINK,
    Scratch,
    Tar,
    b,
    fixture,
    judge_link,
    snapshot,
)

comptime SEED: UInt64 = 0x9E3779B97F4A7C15
comptime DAMAGED_PER_SEED: Int = 1500


def damage(mut rng: Rng, bytes: List[UInt8]) -> List[UInt8]:
    """`bytes` damaged in one of five ways."""
    var out = bytes.copy()
    var mode = rng.below(5)
    if mode == 0:
        for _ in range(1 + rng.below(4)):
            var at = rng.below(len(out))
            out[at] = UInt8(rng.step() & 0xFF)
    elif mode == 1:
        var cut = List[UInt8](Span(out)[0 : rng.below(len(out))])
        out = cut^
    elif mode == 2:
        var at = rng.below(len(out) // 512) * 512
        var end = min(at + 512, len(out))
        var damaged = List[UInt8](Span(out)[0:at])
        damaged.extend(Span(out)[at:end])
        damaged.extend(Span(out)[at:])
        out = damaged^
    elif mode == 3:
        var at = rng.below(len(out))
        var damaged = List[UInt8](Span(out)[0:at])
        damaged.extend(Span(List[UInt8](length=512, fill=0)))
        damaged.extend(Span(out)[at:])
        out = damaged^
    else:
        var at = rng.below(len(out) // 512) * 512
        var end = min(at + 512, len(out))
        var damaged = List[UInt8](Span(out)[0:at])
        damaged.extend(Span(out)[end:])
        out = damaged^
    return out^


def _seeds() raises -> List[List[UInt8]]:
    var source = Scratch()
    fixture(source.root(), False)
    var seeds = List[List[UInt8]]()
    seeds.append(pack_tar(source.root()).bytes.copy())
    var hostile = Tar()
    hostile.dir("d")
    hostile.symlink("d/s", "..")
    hostile.symlink("t", "d/s/..")
    var hard = Entry("h", "1")
    hard.set_link(b("d"))
    hostile.entry(hard)
    hostile.pax(["path", "p"])
    hostile.file("p", "x")
    seeds.append(hostile.end())
    return seeds^


def test_damaged_archives_never_escape_or_panic() raises:
    var limits = Limits(entries=64, bytes=1 << 20, model_bytes=1 << 28)
    var rng = Rng(SEED)
    var judged = 0
    var unsupported = False
    var seeds = _seeds()
    for s in range(len(seeds)):
        for _ in range(DAMAGED_PER_SEED):
            var damaged = damage(rng, seeds[s])
            var scratch = Scratch()
            var admitted = True
            try:
                _ = unpack_tar(Span(damaged), scratch.root_raw(), limits)
            except:
                admitted = False
            assert_equal(len(list_dir(scratch.outside())), 0)
            # a refused archive leaves a partial tree for the caller to discard, symlinks included;
            # an admitted one has none that leaves
            if admitted:
                var seen = snapshot(scratch.root())
                for i in range(len(seen)):
                    if seen[i].kind == SEEN_LINK:
                        var verdict = judge_link(scratch.root_raw(), seen[i].path)
                        if verdict == JUDGE_UNSUPPORTED:
                            unsupported = True
                        else:
                            judged += 1
                        assert_true(verdict != JUDGE_ESCAPES, seen[i].path + " -> " + seen[i].link)
    if unsupported:
        print("test_damaged_archives: the kernel has no openat2 here; only the outside directory was checked")
    else:
        assert_true(judged > 0, "no admitted archive held a symlink to judge")


def main() raises:
    test_damaged_archives_never_escape_or_panic()
    print("test_damaged_archives: PASS")
