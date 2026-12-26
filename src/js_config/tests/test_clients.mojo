# =============================================================================
# test_clients.mojo: the clients of the job service (js_config.clients).
#
# The ported cases of config/tokens_tests.rs: `a_client_has_a_name_and_a_token_
# of_its_own`, `flag_and_config_table_agree`, `config_is_validated_naming_the_
# entry` (every refusal of a `--client-token` entry and of a `[[client]]`
# table, by its full text, and that no message holds a token), `a_named_client_
# is_a_client_unless_its_entry_says_operator`, `a_named_client_is_a_reader_when_
# its_entry_says_reader`, the class cases (`class` of a table, `--client-class`
# and its refusals) and the trusted cases (`trusted` of a table and
# `Clients::trust`); and of `clients::read` (file/clients.rs): the order of
# its checks. The set's identification and reload are the job service's and
# are not ported.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true
from toml import TomlValue, parse_toml

from js_config.clients import (
    CLASS_MUST,
    CLIENT_NAME_MUST,
    ROLE_MUST,
    Client,
    Clients,
    JobClass,
    Role,
    clients_from_flags,
    read_clients,
    valid_client_name,
)
from js_config.refusal import BadValue
from js_config.secret import SecretFiles, Token

comptime DEFAULT_TOKEN = "default-token-0123456789-abcdefghijklm"
comptime CI = "ci-token-0123456789-abcdefghijklmnopqrst"
comptime OPS = "ops-token-0123456789-abcdefghijklmnopqrs"
comptime READER = "reader-token-0123456789-abcdefghijklmn"
comptime STRANGER = "stranger-token-0123456789-abcdefghijklmn"
comptime MERGE_QUEUE = "kbf-mq-token-0123456789-abcdefghijklmn"

comptime ENTRY = "must be NAME=PATH or NAME:ROLE=PATH, with NAME 1 to 40 bytes of letters, digits, '.', '_' and '-' and ROLE \"client\", \"operator\" or \"reader\""
comptime CLASS_ENTRY = "must be NAME=CLASS, with NAME a client of --client-token and CLASS \"default\", \"pr-check\", \"target\", \"release\" or \"merge-queue\""
comptime CLASS_TEXT = "must be \"default\", \"pr-check\", \"target\", \"release\" or \"merge-queue\""
comptime ROLE_TEXT = "must be \"client\", \"operator\" or \"reader\""
comptime NAME_TEXT = "must be 1 to 40 bytes of letters, digits, '.', '_' and '-'"
comptime SHORT = "holds a token of 11 bytes; a token must have at least 32 (use a random one)"
comptime OPEN = "/p/open must be a regular file owned by the user running the server and readable only by that user (mode 0600 or 0400), not mode 0644 owned by uid 1000"
comptime CLIENT_KEYS = "name, token_file, role, class, trusted"


struct MemoryFiles(SecretFiles, Copyable, Movable):
    """Files held in memory: a path and the bytes it holds; a path may be
    refused with a reason of its own."""

    var paths: List[String]
    var contents: List[List[UInt8]]
    var refused: List[String]
    var reasons: List[String]

    def __init__(out self):
        self.paths = List[String]()
        self.contents = List[List[UInt8]]()
        self.refused = List[String]()
        self.reasons = List[String]()

    def add(mut self, path: String, text: String):
        self.paths.append(path.copy())
        self.contents.append(_bytes(text))

    def refuse(mut self, path: String, reason: String):
        self.refused.append(path.copy())
        self.reasons.append(reason.copy())

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        for i in range(len(self.refused)):
            if self.refused[i] == path:
                raise BadValue(self.reasons[i].copy())
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return self.contents[i].copy()
        raise BadValue(path + ": No such file or directory (os error 2)")

    def read_plain(self, path: String) raises BadValue -> String:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return String(unsafe_from_utf8=Span(self.contents[i]))
        raise BadValue(String("No such file or directory (os error 2)"))


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _strs(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _repeat(ch: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += ch
    return out^


def _token(text: String) -> Token:
    return Token(_bytes(text))


def _files() -> MemoryFiles:
    """The files of the tests: a token file for each client, a short one and
    the file of the default token."""
    var files = MemoryFiles()
    files.add("/p/ci", CI + "\n")
    files.add("/p/ops", OPS + "\n")
    files.add("/p/reader", READER)
    files.add("/p/stranger", STRANGER)
    files.add("/p/mq", MERGE_QUEUE)
    files.add("/p/same-as-ci", CI)
    files.add("/p/default", DEFAULT_TOKEN)
    files.add("/p/short", "short-token")
    files.add("/p/open", CI)
    files.refuse("/p/open", OPEN)
    return files^


def _client(name: String, role: Role, place: String, token: String) -> Client:
    return Client(
        name.copy(),
        role,
        place.copy(),
        Optional[String](String("/f/") + name),
        _token(token),
    )


def _three() raises -> Clients:
    """`default`, `ci` and `ops`, in that order."""
    var clients = Clients.only(_token(DEFAULT_TOKEN), "the client of --token-file")
    clients.add(_client("ci", Role.Client, "--client-token ci", CI))
    clients.add(_client("ops", Role.Client, "--client-token ops", OPS))
    return clients^


def _shown(clients: Clients) -> String:
    """The names and roles, as the Rust `Debug` of the set shows them."""
    var out = String()
    for i in range(len(clients.each)):
        if i > 0:
            out += ", "
        out += clients.each[i].name + ":" + String(clients.each[i].role)
    return out^


def _classes(clients: Clients) -> String:
    var out = String()
    for i in range(len(clients.classes)):
        if i > 0:
            out += ", "
        out += clients.classes[i].name + "=" + String(clients.classes[i].class_)
    return out^


def _trusted(clients: Clients) -> String:
    var out = String()
    for i in range(len(clients.trusted)):
        if i > 0:
            out += ", "
        out += clients.trusted[i]
    return out^


def _add_reason(mut clients: Clients, var client: Client) -> String:
    try:
        clients.add(client^)
    except e:
        return e.reason.copy()
    return String("accepted")


def _by_flags(
    tokens: List[String], classes: List[String], listens: Bool
) raises -> Clients:
    return clients_from_flags(
        _token(DEFAULT_TOKEN), tokens, classes, listens, _files()
    )


def _flags_refusal(
    tokens: List[String], classes: List[String], listens: Bool
) -> String:
    """`flag: message` of the refusal of the flags; `accepted` when they
    start."""
    try:
        _ = clients_from_flags(
            _token(DEFAULT_TOKEN), tokens, classes, listens, _files()
        )
    except e:
        return String(e)
    return String("accepted")


def _tokens_refusal(*entries: String) -> String:
    """The refusal of the flags given these `--client-token` entries, with
    the job service on."""
    var list = List[String]()
    for entry in entries:
        list.append(entry.copy())
    return _flags_refusal(list^, List[String](), True)


def _tables(text: String) raises -> List[TomlValue]:
    """The `[[client]]` tables of the document `text`."""
    var doc = parse_toml(text.as_bytes())
    var out = List[TomlValue]()
    if doc.has("client"):
        var array = doc.get("client").copy()
        for i in range(len(array)):
            out.append(array.at(i).copy())
    return out^


def _by_file(text: String) raises -> Clients:
    return read_clients(_tables(text), _token(DEFAULT_TOKEN), True, _files())


def _file_refusal(text: String, serves: Bool = True) raises -> String:
    """The refusal of the `[[client]]` tables of `text`, or `accepted`."""
    var tables = _tables(text)
    try:
        _ = read_clients(tables, _token(DEFAULT_TOKEN), serves, _files())
    except e:
        return String(e)
    return String("accepted")


def _origin_of_flags(tokens: List[String], classes: List[String]) -> String:
    """`flag|place` of the refusal of the flags (`-` for no place); `accepted`
    when they start."""
    try:
        _ = clients_from_flags(
            _token(DEFAULT_TOKEN), tokens, classes, True, _files()
        )
    except e:
        if e.place:
            return e.flag + "|" + e.place.value()
        return e.flag + "|-"
    return String("accepted")


def _origin_of_file(text: String) raises -> String:
    var tables = _tables(text)
    try:
        _ = read_clients(tables, _token(DEFAULT_TOKEN), True, _files())
    except e:
        if e.place:
            return e.flag + "|" + e.place.value()
        return e.flag + "|-"
    return String("accepted")


def _table(lines: String) -> String:
    return "[[client]]\n" + lines + "\n"


def _named(name: String, path: String, extra: String = "") -> String:
    return _table(
        "name = \"" + name + "\"\ntoken_file = \"" + path + "\"\n" + extra
    )


def _holds_no_token(message: String) -> Bool:
    for secret in [DEFAULT_TOKEN, CI, OPS, READER, STRANGER, MERGE_QUEUE]:
        if String(secret) in message:
            return False
    return True


# ---- Role and JobClass ------------------------------------------------------


def test_a_role_is_named_exactly_and_reads_back_under_its_name() raises:
    for text in ["client", "operator", "reader"]:
        var role = Role.named(String(text))
        assert_true(Bool(role))
        assert_equal(String(role.value().name()), String(text))
    assert_true(Role.named("client").value() == Role.Client)
    assert_true(Role.named("operator").value() == Role.Operator)
    assert_true(Role.named("reader").value() == Role.Reader)
    assert_true(Role.Client != Role.Reader)
    for wrong in ["Reader", "readers", "read", "admin", "Operator", "", " client", "client "]:
        assert_false(Bool(Role.named(String(wrong))))


def test_a_class_is_named_exactly_and_reads_back_under_its_name() raises:
    for text in ["default", "pr-check", "target", "release", "merge-queue"]:
        var class_ = JobClass.named(String(text))
        assert_true(Bool(class_))
        assert_equal(String(class_.value().name()), String(text))
    assert_true(JobClass.named("default").value() == JobClass.Default)
    assert_true(JobClass.named("pr-check").value() == JobClass.PrCheck)
    assert_true(JobClass.named("target").value() == JobClass.Target)
    assert_true(JobClass.named("release").value() == JobClass.Release)
    assert_true(JobClass.named("merge-queue").value() == JobClass.MergeQueue)
    assert_true(JobClass.Release != JobClass.Target)
    for wrong in ["urgent", "Release", "Merge-Queue", "merge_queue", "pr", ""]:
        assert_false(Bool(JobClass.named(String(wrong))))


def test_the_texts_of_the_must_refusals_are_rusts() raises:
    assert_equal(String(ROLE_MUST), ROLE_TEXT)
    assert_equal(String(CLASS_MUST), CLASS_TEXT)
    assert_equal(String(CLIENT_NAME_MUST), NAME_TEXT)


def test_a_client_name_is_1_to_40_bytes_of_letters_digits_dot_underscore_dash() raises:
    for good in _strs("a", "A", "0", ".", "_", "-", "ops.team_1-A", "default", _repeat("a", 40)):
        assert_true(valid_client_name(String(good)), String(good))
    var too_long = _repeat("a", 41)
    for bad in _strs("", too_long, "a/b", "a b", "a=b", "a:b", "café", "é", "a\n", "bad name"):
        assert_false(valid_client_name(String(bad)), String(bad))


# ---- the set ------------------------------------------------------------------


def test_default_alone_is_an_operator_named_by_its_place() raises:
    var clients = Clients.only(_token(DEFAULT_TOKEN), "the client of --token-file")
    assert_equal(_shown(clients), "default:operator")
    assert_equal(clients.each[0].place, "the client of --token-file")
    assert_false(Bool(clients.each[0].file))
    assert_true(clients.each[0].token == _token(DEFAULT_TOKEN))
    assert_equal(len(clients.names()), 1)
    assert_equal(clients.names()[0], "default")
    assert_equal(_classes(clients), "")
    assert_equal(_trusted(clients), "")


def test_a_client_has_a_name_and_a_token_of_its_own() raises:
    var clients = _three()
    assert_equal(
        _add_reason(clients, _client("ci", Role.Client, "ci again", STRANGER)),
        "also the name of --client-token ci",
    )
    assert_equal(
        _add_reason(clients, _client("default", Role.Client, "x", STRANGER)),
        "also the name of the client of --token-file",
    )
    assert_equal(
        _add_reason(clients, _client("new", Role.Client, "x", OPS)),
        "holds the same token as --client-token ops; each client needs its own token",
    )
    assert_equal(
        _add_reason(clients, _client("new", Role.Client, "x", DEFAULT_TOKEN)),
        "holds the same token as the client of --token-file; each client needs its own token",
    )
    assert_equal(
        _shown(clients), "default:operator, ci:client, ops:client"
    )
    assert_equal(len(clients.names()), 3)


def test_the_name_is_checked_before_the_token() raises:
    var clients = _three()
    assert_equal(
        _add_reason(clients, _client("ci", Role.Client, "x", OPS)),
        "also the name of --client-token ci",
    )


def test_a_client_that_is_accepted_joins_the_end_of_the_set() raises:
    var clients = _three()
    assert_equal(
        _add_reason(clients, _client("rel", Role.Reader, "--client-token rel", STRANGER)),
        "accepted",
    )
    assert_equal(
        _shown(clients), "default:operator, ci:client, ops:client, rel:reader"
    )
    assert_equal(clients.names()[3], "rel")


def test_a_class_is_replaced_and_the_classes_stay_sorted_by_name() raises:
    var clients = _three()
    clients.classify("ops", JobClass.Release)
    clients.classify("ci", JobClass.PrCheck)
    clients.classify("a", JobClass.Target)
    clients.classify("ci", JobClass.MergeQueue)
    assert_equal(_classes(clients), "a=target, ci=merge-queue, ops=release")
    assert_true(clients.class_of("ci") == JobClass.MergeQueue)
    assert_true(clients.class_of("a") == JobClass.Target)
    assert_true(clients.class_of("nobody") == JobClass.Default)
    assert_true(clients.class_of("default") == JobClass.Default)


def test_names_sort_in_byte_order_not_in_the_order_given() raises:
    var clients = _three()
    clients.classify("b", JobClass.Release)
    clients.classify("B", JobClass.Release)
    clients.classify("a-b", JobClass.Release)
    clients.classify("a", JobClass.Release)
    assert_equal(_classes(clients), "B=release, a=release, a-b=release, b=release")


def test_trust_is_marked_and_unmarked_by_name() raises:
    var clients = _three()
    assert_equal(_trusted(clients), "")
    clients.trust("ci", True)
    clients.trust("ops", False)
    assert_equal(_trusted(clients), "ci")
    assert_true(clients.is_trusted("ci"))
    assert_false(clients.is_trusted("ops"))
    clients.trust("ci", True)
    assert_equal(_trusted(clients), "ci")
    clients.trust("ops", True)
    clients.trust("a", True)
    assert_equal(_trusted(clients), "a, ci, ops")
    clients.trust("ci", False)
    assert_equal(_trusted(clients), "a, ops")
    assert_false(clients.is_trusted("ci"))
    clients.trust("a", False)
    clients.trust("ops", False)
    assert_equal(_trusted(clients), "")


# ---- --client-token ---------------------------------------------------------


def test_client_token_entries_give_the_clients_in_order_each_with_its_own_token() raises:
    var clients = _by_flags(_strs("ci=/p/ci", "ops.team_1-A=/p/ops"), _strs(), True)
    assert_equal(_shown(clients), "default:operator, ci:client, ops.team_1-A:client")
    assert_true(clients.each[0].token == _token(DEFAULT_TOKEN))
    assert_true(clients.each[1].token == _token(CI))
    assert_true(clients.each[2].token == _token(OPS))
    assert_equal(clients.each[1].place, "--client-token ci")
    assert_equal(clients.each[2].place, "--client-token ops.team_1-A")
    assert_equal(clients.each[1].file.value(), "/p/ci")
    assert_equal(clients.each[2].file.value(), "/p/ops")


def test_no_client_token_is_default_alone_even_without_the_job_service() raises:
    for listens in [True, False]:
        var clients = _by_flags(_strs(), _strs(), listens)
        assert_equal(_shown(clients), "default:operator")


def test_a_named_client_is_a_client_unless_its_entry_says_otherwise() raises:
    var clients = _by_flags(
        _strs(
            "ci=/p/ci",
            "rel:client=/p/stranger",
            "ops:operator=/p/ops",
            "bridge:reader=/p/reader",
        ),
        _strs(),
        True,
    )
    assert_equal(
        _shown(clients),
        "default:operator, ci:client, rel:client, ops:operator, bridge:reader",
    )


def test_a_name_may_hold_dots_and_a_name_of_40_bytes_is_taken() raises:
    var long = _repeat("a", 40)
    var clients = _by_flags(_strs(long + "=/p/ci"), _strs(), True)
    assert_equal(clients.each[1].name, long)


def test_an_entry_that_is_not_name_equals_path_is_refused_by_its_position() raises:
    var said = "--client-token: entry "
    assert_equal(_tokens_refusal("bad name=/p/ci"), said + "1: " + ENTRY)
    assert_equal(_tokens_refusal("ci=/p/ci", CI), said + "2: " + ENTRY)
    assert_equal(_tokens_refusal("ci"), said + "1: " + ENTRY)
    assert_equal(_tokens_refusal("=/p/ci"), said + "1: " + ENTRY)
    assert_equal(_tokens_refusal("ci:admin=/p/ci"), said + "1: " + ENTRY)
    assert_equal(_tokens_refusal("ci:Reader=/p/ci"), said + "1: " + ENTRY)
    assert_equal(_tokens_refusal("ci:=/p/ci"), said + "1: " + ENTRY)
    assert_equal(_tokens_refusal("ci:reader:client=/p/ci"), said + "1: " + ENTRY)
    assert_equal(
        _tokens_refusal(_repeat("a", 41) + "=/p/ci"), said + "1: " + ENTRY
    )
    assert_equal(_tokens_refusal("a=/p/ci", "bad name=/p/ops"), said + "2: " + ENTRY)


def test_the_first_equals_sign_ends_the_name_and_the_path_may_hold_more() raises:
    var files = MemoryFiles()
    files.add("/p/a=b", CI)
    var clients = clients_from_flags(
        _token(DEFAULT_TOKEN), _strs("ci=/p/a=b"), _strs(), True, files
    )
    assert_equal(clients.each[1].file.value(), "/p/a=b")


def test_a_refused_entry_does_not_repeat_what_was_given_in_a_tokens_place() raises:
    var said = _tokens_refusal("ci:admin=/p/ci")
    assert_false("admin" in said)
    var bare = _tokens_refusal(CI)
    assert_true(_holds_no_token(bare))


def test_a_client_named_default_or_twice_is_refused_naming_the_first_holder() raises:
    assert_equal(
        _tokens_refusal("ci=/p/ci", "ci=/p/ops"),
        "--client-token: ci: also the name of --client-token ci",
    )
    assert_equal(
        _tokens_refusal("default=/p/ci"),
        "--client-token: default: also the name of the client of --token-file",
    )


def test_a_token_that_two_clients_would_share_is_refused_naming_the_first_holder() raises:
    assert_equal(
        _tokens_refusal("ci=/p/ci", "ops=/p/same-as-ci"),
        "--client-token: ops: holds the same token as --client-token ci; each client needs its own token",
    )
    assert_equal(
        _tokens_refusal("ci=/p/default"),
        "--client-token: ci: holds the same token as the client of --token-file; each client needs its own token",
    )


def test_a_token_file_that_is_short_missing_or_refused_is_named_by_its_client() raises:
    assert_equal(
        _tokens_refusal("ci=/p/short"), "--client-token: ci: /p/short " + SHORT
    )
    assert_equal(
        _tokens_refusal("ci=/p/none"),
        "--client-token: ci: /p/none: No such file or directory (os error 2)",
    )
    assert_equal(_tokens_refusal("ci=/p/open"), "--client-token: ci: " + OPEN)
    assert_equal(
        _tokens_refusal("ci=/p/ci", "ops=/p/short"),
        "--client-token: ops: /p/short " + SHORT,
    )


def test_a_client_token_without_the_job_service_is_refused_before_any_entry() raises:
    assert_equal(
        _flags_refusal(_strs("ci=/p/ci"), _strs(), False),
        "--client-token: requires --job-listen",
    )
    assert_equal(
        _flags_refusal(_strs("bad name=/p/ci"), _strs(), False),
        "--client-token: requires --job-listen",
    )


def test_a_refusal_of_a_client_token_is_of_the_flag_not_of_the_file() raises:
    assert_equal(
        _origin_of_flags(_strs("ci=/p/short"), _strs()), "--client-token|-"
    )


def test_no_refusal_of_the_flags_holds_a_token() raises:
    var refused = List[String]()
    refused.append(_tokens_refusal("ci=/p/ci", "ops=/p/same-as-ci"))
    refused.append(_tokens_refusal("ci=/p/default"))
    refused.append(_tokens_refusal("ci=/p/open"))
    refused.append(_tokens_refusal("ci=/p/short"))
    refused.append(_tokens_refusal(CI))
    refused.append(_tokens_refusal("ci=/p/ci", STRANGER))
    for message in refused:
        assert_true(_holds_no_token(message), message)


# ---- --client-class ---------------------------------------------------------


def test_client_class_gives_each_named_client_its_class_and_the_rest_default() raises:
    var clients = _by_flags(
        _strs("kbf-mq=/p/mq", "ci=/p/ci", "ops=/p/ops"),
        _strs("kbf-mq=merge-queue", "ci=pr-check"),
        True,
    )
    assert_equal(_classes(clients), "ci=pr-check, kbf-mq=merge-queue")
    assert_true(clients.class_of("ops") == JobClass.Default)
    assert_true(clients.class_of("default") == JobClass.Default)


def test_every_class_name_is_accepted_by_client_class() raises:
    for class_ in ["default", "pr-check", "target", "release", "merge-queue"]:
        var clients = _by_flags(
            _strs("kbf-mq=/p/mq"), _strs("kbf-mq=" + String(class_)), True
        )
        assert_equal(String(clients.class_of("kbf-mq")), String(class_))


def test_a_client_class_entry_of_another_form_is_refused_by_its_position() raises:
    var said = "--client-class: entry "
    var tokens = _strs("kbf-mq=/p/mq")
    assert_equal(
        _flags_refusal(tokens, _strs("kbf-mq"), True),
        said + "1: " + CLASS_ENTRY,
    )
    assert_equal(
        _flags_refusal(tokens, _strs("kbf-mq=release", "=release"), True),
        said + "2: " + CLASS_ENTRY,
    )
    assert_equal(
        _flags_refusal(tokens, _strs("bad name=release"), True),
        said + "1: " + CLASS_ENTRY,
    )
    assert_equal(
        _flags_refusal(tokens, _strs(_repeat("a", 41) + "=release"), True),
        said + "1: " + CLASS_ENTRY,
    )


def test_a_class_that_is_no_class_is_refused_without_repeating_it() raises:
    var tokens = _strs("kbf-mq=/p/mq")
    var want = "--client-class: kbf-mq: the class " + CLASS_TEXT
    for entry in ["kbf-mq=urgent", "kbf-mq=Merge-Queue", "kbf-mq=", "kbf-mq=release "]:
        var said = _flags_refusal(tokens, _strs(String(entry)), True)
        assert_equal(said, want)
    assert_false("urgent" in _flags_refusal(tokens, _strs("kbf-mq=urgent"), True))


def test_a_class_for_a_client_no_client_token_gives_is_refused() raises:
    var tokens = _strs("kbf-mq=/p/mq")
    assert_equal(
        _flags_refusal(tokens, _strs("other=merge-queue"), True),
        "--client-class: other: no --client-token gives this client",
    )
    assert_equal(
        _flags_refusal(tokens, _strs("default=release"), True),
        "--client-class: default: no --client-token gives this client",
    )
    assert_equal(
        _flags_refusal(_strs(), _strs("ci=release"), True),
        "--client-class: ci: no --client-token gives this client",
    )


def test_a_client_has_one_class() raises:
    assert_equal(
        _flags_refusal(
            _strs("kbf-mq=/p/mq"), _strs("kbf-mq=merge-queue", "kbf-mq=release"), True
        ),
        "--client-class: kbf-mq: given twice; a client has one class",
    )


def test_a_class_entry_is_checked_for_its_class_then_its_client_then_its_repeat() raises:
    var tokens = _strs("kbf-mq=/p/mq")
    assert_equal(
        _flags_refusal(tokens, _strs("other=urgent"), True),
        "--client-class: other: the class " + CLASS_TEXT,
    )
    assert_equal(
        _flags_refusal(tokens, _strs("kbf-mq=merge-queue", "kbf-mq=urgent"), True),
        "--client-class: kbf-mq: the class " + CLASS_TEXT,
    )
    assert_equal(
        _flags_refusal(tokens, _strs("kbf-mq=merge-queue", "other=release"), True),
        "--client-class: other: no --client-token gives this client",
    )


def test_a_refusal_of_a_client_class_is_of_its_own_flag() raises:
    assert_equal(
        _origin_of_flags(_strs("kbf-mq=/p/mq"), _strs("kbf-mq=urgent")),
        "--client-class|-",
    )


def test_a_refused_token_is_reported_before_a_refused_class() raises:
    assert_equal(
        _flags_refusal(_strs("ci=/p/short"), _strs("ci=urgent"), True),
        "--client-token: ci: /p/short " + SHORT,
    )


# ---- [[client]] tables ------------------------------------------------------


def test_client_tables_give_the_same_clients_as_the_flags() raises:
    var tables = _named("ci", "/p/ci") + _named("ops.team_1-A", "/p/ops")
    var clients = _by_file(tables)
    assert_equal(_shown(clients), "default:operator, ci:client, ops.team_1-A:client")
    assert_true(clients.each[1].token == _token(CI))
    assert_true(clients.each[2].token == _token(OPS))
    assert_equal(clients.each[1].place, "[[client]] \"ci\"")
    assert_equal(clients.each[2].place, "[[client]] \"ops.team_1-A\"")
    assert_equal(clients.each[1].file.value(), "/p/ci")
    var by_flag = _by_flags(_strs("ci=/p/ci", "ops.team_1-A=/p/ops"), _strs(), True)
    assert_equal(_shown(clients), _shown(by_flag))
    assert_equal(clients.each[0].place, "the client of server.client_token_file")


def test_no_client_table_is_default_alone_with_or_without_the_job_service() raises:
    for serves in [True, False]:
        var clients = read_clients(
            List[TomlValue](), _token(DEFAULT_TOKEN), serves, _files()
        )
        assert_equal(_shown(clients), "default:operator")


def test_a_table_is_a_client_unless_it_says_operator_or_reader() raises:
    var tables = (
        _named("ci", "/p/ci")
        + _named("rel", "/p/stranger", "role = \"client\"")
        + _named("ops", "/p/ops", "role = \"operator\"")
        + _named("bridge", "/p/reader", "role = \"reader\"")
    )
    assert_equal(
        _shown(_by_file(tables)),
        "default:operator, ci:client, rel:client, ops:operator, bridge:reader",
    )


def test_a_role_that_is_no_role_is_refused_at_its_key_without_repeating_it() raises:
    var head = "client \"ci\": role: "
    for role in ["admin", "Operator", "Reader", "readers", "read", ""]:
        var said = _file_refusal(
            _named("ci", "/p/ci", "role = \"" + String(role) + "\"")
        )
        assert_equal(said, head + ROLE_TEXT)
    assert_equal(
        _file_refusal(_named("ci", "/p/ci", "role = 3")), head + "must be a string"
    )


def test_a_table_gives_its_class_and_a_table_without_one_is_default() raises:
    var tables = (
        _named("ci", "/p/ci", "class = \"pr-check\"")
        + _named("rel", "/p/stranger", "class = \"release\"")
        + _named("ops", "/p/ops")
        + _named("tgt", "/p/reader", "class = \"target\"")
        + _named("mq", "/p/mq", "class = \"merge-queue\"")
    )
    var clients = _by_file(tables)
    assert_equal(
        _classes(clients),
        "ci=pr-check, mq=merge-queue, ops=default, rel=release, tgt=target",
    )
    assert_true(clients.class_of("ops") == JobClass.Default)


def test_a_class_that_is_no_class_is_refused_at_its_key_without_repeating_it() raises:
    var head = "client \"ci\": class: "
    for class_ in ["urgent", "Release", "Merge-Queue", ""]:
        assert_equal(
            _file_refusal(_named("ci", "/p/ci", "class = \"" + String(class_) + "\"")),
            head + CLASS_TEXT,
        )
    assert_equal(
        _file_refusal(_named("ci", "/p/ci", "class = 3")), head + "must be a string"
    )


def test_a_table_marks_its_client_trusted_only_when_it_says_true() raises:
    var tables = (
        _named("ci", "/p/ci", "trusted = true")
        + _named("rel", "/p/stranger", "trusted = false")
        + _named("ops", "/p/ops")
    )
    var clients = _by_file(tables)
    assert_equal(_trusted(clients), "ci")
    assert_true(clients.is_trusted("ci"))
    assert_false(clients.is_trusted("rel"))
    assert_false(clients.is_trusted("ops"))
    for given in ["trusted = \"yes\"", "trusted = 1", "trusted = \"true\""]:
        var said = _file_refusal(_named("ci", "/p/ci", String(given)))
        assert_equal(said, "client \"ci\": trusted: must be true or false")


def test_every_refusal_of_a_table_names_the_table_and_the_key() raises:
    assert_equal(
        _file_refusal(_named("ci", "/p/ci") + _named("ci", "/p/ops")),
        "client \"ci\": name: also the name of [[client]] \"ci\"",
    )
    assert_equal(
        _file_refusal(_named("default", "/p/ci")),
        "client \"default\": name: also the name of the client of server.client_token_file",
    )
    assert_equal(
        _file_refusal(_named("ci", "/p/ci") + _named("bad name", "/p/ops")),
        "client #2: name: " + NAME_TEXT,
    )
    assert_equal(
        _file_refusal(_named(_repeat("a", 41), "/p/ci")),
        "client #1: name: " + NAME_TEXT,
    )
    assert_equal(
        _file_refusal(_table("token_file = \"/p/ci\"")),
        "client #1: name: required",
    )
    assert_equal(
        _file_refusal(_table("name = 7\ntoken_file = \"/p/ci\"")),
        "client #1: name: must be a string",
    )
    assert_equal(
        _file_refusal(_table("name = \"ci\"")),
        "client \"ci\": token_file: required",
    )
    assert_equal(
        _file_refusal(_table("name = \"ci\"\ntoken_file = 4")),
        "client \"ci\": token_file: must be a string",
    )
    assert_equal(
        _file_refusal(_named("ci", "/p/ci", "token = \"x\"")),
        "client \"ci\": token: unknown field; known: " + CLIENT_KEYS,
    )
    assert_equal(
        _file_refusal(_named("ci", "/p/short")),
        "client \"ci\": token_file: /p/short " + SHORT,
    )
    assert_equal(
        _file_refusal(_named("ci", "/p/none")),
        "client \"ci\": token_file: /p/none: No such file or directory (os error 2)",
    )
    assert_equal(
        _file_refusal(_named("ci", "/p/open")),
        "client \"ci\": token_file: " + OPEN,
    )
    assert_equal(
        _file_refusal(_named("ci", "/p/ci") + _named("ops", "/p/same-as-ci")),
        "client \"ops\": token_file: holds the same token as [[client]] \"ci\"; each client needs its own token",
    )
    assert_equal(
        _file_refusal(_named("ci", "/p/default")),
        "client \"ci\": token_file: holds the same token as the client of server.client_token_file; each client needs its own token",
    )
    assert_equal(
        _file_refusal(_named("ci", "/p/ci"), False),
        "client: needs server.job_listen, the job service it serves",
    )


def test_a_table_is_refused_naming_its_number_when_its_name_is_no_name() raises:
    assert_equal(
        _file_refusal(_table("name = \"bad name\"\ntoken_file = \"/p/ci\"\nzzz = 1")),
        "client #1: zzz: unknown field; known: " + CLIENT_KEYS,
    )
    assert_equal(
        _file_refusal(_named("ci", "/p/ci") + _table("name = 7\nzzz = 1")),
        "client #2: zzz: unknown field; known: " + CLIENT_KEYS,
    )


def test_the_keys_of_a_table_are_checked_in_the_order_of_the_rust_reader() raises:
    # The name is checked before the file is asked for.
    assert_equal(
        _file_refusal(_table("name = \"bad name\"")), "client #1: name: " + NAME_TEXT
    )
    # The file is asked for before the role is read.
    assert_equal(
        _file_refusal(_table("name = \"ci\"\nrole = \"admin\"")),
        "client \"ci\": token_file: required",
    )
    # The role, then the class, then the trust, before the file is read.
    assert_equal(
        _file_refusal(_named("ci", "/p/none", "role = \"admin\"\nclass = \"urgent\"")),
        "client \"ci\": role: " + ROLE_TEXT,
    )
    assert_equal(
        _file_refusal(_named("ci", "/p/none", "class = \"urgent\"\ntrusted = 1")),
        "client \"ci\": class: " + CLASS_TEXT,
    )
    assert_equal(
        _file_refusal(_named("ci", "/p/none", "trusted = 1")),
        "client \"ci\": trusted: must be true or false",
    )


def test_a_duplicate_name_is_reported_before_a_duplicate_token() raises:
    assert_equal(
        _file_refusal(_named("ci", "/p/ci") + _named("ci", "/p/ci")),
        "client \"ci\": name: also the name of [[client]] \"ci\"",
    )


def test_a_client_table_without_the_job_service_is_refused_before_any_table_is_read() raises:
    assert_equal(
        _file_refusal(_table("zzz = 1"), False),
        "client: needs server.job_listen, the job service it serves",
    )


def test_a_refusal_of_a_table_is_a_refusal_of_the_file() raises:
    assert_equal(
        _origin_of_file(_named("ci", "/p/short")),
        "--config|client \"ci\": token_file",
    )


def test_no_refusal_of_a_table_holds_a_token() raises:
    var refused = List[String]()
    refused.append(_file_refusal(_named("ci", "/p/ci") + _named("ops", "/p/same-as-ci")))
    refused.append(_file_refusal(_named("ci", "/p/default")))
    refused.append(_file_refusal(_named("ci", "/p/open")))
    refused.append(_file_refusal(_named("ci", "/p/short")))
    refused.append(_file_refusal(_table("name = \"" + CI + "\"\ntoken_file = \"/p/ci\"")))
    for message in refused:
        assert_true(_holds_no_token(message), message)


def main() raises:
    test_a_role_is_named_exactly_and_reads_back_under_its_name()
    test_a_class_is_named_exactly_and_reads_back_under_its_name()
    test_the_texts_of_the_must_refusals_are_rusts()
    test_a_client_name_is_1_to_40_bytes_of_letters_digits_dot_underscore_dash()
    test_default_alone_is_an_operator_named_by_its_place()
    test_a_client_has_a_name_and_a_token_of_its_own()
    test_the_name_is_checked_before_the_token()
    test_a_client_that_is_accepted_joins_the_end_of_the_set()
    test_a_class_is_replaced_and_the_classes_stay_sorted_by_name()
    test_names_sort_in_byte_order_not_in_the_order_given()
    test_trust_is_marked_and_unmarked_by_name()
    test_client_token_entries_give_the_clients_in_order_each_with_its_own_token()
    test_no_client_token_is_default_alone_even_without_the_job_service()
    test_a_named_client_is_a_client_unless_its_entry_says_otherwise()
    test_a_name_may_hold_dots_and_a_name_of_40_bytes_is_taken()
    test_an_entry_that_is_not_name_equals_path_is_refused_by_its_position()
    test_the_first_equals_sign_ends_the_name_and_the_path_may_hold_more()
    test_a_refused_entry_does_not_repeat_what_was_given_in_a_tokens_place()
    test_a_client_named_default_or_twice_is_refused_naming_the_first_holder()
    test_a_token_that_two_clients_would_share_is_refused_naming_the_first_holder()
    test_a_token_file_that_is_short_missing_or_refused_is_named_by_its_client()
    test_a_client_token_without_the_job_service_is_refused_before_any_entry()
    test_a_refusal_of_a_client_token_is_of_the_flag_not_of_the_file()
    test_no_refusal_of_the_flags_holds_a_token()
    test_client_class_gives_each_named_client_its_class_and_the_rest_default()
    test_every_class_name_is_accepted_by_client_class()
    test_a_client_class_entry_of_another_form_is_refused_by_its_position()
    test_a_class_that_is_no_class_is_refused_without_repeating_it()
    test_a_class_for_a_client_no_client_token_gives_is_refused()
    test_a_client_has_one_class()
    test_a_class_entry_is_checked_for_its_class_then_its_client_then_its_repeat()
    test_a_refusal_of_a_client_class_is_of_its_own_flag()
    test_a_refused_token_is_reported_before_a_refused_class()
    test_client_tables_give_the_same_clients_as_the_flags()
    test_no_client_table_is_default_alone_with_or_without_the_job_service()
    test_a_table_is_a_client_unless_it_says_operator_or_reader()
    test_a_role_that_is_no_role_is_refused_at_its_key_without_repeating_it()
    test_a_table_gives_its_class_and_a_table_without_one_is_default()
    test_a_class_that_is_no_class_is_refused_at_its_key_without_repeating_it()
    test_a_table_marks_its_client_trusted_only_when_it_says_true()
    test_every_refusal_of_a_table_names_the_table_and_the_key()
    test_a_table_is_refused_naming_its_number_when_its_name_is_no_name()
    test_the_keys_of_a_table_are_checked_in_the_order_of_the_rust_reader()
    test_a_duplicate_name_is_reported_before_a_duplicate_token()
    test_a_client_table_without_the_job_service_is_refused_before_any_table_is_read()
    test_a_refusal_of_a_table_is_a_refusal_of_the_file()
    test_no_refusal_of_a_table_holds_a_token()
    print("test_clients: PASS")
