# =============================================================================
# test_docs.mojo: the `toml` blocks of the pages hold only keys the loaders
# know: the configuration file of `--config` and the pool file of
# `--agent-pool-config`.
#
# The ported cases of file/docs_keys_tests.rs
# (`the_toml_blocks_of_the_pages_hold_only_keys_the_loaders_know`,
# `the_pages_are_the_front_page_and_the_docs_but_those_of_agents`,
# `an_unknown_key_of_a_server_file_is_named_with_its_page_and_line`,
# `an_unknown_key_of_a_pool_table_is_named_with_its_page_and_line`,
# `an_unknown_key_of_a_pool_file_is_named_with_its_page_and_line` and
# `the_blocks_are_classified_by_their_top_level_keys`).
#
# Which pages: `README.md` and every `.md` file under `docs/` at any depth,
# but `docs/agents/`. Which blocks: a fenced block whose info string is exactly
# `toml`. A block is one TOML document; the first rule that fits decides: not
# TOML, skipped; a top-level key of the configuration file, a configuration
# file; a `name` and a `class`, a pool file; else skipped. A configuration file
# is walked table by table with the key sets the loader refuses an unknown
# field with; a pool file is read by `parse_pool_file`, and only its refusal of
# an unknown field is reported.
#
# The repository's own pages are staged under `pages/` in the directory the
# test runs in (`pages/README.md`, `pages/docs/...`); the scan of them fails
# when either is missing. The scan of a tree the test writes itself always
# runs.
# =============================================================================

from std.os import listdir, mkdir, remove, rmdir
from std.os.path import exists, isdir
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from toml import TomlKind, TomlValue, parse_toml

from js_config.keys import (
    artifact_keys,
    client_keys,
    joined_keys,
    joined_shape_keys,
    limit_keys,
    logs_keys,
    platform_keys,
    pool_keys,
    root_keys,
    server_keys,
    tailscale_keys,
    total_keys,
)
from js_config.pool_file import parse_pool_file
from js_config.text import contains_word, sorted_words
from js_config.text import joined as join_words

# The kinds of table the walk reads, by number.
comptime ROOT = 0
comptime SERVER = 1
comptime CLIENT = 2
comptime POOL = 3
comptime JOINED = 4
comptime SHAPE = 5
comptime NETWORK = 6
comptime ARTIFACT = 7
comptime LIMITS = 8
comptime TOTALS = 9
comptime PLATFORM = 10
comptime LOGS = 11

# How the value of a key that holds tables is walked.
comptime NO_CHILD = 0
comptime AS_TABLE = 1
comptime AS_EACH = 2
comptime AS_POOL = 3


@fieldwise_init
struct Child(Copyable, Movable):
    """How one key of a table is walked: the way, and the table kind."""

    var way: Int
    var spec: Int


@fieldwise_init
struct Unknown(Copyable, Movable):
    """A key a table does not know."""

    var key: String
    var path: String
    var known: String


@fieldwise_init
struct Block(Copyable, Movable):
    """A fenced block of a page."""

    var line: Int
    var info: String
    var body: List[String]


@fieldwise_init
struct Tally(Copyable, Movable):
    """How many blocks of each kind the pages hold."""

    var server: Int
    var pool: Int
    var skipped: Int


struct PageResult(Copyable, Movable):
    """The tally of a page and what is wrong with its keys."""

    var tally: Tally
    var failures: List[String]

    def __init__(out self):
        self.tally = Tally(0, 0, 0)
        self.failures = List[String]()


def _spec_keys(spec: Int) -> List[String]:
    """The keys a table of kind `spec` knows."""
    if spec == ROOT:
        return root_keys()
    if spec == SERVER:
        return server_keys()
    if spec == CLIENT:
        return client_keys()
    if spec == POOL:
        return pool_keys()
    if spec == JOINED:
        return joined_keys()
    if spec == SHAPE:
        return joined_shape_keys()
    if spec == NETWORK:
        return tailscale_keys()
    if spec == ARTIFACT:
        return artifact_keys()
    if spec == LIMITS:
        return limit_keys()
    if spec == TOTALS:
        return total_keys()
    if spec == PLATFORM:
        return platform_keys()
    return logs_keys()


def _child(spec: Int, key: String) -> Child:
    """How the value of `key` is walked in a table of kind `spec`."""
    if spec == ROOT:
        if key == "server":
            return Child(AS_TABLE, SERVER)
        if key == "client":
            return Child(AS_TABLE, CLIENT)
        if key == "pool":
            return Child(AS_POOL, POOL)
        if key == "budget":
            return Child(AS_EACH, TOTALS)
        if key == "platform":
            return Child(AS_TABLE, PLATFORM)
        if key == "logs":
            return Child(AS_TABLE, LOGS)
    elif spec == POOL:
        if key == "network":
            return Child(AS_TABLE, NETWORK)
        if key == "agent":
            return Child(AS_EACH, ARTIFACT)
        if key == "provider_limits":
            return Child(AS_EACH, LIMITS)
    elif spec == JOINED:
        if key == "shape":
            return Child(AS_TABLE, SHAPE)
    elif spec == NETWORK:
        if key == "binary":
            return Child(AS_TABLE, ARTIFACT)
    return Child(NO_CHILD, ROOT)


def _tables_of(value: TomlValue) raises -> List[TomlValue]:
    """The tables a value holds: itself when it is one, the tables among its
    items when it is an array, and none otherwise."""
    var out = List[TomlValue]()
    if value.kind() == TomlKind.TABLE:
        out.append(value.copy())
    elif value.kind() == TomlKind.ARRAY:
        for i in range(len(value)):
            var item = value.at(i).copy()
            if item.kind() == TomlKind.TABLE:
                out.append(item^)
    return out^


def _walk(
    table: TomlValue, spec: Int, head: String, mut found: List[Unknown]
) raises:
    """Collects into `found` every key of `table` that kind `spec` does not
    know, and walks the tables of the keys it does; `head` is the path of
    `table`, ending in `.` unless it is the root."""
    var known = _spec_keys(spec)
    var keys = sorted_words(table.keys())
    for k in range(len(keys)):
        var key = keys[k].copy()
        if not contains_word(known, key):
            found.append(Unknown(key.copy(), head + key, join_words(known, ", ")))
            continue
        var child = _child(spec, key)
        if child.way == NO_CHILD:
            continue
        var value = table.get(key).copy()
        var inners = _tables_of(value)
        for i in range(len(inners)):
            var inner = inners[i].copy()
            if child.way == AS_TABLE:
                _walk(inner, child.spec, head + key + ".", found)
            elif child.way == AS_EACH:
                var names = sorted_words(inner.keys())
                for n in range(len(names)):
                    var entry = inner.get(names[n]).copy()
                    var items = _tables_of(entry)
                    for j in range(len(items)):
                        _walk(
                            items[j],
                            child.spec,
                            head + key + "." + names[n] + ".",
                            found,
                        )
            else:
                var which = POOL
                if inner.has("kind"):
                    which = JOINED
                _walk(inner, which, head + key + ".", found)


def _is_space(b: UInt8) -> Bool:
    """Whether `b` is ASCII white space, as Rust's `trim` counts it: space,
    tab, line feed, vertical tab, form feed and carriage return."""
    return b == UInt8(32) or (b >= UInt8(9) and b <= UInt8(13))


def _trim_start(text: String) -> String:
    """`text` without its leading white space."""
    var bytes = text.as_bytes()
    var i = 0
    while i < len(bytes) and _is_space(bytes[i]):
        i += 1
    return String(text[byte=i:])


def _trim(text: String) -> String:
    """`text` without its leading and trailing white space."""
    var start = _trim_start(text)
    var bytes = start.as_bytes()
    var end = len(bytes)
    while end > 0 and _is_space(bytes[end - 1]):
        end -= 1
    return String(start[byte=0:end])


def _first_word(line: String) -> String:
    """The first word of a line of a block: its key, or the first name of its
    table header."""
    var start = _trim_start(line)
    var bytes = start.as_bytes()
    var i = 0
    while i < len(bytes) and bytes[i] == UInt8(ord("[")):
        i += 1
    var j = i
    while j < len(bytes):
        var b = bytes[j]
        if (
            b == UInt8(ord(" "))
            or b == UInt8(ord("\t"))
            or b == UInt8(ord("="))
            or b == UInt8(ord("]"))
            or b == UInt8(ord("."))
        ):
            break
        j += 1
    return String(start[byte=i:j])


def _line_of(block: Block, key: String) -> Int:
    """The line of the page where the block spells `key`: the first line that
    starts with it (as a key, or as the table `[key]` or `[[key]]`), else the
    first that holds it; the block's first line when none does."""
    var at = -1
    for i in range(len(block.body)):
        if _first_word(block.body[i]) == key:
            at = i
            break
    if at < 0:
        for i in range(len(block.body)):
            if block.body[i].find(key).or_else(-1) >= 0:
                at = i
                break
    if at < 0:
        at = 0
    return block.line + 1 + at


def _blocks(text: String) -> List[Block]:
    """The fenced blocks of `text`: from a line that starts (after its
    indentation) with three backticks to the next such line. A block that is
    not closed is left out."""
    var found = List[Block]()
    var is_open = False
    var open_line = 0
    var open_info = String()
    var open_body = List[String]()
    var pieces = text.split("\n")
    for index in range(len(pieces)):
        var line = String(pieces[index])
        # As `str::lines` does: a line ends at `\n`, and one `\r` before it
        # goes too (not on the last piece, which no `\n` ends).
        if index + 1 < len(pieces) and line.endswith("\r"):
            var bare = String(line[byte = 0 : line.byte_length() - 1])
            line = bare^
        var trimmed = _trim_start(line)
        if trimmed.startswith("```"):
            if is_open:
                found.append(Block(open_line, open_info.copy(), open_body.copy()))
                is_open = False
            else:
                is_open = True
                open_line = index + 1
                open_info = _trim(String(trimmed[byte=3:]))
                open_body = List[String]()
        elif is_open:
            open_body.append(line^)
    return found^


def _parsed(body: String) -> Optional[TomlValue]:
    """The block's body as a TOML table, none when it is not TOML."""
    try:
        return parse_toml(body.as_bytes())
    except:
        return None


def _pool_file_refusal(body: String) -> Optional[String]:
    """The reason the pool file loader refuses `body` with, none when it loads."""
    try:
        _ = parse_pool_file(body)
    except e:
        return e.reason.copy()
    return None


def _has_root_key(table: TomlValue) -> Bool:
    for key in root_keys():
        if table.has(key):
            return True
    return False


def _less(a: Int, b: String, c: Int, d: String) -> Bool:
    """Whether (`a`, `b`) sorts before (`c`, `d`): by line, then by text."""
    if a != c:
        return a < c
    return b < d


def check_page(file: String, text: String) raises -> PageResult:
    """The tally of the `toml` blocks of the page `file` (its path from the
    repository root) whose text is `text`, and what is wrong with their keys,
    each as `file:line: key: reason`."""
    var result = PageResult()
    var blocks = _blocks(text)
    for b in range(len(blocks)):
        var block = blocks[b].copy()
        if block.info != "toml":
            continue
        var body = join_words(block.body, "\n")
        var table = _parsed(body)
        if not table:
            result.tally.skipped += 1
            continue
        var doc = table.value().copy()
        if _has_root_key(doc):
            result.tally.server += 1
            var unknown = List[Unknown]()
            _walk(doc, ROOT, "", unknown)
            var lines = List[Int]()
            var texts = List[String]()
            for u in range(len(unknown)):
                var line = _line_of(block, unknown[u].key)
                var failure = (
                    file
                    + ":"
                    + String(line)
                    + ": "
                    + unknown[u].path
                    + ": unknown field; known: "
                    + unknown[u].known
                )
                var at = len(lines)
                while at > 0 and _less(line, failure, lines[at - 1], texts[at - 1]):
                    at -= 1
                lines.insert(at, line)
                texts.insert(at, failure)
            for t in range(len(texts)):
                result.failures.append(texts[t].copy())
        elif doc.has("name") and doc.has("class"):
            result.tally.pool += 1
            var refusal = _pool_file_refusal(body)
            if refusal:
                var message = refusal.value().copy()
                var marker = String("unknown field `")
                var at = message.find(marker).or_else(-1)
                if at >= 0:
                    var from_ = at + marker.byte_length()
                    var rest = String(message[byte=from_:])
                    var stop = rest.find("`").or_else(-1)
                    var key = String(rest[byte=0:stop]) if stop >= 0 else rest.copy()
                    var line = _line_of(block, key)
                    result.failures.append(
                        file
                        + ":"
                        + String(line)
                        + ": "
                        + key
                        + ": unknown field of a pool file"
                    )
        else:
            result.tally.skipped += 1
    return result^


def pages(root: String) raises -> List[String]:
    """The pages under `root`: `README.md` and the `.md` files under `docs/`
    but those under `docs/agents/`, in path order."""
    var found = List[String]()
    found.append(root + "/README.md")
    var agents = root + "/docs/agents"
    var folders = List[String]()
    folders.append(root + "/docs")
    while len(folders) > 0:
        var folder = folders.pop()
        var names = listdir(folder)
        for n in range(len(names)):
            var path = folder + "/" + names[n]
            if path == agents:
                continue
            if isdir(path):
                folders.append(path^)
            elif path.endswith(".md"):
                found.append(path^)
    return sorted_words(found^)


def require_pages(root: String) raises:
    """Raises unless `root` holds `README.md` and a `docs` directory."""
    if not exists(root + "/README.md"):
        raise Error("the pages are not staged: " + root + "/README.md is missing")
    if not isdir(root + "/docs"):
        raise Error("the pages are not staged: " + root + "/docs is missing")


def scan(root: String) raises -> PageResult:
    """The tally of every page under `root` and the failures of all of them;
    a page is named by its path from `root`."""
    var total = PageResult()
    require_pages(root)
    var listing = pages(root)
    var cut = root.byte_length() + 1
    for p in range(len(listing)):
        var name = String(listing[p][byte=cut:])
        var text = String()
        with open(listing[p], "r") as f:
            text = f.read()
        var one = check_page(name, text)
        total.tally.server += one.tally.server
        total.tally.pool += one.tally.pool
        total.tally.skipped += one.tally.skipped
        for i in range(len(one.failures)):
            total.failures.append(one.failures[i].copy())
    return total^


def _page(blocks: List[String]) -> String:
    """The text of a page that holds `blocks`, each a body between `toml`
    fences."""
    var text = String("# Page\n\n")
    for i in range(len(blocks)):
        text += "```toml\n" + blocks[i] + "```\n\n"
    return text^


def _one(block: String) -> String:
    var blocks = List[String]()
    blocks.append(block)
    return _page(blocks)


def _unknown(path: String, known: List[String]) -> String:
    """The loader's reason for a key a table with the keys `known` does not
    know."""
    return path + ": unknown field; known: " + join_words(known, ", ")


def _failures(file: String, text: String) raises -> List[String]:
    return check_page(file, text).failures.copy()


def _expect(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


# ---- the pages --------------------------------------------------------------


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _tree() raises -> String:
    """A directory of pages: the front page, a page at the top of `docs/`, one
    deeper, a page of `docs/agents/` (also deeper), and a file that is not a
    page."""
    var root = mkdtemp()
    mkdir(root + "/docs")
    mkdir(root + "/docs/deep")
    mkdir(root + "/docs/agents")
    mkdir(root + "/docs/agents/more")
    _write(root + "/README.md", _one('[server]\nlisten = "127.0.0.1:7300"\n'))
    _write(root + "/docs/b.md", _one("[server]\nbogus = 1\n"))
    _write(root + "/docs/deep/z.md", _one('name = "gpu"\nclass = "whole-node"\nmax_machines = 2\nbogus = 1\n\n[shape]\ncpu_millis = 1\nmemory_bytes = 1\n'))
    _write(root + "/docs/notes.txt", _one("[server]\nbogus = 1\n"))
    _write(root + "/docs/agents/shared-core.md", _one("[server]\nbogus = 1\n"))
    _write(root + "/docs/agents/more/x.md", _one("[server]\nbogus = 1\n"))
    return root^


def _scrub(root: String) raises:
    """Removes the tree `_tree` made."""
    remove(root + "/docs/agents/more/x.md")
    rmdir(root + "/docs/agents/more")
    remove(root + "/docs/agents/shared-core.md")
    rmdir(root + "/docs/agents")
    remove(root + "/docs/notes.txt")
    remove(root + "/docs/deep/z.md")
    rmdir(root + "/docs/deep")
    remove(root + "/docs/b.md")
    rmdir(root + "/docs")
    remove(root + "/README.md")
    rmdir(root)


def test_the_pages_are_the_front_page_and_the_docs_but_those_of_agents() raises:
    var root = _tree()
    var found = pages(root)
    var scanned = scan(root)
    _scrub(root)
    assert_equal(len(found), 3)
    assert_equal(found[0], root + "/README.md")
    assert_equal(found[1], root + "/docs/b.md")
    assert_equal(found[2], root + "/docs/deep/z.md")
    assert_equal(scanned.tally.server, 2)
    assert_equal(scanned.tally.pool, 1)
    assert_equal(scanned.tally.skipped, 0)
    _expect(
        scanned.failures,
        [
            "docs/b.md:5: "
            + _unknown("server.bogus", server_keys()),
            "docs/deep/z.md:7: bogus: unknown field of a pool file",
        ],
    )


def _named(found: List[String], name: String) -> Bool:
    """Whether `name` is among the pages `found`."""
    for i in range(len(found)):
        if found[i] == name:
            return True
    return False


def _refusal(root: String) -> String:
    """The reason scanning `root` raises with, empty when it does not."""
    try:
        _ = scan(root)
    except e:
        return String(e)
    return String()


def test_a_missing_front_page_or_docs_directory_fails_the_scan() raises:
    var empty = mkdtemp()
    assert_equal(
        _refusal(empty),
        "the pages are not staged: " + empty + "/README.md is missing",
    )
    _write(empty + "/README.md", "# Page\n")
    assert_equal(
        _refusal(empty),
        "the pages are not staged: " + empty + "/docs is missing",
    )
    remove(empty + "/README.md")
    rmdir(empty)


def test_the_toml_blocks_of_the_pages_hold_only_keys_the_loaders_know() raises:
    var found = pages("pages")
    assert_true(_named(found, "pages/README.md"))
    assert_true(_named(found, "pages/docs/design/configuration.md"))
    assert_true(_named(found, "pages/docs/runbooks/first-live-launch.md"))
    assert_false(_named(found, "pages/docs/agents/shared-core.md"))
    for i in range(len(found)):
        assert_false(found[i].startswith("pages/docs/agents/"))
        assert_true(found[i].endswith(".md"))
    var total = scan("pages")
    assert_equal(join_words(total.failures, "\n"), "")
    assert_true(total.tally.server >= 8)
    assert_true(total.tally.pool >= 2)


# ---- the keys of a block ----------------------------------------------------


def test_an_unknown_key_of_a_server_file_is_named_with_its_page_and_line() raises:
    var top = check_page(
        "docs/a.md",
        _one('[server]\nlisten = "127.0.0.1:7300"\n\n[bogus]\nx = 1\n'),
    )
    assert_equal(top.tally.server, 1)
    assert_equal(top.tally.pool, 0)
    assert_equal(top.tally.skipped, 0)
    _expect(top.failures, ["docs/a.md:7: " + _unknown("bogus", root_keys())])
    _expect(
        _failures(
            "docs/b.md", _one('[server]\nlisten = "127.0.0.1:7300"\nlistn = "b"\n')
        ),
        ["docs/b.md:6: " + _unknown("server.listn", server_keys())],
    )
    _expect(
        _failures(
            "docs/c.md",
            _one(
                '[[client]]\nname = "a"\n\n[[client]]\nname = "b"\ntoken = "c"\n'
            ),
        ),
        ["docs/c.md:9: " + _unknown("client.token", client_keys())],
    )
    _expect(
        _failures("docs/d.md", _one('[logs]\nsink = "none"\nsinks = 1\n')),
        ["docs/d.md:6: " + _unknown("logs.sinks", logs_keys())],
    )
    _expect(
        _failures(
            "docs/e.md",
            _one(
                '[server]\nlisten = "127.0.0.1:7300"\ntick = "5s"\n\n[[client]]\nname'
                ' = "a"\n\n[logs]\nsink = "none"\n'
            ),
        ),
        List[String](),
    )


def test_an_unknown_key_of_a_pool_table_is_named_with_its_page_and_line() raises:
    var pool = _one(
        '[[pool]]\nname = "a"\nmax_instancs = 3\n\n'
        + '[pool.provider]\nkind = "x"\nanything = 1\n\n'
        + '[pool.network]\nkind = "tailscale"\ntagg = "t"\n\n'
        + '[pool.network.binary]\nurl = "u"\nsha = "s"\n\n'
        + '[pool.agent.x86_64]\nurl = "u"\nhash = "h"\n\n'
        + "[pool.provider_limits.aws]\nmax_machine = 1\n"
    )
    _expect(
        _failures("docs/a.md", pool),
        [
            "docs/a.md:6: " + _unknown("pool.max_instancs", pool_keys()),
            "docs/a.md:14: " + _unknown("pool.network.tagg", tailscale_keys()),
            "docs/a.md:18: "
            + _unknown("pool.network.binary.sha", artifact_keys()),
            "docs/a.md:22: "
            + _unknown("pool.agent.x86_64.hash", artifact_keys()),
            "docs/a.md:25: "
            + _unknown("pool.provider_limits.aws.max_machine", limit_keys()),
        ],
    )
    var joined = _one(
        '[[pool]]\nkind = "joined"\nname = "j"\nmax_instances = 1\n\n'
        + "[pool.shape]\ncpu_millis = 1\nmemory = 2\n"
    )
    _expect(
        _failures("docs/b.md", joined),
        [
            "docs/b.md:7: " + _unknown("pool.max_instances", joined_keys()),
            "docs/b.md:11: " + _unknown("pool.shape.memory", joined_shape_keys()),
        ],
    )
    var inline = _one(
        '[[pool]]\nname = "a"\nnetwork = { kind = "default", tagg = 1 }\n'
    )
    _expect(
        _failures("docs/c.md", inline),
        ["docs/c.md:6: " + _unknown("pool.network.tagg", tailscale_keys())],
    )
    var others = _one(
        '[budget.aws]\nmax_spend_per_day_total = "1.00"\nmax_spend = "2"\n\n'
        + '[[platform]]\nname = "p"\nkind = "k"\nmachine_provider = []\n\n'
        + '[[machine_provider]]\nname = "m"\nkind = "aws"\nregion = "anywhere"\n'
    )
    _expect(
        _failures("docs/d.md", others),
        [
            "docs/d.md:6: " + _unknown("budget.aws.max_spend", total_keys()),
            "docs/d.md:11: "
            + _unknown("platform.machine_provider", platform_keys()),
        ],
    )


def test_an_unknown_key_of_a_pool_file_is_named_with_its_page_and_line() raises:
    var top = check_page(
        "docs/a.md",
        _one(
            'name = "gpu"\nclass = "whole-node"\nmax_machines = 2\nbogus = 1\n\n'
            "[shape]\ncpu_millis = 1\nmemory_bytes = 1\n"
        ),
    )
    assert_equal(top.tally.server, 0)
    assert_equal(top.tally.pool, 1)
    assert_equal(top.tally.skipped, 0)
    _expect(top.failures, ["docs/a.md:7: bogus: unknown field of a pool file"])
    _expect(
        _failures(
            "docs/b.md",
            _one(
                'name = "gpu"\nclass = "whole-node"\nmax_machines = 2\n\n'
                "[shape]\ncpu_millis = 1\nmemory_bytes = 1\ncores = 3\n"
            ),
        ),
        ["docs/b.md:11: cores: unknown field of a pool file"],
    )
    # A file that is wrong in another way is the loader's own tests' business.
    _expect(
        _failures("docs/c.md", _one('name = "gpu"\nclass = "whole-node"\n')),
        List[String](),
    )
    _expect(
        _failures(
            "docs/d.md",
            _one(
                'name = "gpu"\nclass = "whole-node"\nmax_machines = 2\n\n'
                "[shape]\ncpu_millis = 1000\nmemory_bytes = 1073741824\n"
            ),
        ),
        List[String](),
    )


def test_the_blocks_are_classified_by_their_top_level_keys() raises:
    var lines = List[String]()
    lines.append("# Page")
    lines.append("```toml")
    lines.append("[server]")
    lines.append("bogus = 1")
    lines.append("```")
    lines.append("```toml ignore (a sketch with an unknown key)")
    lines.append("[server]")
    lines.append("bogus = 1")
    lines.append("```")
    lines.append("```json")
    lines.append('{ "server": 1 }')
    lines.append("```")
    lines.append("  ```toml")
    lines.append('  name = "a"')
    lines.append('  class = "b"')
    lines.append("  ```")
    lines.append("```toml")
    lines.append("[dependencies]")
    lines.append('js-types = "1"')
    lines.append("```")
    lines.append("```toml")
    lines.append('name = "only a name"')
    lines.append("```")
    lines.append("```toml")
    lines.append("this is not toml")
    lines.append("```")
    lines.append("```toml")
    lines.append("server = 1")
    lines.append("pool = [1]")
    lines.append("budget = { aws = 1 }")
    lines.append("```")
    lines.append("```toml")
    lines.append("[server]")
    lines.append("bogus = 1")
    lines.append("")
    var result = check_page("docs/a.md", join_words(lines, "\n"))
    assert_equal(result.tally.server, 2)
    assert_equal(result.tally.pool, 1)
    assert_equal(result.tally.skipped, 3)
    _expect(
        result.failures,
        ["docs/a.md:4: " + _unknown("server.bogus", server_keys())],
    )


def test_a_page_with_crlf_line_ends_is_read_like_one_with_lf() raises:
    var lf = String(
        "# Page\n\n```toml\n[server]\nlisten = \"127.0.0.1:7300\"\nbogus = 1\n```\n"
    )
    var crlf = lf.replace("\n", "\r\n")
    var want = List[String]()
    want.append("docs/a.md:6: " + _unknown("server.bogus", server_keys()))
    _expect(_failures("docs/a.md", lf), want.copy())
    var result = check_page("docs/a.md", crlf)
    assert_equal(result.tally.server, 1)
    assert_equal(result.tally.skipped, 0)
    _expect(result.failures, want.copy())
    # An info string is trimmed of all white space, a carriage return too.
    var padded = check_page(
        "docs/b.md",
        "```toml \t\r\n[server]\r\nbogus = 1\r\n```\r\n",
    )
    assert_equal(padded.tally.server, 1)
    assert_equal(len(padded.failures), 1)


def test_an_empty_block_is_neither_a_server_file_nor_a_pool_file() raises:
    var result = check_page("docs/a.md", _one(""))
    assert_equal(result.tally.server, 0)
    assert_equal(result.tally.pool, 0)
    assert_equal(result.tally.skipped, 1)
    assert_equal(len(result.failures), 0)


def test_a_block_that_never_closes_is_left_out() raises:
    var result = check_page("docs/a.md", "```toml\n[server]\nbogus = 1\n")
    assert_equal(result.tally.server, 0)
    assert_equal(result.tally.skipped, 0)
    assert_equal(len(result.failures), 0)


def test_a_key_is_found_on_the_line_that_holds_it_when_none_starts_with_it() raises:
    var page = _one(
        '[server]\nlisten = "127.0.0.1:7300"\n\n[pool.x]\nbogus_key = 1\n'
    )
    _expect(
        _failures("docs/a.md", page),
        ["docs/a.md:7: " + _unknown("pool.x", pool_keys())],
    )


def main() raises:
    test_the_pages_are_the_front_page_and_the_docs_but_those_of_agents()
    test_a_missing_front_page_or_docs_directory_fails_the_scan()
    test_a_page_with_crlf_line_ends_is_read_like_one_with_lf()
    test_the_toml_blocks_of_the_pages_hold_only_keys_the_loaders_know()
    test_an_unknown_key_of_a_server_file_is_named_with_its_page_and_line()
    test_an_unknown_key_of_a_pool_table_is_named_with_its_page_and_line()
    test_an_unknown_key_of_a_pool_file_is_named_with_its_page_and_line()
    test_the_blocks_are_classified_by_their_top_level_keys()
    test_an_empty_block_is_neither_a_server_file_nor_a_pool_file()
    test_a_block_that_never_closes_is_left_out()
    test_a_key_is_found_on_the_line_that_holds_it_when_none_starts_with_it()
    print("test_docs: PASS")
