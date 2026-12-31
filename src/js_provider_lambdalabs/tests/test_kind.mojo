# =============================================================================
# test_kind.mojo: the `lambdalabs` kind: a provider table checked offline and
# turned into a provider.
#
# The port of crates/js-provider-lambdalabs/tests/offline/kind.rs, all nine
# tests by name, and one test of the order of the row warnings. The key file is read through an injected `SecretFiles` and the
# client is built and never used, so no test touches a network.
#
# The API assumed of `js_provider_lambdalabs.kind`:
#   - `Refused(field, reason)`: the error `build` raises (`field`, `reason`).
#   - `trait SecretFiles`: `def read(self, path: String) raises -> List[UInt8]`;
#     it raises an `Error` whose text is the reason the file was refused.
#   - `Context[F: SecretFiles, C: Clock](scheduler, max_machines: Int, live:
#     Bool, clock, files)`.
#   - `build[F, C](table: TomlValue, ctx: Context[F, C]) raises Refused ->
#     Built[HttpApi, C]`.
#   - `Built[A, C]`: `provider`, `gpus: UInt64`, `gpu_class: Model` and
#     `warnings: List[String]` (the Rust code logs these; here they are data,
#     one per `types` row that carries `gpu` or `gpus`).
# The Rust test reads the warning from a captured log; here the exact words are
# compared with `Built.warnings`.
# =============================================================================

from clock import ManualClock
from std.testing import assert_equal, assert_false, assert_true
from toml import TomlValue, parse_toml

from js_elastic import Acquired, Reason, Refusal, RefusalCode, SchedulerId
from js_types import NVIDIA_A10, NVIDIA_A100, NVIDIA_H100

from js_provider_lambdalabs import HttpApi
from js_provider_lambdalabs.kind import Built, Context, DEFAULT_API_URL, Refused, SecretFiles, build, build_logging
from js_provider_lambdalabs.rig import ask_as

comptime _KEY_FILE = "/run/credentials/js/lambda-key"
comptime _SECRET = "LAMBDA-KEY-VALUE-7f3a"
comptime _TYPES = 'types = [{ name = "gpu_1x_a10" }]'
comptime _KNOWN = "api_key_file, regions, types, ssh_key, api_url"
comptime _LOOPBACK = 'api_url = "http://127.0.0.1:9"'


def _bytes(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


struct _Files(SecretFiles, Copyable, Movable):
    """A reader of secret files over a fixed list: a path, what it holds and,
    when it is not empty, the reason the file is refused."""

    var paths: List[String]
    var contents: List[List[UInt8]]
    var errors: List[String]

    def __init__(out self):
        self.paths = List[String]()
        self.contents = List[List[UInt8]]()
        self.errors = List[String]()

    def add(mut self, path: String, content: List[UInt8], error: String):
        self.paths.append(path)
        self.contents.append(content.copy())
        self.errors.append(error)

    def read(self, path: String) raises -> List[UInt8]:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                if self.errors[i] != "":
                    raise Error(self.errors[i])
                return self.contents[i].copy()
        raise Error(path + ": no such file")


def _files(key: List[UInt8]) -> _Files:
    var files = _Files()
    files.add(_KEY_FILE, key, "")
    return files^


def _context(files: _Files, live: Bool) raises -> Context[_Files, ManualClock]:
    return Context[_Files, ManualClock](
        scheduler=SchedulerId.new("sched-one"),
        max_machines=4,
        live=live,
        clock=ManualClock(),
        files=files.copy(),
    )


def _table(text: String) raises -> TomlValue:
    return parse_toml(text.as_bytes())


def _with_key(rest: String) raises -> TomlValue:
    """A table with the key file and `rest` after it."""
    return _table('api_key_file = "' + _KEY_FILE + '"\n' + rest)


def _built(table: TomlValue, live: Bool) raises -> Built[HttpApi, ManualClock]:
    var files = _files(_bytes(_SECRET + "\n"))
    var ctx = _context(files, live)
    try:
        return build(table, ctx)
    except refused:
        raise Error(refused.field + ": " + refused.reason)


def _refused_by(table: TomlValue, files: _Files) raises -> Refused:
    """The refusal of `build`; fails when the table was accepted."""
    var ctx = _context(files, False)
    try:
        _ = build(table, ctx)
    except refused:
        return refused^
    raise Error("the table should be refused")


def _refusal(table: TomlValue) raises -> Refused:
    return _refused_by(table, _files(_bytes(_SECRET)))


def _expect(table: TomlValue, field: String, reason: String) raises:
    var refused = _refusal(table)
    assert_equal(refused.field, field)
    assert_equal(refused.reason, reason)


def _why(answer: Acquired, code: RefusalCode, var reason: Reason) raises:
    assert_equal(answer, Acquired.Refused(Refusal(code=code, reason=reason^)))


def _repeat(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def test_a_pool_floor_comes_from_the_catalog_table() raises:
    """One A10 type gives the A10 family and one GPU; A100 types of 8, 1 and 4
    GPUs in any order give the A100 family and the least count, 1; two
    variants of one family (40 GB and 80 GB SXM4) are one model; one 8x H100
    type gives 8."""
    var one = _built(_with_key(_TYPES), False)
    assert_equal(one.gpus, UInt64(1))
    assert_equal(one.gpu_class.as_str(), String(NVIDIA_A10))
    var rows: List[String] = [
        'types = [{ name = "gpu_8x_a100" }, { name = "gpu_1x_a100" }, { name = "gpu_4x_a100" }]',
        'types = [{ name = "gpu_1x_a100" }, { name = "gpu_8x_a100" }]',
        'types = [{ name = "gpu_8x_a100_80gb_sxm4" }, { name = "gpu_1x_a100_sxm4" }]',
    ]
    for text in rows:
        var several = _built(_with_key(text), False)
        assert_equal(several.gpus, UInt64(1), text)
        assert_equal(several.gpu_class.as_str(), String(NVIDIA_A100), text)
    var eight = _built(_with_key('types = [{ name = "gpu_8x_h100_sxm5" }]'), False)
    assert_equal(eight.gpus, UInt64(8))
    assert_equal(eight.gpu_class.as_str(), String(NVIDIA_H100))


def test_a_pool_mixing_two_models_is_refused() raises:
    """Types of two models are refused at the second type's name, naming both
    canonical models; a listed type the catalog table does not know is refused
    naming `types[i].name`."""
    var mixed = 'types = [{ name = "gpu_1x_a10" }, { name = "gpu_1x_h100_pcie" }]'
    _expect(
        _with_key(mixed),
        "types[2].name",
        'a pool has one gpu model; types[1] ("gpu_1x_a10") has "nvidia-a10", "gpu_1x_h100_pcie" has "nvidia-h100"',
    )
    var unknown = 'types = [{ name = "gpu_1x_a10" }, { name = "gpu_1x_rtx6000" }]'
    _expect(
        _with_key(unknown),
        "types[2].name",
        '"gpu_1x_rtx6000" is not an instance type this release knows the GPUs of; the known types are listed in'
        " js-provider-lambdalabs",
    )


def test_an_old_types_row_with_gpu_fields_is_accepted_and_the_fields_ignored() raises:
    """A `types` row written for an earlier release, with `gpu` and `gpus` of
    any value, builds with the catalog table's model and count and yields one
    warning per such row naming the row and its type; a row without them
    yields none."""
    var text = 'types = [{ name = "gpu_1x_a10", gpu = "nvidia-bogus", gpus = 7 }]'
    var old = _built(_with_key(text), False)
    assert_equal(old.gpus, UInt64(1))
    assert_equal(old.gpu_class.as_str(), String(NVIDIA_A10))
    assert_equal(len(old.warnings), 1)
    assert_equal(
        old.warnings[0],
        "types[1] (gpu_1x_a10): gpu and gpus are ignored; the GPU facts of an instance type come from"
        " js-provider-lambdalabs, so remove them from the row",
    )
    var rows: List[String] = [
        '{ name = "gpu_1x_a100", gpu = 3 }',
        '{ name = "gpu_1x_a100", gpus = "two" }',
        '{ name = "gpu_1x_a100", gpu = "", gpus = 0 }',
    ]
    for row in rows:
        var with_row = 'types = [{ name = "gpu_8x_a100" }, ' + row + "]"
        var made = _built(_with_key(with_row), False)
        assert_equal(made.gpus, UInt64(1), row)
        assert_equal(made.gpu_class.as_str(), String(NVIDIA_A100), row)
        assert_equal(len(made.warnings), 1, row)
        assert_true(made.warnings[0].startswith("types[2] (gpu_1x_a100): "), made.warnings[0])
    assert_equal(len(_built(_with_key(_TYPES), False).warnings), 0)


def test_every_optional_key_builds() raises:
    """A table with every optional key builds: `regions`, `ssh_key` and an
    `api_url` on the loopback interface, which the client accepts over plain
    http."""
    var text = _TYPES + '\nregions = ["us-west-1", "us-east-1"]\nssh_key = "my-key"\n' + _LOOPBACK
    assert_equal(_built(_with_key(text), False).gpus, UInt64(1))


def test_launch_decides_the_second_lock_and_the_rest_reaches_the_provider() raises:
    """A pool in `plan` builds a provider that is not enabled (acquire is
    `Denied`/`Disabled`); a pool in `live` builds one that is, so the same
    acquire is `Shape`/`NotAllowed` for an offer outside `types`; a machine
    named for another scheduler is refused for its name, and a region outside
    `regions` is not allowed. Each refusal is before any call to the API."""
    var text = _TYPES + '\nregions = ["us-west-1"]\n' + _LOOPBACK
    var table = _with_key(text)
    var plan = _built(table, False)
    var outside = ask_as("sched-one", "acquire-1")
    outside.offer.id = "gpu_9x_unknown"
    outside.offer.zone = Optional[String]("us-west-1")
    _why(plan.provider.acquire(outside), RefusalCode.Denied, Reason.Disabled())
    var live = _built(table, True)
    _why(live.provider.acquire(outside), RefusalCode.Shape, Reason.NotAllowed())
    var foreign = ask_as("sched-two", "acquire-1")
    foreign.offer.id = "gpu_1x_a10"
    foreign.offer.zone = Optional[String]("us-west-1")
    _why(live.provider.acquire(foreign), RefusalCode.Shape, Reason.Name())
    var elsewhere = ask_as("sched-one", "acquire-1")
    elsewhere.offer.id = "gpu_1x_a10"
    elsewhere.offer.zone = Optional[String]("us-east-1")
    _why(live.provider.acquire(elsewhere), RefusalCode.Shape, Reason.NotAllowed())


def test_each_fault_of_the_table_names_its_field() raises:
    """An unknown field (with the known ones), a missing key file or `types`,
    a field of the wrong type, and an `api_url` the client cannot use are each
    refused naming the field."""
    _expect(_with_key(_TYPES + '\napi_keyfile = "x"'), "api_keyfile", "unknown field; known: " + _KNOWN)
    _expect(_table(_TYPES), "api_key_file", "required")
    _expect(_table("api_key_file = 3\n" + _TYPES), "api_key_file", "must be a string")
    _expect(_with_key(""), "types", "required")
    _expect(_with_key('types = "gpu_1x_a10"'), "types", "must be an array of tables")
    _expect(_with_key("types = []"), "types", "must list at least one type")
    var name_rule = "the ssh key name must be 1 to 64 printable ASCII characters"
    var region_rule = "a region is 1 to 64 lower case letters, digits or '-'"
    _expect(_with_key(_TYPES + "\nssh_key = 3"), "ssh_key", "must be a string")
    _expect(_with_key(_TYPES + '\nssh_key = "two words"'), "ssh_key", name_rule)
    _expect(_with_key(_TYPES + '\nregions = "us-west-1"'), "regions", "must be an array of strings")
    _expect(_with_key(_TYPES + "\nregions = [3]"), "regions", "must be an array of strings")
    _expect(_with_key(_TYPES + '\nregions = ["US West"]'), "regions", region_rule)
    _expect(_with_key(_TYPES + "\nregions = []"), "regions", region_rule)
    _expect(_with_key(_TYPES + "\napi_url = 3"), "api_url", "must be a string")
    var url = _refusal(_with_key(_TYPES + '\napi_url = "ftp://x"'))
    assert_equal(url.field, "api_url")
    assert_true("base URL" in url.reason, url.reason)


def test_each_rule_of_the_types_names_its_row_and_field() raises:
    """A row that is not a table, an unknown key in a row, a missing or
    mistyped `name`, a type name that is empty, too long, in upper case or
    with a dash, and a type listed twice are each refused naming the row and
    the field."""
    var good = '{ name = "gpu_1x_a10" }'
    var rule = "must be 1 to 64 lower case letters, digits or '_'"
    _expect(_with_key("types = [3]"), "types[1]", "must be a table with a name")
    _expect(
        _with_key("types = [" + good + ', { name = "gpu_2x_a100", size = 2 }]'),
        "types[2].size",
        "unknown field; known: name, gpu, gpus",
    )
    _expect(_with_key('types = [{ gpu = "nvidia-a10", gpus = 1 }]'), "types[1].name", "required")
    _expect(_with_key("types = [{ name = 3 }]"), "types[1].name", "must be a string")
    _expect(_with_key('types = [{ name = "" }]'), "types[1].name", rule)
    _expect(_with_key('types = [{ name = "' + _repeat("a", 65) + '" }]'), "types[1].name", rule)
    _expect(_with_key('types = [{ name = "GPU_1x" }]'), "types[1].name", rule)
    _expect(_with_key('types = [{ name = "gpu-1x" }]'), "types[1].name", rule)
    _expect(_with_key("types = [" + good + ", " + good + "]"), "types[2].name", '"gpu_1x_a10" is listed twice')


def test_the_key_file_is_read_through_the_reader_and_never_quoted() raises:
    """A file the reader refuses is refused naming `api_key_file` with the
    reader's own reason; a missing file, and a file with no key, with two
    words or too long are refused for their content and name the path; the
    key's text is in no refusal; a valid file builds."""
    var table = _with_key(_TYPES)
    var unreadable = _Files()
    unreadable.add(_KEY_FILE, _bytes(_SECRET), "mode 0644, must be 0600 or 0400")
    var refused = _refused_by(table, unreadable)
    assert_equal(refused.field, "api_key_file")
    assert_equal(refused.reason, "mode 0644, must be 0600 or 0400")
    var missing = _refused_by(table, _Files())
    assert_equal(missing.field, "api_key_file")
    assert_true("no such file" in missing.reason, missing.reason)
    var bad: List[String] = ["  \n", "two words", _repeat("k", 5000)]
    for content in bad:
        var got = _refused_by(table, _files(_bytes(content)))
        assert_equal(got.field, "api_key_file")
        assert_false("two words" in got.reason, got.reason)
        assert_false(_SECRET in got.reason, got.reason)
        assert_true(_KEY_FILE in got.reason, got.reason)
    var fine = _built(table, False)
    assert_equal(fine.gpus, UInt64(1))


def test_the_default_address_is_a_base_url() raises:
    """The address the kind uses when the table names none is an `https` base
    URL with no path, so a table with no `api_url` builds. Nothing connects to
    it."""
    var text = String(DEFAULT_API_URL)
    assert_true(text.startswith("https://"))
    assert_false("/" in String(text.removeprefix("https://")))
    assert_equal(_built(_with_key(_TYPES), False).gpus, UInt64(1))


def test_a_pool_that_allows_no_machine_is_refused_naming_max_instances() raises:
    """A pool whose most machines is 0 is refused naming `max_instances`, the
    pool's field, whether the table has an `ssh_key` or none."""
    for text in [_TYPES, _TYPES + '\nssh_key = "my-key"']:
        var files = _files(_bytes(_SECRET + "\n"))
        var ctx = Context[_Files, ManualClock](
            scheduler=SchedulerId.new("sched-one"), max_machines=0, live=False, clock=ManualClock(), files=files^
        )
        var refused = Refused("", "")
        var built = True
        var table = _with_key(text)
        try:
            _ = build(table, ctx)
        except why:
            built = False
            refused = why^
        assert_false(built)
        assert_equal(refused.field, "max_instances")
        assert_equal(refused.reason, "max_machines must be above 0")


def _refused_logging(table: TomlValue, ctx: Context[_Files, ManualClock], mut logged: List[String]) raises -> Refused:
    """The refusal of `build_logging`; fails when the table was accepted."""
    try:
        _ = build_logging(table, ctx, logged)
    except refused:
        return refused^
    raise Error("the table should be refused")


def test_the_gpu_row_warnings_are_logged_before_the_config_key_or_address_can_refuse() raises:
    """A table whose rows are accepted logs each warning, in row order, before
    the config (`max_instances`), the key file or the `api_url` refuses it, so
    the refused table has logged them; a table whose rows are refused has
    logged none."""
    var rows = 'types = [{ name = "gpu_1x_a100", gpu = 1 }, { name = "gpu_8x_a100", gpus = 2 }]\n'
    var good = _context(_files(_bytes(_SECRET)), False)
    var bad_key = _Files()
    bad_key.add(_KEY_FILE, _bytes(_SECRET), "mode 0644, must be 0600 or 0400")
    var none = Context[_Files, ManualClock](
        scheduler=SchedulerId.new("sched-one"),
        max_machines=0,
        live=False,
        clock=ManualClock(),
        files=_files(_bytes(_SECRET)),
    )
    var logged = List[String]()
    assert_equal(_refused_logging(_with_key(rows), none, logged).field, "max_instances")
    assert_equal(len(logged), 2)
    assert_true(logged[0].startswith("types[1] (gpu_1x_a100): "), logged[0])
    assert_true(logged[1].startswith("types[2] (gpu_8x_a100): "), logged[1])
    logged = List[String]()
    assert_equal(_refused_logging(_with_key(rows), _context(bad_key, False), logged).field, "api_key_file")
    assert_equal(len(logged), 2)
    logged = List[String]()
    assert_equal(_refused_logging(_with_key(rows + 'api_url = "ftp://x"'), good, logged).field, "api_url")
    assert_equal(len(logged), 2)
    logged = List[String]()
    var bad_row = _with_key('types = [{ name = "gpu_1x_a100", gpu = 1 }, { name = "nope" }]')
    assert_equal(_refused_logging(bad_row, good, logged).field, "types[2].name")
    assert_equal(len(logged), 0)


def main() raises:
    test_a_pool_floor_comes_from_the_catalog_table()
    test_a_pool_mixing_two_models_is_refused()
    test_an_old_types_row_with_gpu_fields_is_accepted_and_the_fields_ignored()
    test_every_optional_key_builds()
    test_launch_decides_the_second_lock_and_the_rest_reaches_the_provider()
    test_each_fault_of_the_table_names_its_field()
    test_each_rule_of_the_types_names_its_row_and_field()
    test_the_key_file_is_read_through_the_reader_and_never_quoted()
    test_the_default_address_is_a_base_url()
    test_the_gpu_row_warnings_are_logged_before_the_config_key_or_address_can_refuse()
    test_a_pool_that_allows_no_machine_is_refused_naming_max_instances()
    print("test_kind: PASS")
