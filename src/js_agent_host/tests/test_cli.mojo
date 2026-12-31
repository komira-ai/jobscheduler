# =============================================================================
# test_cli.mojo: the command line of js-agent (js_agent_host.cli and
# js_agent_host.flags): the table of flags, the scan that refuses a removed flag
# or a flag of the other platform's build, the refusal by name of a flag of a
# part this release does not serve (design section 5.2), the flags this release
# serves, and the refusals of the parser.
#
# Ported from the unit tests of crates/js-agent/src/cli.rs
# (`the_scan_reads_the_words_as_clap_does`: its 22 rows, minus the four cases of
# a word that is not UTF-8, which a Mojo `String` cannot hold;
# `the_runtime_flag_is_refused_by_name`;
# `the_other_platforms_flags_are_refused_by_name`) and from
# crates/js-agent/tests/agent/flags.rs (`the_removed_flags_are_refused_with_a_message`,
# `a_removed_flag_name_as_a_value_is_not_a_refusal`,
# `a_name_like_a_removed_flag_is_an_unknown_argument`, `usage_errors_and_help`).
#
# Added: every flag of the table is refused by name with the status of a bad flag
# and the words of its part, in the order the scans run; every served flag is
# read; a missing `--server` or `--pool` is the parser's text; the warning of
# `--token-file` and `--instance-file`; a `--flags-file` is expanded before the
# scans; `--help` and `--version` are on standard output with status 0.
#
# Differences from the Rust tests: the Rust tests that run the whole program
# (no connect, nothing sent) belong to the program that calls this package, so
# the command line is read here by `read_agent_flags`, which gives the text, the
# status and the stream of the refusal. The usage lines of the parser's errors
# are not asserted whole.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_agent_host.cli import (
    EXIT_USAGE,
    MACOS_ONLY,
    PROGRAM,
    REMOVED,
    agent_flags,
    foreign_flag,
    not_served_flag,
    removed_flag,
)
from js_agent_host.fake import FakeFiles
from js_agent_host.flags import (
    AgentFlags,
    BadValue,
    ignored_flags,
    key_value,
    read_agent_flags,
)
from js_agent_host.seams import FileFacts

comptime VERSION = "0.1.0"
comptime MORE = "\n\nFor more information, try '--help'.\n"
comptime NOT_SERVED = " is not served by this release yet; the Rust release of js-agent serves it"

comptime NO_NETWORK = "--container-network: removed. A job run through the container engine now always has network none. For networking run crun (the Linux build's runtime) with --egress, and ask for a network per job in the job's network field"
comptime NO_EGRESS_ALLOW = "--container-egress-allow: removed. Use --egress allow-list with --egress-allow on the crun runtime, or the job's network field"
comptime NO_NFT = "--container-nft: removed together with --container-network. The crun runtime's nft program is --egress-nft"
comptime NO_RUNTIME = "--runtime: removed. The runtime is the build's: a Linux build runs crun (or, with --allow-container-engine and --container-bin, the container engine), a macOS build the native runtime of --native-accounts; --no-jobs starts an agent that runs no job"


def _args(*words: String) -> List[String]:
    """The command line `js-agent` then `words`."""
    var out = List[String]()
    out.append(String(PROGRAM))
    for k in range(len(words)):
        out.append(words[k])
    return out^


def _valid(*words: String) -> List[String]:
    """The command line with the two required flags, then `words`."""
    var out = _args("--server", "http://127.0.0.1:1", "--pool", "macs")
    for k in range(len(words)):
        out.append(words[k])
    return out^


def _list(*items: String) -> List[String]:
    var out = List[String]()
    for k in range(len(items)):
        out.append(items[k])
    return out^


def _contains(names: List[String], name: String) -> Bool:
    for item in names:
        if item == name:
            return True
    return False


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _refusal_text(args: List[String], files: FakeFiles) -> String:
    """The text `read_agent_flags` refuses `args` with; `accepted` when it reads
    them."""
    try:
        _ = read_agent_flags(args, UInt32(0), files, String(VERSION))
    except e:
        return e.text.copy()
    return String("accepted")


def _text(args: List[String]) -> String:
    return _refusal_text(args, FakeFiles())


def _status(args: List[String]) -> Int:
    """The exit status of the refusal of `args`; -1 when they are read."""
    try:
        _ = read_agent_flags(args, UInt32(0), FakeFiles(), String(VERSION))
    except e:
        return e.exit_status
    return -1


def _on_stdout(args: List[String]) -> Bool:
    try:
        _ = read_agent_flags(args, UInt32(0), FakeFiles(), String(VERSION))
    except e:
        return e.to_stdout
    return False


def _read(args: List[String]) raises -> AgentFlags:
    return read_agent_flags(args, UInt32(0), FakeFiles(), String(VERSION))


def _removed(name: String) -> String:
    """The refusal of the removed flag `name`; empty when no flag of that name
    was removed."""
    for entry in REMOVED():
        if entry.name == name:
            return entry.refusal.copy()
    return String("")


def _found(args: List[String]) -> String:
    """What `removed_flag` finds in `args`; `none` for no refusal."""
    var found = removed_flag(args)
    if found:
        return found.value().copy()
    return String("none")


struct _Row(Copyable, Movable):
    """A command line of the scan table and the removed flag it must find."""

    var args: List[String]
    var removed_name: String

    def __init__(out self, var args: List[String], var removed_name: String):
        self.args = args^
        self.removed_name = removed_name^


def _row(removed_name: String, *words: String) -> _Row:
    """The row for the command line `js-agent` then `words`."""
    var args = List[String]()
    args.append(String(PROGRAM))
    for k in range(len(words)):
        args.append(words[k])
    return _Row(args^, removed_name)


def _scan_rows() -> List[_Row]:
    """The 22 rows of Rust's `the_scan_reads_the_words_as_clap_does`."""
    var rows = List[_Row]()
    var n = "container-network"
    var a = "container-egress-allow"
    var f = "container-nft"
    rows.append(_row(""))
    rows.append(_row(n, "--container-network", "jobs"))
    rows.append(_row(n, "--container-network=jobs"))
    rows.append(_row(n, "--container-network"))
    rows.append(_row(n, "--container-network="))
    rows.append(_row(f, "--container-nft=/usr/sbin/nft"))
    rows.append(_row("", "--container-network-extra", "x"))
    rows.append(_row("", "--container-nftx=/x"))
    rows.append(_row(a, "--container-egress-allow=192.0.2.1:443"))
    rows.append(_row(f, "stray", "--container-nft", "/usr/sbin/nft"))
    rows.append(_row(f, "--scratch-quota", "--container-nft", "/x"))
    rows.append(_row(n, "--no-such-flag", "--container-network", "x"))
    rows.append(_row(n, "--label", "k=v", "--container-network", "x"))
    rows.append(_row(n, "--label", "--container-network", "x"))
    rows.append(_row("", "--label"))
    rows.append(_row("", "--readiness-hook-arg", "--container-network"))
    rows.append(
        _row(f, "--readiness-hook-arg", "--container-network", "--container-nft=/usr/sbin/nft")
    )
    rows.append(_row(n, "--readiness-hook-arg", "--", "--container-network", "x"))
    rows.append(_row("", "--readiness-hook-arg", "x", "--", "--container-network"))
    rows.append(_row("", "--label=k=--container-network"))
    rows.append(_row("", "--", "--container-network", "x"))
    rows.append(_row(f, "--container-nft", "/x", "--container-network", "x"))
    return rows^


def test_the_four_removed_flags_have_the_rust_texts() raises:
    """`REMOVED` holds exactly the four removed flags, in order, each with its
    refusal word for word: what replaced the flag and how an operator spells it
    now.

    Catches: a refusal reworded from the Rust text, or a removed flag dropped from or reordered
    in the table."""
    var removed = REMOVED()
    assert_equal(len(removed), 4)
    assert_equal(removed[0].name, "container-network")
    assert_equal(removed[0].refusal, NO_NETWORK)
    assert_equal(removed[1].name, "container-egress-allow")
    assert_equal(removed[1].refusal, NO_EGRESS_ALLOW)
    assert_equal(removed[2].name, "container-nft")
    assert_equal(removed[2].refusal, NO_NFT)
    assert_equal(removed[3].name, "runtime")
    assert_equal(removed[3].refusal, NO_RUNTIME)


def test_the_scan_reads_the_words_as_clap_does() raises:
    """A removed flag is found in both spellings, with no value and with an empty
    attached one, after a word that is not a flag, a flag that takes no value, a
    flag the parser does not know and the value of a flag; a name that only
    starts like a removed one is not it; a removed name is a value after a flag
    that takes values starting with `-` (and the scan goes on after that value,
    a `--` included), attached with `=` to another flag, and after a bare `--`,
    but is the flag after one whose value cannot start with `-`; and the first
    removed flag given is the one named.

    Catches: a scan that is a substring over the words."""
    for row in _scan_rows():
        var want = String("none")
        if row.removed_name.byte_length() > 0:
            want = _removed(row.removed_name)
            assert_true(want.byte_length() > 0, row.removed_name)
        assert_equal(_found(row.args), want, String(" ").join(row.args))


def test_the_runtime_flag_is_refused_by_name() raises:
    """`--runtime` is refused by name, with every value it took and in both
    spellings, with the text that says the runtime is the build's and names
    `--no-jobs`; and a word that only starts like it, or is the value of another
    flag, is not.

    Catches: a config package or flags file that still picks a runtime being run with the
    build's own, or refused only as unknown."""
    var removed = _removed("runtime")
    assert_true(removed.startswith("--runtime: removed."), removed)
    assert_true("--no-jobs" in removed, removed)
    for value in _list("crun", "docker", "none", "native"):
        assert_equal(_found(_args("--runtime", value)), removed, value)
        assert_equal(_found(_args(String("--runtime=") + value)), removed, value)
    assert_equal(_found(_args("--runtimes", "crun")), "none")
    assert_equal(_found(_args("--label=--runtime")), "none")
    assert_equal(_found(_args("--readiness-hook-arg", "--runtime")), "none")


def test_the_other_platforms_flags_are_refused_by_name() raises:
    """Every flag only the other platform's build has (its runtime's) is refused
    by name with this build's refusal, in both spellings, and the table of this
    build does not hold it.

    Catches: a flag of the other platform that this build would silently accept."""
    var own = List[String]()
    for flag in agent_flags():
        own.append(flag.name.copy())
    var foreign = MACOS_ONLY()
    assert_equal(len(foreign), 18)
    for name in foreign:
        assert_false(_contains(own, name), name)
        var refused = foreign_flag(name)
        assert_true(refused.startswith(String("--") + name + ": "), refused)
        assert_equal(_found(_args(String("--") + name, "x")), refused, name)
        assert_equal(_found(_args(String("--") + name + "=x")), refused, name)
    assert_equal(
        foreign_flag("native-accounts"),
        "--native-accounts: macOS only (a flag of the native runtime): this Linux build runs its jobs with crun, or with the container engine of --allow-container-engine",
    )


def test_a_removed_flag_with_any_command_line_is_refused_with_status_2() raises:
    """Each removed flag, in both spellings and beside an otherwise valid command
    line, is refused with status 2 and exactly one line `js-agent: <text>` that
    names the flag and what replaces it, on standard error; the refusal comes
    before the parser's (an unknown flag ahead of it does not turn it into the
    parser's usage error); a removed name after a flag whose value cannot start
    with `-` is read as the flag; the scan goes on after a value it skipped, a
    `--` taken as the value of `--readiness-hook-arg` included; and of two
    removed flags only the first given is reported.

    Catches: a removed flag silently accepted and the parser's generic error printed in place of
    the replacement."""
    var net = String(NO_NETWORK)
    var allow = String(NO_EGRESS_ALLOW)
    var nft = String(NO_NFT)
    var rt = String(NO_RUNTIME)
    var lines = List[List[String]]()
    var wants = List[String]()
    lines.append(_valid("--container-network", "jobs"))
    wants.append(net)
    lines.append(_valid("--container-network=jobs"))
    wants.append(net)
    lines.append(_valid("--container-egress-allow", "192.0.2.1:443"))
    wants.append(allow)
    lines.append(_valid("--container-egress-allow=192.0.2.1:443"))
    wants.append(allow)
    lines.append(_valid("--container-nft", "/usr/sbin/nft"))
    wants.append(nft)
    lines.append(_valid("--container-nft=/usr/sbin/nft"))
    wants.append(nft)
    lines.append(_valid("--container-network"))
    wants.append(net)
    lines.append(_valid("--runtime", "crun"))
    wants.append(rt)
    lines.append(_valid("--runtime=docker"))
    wants.append(rt)
    lines.append(_valid("--runtime", "none", "--no-jobs"))
    wants.append(rt)
    lines.append(_valid("--runtime"))
    wants.append(rt)
    lines.append(_valid("--container-egress-allow="))
    wants.append(allow)
    lines.append(_valid("--container-nft="))
    wants.append(nft)
    lines.append(
        _valid("--readiness-hook", "/bin/sh", "--readiness-hook-arg", "--container-network", "--container-nft=/usr/sbin/nft")
    )
    wants.append(nft)
    lines.append(
        _valid("--readiness-hook", "/bin/sh", "--readiness-hook-arg", "--", "--container-network", "jobs")
    )
    wants.append(net)
    lines.append(_valid("--no-such-flag", "--container-network", "jobs"))
    wants.append(net)
    lines.append(_valid("--label", "--container-network", "jobs"))
    wants.append(net)
    lines.append(_valid("--container-nft", "/usr/sbin/nft", "--container-network", "jobs"))
    wants.append(nft)
    for i in range(len(lines)):
        var shown = String(" ").join(lines[i])
        assert_equal(_status(lines[i]), 2, shown)
        assert_equal(_text(lines[i]), String("js-agent: ") + wants[i] + "\n", shown)
        assert_false(_on_stdout(lines[i]), shown)


def test_a_removed_flag_name_as_a_value_is_not_a_refusal() raises:
    """A removed flag's name given as the value of another flag is that flag's
    value and not a refusal: as the value of `--readiness-hook-arg` (which takes
    values that start with `-`) the scan passes it on, and the refusal that
    follows is the next check's, not a removal; attached with `=` it is a value
    of `--label`, which reaches the flags; and a removed name after a bare `--` is
    not read as a flag (the parser refuses the stray word).

    Catches: a scan that is a substring or `contains` over the arguments."""
    var hook = _valid("--readiness-hook", "/bin/sh", "--readiness-hook-arg", "--container-network")
    var said = _text(hook)
    assert_equal(
        said,
        String("js-agent: --readiness-hook: the readiness hook") + NOT_SERVED + "\n",
    )
    assert_false("removed" in said)
    var flags = _read(_valid("--label=k=--container-nft"))
    assert_equal(len(flags.labels), 1)
    assert_equal(flags.labels[0].key, "k")
    assert_equal(flags.labels[0].value, "--container-nft")
    var stray = _valid("--", "--container-egress-allow", "192.0.2.1:443")
    assert_equal(_status(stray), 2)
    assert_false("removed" in _text(stray))


def test_a_name_like_a_removed_flag_is_an_unknown_argument() raises:
    """A flag whose name only starts like a removed one is an ordinary unknown
    argument: the parser's usage error, status 2, no removal message.

    Catches: a scan that matches a prefix and tells an operator that a flag they never gave was
    removed."""
    var given = _list("--container-network-extra", "--container-nftx=/x")
    var named = _list("--container-network-extra", "--container-nftx")
    for i in range(len(given)):
        var args = _valid(given[i])
        assert_equal(_status(args), 2, given[i])
        var said = _text(args)
        assert_true("unexpected argument '" + named[i] + "' found" in said, said)
        assert_false("removed" in said, said)


def test_the_flag_table_is_the_102_flags_of_the_rust_build() raises:
    """The table holds the 102 long flags of the Rust build for Linux, each once;
    the nine switches take no value and no other flag is a switch; the 22
    repeatable flags are exactly the ones Rust gives the `Append` action; and
    `--readiness-hook-arg` is the one flag that takes a value that starts with
    `-`.

    Catches: a flag added to one build and not to the table."""
    var table = agent_flags()
    assert_equal(len(table), 102)
    var switches = _list(
        "scratch-quota",
        "no-jobs",
        "cpu-series",
        "memory-series",
        "host-second-samples",
        "allow-host-jobs",
        "allow-fuse-jobs",
        "allow-fuse-device",
        "allow-container-engine",
    )
    var repeated = _list(
        "label",
        "capability",
        "mount-root",
        "mount-root-ro",
        "mount-provider",
        "mount-provider-user",
        "host-port",
        "readiness-hook-arg",
        "image-allow",
        "registry-credentials",
        "bundle-registry-allow",
        "bundle-registry-allow-private",
        "watch-dir",
        "gpu-device",
        "gpu-mount",
        "gpu-env",
        "container-add-host",
        "egress-allow",
        "egress-target-allow",
        "egress-dns",
        "egress-forward-port",
        "image-allow-loopback",
    )
    var seen = List[String]()
    for flag in table:
        assert_false(_contains(seen, flag.name), flag.name + " is in the table twice")
        seen.append(flag.name.copy())
        assert_equal(flag.takes_value, not _contains(switches, flag.name), flag.name)
        assert_equal(flag.repeatable, _contains(repeated, flag.name), flag.name)
        assert_equal(flag.hyphen_values, flag.name == "readiness-hook-arg", flag.name)
    for name in switches:
        assert_true(_contains(seen, name), name)
    for name in repeated:
        assert_true(_contains(seen, name), name)


def _served_names() -> List[String]:
    """The flags this release reads: the hello's, and the two it ignores."""
    return _list(
        "server",
        "pool",
        "flags-file",
        "host-id",
        "host-id-from-facts",
        "label",
        "capability",
        "cpu-millis",
        "memory-bytes",
        "gpus",
        "gpu-class",
        "scratch-root",
        "scratch-low-water-gib",
        "no-jobs",
        "token-file",
        "instance-file",
    )


def _part_words(name: String) -> String:
    """The words of the part of the flag `name`, as the design's section 5.2
    names the parts; `unmapped` for a name this table does not know."""
    var session = _list("server-address", "host-cert", "host-key", "ca-cert")
    var lifecycle = _list("state-root", "stop-grace", "drain-wait", "silence-stop")
    var samples = _list("cpu-series", "memory-series", "host-second-samples")
    var quota = _list(
        "scratch-quota",
        "scratch-default-gib",
        "scratch-max-inodes",
        "scratch-quota-failures",
        "scratch-usage-wait-secs",
        "scratch-abandon-limit",
        "job-tmp-gib",
        "scratch-image",
        "scratch-image-gib",
        "scratch-device",
    )
    var images = _list("image-allow", "registry-credentials", "image-budget-gib", "image-allow-loopback")
    var crun = _list(
        "allow-host-jobs",
        "watch-dir",
        "crun-bin",
        "cpu-ceiling",
        "job-user",
        "supervisor-memory-min",
        "settle-ms",
        "taint-recheck-ms",
    )
    var gpu = _list("gpu-device", "gpu-mount", "gpu-env", "gpu-toolkit-hook")
    if _contains(session, name):
        return String("the session with the lease server")
    if name == "health-listen":
        return String("the health route")
    if name.startswith("identity-"):
        return String("the cloud identity of the hello")
    if _contains(lifecycle, name):
        return String("the job lifecycle")
    if name == "mount-root" or name == "mount-root-ro":
        return String("mount roots")
    if name.startswith("mount-provider"):
        return String("node-local mount providers")
    if name == "host-port":
        return String("host ports")
    if _contains(samples, name):
        return String("usage samples")
    if _contains(quota, name):
        return String("the scratch quota")
    if name == "run-files-root":
        return String("run files")
    if name == "log-file-cap":
        return String("live logs")
    if name.startswith("readiness-hook"):
        return String("the readiness hook")
    if _contains(images, name):
        return String("image pulls")
    if name.startswith("bundle-") or name == "read-model":
        return String("the bundle store")
    if _contains(crun, name):
        return String("the crun runtime")
    if name.startswith("container-") or name == "allow-container-engine" or name == "actions-cgroup":
        return String("the container engine")
    if name.startswith("egress"):
        return String("egress")
    if _contains(gpu, name):
        return String("GPU passthrough")
    if name.startswith("allow-fuse-"):
        return String("FUSE")
    if name.startswith("vm-"):
        return String("the VM backend")
    return String("unmapped")


def test_every_flag_of_a_part_not_served_is_refused_by_name_with_status_2() raises:
    """Every flag of the table that this release does not serve is refused by
    name, whatever the rest of the command line holds: the status of a bad flag
    (2), on standard error, the text `js-agent: --<flag>: <the words of its part>
    is not served by this release yet; the Rust release of js-agent serves it`,
    for the flag alone, with a value where it takes one.

    Catches: a flag the release would accept and ignore, and a refusal that names the wrong
    part."""
    var served = _served_names()
    var refused = 0
    for flag in agent_flags():
        if _contains(served, flag.name):
            assert_true(flag.part.served(), flag.name)
            continue
        refused += 1
        assert_false(flag.part.served(), flag.name)
        var words = _list(String("--") + flag.name)
        if flag.takes_value:
            words.append("x")
        var args = _args("--server", "http://127.0.0.1:1", "--pool", "macs")
        for word in words:
            args.append(word.copy())
        var part = _part_words(flag.name)
        assert_true(part != "unmapped", flag.name + " is in no part")
        var want = String("js-agent: --") + flag.name + ": " + part + NOT_SERVED + "\n"
        assert_equal(_text(args), want, flag.name)
        assert_equal(_status(args), EXIT_USAGE, flag.name)
        assert_false(_on_stdout(args), flag.name)
        # The same flag attached with `=` is refused the same way.
        if flag.takes_value:
            var attached = _valid(String("--") + flag.name + "=x")
            assert_equal(_text(attached), want, flag.name)
    assert_equal(refused, 102 - len(served))


def test_a_flag_not_served_is_refused_before_the_parser_reads_the_line() raises:
    """The refusal by name comes before the parser's: a command line with a
    flag of an unserved part and no `--server` or `--pool`, or with an unknown
    flag ahead of it, is refused as the unserved flag; of two unserved flags the
    first given is the one named.

    Catches: a refusal that waits for the parser."""
    var egress = String("js-agent: --egress: egress") + NOT_SERVED + "\n"
    assert_equal(_text(_args("--egress", "open")), egress)
    assert_equal(_text(_args("--no-such-flag", "--egress", "open")), egress)
    assert_equal(
        _text(_valid("--vm-store", "/vm", "--egress", "open")),
        String("js-agent: --vm-store: the VM backend") + NOT_SERVED + "\n",
    )
    assert_equal(
        not_served_flag(_args("--egress", "open")).value(),
        String("--egress: egress") + NOT_SERVED,
    )
    assert_false(Bool(not_served_flag(_valid("--cpu-millis", "2"))))
    # A word that starts with `-` is not the value of `--label`: it is read as a flag, as clap reads it.
    assert_equal(
        not_served_flag(_args("--label", "--egress")).value(),
        String("--egress: egress") + NOT_SERVED,
    )
    assert_false(Bool(not_served_flag(_args("--", "--egress"))))
    assert_false(Bool(not_served_flag(_args("--label=--egress"))))


def test_the_removed_scan_runs_before_the_unserved_scan() raises:
    """A command line that has a removed flag and a flag of an unserved part is
    refused as the removed flag, whichever comes first.

    Catches: scans that run in the other order."""
    var removed = String("js-agent: ") + NO_RUNTIME + "\n"
    assert_equal(_text(_valid("--egress", "open", "--runtime", "crun")), removed)
    assert_equal(_text(_valid("--runtime", "crun", "--egress", "open")), removed)


def test_every_served_flag_is_read() raises:
    """Each flag this release serves is read into the flags: the server and the
    pool, a host id, the labels and the capabilities in the order given, the
    three shape limits, a GPU class, a scratch root and its low-water mark, and
    `--no-jobs`; and a command line with none of the optional flags reads them as
    absent.

    Catches: a flag read into the wrong field and a default that is not absence."""
    var bare = _read(_args("--server", "https://leases.example:7300", "--pool", "macs"))
    assert_equal(bare.server, "https://leases.example:7300")
    assert_equal(bare.pool, "macs")
    assert_false(Bool(bare.host_id))
    assert_false(Bool(bare.host_id_from_facts))
    assert_equal(len(bare.labels), 0)
    assert_equal(len(bare.capabilities), 0)
    assert_false(Bool(bare.cpu_millis))
    assert_false(Bool(bare.memory_bytes))
    assert_false(Bool(bare.gpus))
    assert_false(Bool(bare.gpu_class))
    assert_false(Bool(bare.scratch_root))
    assert_false(Bool(bare.scratch_low_water_gib))
    assert_false(bare.no_jobs)
    assert_false(Bool(bare.token_file))
    assert_false(Bool(bare.instance_file))

    var all = _read(
        _valid(
            "--host-id",
            "build-1",
            "--label",
            "rack=r1",
            "--label",
            "zone=a=b",
            "--capability",
            "toolchain=xcode16",
            "--cpu-millis",
            "2000",
            "--memory-bytes",
            "1073741824",
            "--gpus",
            "1",
            "--gpu-class",
            "nvidia-a100",
            "--scratch-root",
            "/scratch",
            "--scratch-low-water-gib",
            "3",
            "--no-jobs",
        )
    )
    assert_equal(all.server, "http://127.0.0.1:1")
    assert_equal(all.pool, "macs")
    assert_equal(all.host_id.value(), "build-1")
    assert_equal(len(all.labels), 2)
    assert_equal(all.labels[0].key, "rack")
    assert_equal(all.labels[0].value, "r1")
    assert_equal(all.labels[1].key, "zone")
    assert_equal(all.labels[1].value, "a=b")
    assert_equal(len(all.capabilities), 1)
    assert_equal(all.capabilities[0].key, "toolchain")
    assert_equal(all.capabilities[0].value, "xcode16")
    assert_equal(all.cpu_millis.value(), UInt64(2000))
    assert_equal(all.memory_bytes.value(), UInt64(1073741824))
    assert_equal(all.gpus.value(), UInt64(1))
    assert_equal(all.gpu_class.value(), "nvidia-a100")
    assert_equal(all.scratch_root.value(), "/scratch")
    assert_equal(all.scratch_low_water_gib.value(), UInt64(3))
    assert_true(all.no_jobs)

    var facts = _read(_valid("--host-id-from-facts", "/var/lib/hostkeeper/facts.json"))
    assert_equal(facts.host_id_from_facts.value(), "/var/lib/hostkeeper/facts.json")
    assert_false(Bool(facts.host_id))

    var attached = _read(_valid("--cpu-millis=500", "--gpu-class=a-b"))
    assert_equal(attached.cpu_millis.value(), UInt64(500))
    assert_equal(attached.gpu_class.value(), "a-b")


def test_a_label_and_a_capability_are_key_value_pairs() raises:
    """A `--label` or `--capability` is split at the first `=`, the value may be
    empty or hold more `=`, and one with no `=` is refused as the parser words
    a refused value, with the text `"<the value>" is not key=value` quoted as
    Rust quotes a string, status 2, on standard error.

    Catches: a value split at the last `=` and a refusal that is not the Rust text."""
    var pair = key_value("a=b=c")
    assert_equal(pair.key, "a")
    assert_equal(pair.value, "b=c")
    pair = key_value("k=")
    assert_equal(pair.key, "k")
    assert_equal(pair.value, "")
    pair = key_value("=v")
    assert_equal(pair.key, "")
    assert_equal(pair.value, "v")
    var reason = String("accepted")
    try:
        _ = key_value("no-equals-sign")
    except e:
        reason = e.reason.copy()
    assert_equal(reason, '"no-equals-sign" is not key=value')
    reason = String("accepted")
    try:
        _ = key_value('a"b\tc\\d')
    except e:
        reason = e.reason.copy()
    assert_equal(reason, '"a\\"b\\tc\\\\d" is not key=value')

    var label = _valid("--label", "no-equals-sign")
    assert_equal(
        _text(label),
        String("error: invalid value 'no-equals-sign' for '--label <KEY=VALUE>': ")
        + '"no-equals-sign" is not key=value'
        + MORE,
    )
    assert_equal(_status(label), 2)
    assert_false(_on_stdout(label))
    var capability = _valid("--capability", "toolchain")
    assert_equal(
        _text(capability),
        String("error: invalid value 'toolchain' for '--capability <KEY=VALUE>': ")
        + '"toolchain" is not key=value'
        + MORE,
    )
    assert_equal(_status(capability), 2)


def test_a_missing_server_or_pool_is_the_parsers_text() raises:
    """A command line without `--server` or `--pool` is refused with the
    parser's own text (no `js-agent:` prefix), status 2, on standard error: it
    names every required flag that is missing, with its value name.

    Catches: a missing `--server` or `--pool` refused with a `js-agent:` prefix, or one that
    names only the first missing flag."""
    var neither = _text(_args())
    assert_true(
        neither.startswith(
            "error: the following required arguments were not provided:\n  --server <URL>\n  --pool <NAME>\n"
        ),
        neither,
    )
    assert_true(neither.endswith(MORE), neither)
    assert_true("Usage: js-agent" in neither, neither)
    assert_equal(_status(_args()), 2)
    assert_false(_on_stdout(_args()))

    var only_server = _text(_args("--server", "http://127.0.0.1:1"))
    assert_true(
        only_server.startswith("error: the following required arguments were not provided:\n  --pool <NAME>\n"),
        only_server,
    )
    var head = String(only_server[byte=0 : only_server.find("Usage:").or_else(-1)])
    assert_false("--server" in head, only_server)
    assert_equal(_status(_args("--server", "http://127.0.0.1:1")), 2)

    var only_pool = _text(_args("--pool", "macs"))
    assert_true(
        only_pool.startswith("error: the following required arguments were not provided:\n  --server <URL>\n"),
        only_pool,
    )
    assert_equal(_status(_args("--pool", "macs")), 2)


def test_the_parser_refuses_what_clap_refuses() raises:
    """An unknown flag, a flag given twice, a value that is no number, a flag
    without its value and `--host-id` with `--host-id-from-facts` are refused with
    the parser's text, status 2, on standard error, naming the flag.

    Catches: a command line the Rust agent refuses being accepted here."""
    var unknown = _valid("--join-token", "x")
    assert_equal(_status(unknown), 2)
    assert_true("unexpected argument '--join-token' found" in _text(unknown), _text(unknown))
    assert_false(_on_stdout(unknown))

    var twice = _valid("--cpu-millis", "1", "--cpu-millis", "2")
    assert_equal(_status(twice), 2)
    assert_true("the argument '--cpu-millis <N>' cannot be used multiple times" in _text(twice), _text(twice))

    var number = _valid("--cpu-millis", "abc")
    assert_equal(_status(number), 2)
    assert_true(
        "invalid value 'abc' for '--cpu-millis <N>': invalid digit found in string" in _text(number),
        _text(number),
    )

    var missing = _valid("--gpu-class")
    assert_equal(_status(missing), 2)
    assert_true("a value is required for '--gpu-class <CLASS>' but none was supplied" in _text(missing), _text(missing))

    var both = _valid("--host-id", "a", "--host-id-from-facts", "/f")
    assert_equal(_status(both), 2)
    assert_true("--host-id" in _text(both), _text(both))
    assert_true("--host-id-from-facts" in _text(both), _text(both))
    assert_true(_text(both).startswith("error: "), _text(both))

    var stray = _valid("stray")
    assert_equal(_status(stray), 2)
    assert_true("unexpected argument 'stray' found" in _text(stray), _text(stray))


def test_the_ignored_flags_are_read_and_warned_about() raises:
    """`--token-file` and `--instance-file` are accepted and read, and
    `ignored_flags` says one warning for each, `--token-file` first whatever the
    order given, with the Rust text; none is said when neither is given. The files
    are never opened.

    Catches: a unit that still passes them failing to start, and one that is never told they do
    nothing."""
    var both = _read(_valid("--instance-file", "/etc/js/instance", "--token-file", "/etc/js/token"))
    assert_equal(both.token_file.value(), "/etc/js/token")
    assert_equal(both.instance_file.value(), "/etc/js/instance")
    var said = ignored_flags(both)
    assert_equal(len(said), 2)
    var tail = " is accepted and ignored: agents are admitted by host certificate only (--host-cert and --host-key)"
    assert_equal(said[0], String("--token-file") + tail)
    assert_equal(said[1], String("--instance-file") + tail)

    var token = ignored_flags(_read(_valid("--token-file=/x")))
    assert_equal(len(token), 1)
    assert_equal(token[0], String("--token-file") + tail)
    var instance = ignored_flags(_read(_valid("--instance-file=/y")))
    assert_equal(len(instance), 1)
    assert_equal(instance[0], String("--instance-file") + tail)
    assert_equal(len(ignored_flags(_read(_valid()))), 0)


def _facts_file(text: String) -> FileFacts:
    """The facts of a flags file the agent may read: regular, mode 0644, owned
    by root."""
    return FileFacts(True, 0o644, UInt32(0), _bytes(text))


def test_a_flags_file_is_expanded_before_the_scans() raises:
    """A `--flags-file` is replaced by the words of the file before the removed
    scan, the unserved scan and the parser read the line: its flags are read in
    place (both spellings of the flag), a removed flag or a flag of an unserved
    part named in the file is refused by name as if it were on the command line,
    and a file that cannot be used is refused as `js-agent: <why>` with status 2.

    Catches: a file that hides a refused flag from the scans."""
    var good = FakeFiles().with_facts(
        "/etc/js/flags", _facts_file("# the host\n--server=http://127.0.0.1:1\n  --pool=macs  \n\n--label=rack=r1\n")
    )
    for form in _list("two words", "attached"):
        var args = _args("--cpu-millis", "2000")
        if form == "two words":
            args.append("--flags-file")
            args.append("/etc/js/flags")
        else:
            args.append("--flags-file=/etc/js/flags")
        args.append("--gpus")
        args.append("1")
        var flags = read_agent_flags(args, UInt32(0), good, String(VERSION))
        assert_equal(flags.server, "http://127.0.0.1:1", form)
        assert_equal(flags.pool, "macs", form)
        assert_equal(len(flags.labels), 1, form)
        assert_equal(flags.labels[0].key, "rack", form)
        assert_equal(flags.cpu_millis.value(), UInt64(2000), form)
        assert_equal(flags.gpus.value(), UInt64(1), form)

    var runtime = FakeFiles().with_facts(
        "/etc/js/old", _facts_file("--server=http://127.0.0.1:1\n--pool=macs\n--runtime=crun\n")
    )
    assert_equal(
        _refusal_text(_args("--flags-file", "/etc/js/old"), runtime),
        String("js-agent: ") + NO_RUNTIME + "\n",
    )
    var egress = FakeFiles().with_facts(
        "/etc/js/old", _facts_file("--server=http://127.0.0.1:1\n--pool=macs\n--egress=open\n")
    )
    assert_equal(
        _refusal_text(_args("--flags-file=/etc/js/old"), egress),
        String("js-agent: --egress: egress") + NOT_SERVED + "\n",
    )

    var gone = _refusal_text(_args("--flags-file", "/etc/js/none"), FakeFiles())
    assert_equal(
        gone,
        "js-agent: --flags-file /etc/js/none: cannot be read: No such file or directory (os error 2)\n",
    )
    var writable = FakeFiles().with_facts("/etc/js/open", FileFacts(True, 0o664, UInt32(0), _bytes("--pool=p\n")))
    assert_equal(
        _refusal_text(_args("--flags-file", "/etc/js/open"), writable),
        "js-agent: --flags-file /etc/js/open: writable by group or others (mode 0664)\n",
    )
    var bare = _refusal_text(_args("--flags-file"), FakeFiles())
    assert_equal(bare, "js-agent: --flags-file: needs a path\n")
    var twice = _refusal_text(
        _args("--flags-file", "/etc/js/flags", "--flags-file", "/etc/js/flags"), good
    )
    assert_equal(twice, "js-agent: --flags-file: given more than once\n")
    var status = 0
    try:
        _ = read_agent_flags(_args("--flags-file", "/etc/js/none"), UInt32(0), FakeFiles(), String(VERSION))
    except e:
        status = e.exit_status
        assert_false(e.to_stdout)
    assert_equal(status, EXIT_USAGE)


def test_help_and_version_are_on_standard_output_with_status_0() raises:
    """`--help` and `-h` print the usage and the flags this release serves, and
    `--version` and `-V` print the program and its version, each on standard
    output with status 0 (the parser's own outcomes, not failures), even without
    the required flags. The hidden flags are not listed and neither is a flag of
    a part this release does not serve.

    Catches: help that advertises a flag the agent refuses and a version on standard error."""
    for flag in _list("--help", "-h"):
        var args = _args(flag)
        assert_equal(_status(args), 0, flag)
        assert_true(_on_stdout(args), flag)
        var help = _text(args)
        assert_true("Usage: js-agent" in help, help)
        assert_true("--server <URL>" in help, help)
        assert_true("--pool <NAME>" in help, help)
        assert_true("--host-id <ID>" in help, help)
        assert_true("--gpu-class <CLASS>" in help, help)
        assert_true("--label <KEY=VALUE>" in help, help)
        assert_false("--token-file" in help, help)
        assert_false("--instance-file" in help, help)
        assert_false("--host-cert" in help, help)
        assert_false("--egress" in help, help)
        assert_false("--runtime" in help, help)
    for flag in _list("--version", "-V"):
        var args = _args(flag)
        assert_equal(_status(args), 0, flag)
        assert_true(_on_stdout(args), flag)
        assert_equal(_text(args), String("js-agent ") + VERSION + "\n", flag)
    assert_equal(_status(_valid("--help")), 0)
    assert_equal(_status(_valid("--version")), 0)


def main() raises:
    test_the_four_removed_flags_have_the_rust_texts()
    test_the_scan_reads_the_words_as_clap_does()
    test_the_runtime_flag_is_refused_by_name()
    test_the_other_platforms_flags_are_refused_by_name()
    test_a_removed_flag_with_any_command_line_is_refused_with_status_2()
    test_a_removed_flag_name_as_a_value_is_not_a_refusal()
    test_a_name_like_a_removed_flag_is_an_unknown_argument()
    test_the_flag_table_is_the_102_flags_of_the_rust_build()
    test_every_flag_of_a_part_not_served_is_refused_by_name_with_status_2()
    test_a_flag_not_served_is_refused_before_the_parser_reads_the_line()
    test_the_removed_scan_runs_before_the_unserved_scan()
    test_every_served_flag_is_read()
    test_a_label_and_a_capability_are_key_value_pairs()
    test_a_missing_server_or_pool_is_the_parsers_text()
    test_the_parser_refuses_what_clap_refuses()
    test_the_ignored_flags_are_read_and_warned_about()
    test_a_flags_file_is_expanded_before_the_scans()
    test_help_and_version_are_on_standard_output_with_status_0()
    print("test_cli: PASS")
