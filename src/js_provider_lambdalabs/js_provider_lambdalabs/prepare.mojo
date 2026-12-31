# =============================================================================
# prepare.mojo: what a launch needs besides its type and name: the no-inbound
# firewall ruleset of its region, one ssh key, and the answers that stop a
# launch before it is sent.
#
# The port of `PrepareError`, `KeyPick`, `ensure_firewall`, `ssh_key`,
# `pick_key`, `unprotected` and `failed` of `provider.rs` of the Rust crate
# js-provider-lambdalabs, as free functions over a `LambdaApi` and the
# configuration.
# =============================================================================

from js_elastic import Acquired, Reason, Refusal, RefusalCode

from .api import LambdaApi
from .config import ElasticConfig
from .error import ApiError, ErrorCode
from .model import FirewallRuleset, LaunchRequest, SshKey


def ruleset_name(config: ElasticConfig) -> String:
    """The name of the scheduler's ruleset that lets nothing in."""
    return "js-" + config.scheduler.as_str() + "-noinbound"


struct PrepareError(Copyable, Movable, Equatable, Writable):
    """Why the firewall or the ssh key of a launch could not be settled.
    Nothing was launched. Written as the sentence that says what to do."""

    comptime API: Int = 0
    comptime FIREWALL_NAME: Int = 1
    comptime FIREWALL_RULES: Int = 2
    comptime KEY_NAME: Int = 3
    comptime SSH_KEYS: Int = 4

    # One of the kinds above.
    var kind: Int
    # The failed call (`API`).
    var api: ApiError
    # The ruleset's name (`FIREWALL_RULES`).
    var name: String
    # How many rules the ruleset holds (`FIREWALL_RULES`) or how many keys the
    # account has (`SSH_KEYS`).
    var count: Int

    def __init__(out self, kind: Int, var api: ApiError, var name: String, count: Int):
        self.kind = kind
        self.api = api^
        self.name = name^
        self.count = count

    @staticmethod
    def Api(var error: ApiError) -> Self:
        """A call to the API failed."""
        return Self(Self.API, error^, String(), 0)

    @staticmethod
    def FirewallName() -> Self:
        """The scheduler id is too long for the ruleset's name (64 characters
        at most)."""
        return Self(Self.FIREWALL_NAME, ApiError.Incomplete(), String(), 0)

    @staticmethod
    def FirewallRules(var name: String, rules: Int) -> Self:
        """The ruleset of our name holds rules, so it is not the one that lets
        nothing in."""
        return Self(Self.FIREWALL_RULES, ApiError.Incomplete(), name^, rules)

    @staticmethod
    def KeyName() -> Self:
        """The scheduler id is too long for the name of a key to make (64
        characters at most)."""
        return Self(Self.KEY_NAME, ApiError.Incomplete(), String(), 0)

    @staticmethod
    def SshKeys(count: Int) -> Self:
        """The account has several keys and none is named."""
        return Self(Self.SSH_KEYS, ApiError.Incomplete(), String(), count)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.API:
            return self.api == other.api
        if self.kind == Self.FIREWALL_RULES:
            return self.name == other.name and self.count == other.count
        if self.kind == Self.SSH_KEYS:
            return self.count == other.count
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence of the kind."""
        if self.kind == Self.API:
            writer.write(self.api)
        elif self.kind == Self.FIREWALL_NAME:
            writer.write("firewall: the scheduler id is too long for a ruleset name of 64 characters")
        elif self.kind == Self.FIREWALL_RULES:
            writer.write("firewall: the ruleset ", self.name, " holds ", self.count, " rules; it must hold none")
        elif self.kind == Self.KEY_NAME:
            writer.write("provider.ssh_key: the scheduler id is too long to name a key; name one")
        else:
            writer.write("provider.ssh_key: account has ", self.count, " keys; name one")

    def answer(self, retry_ms: UInt64) -> Acquired:
        """The answer to an acquire that stopped here. A failed call that may
        or may not have reached the API is `Deferred` by `retry_ms`, not
        `Unknown`: no launch was sent."""
        if self.kind == Self.API:
            var definite = failed(self.api)
            if definite.is_unknown():
                return Acquired.Deferred(retry_ms)
            return definite^
        if self.kind == Self.FIREWALL_NAME:
            return _refuse(RefusalCode.Shape, Reason.Firewall(String(self)))
        if self.kind == Self.FIREWALL_RULES:
            return _refuse(RefusalCode.Denied, Reason.Firewall(String(self)))
        return _refuse(RefusalCode.Denied, Reason.SshKey(String(self)))


def _refuse(code: RefusalCode, var reason: Reason) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=reason^))


struct KeyPick(Copyable, Movable):
    """The key a launch holds, as `pick_key` settles it: one the account has,
    or one to make, by name."""

    # Whether the account has none and the key is to be made.
    var make: Bool
    # The key's name.
    var name: String

    def __init__(out self, make: Bool, var name: String):
        self.make = make
        self.name = name^


def ensure_firewall[A: LambdaApi](api: A, config: ElasticConfig, region: String) raises PrepareError -> String:
    """The id of this scheduler's ruleset that lets nothing in, in `region`:
    found by the name `js-<scheduler>-noinbound`, or created with no rules when
    the region has none. Read again before every launch, never remembered: a
    rule added since the last launch must not ride along on the next one, and
    one list call is cheap next to a launch. A ruleset of that name that holds
    rules is refused, never used.

    Raises `PrepareError` when the scheduler id is too long for the name, a call
    fails, or the ruleset holds rules."""
    var name = ruleset_name(config)
    if name.byte_length() > 64:
        raise PrepareError.FirewallName()
    var found = Optional[FirewallRuleset]()
    try:
        var listed = api.list_firewall_rulesets()
        for ruleset in listed:
            if not found and ruleset.name == name and ruleset.region == region:
                found = Optional[FirewallRuleset](ruleset.copy())
    except error:
        raise PrepareError.Api(error^)
    if not found:
        try:
            found = Optional[FirewallRuleset](api.create_firewall_ruleset(region, name))
        except error:
            raise PrepareError.Api(error^)
    var ruleset = found.take()
    if ruleset.rules > 0:
        raise PrepareError.FirewallRules(name^, ruleset.rules)
    return ruleset.id.copy()


def pick_key(config: ElasticConfig, keys: List[SshKey]) raises PrepareError -> KeyPick:
    """Which of the account's `keys` a launch holds when no key is configured:
    the one named `js-<scheduler>`, else the only key, else (on an account with
    none) a key to make under that name. Calls nothing."""
    var ours = "js-" + config.scheduler.as_str()
    var nameable = ours.byte_length() <= 64
    if nameable:
        for key in keys:
            if key.name == ours:
                return KeyPick(False, key.name.copy())
    if len(keys) == 1:
        return KeyPick(False, keys[0].name.copy())
    if len(keys) == 0:
        if nameable:
            return KeyPick(True, ours^)
        raise PrepareError.KeyName()
    raise PrepareError.SshKeys(len(keys))


def settle_key[
    A: LambdaApi
](api: A, config: ElasticConfig, mut chosen: Optional[String]) raises PrepareError -> String:
    """The name of the one ssh key every launch holds. Lambda takes exactly one
    name and the key is never used to log in, because the ruleset lets nothing
    in. The key is, in this order: the one named in the configuration (not
    looked up: a name the account does not hold is refused by the API at
    launch); the account's key named `js-<scheduler>`; the account's only key;
    or, on an account with no key, a key made under the name `js-<scheduler>` by
    the API, of which neither half is kept. An account with several keys and
    none of that name is an error that asks for a name. Settled once and kept
    in `chosen`.

    Raises `PrepareError` when a call fails, the account has several keys and
    none to pick, or the key to make cannot be named."""
    if config.ssh_key:
        return config.ssh_key.value()
    if chosen:
        return chosen.value()
    var keys = List[SshKey]()
    try:
        keys = api.list_ssh_keys()
    except error:
        raise PrepareError.Api(error^)
    var picked = pick_key(config, keys)
    var name = picked.name.copy()
    if picked.make:
        try:
            name = api.create_ssh_key(picked.name).name.copy()
        except error:
            raise PrepareError.Api(error^)
    chosen = Optional[String](name.copy())
    return name^


def unprotected(launch: LaunchRequest) -> Optional[Acquired]:
    """The refusal of a launch that carries no firewall ruleset: it would have
    the account's default rules, and a ruleset can only be attached at launch.
    Never sent."""
    if len(launch.firewall_ruleset_ids) == 0:
        return Optional[Acquired](
            _refuse(RefusalCode.Shape, Reason.Firewall(String("a launch needs a firewall ruleset")))
        )
    return None


def failed(error: ApiError) -> Acquired:
    """The answer of the API to a launch that did not succeed. A definite
    answer is a client error. A server error with a familiar code may be a
    gateway speaking after the launch landed."""
    if error.kind != ApiError.API:
        return Acquired.Unknown()
    if error.status < 400 or error.status >= 500:
        return Acquired.Unknown()
    var code = error.code.copy()
    var refusal = RefusalCode.Denied
    if code == ErrorCode.InsufficientCapacity():
        refusal = RefusalCode.Capacity
    elif code == ErrorCode.QuotaExceeded():
        refusal = RefusalCode.Quota
    elif (
        code == ErrorCode.InvalidParameters()
        or code == ErrorCode.ObjectDoesNotExist()
        or code == ErrorCode.FileSystemInWrongRegion()
    ):
        refusal = RefusalCode.Shape
    elif (
        code == ErrorCode.InvalidApiKey()
        or code == ErrorCode.Forbidden()
        or code == ErrorCode.AccountInactive()
        or code == ErrorCode.InvalidAddress()
    ):
        refusal = RefusalCode.Denied
    else:
        return Acquired.Unknown()
    return _refuse(refusal, Reason.Api(code.as_str()))
