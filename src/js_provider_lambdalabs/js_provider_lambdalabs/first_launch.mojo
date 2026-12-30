# =============================================================================
# first_launch.mojo: the first live launch as a program: one instance, launched
# through `LambdaProvider`, waited for until it is active, and terminated, under
# hard limits.
#
# The port of `first_launch.rs` of the Rust crate js-provider-lambdalabs. It is
# a library module so that every branch runs in a test against `FakeLambda`
# with a `ManualClock`; `run` takes everything outside the process through
# `Seams`. Nothing here makes an HTTP request of its own.
#
# - A dry run (the default) reads the instance types, picks the cheapest x86_64
#   GPU type with capacity among those the catalog table knows (or the one named
#   by flag), prints the plan with the price the API gave and the limits, and
#   stops. The plan ends in a hash of its text.
# - `--go --plan-hash H` launches only when the plan read now hashes to `H`; a
#   price, capacity or flag that changed since the dry run gives a different
#   hash and a refusal.
# - `--go` first lists the instances; one carrying this runner's ownership
#   marks, whole or partial, that is not terminated refuses the launch, and so
#   does a list that fails. A dry run shows the same finding as a warning.
# - The state file is created before the launch is sent and rewritten when it
#   answers, so `--teardown-only <state file>` can find the instance after a
#   crash. Each write ends with a sync of the directory.
# - A boot deadline, a wall-clock cap and a spend cap (the API's hourly price
#   times the time since the launch) each force teardown. Termination is tried
#   a bounded number of times and each try reads the instance back.
#
# The launch goes through `LambdaProvider.acquire`, so the instance carries the
# no-inbound firewall ruleset that every launch carries: nothing can connect to
# it, so the runner takes no ssh flag (`--ssh-key`, `--ssh-user` and
# `--ssh-command` are refused) and checks nothing on the instance: it waits for
# the API to report it active.
#
# This package ships no program around `run`: the Rust example only wires the
# real client, clock and sleep into it.
# =============================================================================

from clock import Clock
from crypto import hex_lower_array_32, sha256_string
from libc.at_calls import at_cwd, unlinkat

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootPayload,
    Claim,
    Demand,
    Held,
    HostName,
    HostRef,
    HostStatus,
    Offer,
    Released,
    SchedulerId,
)
from js_types import JobNetwork, Resources
from js_types._debug import debug_quoted

from .api import LambdaApi
from .config import ElasticConfig
from .error import ApiError
from .first_launch_args import Args, parse
from .first_launch_state import DirSync, State
from .http_api import SetupError
from .model import Instance
from .key import ApiKey
from .options import OptionTable
from .own import Owner
from .provider import LambdaProvider

comptime OWNER: StaticString = "first-launch"
"""The scheduler id and pool name on everything this runner launches."""

comptime TERMINATE_ATTEMPTS: Int = 5
"""The most tries to terminate one instance."""

comptime _POLL_MS: UInt64 = 10_000
comptime _TERMINATE_PAUSE_MS: UInt64 = 10_000
comptime _MAX_U64: UInt128 = 18446744073709551615
comptime _STOP_DONE: StaticString = "paste back everything printed above, from the plan line to here."
comptime _STOP_CHECK_FAILED: StaticString = (
    "the run did not reach active; the instance is terminated. Paste back everything printed above."
)
comptime _INTERRUPTED: StaticString = "interrupted: a stop was requested (SIGINT, SIGTERM or SIGHUP)"


def owner_id() -> SchedulerId:
    """The scheduler id of this runner. `OWNER` is a valid scheduler id."""
    return SchedulerId(_checked=String(OWNER))


def acquire_id(hash: String) -> AcquireId:
    """The acquire id of the plan with `hash`: the owner and the hex digest
    (16 hex digits at most, which make a valid id)."""
    return AcquireId(_checked=String(OWNER, "-", hash))


def allow_list_row(name: String) -> String:
    """The `[[option]]` row that allows the instance type `name`: the name
    alone."""
    return "[[option]]\ninstance_type = " + debug_quoted(name) + "\n"


trait Seams(DirSync, Movable, Deinitable):
    """Everything outside the process that the runner touches, except the state
    file's own writes and the clock: waiting, wall-clock time, the stop
    request, the lines it prints, the directory sync (`DirSync`) and the client
    it talks through."""

    comptime Api: LambdaApi & Copyable

    def sleep_ms(self, ms: UInt64):
        """Blocks for `ms` milliseconds."""
        ...

    def wall_unix(self) -> UInt64:
        """Seconds since the Unix epoch, for the state file."""
        ...

    def stop_requested(self) -> Bool:
        """True once a stop was requested. Read before the launch, on every
        wait iteration; once a launch has happened it sends the run straight to
        teardown."""
        ...

    def write_line(self, text: String):
        """Writes one line of what the program has to say."""
        ...

    def connect(self, base_url: String, key: ApiKey, ca_bundle: Optional[String]) raises SetupError -> Self.Api:
        """Builds the API client for `base_url`, `key` and an optional CA
        bundle."""
        ...


def _hit(elapsed_ms: UInt64, spend_after_ms: UInt64, wall_ms: UInt64) -> Optional[String]:
    """Which cap `elapsed_ms` has reached, the spend cap first."""
    if elapsed_ms >= spend_after_ms:
        return Optional[String]("the spend cap is reached")
    if elapsed_ms >= wall_ms:
        return Optional[String]("the wall-clock cap is reached")
    return None


def _spend_after_ms(spend_cap_cents: UInt64, price_cents_per_hour: UInt64) -> UInt64:
    """When the cap is reached, price * time >= cap * 1 hour, in whole
    milliseconds, saturating."""
    var ms = (UInt128(spend_cap_cents) * 3_600_000 + UInt128(price_cents_per_hour) - 1) // UInt128(price_cents_per_hour)
    if ms > _MAX_U64:
        return UInt64(18446744073709551615)
    return UInt64(ms)


struct _Plan(Movable):
    """What a dry run prints and a launch is checked against."""

    var offer: Offer
    # The offer's price per hour, which is more than zero.
    var price_cents_per_hour: UInt64
    var key_name: String
    var state_file: String
    var text: String
    var hash: String

    def __init__(
        out self,
        var offer: Offer,
        price_cents_per_hour: UInt64,
        var key_name: String,
        var state_file: String,
        var text: String,
        var hash: String,
    ):
        self.offer = offer^
        self.price_cents_per_hour = price_cents_per_hour
        self.key_name = key_name^
        self.state_file = state_file^
        self.text = text^
        self.hash = hash^


@fieldwise_init
struct _Finding(Copyable, Movable):
    """What `existing` found: what is wrong, and a line for each instance."""

    var what: String
    var lines: List[String]


def _matching(held: List[Held], acquire: AcquireId) -> List[HostRef]:
    """The ids of the instances of `held` that carry the acquire id."""
    var found = List[HostRef]()
    for each in held:
        if each.acquire == acquire.as_str():
            found.append(each.id.copy())
    return found^


def _status_text(status: Optional[HostStatus]) -> String:
    if status:
        return String("Some(", status.value(), ")")
    return String("None")


def _same(a: Optional[HostStatus], b: Optional[HostStatus]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return (not Bool(a)) and (not Bool(b))


def _ended(status: HostStatus) -> Bool:
    return (
        status == HostStatus.Terminating()
        or status == HostStatus.Terminated()
        or status == HostStatus.Preempted()
    )


def _ids_text(ids: List[HostRef]) -> String:
    var text = String()
    for i in range(len(ids)):
        if i > 0:
            text += " "
        text += ids[i].as_str()
    return text^


struct _Runner[S: Seams, A: LambdaApi & Copyable, C: Clock & Copyable](Movable):
    """One run of the program."""

    var args: Args
    var seams: Self.S
    var api: Self.A
    var clock: Self.C

    def __init__(out self, var args: Args, var seams: Self.S, var api: Self.A, var clock: Self.C):
        self.args = args^
        self.seams = seams^
        self.api = api^
        self.clock = clock^

    def say(self, line: String):
        self.seams.write_line(line)

    def _stop_requested(self) -> Bool:
        return self.seams.stop_requested()

    def _elapsed_ms(self, since_ns: UInt64) -> UInt64:
        var now = self.clock.now_ns()
        return (now - since_ns) // 1_000_000 if now >= since_ns else 0

    def fail(self, line: String, stop: String) -> Int:
        self.say("error: " + line)
        self.say("STOP: " + stop)
        return 1

    def build(self, names: List[String], key_name: String, mut status: Int) -> Optional[LambdaProvider[Self.A, Self.C]]:
        """A provider that may use the instance types `names`, with room for
        one machine. The rows it writes name the type alone: the GPU facts come
        from the catalog table, which offers only the GPU types it knows. Sets
        `status` when there is none."""
        # One row at a time, so that a type name the table would refuse (the API's naming is not ours to trust)
        # only drops that type; a name seen twice is one row.
        var valid = List[String]()
        for name in names:
            var accepted = False
            try:
                _ = OptionTable.parse(allow_list_row(name))
                accepted = True
            except:
                pass
            if not accepted:
                continue
            var at = 0
            var seen = False
            while at < len(valid) and valid[at] <= name:
                if valid[at] == name:
                    seen = True
                at += 1
            if not seen:
                valid.insert(at, name)
        var text = String()
        for name in valid:
            text += allow_list_row(name)
        var table = OptionTable.empty()
        try:
            table = OptionTable.parse(text)
        except:
            status = self.fail("there is no usable GPU instance type", "paste back this output.")
            return None
        var config: ElasticConfig
        try:
            config = ElasticConfig.new(owner_id(), key_name, 1)
        except:
            status = self.fail(
                "the ssh key name must be 1 to 64 printable ASCII characters",
                "fix the command line and paste back this output.",
            )
            return None
        return Optional[LambdaProvider[Self.A, Self.C]](
            LambdaProvider[Self.A, Self.C].new(self.api.copy(), self.clock.copy(), table^, config.enable().live())
        )

    def plan(self, mut status: Int) -> Optional[Tuple[_Plan, LambdaProvider[Self.A, Self.C]]]:
        """The plan for the flags and the account as the API shows it now.
        Sets `status` when there is none."""
        if not self.args.key_name or not self.args.state_file:
            self.say("error: --key-name and --state-file are required")
            self.say("STOP: fix the command line and paste back this output.")
            status = 2
            return None
        var key_name = self.args.key_name.value()
        var state_file = self.args.state_file.value()
        var names = List[String]()
        try:
            for offered in self.api.instance_types():
                names.append(offered.name)
        except why:
            status = self.fail("the instance types cannot be read: " + String(why), "paste back this output.")
            return None
        var provider_or = self.build(names, key_name, status)
        if not provider_or:
            return None
        var provider = provider_or.take()
        # The catalog table offers only the GPU types it knows, so asking for no resources at all still picks only
        # among GPU types; the agent is released for x86_64 only.
        var want = Demand(
            resources=Resources.default(),
            disk_bytes=None,
            os=None,
            arch=Optional[String]("x86_64"),
            isa_level=None,
            os_version=None,
            exec=None,
            accelerator=None,
            network=JobNetwork.None_,
            host_ports=List[UInt16](),
            layered_rootfs=False,
            vm_mounts=False,
            mount_providers=List[String](),
        )
        var options = List[Offer]()
        try:
            options = provider.launch_options(want)
        except why:
            status = self.fail("the instance types cannot be read: " + String(why), "paste back this output.")
            return None
        var chosen = Optional[Offer]()
        for each in options:
            var type_ok = (not self.args.instance_type) or self.args.instance_type.value() == each.id
            var region_ok = (not self.args.region) or (
                Bool(each.zone) and each.zone.value() == self.args.region.value()
            )
            if type_ok and region_ok:
                chosen = Optional[Offer](each.copy())
                break
        if not chosen:
            status = self.fail(
                "no x86_64 GPU instance type with capacity fits the flags",
                "nothing was launched; paste back this output.",
            )
            return None
        var offer = chosen.take()
        var price = offer.price_cents_per_hour.or_else(0)
        if price == 0:
            status = self.fail(
                "the API gave no price for the instance type", "nothing was launched; paste back this output."
            )
            return None
        var spend_after = _spend_after_ms(self.args.spend_cap_cents, price)
        var how = String("the cheapest x86_64 GPU type with capacity")
        if self.args.instance_type or self.args.region:
            how = String("named by flag, with capacity")
        var gpus = UInt32(0)
        if offer.accelerator:
            gpus = offer.accelerator.value().count
        var text = String(
            "first launch plan\n  api: ",
            self.args.base_url,
            "\n  choice: ",
            how,
            "\n  instance type: ",
            offer.id,
            "\n  region: ",
            offer.zone.or_else(String()),
            "\n  gpus: ",
            gpus,
            "\n  price: ",
            price,
            " cents per hour (from the API)\n  ssh key name on the account: ",
            key_name,
            "\n  state file: ",
            state_file,
            "\n  boot deadline: ",
            self.args.boot_deadline_ms // 1000,
            " s\n  wall-clock cap: ",
            self.args.wall_cap_ms // 1000,
            " s\n  spend cap: ",
            self.args.spend_cap_cents,
            " cents, reached ",
            spend_after // 1000 + UInt64(1 if spend_after % 1000 != 0 else 0),
            " s after the launch at this price\n  instances launched: 1\n",
        )
        var hash = String(hex_lower_array_32(sha256_string(text))[byte=0:16])
        return Optional[Tuple[_Plan, LambdaProvider[Self.A, Self.C]]](
            (_Plan(offer^, price, key_name^, state_file^, text^, hash^), provider^)
        )

    def existing(self) -> Optional[_Finding]:
        """The instances of the account that carry this runner's ownership
        marks (whole or partial) and still exist, or why the account could not
        be read. None when the account holds none. A terminated instance no
        longer bills and is skipped."""
        var owner = Owner.new(owner_id())
        var all = List[Instance]()
        try:
            all = self.api.list_instances()
        except why:
            return Optional[_Finding](
                _Finding(
                    "the instances cannot be listed, so none can be ruled out: " + String(why), List[String]()
                )
            )
        var lines = List[String]()
        for each in all:
            if each.status == HostStatus.Terminated():
                continue
            var claim = owner.claim(each)
            var marks = String()
            if claim == Claim.Ours:
                marks = "ours"
            elif claim == Claim.Suspect:
                marks = "suspect, some marks only"
            else:
                continue
            lines.append(
                String(
                    "  ",
                    each.id.as_str(),
                    " name=",
                    each.name.or_else(String("-")),
                    " status=",
                    each.status,
                    " marks=",
                    marks,
                )
            )
        if len(lines) == 0:
            return None
        return Optional[_Finding](_Finding("instances with this runner's ownership marks already exist", lines^))

    def plan_and_go(self) -> Int:
        var status = 0
        var planned = self.plan(status)
        if not planned:
            return status
        var pair = planned.take()
        ref plan = pair[0]
        self.say(String(plan.text.rstrip()))
        self.say("plan hash: " + plan.hash)
        if not self.args.mode.is_go():
            var found = self.existing()
            if found:
                self.say("warning: " + found.value().what + "; --go would refuse")
                for line in found.value().lines:
                    self.say(line)
            self.say("dry run: nothing was launched.")
            self.say("STOP: paste back this output, the plan hash line included.")
            return 0
        var given = self.args.mode.plan_hash.copy()
        if not given or given.value() != plan.hash:
            return self.fail(
                "--go needs --plan-hash equal to the hash of the plan above; the plan read now does not match, so"
                " nothing was launched",
                "paste back this output.",
            )
        var found = self.existing()
        if found:
            self.say("error: " + found.value().what + "; nothing was launched")
            for line in found.value().lines:
                self.say(line)
            self.say(
                "STOP: run teardown (--teardown-only with the state file of that run) or inspect the provider console"
                " first, then paste back this output."
            )
            return 1
        return self.launch(plan, pair[1])

    def _remove(self, path: String):
        """Removes the state file; a file that is already gone is no matter."""
        try:
            unlinkat(at_cwd(), path, False)
        except:
            pass

    def launch(self, plan: _Plan, provider: LambdaProvider[Self.A, Self.C]) -> Int:
        var acquire = acquire_id(plan.hash)
        var state = State(
            acquire=acquire.copy(),
            launched_unix=self.seams.wall_unix(),
            key_name=plan.key_name,
            instance_type=plan.offer.id,
            region=plan.offer.zone.or_else(String()),
            price_cents_per_hour=plan.price_cents_per_hour,
            instances=List[HostRef](),
        )
        try:
            state.create(plan.state_file, self.seams)
        except why:
            return self.fail(
                String(why) + "; nothing was launched",
                "remove or move the state file only if you know no instance runs, then paste back this output.",
            )
        # Printed before anything can take long, so that the operator holds it even if this process is killed
        # beyond catching.
        var ca = String()
        if self.args.ca_bundle:
            ca = " --ca-bundle " + self.args.ca_bundle.value()
        self.say(
            "teardown command (run it if this process dies): first_launch --base-url "
            + self.args.base_url
            + " --key-file "
            + self.args.key_file
            + ca
            + " --teardown-only "
            + plan.state_file
        )
        if self._stop_requested():
            self._remove(plan.state_file)
            return self.fail(
                String(_INTERRUPTED) + "; nothing was launched", "nothing was launched; paste back this output."
            )
        var launched_at = self.clock.now_ns()
        # The first-launch runner has no scaler and so no `max_age` or lease ceiling to work a lifetime from, and
        # Lambda would ignore it. It boots nothing of its own: the stock image, no payload.
        var request = AcquireRequest(
            acquire=acquire.copy(),
            pool=String(OWNER),
            name=HostName.derive(owner_id(), acquire),
            offer=plan.offer.copy(),
            lifetime_ms=None,
            labels=List[Tuple[String, String]](),
            payload=BootPayload(String()),
        )
        var answer = provider.acquire(request)
        var ids = List[HostRef]()
        if answer.is_accepted():
            ids.append(answer.held.value().id.copy())
            for extra in answer.extras:
                ids.append(extra.id.copy())
        elif answer.is_unknown():
            self.say("the launch got no answer; looking for the instance by its acquire id")
            try:
                ids = _matching(provider.list(), acquire)
            except:
                pass
            if len(ids) == 0:
                return self.fail(
                    "the launch got no answer and no instance shows yet; the state file is kept",
                    "wait a minute, run teardown with the state file, and check the provider console; paste back"
                    " this output.",
                )
        else:
            self._remove(plan.state_file)
            return self.fail("nothing was launched: " + String(answer), "paste back this output.")
        state.instances = ids.copy()
        var reason = Optional[String]()
        try:
            state.replace(plan.state_file, self.seams)
        except why:
            reason = Optional[String]("the state file could not be updated: " + String(why))
        self.say("launched: " + _ids_text(ids))
        self.say("state file: " + plan.state_file)
        if not reason:
            reason = self.wait_for_active(provider, ids, launched_at, plan.price_cents_per_hour)
        if reason:
            self.say("teardown forced: " + reason.value())
        var ok = not reason
        var torn = self.terminate_all(provider, ids)
        var elapsed = self._elapsed_ms(launched_at)
        var spent = (UInt128(plan.price_cents_per_hour) * UInt128(elapsed) + 3_599_999) // 3_600_000
        self.say(
            String(
                "result: ",
                "terminated" if torn else "TERMINATION NOT CONFIRMED",
                " after ",
                elapsed // 1000,
                " s, at most ",
                spent,
                " cents spent at ",
                plan.price_cents_per_hour,
                " cents per hour",
            )
        )
        return self.finish(ok and torn, torn, plan.state_file)

    def finish(self, ok: Bool, torn: Bool, state_file: String) -> Int:
        var stop = String()
        if ok:
            stop = String(_STOP_DONE)
        elif torn:
            stop = String(_STOP_CHECK_FAILED)
        else:
            stop = (
                "AN INSTANCE MAY STILL BE RUNNING AND BILLING. Run the teardown command with "
                + state_file
                + ", check the provider console, and paste back everything printed above."
            )
        self.say("STOP: " + stop)
        return 0 if ok else 1

    def wait_for_active(
        self, provider: LambdaProvider[Self.A, Self.C], ids: List[HostRef], launched_at: UInt64, price: UInt64
    ) -> Optional[String]:
        """Waits for active within the limits. Returns why the run must be
        torn down early, or None when it reached active."""
        var spend_after = _spend_after_ms(self.args.spend_cap_cents, price)
        var shown = Optional[HostStatus]()
        while True:
            if self._stop_requested():
                return Optional[String](String(_INTERRUPTED))
            var elapsed = self._elapsed_ms(launched_at)
            try:
                var status = Optional[HostStatus]()
                var all = provider.list()
                for each in all:
                    if each.id == ids[0]:
                        status = Optional[HostStatus](each.status.copy())
                        break
                if not _same(status, shown):
                    self.say("t+" + String(elapsed // 1000) + " s: status " + _status_text(status))
                    shown = status.copy()
                if status:
                    if status.value() == HostStatus.Active():
                        break
                    if _ended(status.value()):
                        return Optional[String]("the instance ended on its own")
            except why:
                self.say("t+" + String(elapsed // 1000) + " s: list failed: " + String(why))
            var cap = _hit(elapsed, spend_after, self.args.wall_cap_ms)
            if cap:
                return cap^
            if elapsed >= self.args.boot_deadline_ms:
                return Optional[String]("the boot deadline passed before the instance was active")
            # A stop that came during the list is honoured before the pause, not after.
            if self._stop_requested():
                return Optional[String](String(_INTERRUPTED))
            self.seams.sleep_ms(_POLL_MS)
        var cap = _hit(self._elapsed_ms(launched_at), spend_after, self.args.wall_cap_ms)
        if cap:
            return cap^
        if self._stop_requested():
            return Optional[String](String(_INTERRUPTED))
        return None

    def terminate_all(self, provider: LambdaProvider[Self.A, Self.C], ids: List[HostRef]) -> Bool:
        """Terminates every instance of `ids`, a bounded number of tries each,
        reading each back. True when every one is confirmed going or gone."""
        var all = True
        for id in ids:
            var done = False
            for attempt in range(1, TERMINATE_ATTEMPTS + 1):
                var released = provider.release(id)
                self.say("terminate " + id.as_str() + ", try " + String(attempt) + ": " + String(released))
                if released.is_gone():
                    done = True
                    break
                if released.is_terminating():
                    if released.status == HostStatus.Terminating() or released.status == HostStatus.Terminated():
                        done = True
                        break
                elif released.is_refused():
                    break
                if attempt < TERMINATE_ATTEMPTS:
                    self.seams.sleep_ms(_TERMINATE_PAUSE_MS)
            all = all and done
        return all

    def teardown_only(self, state_file: String) -> Int:
        var state: State
        try:
            state = State.read(state_file)
        except why:
            return self.fail(String(why), "fix the state file path and paste back this output.")
        var status = 0
        var provider_or = self.build([state.instance_type], state.key_name, status)
        if not provider_or:
            return status
        var provider = provider_or.take()
        var ids = state.instances.copy()
        try:
            for id in _matching(provider.list(), state.acquire):
                var present = False
                for each in ids:
                    if each == id:
                        present = True
                if not present:
                    ids.append(id.copy())
        except why:
            self.say("the instances could not be listed: " + String(why))
        if len(ids) == 0:
            return self.fail(
                "no instance of this state file was found; if a launch landed it may not be listed yet",
                "check the provider console, then paste back this output.",
            )
        self.say("tearing down: " + _ids_text(ids))
        var torn = self.terminate_all(provider, ids)
        self.say("result: " + String("terminated" if torn else "TERMINATION NOT CONFIRMED"))
        return self.finish(torn, torn, state_file)


def run[S: Seams, C: Clock & Copyable](args: List[String], var seams: S, clock: C) -> Int:
    """Runs the program with `args` (the command line without the program
    name), writing everything it has to say through `seams`. Returns the exit
    status: 0 when the run did what was asked, 2 for a usage error, 1 otherwise
    (a stop request after the launch is a teardown, then 1)."""
    var parsed: Args
    try:
        parsed = parse(args)
    except usage:
        seams.write_line("error: " + String(usage))
        seams.write_line("STOP: fix the command line and paste back this output.")
        return 2
    var key: ApiKey
    try:
        key = ApiKey.from_file(parsed.key_file)
    except why:
        seams.write_line("error: " + String(why))
        seams.write_line("STOP: fix the key file and paste back this output.")
        return 1
    var api: S.Api
    try:
        api = seams.connect(parsed.base_url, key, parsed.ca_bundle.copy())
    except why:
        seams.write_line("error: " + String(why))
        seams.write_line("STOP: fix the base URL or CA bundle and paste back this output.")
        return 1
    var runner = _Runner[S, S.Api, C](parsed^, seams^, api^, clock.copy())
    if runner.args.mode.is_teardown():
        return runner.teardown_only(runner.args.mode.state_file)
    return runner.plan_and_go()
