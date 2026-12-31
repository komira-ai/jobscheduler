# =============================================================================
# test_metadata_block.mojo: the block on the metadata address, through the
# rendered script: the rules, their place before the agent, their persistence
# across a reboot, and the agent's unit requiring them. That a container really
# cannot read the address is a live check.
#
# The port of crates/js-lease-server/tests/network/metadata_block.rs, test for test:
#   - the_rules_drop_the_address_from_containers_and_from_every_user_but_root
#   - the_block_is_loaded_before_the_agent_exists
#   - the_block_persists_and_is_ordered_before_the_agent
#   - the_agent_unit_requires_the_block_and_gives_containers_no_network
#   - nothing_from_the_plan_reaches_the_block
#   - the_readback_counts_both_drop_rules
# Added: the constants, and the whole text of the rules file and of the unit as
# `metadata_rules()` and `metadata_unit()` return them.
#
# What differs from the Rust tests: the Rust `script()` takes its network steps
# from `DefaultMode.describe`, which is js_network's and returns no steps; the
# plan here has none. `render(plan, Fill::Mask)` is `render_masked`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bootstrap import (
    DROP_RULES,
    METADATA_ADDRESS,
    METADATA_RULES_PATH,
    METADATA_TABLE,
    METADATA_UNIT,
    NFT_BIN,
    metadata_rules,
    metadata_unit,
    render_masked,
)
from js_elastic import (
    AcquireId,
    Artifact,
    BootPlan,
    BootStep,
    HostName,
    SchedulerId,
)


def _digest(byte: UInt8) -> List[UInt8]:
    """A SHA-256 of 32 copies of `byte`."""
    var out = List[UInt8]()
    for _ in range(32):
        out.append(byte)
    return out^


def _plan() raises -> BootPlan:
    """A plan with no network steps, as the default mode describes."""
    var prep = List[BootStep]()
    var args = List[String]()
    args.append("apt-get")
    args.append("install")
    args.append("-y")
    args.append("curl")
    prep.append(BootStep.Run(args^))
    return BootPlan(
        agent=Artifact(
            url="https://sched.example.org:7301/v1/bootstrap/agent/x86_64",
            sha256=_digest(0xAB),
        ),
        scheduler_url="https://sched.example.org:7301",
        pool="gpu",
        host=HostName.derive(SchedulerId.new("sched"), AcquireId.new("acquire-1")),
        host_prep=prep^,
        network=List[BootStep](),
    )


def _script() raises -> String:
    return render_masked(_plan())


def _count(text: String, needle: String) -> Int:
    """How many times `needle` occurs in `text`, not overlapping."""
    var n = 0
    var at = text.find(needle).or_else(-1)
    while at >= 0:
        n += 1
        at = text.find(needle, at + needle.byte_length()).or_else(-1)
    return n


def _lines(text: String, trim: Bool) -> List[String]:
    """The lines of `text`, each trimmed when `trim`; a final newline does not
    start another line."""
    var out = List[String]()
    var parts = text.split("\n")
    for i in range(len(parts)):
        if trim:
            out.append(String(parts[i].strip()))
        else:
            out.append(String(parts[i]))
    if len(out) > 0 and out[len(out) - 1] == "":
        _ = out.pop()
    return out^


def _has(lines: List[String], line: String) -> Bool:
    """Whether `lines` holds `line` as a whole line."""
    for i in range(len(lines)):
        if lines[i] == line:
            return True
    return False


def _heredoc(script: String, opens: String, close: String) raises -> String:
    """The text between a line that opens a heredoc and the line that closes it,
    with the newline that ends its last line."""
    var open_at = script.find(opens).or_else(-1)
    if open_at < 0:
        raise Error("no heredoc opens with " + opens)
    var start = open_at + opens.byte_length()
    var end = script.find("\n" + close + "\n", start).or_else(-1)
    if end < 0:
        raise Error("the heredoc " + opens + " is not closed")
    return String(script[byte=start : end + 1])


def _at(script: String, needle: String) raises -> Int:
    """Where `needle` is in `script`; raises when it is not."""
    var at = script.find(needle).or_else(-1)
    if at < 0:
        raise Error("not in the script: " + needle)
    return at


def test_the_constants_of_the_block() raises:
    """Asserts the address, the rules path, the unit, the program, the table and
    the count of drop rules the block is made of. Catches a constant that changes
    without the machine's files changing with it."""
    assert_equal(String(METADATA_ADDRESS), "169.254.169.254")
    assert_equal(String(METADATA_RULES_PATH), "/etc/jobscheduler/metadata-block.nft")
    assert_equal(String(METADATA_UNIT), "js-metadata-block.service")
    assert_equal(String(NFT_BIN), "/usr/sbin/nft")
    assert_equal(String(METADATA_TABLE), "js_metadata")
    assert_equal(DROP_RULES, 2)


def test_the_rules_file_and_the_unit_are_these_texts() raises:
    """Asserts the whole text of the rules file and of the unit that loads it,
    character for character. Catches a change to a line of either, which a
    machine would load as it is."""
    assert_equal(
        metadata_rules(),
        "table inet js_metadata\n"
        "delete table inet js_metadata\n"
        "table inet js_metadata {\n"
        "  chain forward {\n"
        "    type filter hook forward priority -10; policy accept;\n"
        "    ip daddr 169.254.169.254 drop\n"
        "  }\n"
        "  chain output {\n"
        "    type filter hook output priority -10; policy accept;\n"
        "    meta skuid != 0 ip daddr 169.254.169.254 drop\n"
        "  }\n"
        "}\n",
    )
    assert_equal(
        metadata_unit(),
        "[Unit]\n"
        "Description=jobscheduler metadata address block\n"
        "DefaultDependencies=no\n"
        "After=nftables.service\n"
        "Before=network-pre.target js-agent.service\n"
        "Wants=network-pre.target\n"
        "\n"
        "[Service]\n"
        "Type=oneshot\n"
        "RemainAfterExit=yes\n"
        "ExecStart=/usr/sbin/nft --file /etc/jobscheduler/metadata-block.nft\n"
        "\n"
        "[Install]\n"
        "WantedBy=multi-user.target\n",
    )


def test_the_rules_drop_the_address_from_containers_and_from_every_user_but_root() raises:
    """Asserts the rules: one table, a forward chain that drops the destination
    for every container network, and an output chain that drops it for every uid
    but root, both running before the container engine's own rules (priority
    below 0), both with an accept policy so nothing else is dropped. The table is
    deleted and made again so that a second load changes nothing. Catches a rule
    that opens the metadata address to a container or to a user."""
    var script = _script()
    var rules = _heredoc(
        script, "cat > " + String(METADATA_RULES_PATH) + " <<'RULES'\n", "RULES"
    )
    var lines = _lines(rules, True)
    assert_equal(lines[0], "table inet js_metadata")
    assert_equal(lines[1], "delete table inet js_metadata")
    assert_true(_has(lines, "type filter hook forward priority -10; policy accept;"))
    assert_true(_has(lines, "type filter hook output priority -10; policy accept;"))
    assert_true(_has(lines, "ip daddr " + String(METADATA_ADDRESS) + " drop"))
    assert_true(
        _has(lines, "meta skuid != 0 ip daddr " + String(METADATA_ADDRESS) + " drop")
    )
    assert_equal(_count(rules, " drop\n"), 2, "only these two drops")
    assert_equal(_count(rules, "accept;"), 2)
    assert_equal(rules, metadata_rules())


def test_the_block_is_loaded_before_the_agent_exists() raises:
    """Asserts the order: the program is checked, the rules and the unit are
    written, the unit is started and the loaded table is read back, all before
    the network steps run, the agent is fetched or its unit exists. Catches an
    agent that can start before the block is in place."""
    var script = _script()
    var order = List[String]()
    order.append("test -x " + String(NFT_BIN))
    order.append("cat > " + String(METADATA_RULES_PATH))
    order.append("cat > /etc/systemd/system/" + String(METADATA_UNIT))
    order.append("systemctl enable --now " + String(METADATA_UNIT))
    order.append(String(NFT_BIN) + " list table inet js_metadata")
    order.append("# network")
    order.append("curl ")
    order.append("cat > /etc/systemd/system/js-agent.service")
    order.append("systemctl enable --now js-agent.service")
    var places = List[Int]()
    for i in range(len(order)):
        places.append(_at(script, order[i]))
    for i in range(len(places) - 1):
        assert_true(places[i] < places[i + 1], order[i] + " is not before " + order[i + 1])
    assert_true(_at(script, "# metadata block") < _at(script, "# network"))


def test_the_block_persists_and_is_ordered_before_the_agent() raises:
    """Asserts that the rules persist across a reboot: they are in a file, a
    oneshot unit loads that file, the unit is enabled (not only started), stays
    active after the load, and is ordered before the agent and before the network
    comes up, and after the image's own `nftables.service`, which flushes the
    whole ruleset as it starts. Catches a block that is gone after a reboot or
    flushed by the image's firewall service."""
    var script = _script()
    var unit_text = _heredoc(
        script,
        "cat > /etc/systemd/system/" + String(METADATA_UNIT) + " <<'BLOCK'\n",
        "BLOCK",
    )
    var unit = _lines(unit_text, False)
    assert_true(_has(unit, "Type=oneshot") and _has(unit, "RemainAfterExit=yes"), unit_text)
    assert_true(
        _has(unit, "ExecStart=" + String(NFT_BIN) + " --file " + String(METADATA_RULES_PATH))
    )
    assert_true(_has(unit, "WantedBy=multi-user.target"))
    assert_true(_has(unit, "Before=network-pre.target js-agent.service"), unit_text)
    assert_true(_has(unit, "After=nftables.service"), unit_text)
    assert_true(
        ("systemctl enable --now " + String(METADATA_UNIT) + "\n") in script
    )
    assert_equal(unit_text, metadata_unit())


def test_the_agent_unit_requires_the_block_and_gives_containers_no_network() raises:
    """Asserts that the agent's unit requires the block and starts after it, so
    the agent never starts on a boot where the rules did not load, and that it
    passes no `--container-network`: containers get the agent's default, no
    network at all. Catches an agent that starts without the block, or one that
    gives its containers a network."""
    var script = _script()
    var unit_text = _heredoc(
        script, "cat > /etc/systemd/system/js-agent.service <<'UNIT'\n", "UNIT"
    )
    var unit = _lines(unit_text, False)
    assert_true(_has(unit, "Requires=" + String(METADATA_UNIT)), unit_text)
    assert_true(_has(unit, "After=" + String(METADATA_UNIT)), unit_text)
    assert_false("--container-network" in unit_text, unit_text)


def test_nothing_from_the_plan_reaches_the_block() raises:
    """Asserts that the block holds only constants: a plan whose values hold
    shell and unit syntax changes nothing between the `# metadata block` line and
    `# network`. Catches a plan value that is written into the block."""
    var odd = _plan()
    odd.pool = "p'; rm -rf /; echo '$(id)"
    odd.scheduler_url = "https://h.example/%h\"$x"
    var odd_text = render_masked(odd)
    var plain = _script()
    var odd_section = String(
        odd_text[byte = _at(odd_text, "# metadata block") : _at(odd_text, "# network")]
    )
    var plain_section = String(
        plain[byte = _at(plain, "# metadata block") : _at(plain, "# network")]
    )
    assert_equal(odd_section, plain_section)
    assert_true(odd_section.byte_length() > 0)


def test_the_readback_counts_both_drop_rules() raises:
    """Asserts that the readback proves the rules and not only the table: the
    script lists the table and compares the number of `drop` lines with the
    number of drop rules in the rules file, and `set -e` stops the script on a
    mismatch. Catches a table that exists but lost a chain (or an image that
    flushed it) passing the check."""
    var script = _script()
    var rules = _heredoc(
        script, "cat > " + String(METADATA_RULES_PATH) + " <<'RULES'\n", "RULES"
    )
    assert_equal(_count(rules, " drop\n"), DROP_RULES)
    var readback = (
        "test \"$("
        + String(NFT_BIN)
        + " list table inet js_metadata | grep -c drop)\" = "
        + String(DROP_RULES)
        + "\n"
    )
    assert_true(readback in script, script)
    assert_true("\nset -eu\n" in script)


def main() raises:
    test_the_constants_of_the_block()
    test_the_rules_file_and_the_unit_are_these_texts()
    test_the_rules_drop_the_address_from_containers_and_from_every_user_but_root()
    test_the_block_is_loaded_before_the_agent_exists()
    test_the_block_persists_and_is_ordered_before_the_agent()
    test_the_agent_unit_requires_the_block_and_gives_containers_no_network()
    test_nothing_from_the_plan_reaches_the_block()
    test_the_readback_counts_both_drop_rules()
