# =============================================================================
# test_inspect.mojo: `inspect` prints what the manifest and the config say.
#
# The port of crates/js-bundle-cli/tests/inspect.rs (4 tests), every assertion
# kept, run in process over `run_with`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle_cli.testing import (
    Edit,
    Scratch,
    TreeFlag,
    blob_path,
    config_path,
    fs_mkdir,
    fs_read,
    fs_write_bytes,
    json_string,
    json_value,
    make_tree,
    manifest_path,
    pack_args,
    packed,
    rewrite,
    run,
    words,
)


def _count_prefix(text: String, prefix: String) -> Int:
    var count = 0
    var start = 0
    while True:
        var at = text.find(prefix, start).or_else(-1)
        if at < 0:
            return count
        if at == 0 or text.as_bytes()[at - 1] == 10:
            count += 1
        start = at + 1


def test_inspect_prints_the_manifest_and_the_config() raises:
    """A bundle packed with every kind of flag is printed as exactly these 18
    lines: manifest, artifact type, config, bundle, system-path, network, reads,
    writable-trees, the layer and its five lines, annotations in key order, the
    entrypoint and the env rules in config order."""
    var work = Scratch()
    var tree = work.join("tree")
    fs_mkdir(tree)
    make_tree(tree, "a")
    var layout = work.join("layout")
    var trees = List[TreeFlag]()
    trees.append(TreeFlag("main", tree))
    var args = pack_args(layout, trees)
    args.extend(
        words(
            "--annotation", "org.example.b=two",
            "--annotation", "org.example.a=one",
            "--entrypoint", "tool=${tree:main}/bin/tool",
            "--env", "prepend:PATH=${tree:main}/bin",
            "--env", "prepend:PATH=${tree:main}/lib",
            "--env", "set:LANG=C",
            "--lock-env", "LANG",
            "--read", "system-certs",
            "--read", "timezone",
            "--network", "loopback",
            "--system-path",
            "--writable-tree", "main",
        )
    )
    var made = run(args)
    assert_equal(made.status, 0, made.err)
    var digest = String(made.out.strip())

    var shown = run(words("inspect", layout))
    assert_equal(shown.status, 0, shown.err)
    assert_equal(shown.err, "")
    var manifest = manifest_path(layout)
    var layer_digest = json_string(manifest, "/layers/0/digest")
    var layer_size = len(fs_read(blob_path(layout, layer_digest)))
    var config = config_path(layout)
    var want = String()
    want += "manifest " + digest + "\n"
    want += "artifact-type application/vnd.komira.js.bundle.v1\n"
    want += (
        "config " + json_string(manifest, "/config/digest")
        + " application/vnd.komira.js.bundle.config.v1+json "
        + json_value(manifest, "/config/size") + " bytes\n"
    )
    want += "bundle sample 1.0.0 darwin/arm64 macos>=14.0\n"
    want += "system-path true\n"
    want += "network loopback\n"
    want += "reads system-certs timezone\n"
    want += "writable-trees main\n"
    want += (
        "layer 0 main " + layer_digest + " " + String(layer_size)
        + " bytes application/vnd.komira.js.bundle.layer.v1.tar+zstd\n"
    )
    want += "  diff-id " + json_string(config, "/layers/0/diff_id") + "\n"
    want += "  entries 5\n"
    want += "  uncompressed-bytes " + json_value(config, "/layers/0/uncompressed_bytes") + "\n"
    want += "  license MIT\n"
    want += "  source-url https://example.invalid/main\n"
    want += "annotation org.example.a one\n"
    want += "annotation org.example.b two\n"
    want += "entrypoint tool ${tree:main}/bin/tool\n"
    want += "env prepend PATH ${tree:main}/bin:${tree:main}/lib locked=false\n"
    want += "env set LANG C locked=true\n"
    assert_equal(shown.out, want)
    work.remove()


def test_inspect_refuses_what_verify_refuses_before_any_layer() raises:
    """A manifest blob that no longer hashes to its digest is refused with
    `not the pinned`, exit 1, nothing on stdout."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var path = blob_path(made.layout, made.digest)
    var bytes = fs_read(path)
    bytes.append(32)
    fs_write_bytes(path, bytes)
    var shown = run(words("inspect", made.layout))
    assert_equal(shown.status, 1)
    assert_true(shown.err.find("not the pinned").or_else(-1) >= 0, shown.err)
    assert_equal(shown.out, "")
    work.remove()


def test_inspect_names_a_manifest_by_digest() raises:
    """`--digest` with the digest pack printed prints that manifest first."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var shown = run(words("inspect", made.layout, "--digest", made.digest))
    assert_equal(shown.status, 0, shown.err)
    assert_true(shown.out.startswith("manifest " + made.digest + "\n"), shown.out)
    work.remove()


def test_inspect_prints_a_hostile_annotation_as_one_escaped_line() raises:
    """An annotation whose key and value hold a newline, an escape, a backslash
    and a right-to-left override is printed escaped on one line each: one
    `manifest ` line, no raw escape or override, `\\u{xxxx}` and `\\\\` for the
    rest, keys in sorted order."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var edits = List[Edit]()
    edits.append(
        Edit.set(
            "annotations",
            '{"org.example.k":"x\\nmanifest sha256:fake\\u001b[31m back\\\\slash \\u202e",'
            '"org.example\\u001b.j":"plain"}',
        )
    )
    rewrite(made.layout, edits, List[Edit]())
    var shown = run(words("inspect", made.layout))
    assert_equal(shown.status, 0, shown.err)
    assert_equal(_count_prefix(shown.out, "manifest "), 1)
    assert_false(shown.out.find(chr(0x1B)).or_else(-1) >= 0)
    assert_false(shown.out.find(chr(0x202E)).or_else(-1) >= 0)
    var want = (
        "annotation org.example\\u{001b}.j plain\n"
        "annotation org.example.k x\\u{000a}manifest sha256:fake\\u{001b}[31m back\\\\slash \\u{202e}\n"
    )
    assert_true(shown.out.find(want).or_else(-1) >= 0, shown.out)
    work.remove()


def main() raises:
    test_inspect_prints_the_manifest_and_the_config()
    test_inspect_refuses_what_verify_refuses_before_any_layer()
    test_inspect_names_a_manifest_by_digest()
    test_inspect_prints_a_hostile_annotation_as_one_escaped_line()
    print("test_inspect: PASS")
