# =============================================================================
# test_image.mojo: reading the config the store keeps for an image
# (`kept_config`), over files of the test's own.
#
# Catches: see the line before each test.
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_true

from js_agent_crun.image import CONFIG_LIMIT_BYTES, config_path, kept_config
from libc.posix_io import RawWriteFd

comptime DIGEST: StaticString = "sha256:abababababababababababababababababababababababababababababababab"


def _remove_tree(path: String):
    """Removes `path` and everything under it (a link is removed, not
    followed); what cannot be removed is left."""
    try:
        if islink(path) or not isdir(path):
            remove(path)
            return
        var names = listdir(path)
        for i in range(len(names)):
            _remove_tree(path + "/" + names[i])
        rmdir(path)
    except:
        pass


def _put(path: String, body: List[UInt8]) raises:
    """Makes the file `path` hold `body`."""
    var file = RawWriteFd.open_truncate(path)
    if len(body) > 0:
        file.write_bytes(Span(body))
    file.close()


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _refusal(dir: String) -> String:
    """The text of the refusal of the config kept in `dir` for `DIGEST`; empty
    when it is read."""
    try:
        _ = kept_config(dir, String(DIGEST))
    except e:
        return e.message.copy()
    return String()


# Catches: a kept config that is not read as the image's own, or a file of bytes that are not UTF-8 text turned into text
# without a look: the config that is there is read; one whose bytes are not UTF-8 is refused with the words of a failed
# read (as `read_to_string` gives in the Rust) and names the file; so are one that is too big and one that is not there.
def test_a_kept_config_that_is_not_utf8_text_is_refused() raises:
    var dir = realpath(mkdtemp())
    var path = config_path(dir, String(DIGEST))
    _put(path, _bytes('{"config":{"Entrypoint":["/bin/tool"]},"rootfs":{"diff_ids":[]}}'))
    var config = kept_config(dir, String(DIGEST))
    var args = List[String]()
    args.append("--go")
    var argv = config.argv(args)
    assert_equal(len(argv), 2)
    assert_equal(argv[0], "/bin/tool")
    assert_equal(argv[1], "--go")
    var prefix = "the config kept for the image cannot be read: " + path + ": "

    var not_text = _bytes('{"config":{"Entrypoint":["/bin/')
    not_text.append(0xFF)
    var tail = _bytes('"]}}')
    not_text.extend(Span(tail))
    _put(path, not_text)
    assert_equal(_refusal(dir), prefix + "stream did not contain valid UTF-8")

    _put(path, List[UInt8](length=CONFIG_LIMIT_BYTES + 1, fill=UInt8(32)))
    assert_equal(_refusal(dir), prefix + "too big")

    remove(path)
    assert_true(_refusal(dir).startswith(prefix), _refusal(dir))
    _remove_tree(dir)


def main() raises:
    test_a_kept_config_that_is_not_utf8_text_is_refused()
    print("test_image: PASS")
