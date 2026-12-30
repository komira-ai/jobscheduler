# =============================================================================
# userns.mojo: the user whose subordinate ids every job's user namespace is
# mapped onto.
#
# The port of crates/js-lease-server/src/bootstrap/userns.rs. The agent refuses
# to start with `--container-bin` and without `--container-subuid`, and unless
# `/etc/subuid` and `/etc/subgid` give that user exactly one entry of 65536 ids
# with the daemon running `userns-remap` set to that user. The stock image has
# none of this, so the script makes it before the agent's unit exists:
#
#   - a check that neither id file holds an entry for `SUBID_USER` or any entry
#     that overlaps the range (comment lines skipped); a missing id file is first
#     created empty with mode 0644;
#   - the key `"userns-remap": "js-jobs"` merged into `/etc/docker/daemon.json`
#     with every other key kept, refused when the file names a different remap;
#   - a system user, `SUBID_USER`;
#   - the entry `js-jobs:2000000000:65536` in both id files;
#   - a restart of the daemon, after the id entries.
#
# The merge is one constant `python3 -I` heredoc, so the script names no path of
# `dockerd` and no unit file. Every line is a constant.
# =============================================================================

# The user the jobs' ids are mapped onto, passed as `--container-subuid`.
comptime SUBID_USER: StaticString = "js-jobs"

# The first subordinate id of the range.
comptime SUBID_START: Int = 2_000_000_000

# How many ids the range holds: the ids 0 to 65535 of a job's namespace.
comptime SUBID_COUNT: Int = 65_536

# The daemon's configuration file, which the remap is merged into.
comptime DAEMON_JSON: StaticString = "/etc/docker/daemon.json"

# The merge, with `@USER@` where the remap user goes. Reads the file (absent,
# empty or blank means an empty object), refuses another remap, sets the key and
# replaces the file by a rename of a complete temporary file.
comptime _MERGE: StaticString = """import json, os, sys
path = "/etc/docker/daemon.json"
user = "@USER@"
try:
    with open(path) as f:
        text = f.read()
except FileNotFoundError:
    text = ""
conf = json.loads(text) if text.strip() else {}
if not isinstance(conf, dict):
    sys.exit("bootstrap: " + path + " is not a JSON object")
if conf.get("userns-remap", user) != user:
    sys.exit("bootstrap: " + path + " already sets userns-remap to " + str(conf["userns-remap"]))
conf["userns-remap"] = user
tmp = path + ".js-tmp"
with open(tmp, "w") as f:
    json.dump(conf, f, indent=2)
    f.write("\\n")
os.chmod(tmp, 0o644)
os.rename(tmp, path)
"""


def userns_merge() -> String:
    """The merge script with the user filled in."""
    return String(_MERGE).replace("@USER@", String(SUBID_USER))


def _check() -> String:
    """The line that makes a missing id file (empty, mode 0644) and stops the
    script when an id file already holds an entry for the user or an entry that
    overlaps the range; comment lines are skipped."""
    var end = SUBID_START + SUBID_COUNT
    var user = String(SUBID_USER)
    var range = String(SUBID_START) + ":" + String(SUBID_COUNT)
    return (
        'for f in /etc/subuid /etc/subgid; do test -e "$f" || install -m 0644 /dev/null "$f"; awk -F: -v u='
        + user
        + " -v lo="
        + String(SUBID_START)
        + " -v hi="
        + String(end)
        + " '/^#/ { next } $1 == u || ($2 + 0 < hi + 0 && $2 + $3 > lo + 0) { bad = 1 } END { exit bad }' \"$f\""
        + ' || { echo "bootstrap: $f is unreadable, holds an entry for '
        + user
        + ", or holds one overlapping "
        + range
        + '" >&2; exit 1; }; done'
    )


def write_userns(mut out: String):
    """Appends the lines that check the id files, merge the remap into the
    daemon's configuration, make the user and the id entries, and restart the
    daemon. Any failing line stops the script (`set -e`)."""
    var user = String(SUBID_USER)
    var entry = user + ":" + String(SUBID_START) + ":" + String(SUBID_COUNT)
    out += "# container user namespace\n"
    out += _check() + "\n"
    out += "mkdir -p /etc/docker\n"
    out += "python3 -I - <<'PY'\n"
    out += userns_merge()
    out += "PY\n"
    out += "useradd --system --no-create-home --shell /usr/sbin/nologin " + user + "\n"
    out += "printf '%s\\n' " + entry + " >> /etc/subuid\n"
    out += "printf '%s\\n' " + entry + " >> /etc/subgid\n"
    out += "systemctl restart docker.service\n"
