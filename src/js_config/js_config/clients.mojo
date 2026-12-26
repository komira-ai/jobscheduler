# =============================================================================
# clients.mojo: the clients of the job service: the client named `default`,
# whose token is the one of `--token-file`, and each named client, a name and a
# token of its own with a role, a priority class and a trust mark.
#
# The port of the set of clients of `crates/js-lease-server/src/config/tokens.rs`
# (`Role`, `Clients`, `Entry`, `Taken`, `from_flags`, `classify_by_flags`), and
# of `crates/js-lease-server/src/file/clients.rs` (`clients::read`, the
# `[[client]]` tables of the configuration file).
#
# A client is kept as its name, role, the entry that gave it (for the refusals
# that name it), the file of its token and the token. A refusal never repeats a
# token, a name that is not valid, or a role or class that is not one.
#
# What the port does differently from Rust:
#
#   - Rust keeps the SHA-256 digest of a token and compares digests in constant
#     time; this release has no job service to identify a bearer yet, so the
#     set keeps the token and `add` compares tokens byte for byte. No message
#     and no `write_to` prints a token.
#   - `LiveClients` (the reload of the token files) and `identify` are the
#     job service's, not the configuration's, and are not ported here.
#   - The classes and the trusted names are lists sorted by name in byte order
#     (the order of a Rust `BTreeMap` and `BTreeSet`).
# =============================================================================

from toml import TomlKind, TomlValue

from js_config.keys import client_keys
from js_config.refusal import BadValue, StartupError
from js_config.secret import SecretFiles, Token, token_at
from js_config.section import Section
from js_config.text import quoted

comptime ROLE_MUST: StaticString = "must be \"client\", \"operator\" or \"reader\""
"""What the role of a client must be, as a refusal says it."""

comptime CLASS_MUST: StaticString = "must be \"default\", \"pr-check\", \"target\", \"release\" or \"merge-queue\""
"""What the priority class of a client must be, as a refusal says it."""

comptime CLIENT_NAME_MUST: StaticString = "must be 1 to 40 bytes of letters, digits, '.', '_' and '-'"
"""What the `name` of a `[[client]]` table must be."""

comptime _MAX_NAME_BYTES: Int = 40
"""The most bytes of a client's name."""

comptime _TOKEN_FLAG = "--client-token"
comptime _CLASS_FLAG = "--client-class"

comptime _ENTRY_MUST: StaticString = "must be NAME=PATH or NAME:ROLE=PATH, with NAME 1 to 40 bytes of letters, digits, '.', '_' and '-' and ROLE \"client\", \"operator\" or \"reader\""
"""What an entry of `--client-token` must be."""

comptime _CLASS_ENTRY_MUST: StaticString = "must be NAME=CLASS, with NAME a client of --client-token and CLASS \"default\", \"pr-check\", \"target\", \"release\" or \"merge-queue\""
"""What an entry of `--client-class` must be."""


@fieldwise_init
struct Role(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What a client may call on the job service."""

    var _v: UInt8

    # Submits jobs, and reads and cancels only the jobs it submitted; no fleet
    # call. The role of a named client whose entry gives none.
    comptime Client = Role(_v=0)
    # Every call, on every job. The role of `default`.
    comptime Operator = Role(_v=1)
    # Reads every job and nothing else.
    comptime Reader = Role(_v=2)

    def name(self) -> StaticString:
        """The role's name, as an entry gives it: `client`, `operator` or
        `reader`."""
        if self == Self.Client:
            return "client"
        elif self == Self.Operator:
            return "operator"
        return "reader"

    @staticmethod
    def named(text: String) -> Optional[Role]:
        """The role `text` names, exactly (`client`, `operator`, `reader`);
        none for anything else."""
        if text == "client":
            return Optional[Role](Self.Client)
        elif text == "operator":
            return Optional[Role](Self.Operator)
        elif text == "reader":
            return Optional[Role](Self.Reader)
        return None

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the role's name."""
        writer.write(self.name())


@fieldwise_init
struct JobClass(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The priority class the server records on every job a client submits."""

    var _v: UInt8

    # The class of a client whose entry gives none.
    comptime Default = JobClass(_v=0)
    # The work of a pull request's checks.
    comptime PrCheck = JobClass(_v=1)
    # The work of one build target.
    comptime Target = JobClass(_v=2)
    # The work of a release.
    comptime Release = JobClass(_v=3)
    # The work of a merge queue's runs: it ranks over every other class.
    comptime MergeQueue = JobClass(_v=4)

    def name(self) -> StaticString:
        """The class's name, as a configuration writes it: `default`,
        `pr-check`, `target`, `release` or `merge-queue`."""
        if self == Self.Default:
            return "default"
        elif self == Self.PrCheck:
            return "pr-check"
        elif self == Self.Target:
            return "target"
        elif self == Self.Release:
            return "release"
        return "merge-queue"

    @staticmethod
    def named(text: String) -> Optional[JobClass]:
        """The class `text` names, exactly; none for anything else."""
        if text == "default":
            return Optional[JobClass](Self.Default)
        elif text == "pr-check":
            return Optional[JobClass](Self.PrCheck)
        elif text == "target":
            return Optional[JobClass](Self.Target)
        elif text == "release":
            return Optional[JobClass](Self.Release)
        elif text == "merge-queue":
            return Optional[JobClass](Self.MergeQueue)
        return None

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the class's name."""
        writer.write(self.name())


def valid_client_name(text: String) -> Bool:
    """Whether `text` is a client name: 1 to 40 bytes of ASCII letters,
    digits, `.`, `_` and `-`."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > _MAX_NAME_BYTES:
        return False
    for b in bytes:
        var letter = (b >= UInt8(ord("a")) and b <= UInt8(ord("z"))) or (
            b >= UInt8(ord("A")) and b <= UInt8(ord("Z"))
        )
        var digit = b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
        var mark = b == UInt8(ord(".")) or b == UInt8(ord("_")) or b == UInt8(ord("-"))
        if not (letter or digit or mark):
            return False
    return True


@fieldwise_init
struct Client(Copyable, Movable):
    """One client: its name, its role, the entry of the configuration that
    gave it (for the refusals that name it), the file its token is read from
    (none for `default`, whose token is read once at start) and its token."""

    var name: String
    """The client's name."""
    var role: Role
    """What it may call."""
    var place: String
    """The entry of the configuration, as a refusal names it."""
    var file: Optional[String]
    """The file of its token; none for `default`."""
    var token: Token
    """Its token. Never printed."""


@fieldwise_init
struct ClientClass(Copyable, Movable):
    """The priority class a configuration gives one client."""

    var name: String
    """The client's name."""
    var class_: JobClass
    """Its class."""


def _before(a: String, b: String) -> Bool:
    """Whether `a` sorts before `b` in the byte order of their text."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = min(len(x), len(y))
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


@fieldwise_init
struct _Taken(Copyable, Movable):
    """Why a client was refused: an earlier client has its name or token."""

    var is_name: Bool
    var reason: String


struct Clients(Copyable, Movable):
    """The clients of the job service: the client named `default`, whose
    token is the one of `--token-file`, and each named client, in the order
    the configuration gives them. No two have one name or one token."""

    var each: List[Client]
    """The clients, `default` first."""
    var classes: List[ClientClass]
    """The priority class of each client the configuration gives one, sorted
    by name; a client not here is of the default class."""
    var trusted: List[String]
    """The names of the clients the configuration marks trusted, sorted; a
    client not here is untrusted."""

    def __init__(
        out self,
        var each: List[Client],
        var classes: List[ClientClass],
        var trusted: List[String],
    ):
        self.each = each^
        self.classes = classes^
        self.trusted = trusted^

    @staticmethod
    def only(token: Token, place: String) -> Clients:
        """The client named `default` alone, an operator, whose token is
        `token`, given by `place` (the entry a refusal names it by)."""
        var each = List[Client]()
        each.append(
            Client(
                String("default"),
                Role.Operator,
                place.copy(),
                Optional[String](),
                token.copy(),
            )
        )
        return Clients(each^, List[ClientClass](), List[String]())

    def _taken(self, client: Client) -> Optional[_Taken]:
        """Why `client` cannot join the set, none when it can."""
        for other in self.each:
            if other.name == client.name:
                return Optional[_Taken](
                    _Taken(True, "also the name of " + other.place)
                )
        for other in self.each:
            if other.token == client.token:
                return Optional[_Taken](
                    _Taken(
                        False,
                        "holds the same token as "
                        + other.place
                        + "; each client needs its own token",
                    )
                )
        return None

    def add(mut self, var client: Client) raises BadValue:
        """Adds the client `client`. Refused when an earlier client has the
        name (`also the name of {place}`) or the token (`holds the same token
        as {place}; each client needs its own token`), naming that client's
        entry and never the token; the name is checked first. The caller names
        the flag or key at fault."""
        var taken = self._taken(client)
        if taken:
            raise BadValue(taken.value().reason.copy())
        self.each.append(client^)

    def classify(mut self, name: String, class_: JobClass):
        """Puts the jobs of the client `name` in `class_`; a second call for
        one name replaces the class."""
        for i in range(len(self.classes)):
            if self.classes[i].name == name:
                self.classes[i].class_ = class_
                return
        var at = 0
        while at < len(self.classes) and _before(self.classes[at].name, name):
            at += 1
        self.classes.insert(at, ClientClass(name.copy(), class_))

    def trust(mut self, name: String, on: Bool):
        """Marks the client `name` trusted when `on`, untrusted when not."""
        for i in range(len(self.trusted)):
            if self.trusted[i] == name:
                if not on:
                    _ = self.trusted.pop(i)
                return
        if not on:
            return
        var at = 0
        while at < len(self.trusted) and _before(self.trusted[at], name):
            at += 1
        self.trusted.insert(at, name.copy())

    def class_of(self, name: String) -> JobClass:
        """The class of the client `name`: the one the configuration gives
        it, else `default`."""
        for entry in self.classes:
            if entry.name == name:
                return entry.class_
        return JobClass.Default

    def is_trusted(self, name: String) -> Bool:
        """Whether the configuration marks the client `name` trusted."""
        for each in self.trusted:
            if each == name:
                return True
        return False

    def names(self) -> List[String]:
        """The name of every client, in order, `default` first."""
        var out = List[String]()
        for client in self.each:
            out.append(client.name.copy())
        return out^


def _given_name(table: TomlValue) -> Optional[String]:
    """The `name` of a `[[client]]` table when it is a string and a valid
    client name; none otherwise."""
    try:
        if table.has("name"):
            var value = table.get("name").copy()
            if value.kind() == TomlKind.STRING:
                var text = value.as_string()
                if valid_client_name(text):
                    return Optional[String](text^)
    except e:
        pass
    return None


def _slice(text: String, start: Int, stop: Int) -> String:
    """The bytes `start` up to `stop` of `text`, cut at ASCII bytes."""
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    for i in range(start, stop):
        out.append(bytes[i])
    return String(unsafe_from_utf8=Span(out))


def _find(text: String, byte: Int, from_at: Int, stop: Int) -> Int:
    """The place of the first `byte` of `text` between `from_at` and `stop`,
    or -1."""
    var bytes = text.as_bytes()
    for i in range(from_at, stop):
        if Int(bytes[i]) == byte:
            return i
    return -1


@fieldwise_init
struct _TokenEntry(Copyable, Movable):
    """The name, role and path an entry of `--client-token` gives."""

    var name: String
    var role: Role
    var path: String


def _token_entry(entry: String) -> Optional[_TokenEntry]:
    """`NAME=PATH` (the role `client`) or `NAME:ROLE=PATH`: the entry split at
    its first `=`, the head split at its first `:`. None when it is not of
    that form, its name is not valid or its role is not one."""
    var stop = len(entry.as_bytes())
    var eq = _find(entry, ord("="), 0, stop)
    if eq < 0:
        return None
    var path = _slice(entry, eq + 1, stop)
    var colon = _find(entry, ord(":"), 0, eq)
    var name = String()
    var role = Role.Client
    if colon < 0:
        name = _slice(entry, 0, eq)
    else:
        name = _slice(entry, 0, colon)
        var named = Role.named(_slice(entry, colon + 1, eq))
        if not named:
            return None
        role = named.value()
    if not valid_client_name(name):
        return None
    return Optional[_TokenEntry](_TokenEntry(name^, role, path^))


def _class_entry(entry: String) -> Optional[ClientClass]:
    """The name an entry of `--client-class` gives, with its class; the
    class is `Default` for a text that names none (`_class_is_named` says
    which). None when the entry has no `=` or its name is not valid."""
    var stop = len(entry.as_bytes())
    var eq = _find(entry, ord("="), 0, stop)
    if eq < 0:
        return None
    var name = _slice(entry, 0, eq)
    if not valid_client_name(name):
        return None
    var named = JobClass.named(_slice(entry, eq + 1, stop))
    var class_ = JobClass.Default
    if named:
        class_ = named.value()
    return Optional[ClientClass](ClientClass(name^, class_))


def _class_is_named(entry: String) -> Bool:
    """Whether the text after the first `=` of `entry` is a class's name.
    `entry` has an `=`: it is one `_class_entry` took."""
    var stop = len(entry.as_bytes())
    var eq = _find(entry, ord("="), 0, stop)
    return Bool(JobClass.named(_slice(entry, eq + 1, stop)))


def _is_named_client(clients: Clients, name: String) -> Bool:
    """Whether `name` is a client an entry of the configuration gives: one
    with a file of its token, not `default`."""
    for client in clients.each:
        if client.file and client.name == name:
            return True
    return False


def _classify_by_flags(
    mut clients: Clients, entries: List[String]
) raises StartupError:
    """Gives each named client that a `--client-class NAME=CLASS` of
    `entries` names its class. Refused, naming the flag: an entry not of that
    form or whose name is not one, by its position and without repeating it; a
    class that is no class, without repeating it; a name no `--client-token`
    gives (`default` among them); and a name given twice."""
    var given = List[String]()
    for at in range(len(entries)):
        var entry = _class_entry(entries[at])
        if not entry:
            raise StartupError.new(
                _CLASS_FLAG,
                "entry " + String(at + 1) + ": " + String(_CLASS_ENTRY_MUST),
            )
        var name = entry.value().name.copy()
        if not _class_is_named(entries[at]):
            raise StartupError.new(
                _CLASS_FLAG,
                name + ": the class " + String(CLASS_MUST),
            )
        if not _is_named_client(clients, name):
            raise StartupError.new(
                _CLASS_FLAG, name + ": no --client-token gives this client"
            )
        for earlier in given:
            if earlier == name:
                raise StartupError.new(
                    _CLASS_FLAG,
                    name + ": given twice; a client has one class",
                )
        given.append(name.copy())
        clients.classify(name, entry.value().class_)


def clients_from_flags[
    F: SecretFiles
](
    token: Token,
    client_tokens: List[String],
    client_classes: List[String],
    job_listen_given: Bool,
    files: F,
) raises StartupError -> Clients:
    """The clients the flags give: the client named `default`, whose token is
    `token` (the one of `--token-file`), and one per `--client-token
    NAME[:ROLE]=PATH`, in order, each read from its file with the checks of
    `--token-file`, then the classes of `--client-class NAME=CLASS`. An entry
    that is not of the form, with a valid name and role, is refused by its
    position, without repeating it (a token pasted in its place is never
    printed); any other refusal names the entry by its name. Named clients
    need the job service, which alone takes them: without `--job-listen` the
    flag is refused."""
    var clients = Clients.only(token, "the client of --token-file")
    if len(client_tokens) > 0 and not job_listen_given:
        raise StartupError.new(_TOKEN_FLAG, "requires --job-listen")
    for at in range(len(client_tokens)):
        var entry = _token_entry(client_tokens[at])
        if not entry:
            raise StartupError.new(
                _TOKEN_FLAG,
                "entry " + String(at + 1) + ": " + String(_ENTRY_MUST),
            )
        var name = entry.value().name.copy()
        var path = entry.value().path.copy()
        try:
            var read = token_at(path, files)
            clients.add(
                Client(
                    name.copy(),
                    entry.value().role,
                    "--client-token " + name,
                    Optional[String](path.copy()),
                    read^,
                )
            )
        except e:
            raise StartupError.new(_TOKEN_FLAG, name + ": " + e.reason)
    _classify_by_flags(clients, client_classes)
    return clients^


def read_clients[
    F: SecretFiles
](
    tables: List[TomlValue],
    default_token: Token,
    job_listen_set: Bool,
    files: F,
) raises StartupError -> Clients:
    """The clients of the file: the client named `default`, whose token is
    `default_token` (the one of `server.client_token_file`), and one per
    `[[client]]` table of `tables`, in order, each with its role (`client`
    when the table gives none), class, trust and its token read through
    `files`. The tables need the job service, which alone takes them: without
    `server.job_listen` they are refused. A refusal names the table by its
    name when the name is valid, else by its number."""
    var clients = Clients.only(default_token, "the client of server.client_token_file")
    if len(tables) > 0 and not job_listen_set:
        raise StartupError.at(
            "client", "needs server.job_listen, the job service it serves"
        )
    for index in range(len(tables)):
        var given = _given_name(tables[index])
        var head = String()
        if given:
            head = "client " + quoted(given.value()) + ": "
        else:
            head = "client #" + String(index + 1) + ": "
        var s = Section(tables[index].copy(), head^)
        s.only(client_keys())
        _ = s.required_string("name")
        if not given:
            raise s.fail("name", String(CLIENT_NAME_MUST))
        var name = given.value().copy()
        var path = s.required_path("token_file")
        var role = Role.Client
        var role_text = s.string("role")
        if role_text:
            var named = Role.named(role_text.value())
            if not named:
                raise s.fail("role", String(ROLE_MUST))
            role = named.value()
        var class_ = JobClass.Default
        var class_text = s.string("class")
        if class_text:
            var named = JobClass.named(class_text.value())
            if not named:
                raise s.fail("class", String(CLASS_MUST))
            class_ = named.value()
        var trusted = False
        var trusted_given = s.boolean("trusted")
        if trusted_given:
            trusted = trusted_given.value()
        var read = Token(List[UInt8]())
        try:
            read = token_at(path, files)
        except e:
            raise s.fail("token_file", e.reason)
        var client = Client(
            name.copy(),
            role,
            "[[client]] " + quoted(name),
            Optional[String](path.copy()),
            read^,
        )
        var taken = clients._taken(client)
        if taken:
            var key = String("token_file")
            if taken.value().is_name:
                key = String("name")
            raise s.fail(key, taken.value().reason)
        clients.each.append(client^)
        clients.classify(name, class_)
        clients.trust(name, trusted)
    return clients^
