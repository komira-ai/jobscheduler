# =============================================================================
# test_annotations.mojo: `pack --annotation`: manifest annotations, sorted, in
# the manifest only.
#
# The port of crates/js-bundle-cli/tests/annotations.rs (6 tests), every
# assertion kept, run in process over `run_with`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_not_equal, assert_true

from js_bundle_cli.testing import (
    Ran,
    Scratch,
    fs_exists,
    fs_mkdir,
    fs_read_text,
    json_has,
    json_value,
    make_tree,
    manifest_path,
    pack_args,
    run,
    TreeFlag,
    verify_args,
    words,
)

comptime _SOURCE = "org.opencontainers.image.source=https://example.invalid/repo"


struct _Packed(Movable):
    var ran: Ran
    var out: String

    def __init__(out self, var ran: Ran, var out_: String):
        self.ran = ran^
        self.out = out_^


def _pack_into(work: Scratch, name: String, annotations: List[String]) raises -> _Packed:
    """Packs the sample tree `a` (made once in `work`) into `work/name` with the annotations."""
    var tree = work.join("tree")
    if not fs_exists(tree):
        fs_mkdir(tree)
        make_tree(tree, "a")
    var out = work.join(name)
    var trees = List[TreeFlag]()
    trees.append(TreeFlag("main", tree))
    var args = pack_args(out, trees)
    for annotation in annotations:
        args.append("--annotation")
        args.append(annotation)
    return _Packed(run(args), out)


def _repeat(piece: String, count: Int) -> String:
    var text = String()
    for _ in range(count):
        text += piece
    return text^


def _strings(*parts: String) -> List[String]:
    var all = List[String]()
    for k in range(len(parts)):
        all.append(parts[k])
    return all^


def test_annotations_are_in_the_manifest_sorted_and_inspect_prints_them() raises:
    """The manifest holds the annotations, written in key order whatever the
    flag order; `inspect` prints them as lines in key order; the bundle verifies."""
    var work = Scratch()
    var packed = _pack_into(work, "out", _strings("org.example.zeta=last", _SOURCE, "org.example.alpha=first"))
    assert_equal(packed.ran.status, 0, packed.ran.err)
    var manifest = manifest_path(packed.out)
    assert_equal(json_value(manifest, "/annotations/org.example.alpha"), '"first"')
    assert_equal(
        json_value(manifest, "/annotations/org.opencontainers.image.source"),
        '"https://example.invalid/repo"',
    )
    var raw = fs_read_text(manifest)
    var alpha = raw.find("org.example.alpha").or_else(-1)
    var zeta = raw.find("org.example.zeta").or_else(-1)
    var source = raw.find("org.opencontainers.image.source").or_else(-1)
    assert_true(alpha >= 0 and alpha < zeta and zeta < source, raw)
    var shown = run(words("inspect", packed.out))
    assert_equal(shown.status, 0, shown.err)
    var want = (
        "annotation org.example.alpha first\n"
        "annotation org.example.zeta last\n"
        "annotation org.opencontainers.image.source https://example.invalid/repo\n"
    )
    assert_true(shown.out.find(want).or_else(-1) >= 0, shown.out)
    var verified = run(verify_args(packed.out, work.join("scratch")))
    assert_equal(verified.status, 0, verified.err)
    work.remove()


def test_the_same_annotations_give_the_same_digest_in_any_flag_order() raises:
    """The manifest digest does not depend on the order of the --annotation flags."""
    var work = Scratch()
    var one = _pack_into(work, "one", _strings(_SOURCE, "org.example.k=v"))
    var two = _pack_into(work, "two", _strings("org.example.k=v", _SOURCE))
    assert_equal(one.ran.status, 0, one.ran.err)
    assert_equal(one.ran.out, two.ran.out)
    work.remove()


def test_a_different_annotation_gives_a_different_digest_and_the_same_config_and_layers() raises:
    """An annotation changes the manifest digest and nothing of the config or the
    layers it names; a bundle with none has no `annotations` member."""
    var work = Scratch()
    var none = _pack_into(work, "none", List[String]())
    var one = _pack_into(work, "one", _strings("org.example.k=v"))
    var other = _pack_into(work, "other", _strings("org.example.k=w"))
    assert_not_equal(none.ran.out, one.ran.out)
    assert_not_equal(one.ran.out, other.ran.out)
    assert_false(json_has(manifest_path(none.out), "/annotations"))
    assert_equal(
        json_value(manifest_path(none.out), "/config"),
        json_value(manifest_path(one.out), "/config"),
    )
    assert_equal(
        json_value(manifest_path(none.out), "/layers"),
        json_value(manifest_path(one.out), "/layers"),
    )
    work.remove()


struct _Bad(Copyable, Movable):
    var annotations: List[String]
    var reason: String

    def __init__(out self, var annotations: List[String], reason: String):
        self.annotations = annotations^
        self.reason = reason


def _bad_cases() -> List[_Bad]:
    var cases = List[_Bad]()
    cases.append(_Bad(_strings("org.example.k=v", "org.example.k=w"), 'names "org.example.k" twice'))
    cases.append(_Bad(_strings("source=https://example.invalid"), "reverse-domain"))
    cases.append(_Bad(_strings("Org.Example.k=v"), "reverse-domain"))
    cases.append(_Bad(_strings("org..k=v"), "reverse-domain"))
    cases.append(_Bad(_strings("org.example.k="), "non-empty value"))
    cases.append(_Bad(_strings("org.example.k=a\nb"), "control or bidirectional"))
    cases.append(_Bad(_strings("org.example.k=a" + chr(0x1B) + "[31mb"), "control or bidirectional"))
    cases.append(_Bad(_strings("org.example.k=a" + chr(0x202E) + "b"), "control or bidirectional"))
    cases.append(_Bad(_strings("org.example.k=a" + chr(0x2028) + "b"), "control or bidirectional"))
    cases.append(_Bad(_strings("org.example.k=a" + chr(0xFEFF) + "b"), "invisible"))
    cases.append(_Bad(_strings("org.example.k=a" + chr(0x200B) + "b"), "invisible"))
    cases.append(_Bad(_strings("org.example.k=a" + chr(0x200D) + "b"), "invisible"))
    cases.append(_Bad(_strings("org.example.k=a" + chr(0x2060) + "b"), "invisible"))
    cases.append(_Bad(_strings("org.example.k=a" + chr(0xAD) + "b"), "invisible"))
    cases.append(_Bad(_strings("org.example.k=a" + chr(0xE0041) + "b"), "invisible"))
    var many = List[String]()
    for i in range(65):
        many.append("org.example.k" + String(i) + "=v")
    cases.append(_Bad(many^, "at most 64 annotations"))
    cases.append(_Bad(_strings("org.example.k=" + _repeat("v", 4097)), "at most 4096 bytes"))
    cases.append(_Bad(_strings("org." + _repeat("a", 251) + ".k=v"), "at most 256 bytes"))
    return cases^


def test_a_duplicate_or_malformed_annotation_is_refused_before_anything_is_written() raises:
    """Each of 18 bad annotation sets (a repeated key, a key that is not
    reverse-domain, an empty value, control, bidirectional and invisible
    characters, 65 annotations, a 4097-byte value, a 256+-byte key) exits 1 with
    its reason on stderr and leaves no `--out` behind."""
    var cases = _bad_cases()
    assert_equal(len(cases), 18)
    for one in cases:
        var work = Scratch()
        var packed = _pack_into(work, "out", one.annotations)
        assert_equal(packed.ran.status, 1, packed.ran.err)
        assert_true(packed.ran.err.find(one.reason).or_else(-1) >= 0, one.reason + ": " + packed.ran.err)
        assert_false(fs_exists(packed.out), one.reason)
        work.remove()


def test_annotations_at_the_length_caps_are_accepted() raises:
    """A key of 256 bytes and a value of 4096 bytes are taken, and the bundle verifies."""
    var work = Scratch()
    var annotation = "org." + _repeat("a", 250) + ".k=" + _repeat("v", 4096)
    var packed = _pack_into(work, "out", _strings(annotation))
    assert_equal(packed.ran.status, 0, packed.ran.err)
    var verified = run(verify_args(packed.out, work.join("scratch")))
    assert_equal(verified.status, 0, verified.err)
    work.remove()


def test_sixty_four_annotations_are_accepted() raises:
    """64 annotations are taken, and the bundle verifies."""
    var work = Scratch()
    var many = List[String]()
    for i in range(64):
        many.append("org.example.k" + String(i) + "=v")
    var packed = _pack_into(work, "out", many)
    assert_equal(packed.ran.status, 0, packed.ran.err)
    var verified = run(verify_args(packed.out, work.join("scratch")))
    assert_equal(verified.status, 0, verified.err)
    work.remove()


def main() raises:
    test_annotations_are_in_the_manifest_sorted_and_inspect_prints_them()
    test_the_same_annotations_give_the_same_digest_in_any_flag_order()
    test_a_different_annotation_gives_a_different_digest_and_the_same_config_and_layers()
    test_a_duplicate_or_malformed_annotation_is_refused_before_anything_is_written()
    test_annotations_at_the_length_caps_are_accepted()
    test_sixty_four_annotations_are_accepted()
    print("test_annotations: PASS")
