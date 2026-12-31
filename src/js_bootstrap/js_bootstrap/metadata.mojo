# =============================================================================
# metadata.mojo: the block on the provider's metadata address.
#
# The port of crates/js-lease-server/src/bootstrap/metadata.rs. A process that
# reaches the metadata address can read the machine's user data, which holds a
# network key under the Tailscale mode. The host runs jobs in containers, so the
# script drops traffic to that address from every container network and from
# every user but root, with `nftables`.
#
# Two chains, both at priority -10 so they run before the container engine's own
# rules: `forward` (a container's packets are forwarded by the host) and `output`
# (packets of a process on the host, dropped for every uid but 0). The rules live
# in a file loaded by a oneshot unit enabled for boot, ordered after
# `nftables.service` and before the agent; the agent's unit requires it. The
# table is deleted and made again on every load. Nothing here comes from the
# plan: every line is a constant.
# =============================================================================

# The metadata address dropped.
comptime METADATA_ADDRESS: StaticString = "169.254.169.254"

# Where the rules are written.
comptime METADATA_RULES_PATH: StaticString = "/etc/jobscheduler/metadata-block.nft"

# The unit that loads the rules at boot.
comptime METADATA_UNIT: StaticString = "js-metadata-block.service"

# The firewall program the unit runs.
comptime NFT_BIN: StaticString = "/usr/sbin/nft"

# The name of the table the rules are in.
comptime METADATA_TABLE: StaticString = "js_metadata"

# How many `drop` rules the table holds once loaded: the forward chain's and the
# output chain's. The script reads the table back and fails if it holds another
# number.
comptime DROP_RULES: Int = 2


def metadata_rules() -> String:
    """The rules file, as the machine reads it."""
    var table = String(METADATA_TABLE)
    var address = String(METADATA_ADDRESS)
    return (
        "table inet " + table + "\n"
        "delete table inet " + table + "\n"
        "table inet " + table + " {\n"
        "  chain forward {\n"
        "    type filter hook forward priority -10; policy accept;\n"
        "    ip daddr " + address + " drop\n"
        "  }\n"
        "  chain output {\n"
        "    type filter hook output priority -10; policy accept;\n"
        "    meta skuid != 0 ip daddr " + address + " drop\n"
        "  }\n"
        "}\n"
    )


def metadata_unit() -> String:
    """The unit that loads the rules."""
    return (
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
        "ExecStart=" + String(NFT_BIN) + " --file " + String(METADATA_RULES_PATH) + "\n"
        "\n"
        "[Install]\n"
        "WantedBy=multi-user.target\n"
    )


def write_metadata_block(mut out: String):
    """Appends the block's lines: the program checked, the rules and the unit
    written, the unit enabled and started, and the loaded table read back (both
    drop rules must be in it). Any failing line stops the script (`set -e`)
    before the agent's unit is written."""
    var unit_path = "/etc/systemd/system/" + String(METADATA_UNIT)
    out += "# metadata block\n"
    out += "test -x " + String(NFT_BIN) + "\n"
    out += "mkdir -p /etc/jobscheduler\n"
    out += "cat > " + String(METADATA_RULES_PATH) + " <<'RULES'\n"
    out += metadata_rules()
    out += "RULES\n"
    out += "chmod 0644 " + String(METADATA_RULES_PATH) + "\n"
    out += "cat > " + unit_path + " <<'BLOCK'\n"
    out += metadata_unit()
    out += "BLOCK\n"
    out += "chmod 0644 " + unit_path + "\n"
    out += "systemctl daemon-reload\n"
    out += "systemctl enable --now " + String(METADATA_UNIT) + "\n"
    out += (
        'test "$(' + String(NFT_BIN) + " list table inet " + String(METADATA_TABLE)
        + " | grep -c drop)\" = " + String(DROP_RULES) + "\n"
    )
