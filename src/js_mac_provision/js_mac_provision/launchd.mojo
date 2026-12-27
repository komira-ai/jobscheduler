# =============================================================================
# launchd.mojo: the LaunchDaemon that keeps the anchor loaded: the property list in `/Library/LaunchDaemons`.
#
# The port of `crates/js-mac-provision/src/launchd.rs`. It runs its program at boot and again every `interval`
# seconds, so a rule set that something reloaded (an OS update replaces `/etc/pf.conf`), or an install that ran
# before the system's own pf start-up, is put back; `apply` is safe to repeat. The js-agent package ships one with
# fixed arguments (`daemon.pf_pool_plist`).
# =============================================================================

# The daemon's label, and the name of its plist file without `.plist`: a label of the js-agent package's service
# (`js-agent.` and more), as hostkeeper requires of every label a package runs.
comptime LABEL = "js-agent.pf-pool"
# Where the daemon's output goes.
comptime LOG_PATH = "/var/log/js-agent.pf-pool.log"



def plist_head() -> String:
    """The head of every property list this package writes: the XML declaration, the DOCTYPE and the opening of
    the `plist` and its `dict`."""
    var text = String('<?xml version="1.0" encoding="UTF-8"?>\n')
    text += '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
    text += '<plist version="1.0">\n<dict>\n'
    return text^


def render_plist(program: String, args: List[String], interval_secs: UInt32) -> String:
    """The property list of the daemon that runs `program` with `args` at boot and every `interval_secs` seconds."""
    var text = plist_head()
    text += "\t<key>Label</key>\n\t<string>" + String(LABEL) + "</string>\n"
    text += "\t<key>ProgramArguments</key>\n\t<array>\n"
    text += "\t\t<string>" + escape(program) + "</string>\n"
    for i in range(len(args)):
        text += "\t\t<string>" + escape(args[i]) + "</string>\n"
    text += "\t</array>\n\t<key>RunAtLoad</key>\n\t<true/>\n"
    text += "\t<key>StartInterval</key>\n\t<integer>" + String(interval_secs) + "</integer>\n"
    text += "\t<key>StandardErrorPath</key>\n\t<string>" + String(LOG_PATH) + "</string>\n"
    text += "</dict>\n</plist>\n"
    return text^


def escape(text: String) -> String:
    """`text` as XML character data: `&`, `<` and `>` replaced by their entities."""
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
