# =============================================================================
# tls.mojo: `js-mdm tls`: the MDM's TLS certificate from an ACME CA over DNS-01, renewed by a timer, as root. lego, pinned
# and installed by `js-mdm install`, does the ACME work.
#
# The port of crates/js-mdm/src/tls.rs. It checks first, and refuses before anything changes: an ACME setting is unset
# or malformed (`js_mdm_core.Acme`); `MDM_ETC/dns.env` is not a 0600 file of root's holding every variable the provider
# reads; `MDM_BIN/lego` is missing, or its `lego run --help` lists no flag the unit passes. The DNS credentials are never
# read into this program's output or any command line: the certificate unit loads `dns.env` itself (`EnvironmentFile=`),
# so lego gets them in its environment.
#
# The plan has each of these only when the host differs:
# 1. the certificate unit, its twice-a-day timer, and the path unit that restarts the proxy when the certificate changes,
#    under `/etc/systemd/system` (root's, 0644), then `daemon-reload`;
# 2. the timer and the path unit enabled, and restarted when their unit changed, else started when not active;
# 3. the certificate unit started once when there is no certificate yet (the first issuance; the timer renews it after);
# 4. in a second plan, once the certificate is there (after step 3 when it runs; a dry run that would issue shows no proxy
#    step), the proxy enabled and started when not active.
#
# After an apply the certificate must be there, else the run fails (exit 1) before the proxy; its subject, issuer and
# expiry are printed (public data, read by `openssl`).
#
# A refusal changes nothing only for the checks above, which run before the first plan. The plan runs in two parts,
# because the proxy can be planned only once the certificate is there, so a run can end halfway: when the certificate is
# missing after the issuing unit ran, the units, the timer and the first issuance attempt stay in place and the proxy is
# not started. Fix the cause (`journalctl -u` the certificate unit) and run `tls --apply` again; the second run finds the
# rest to do.
# =============================================================================

from js_host_step import Account, Cmd, Host, Kind, Mode, Planner, UnitVerb
from js_mdm_core import Acme, MdmConfig, Unit, UnitNames, is_space, lines_of, render_tls

from ._host import execute_plan, plan_file, plan_service, run_of, say, stat_of
from ._text import contains, joined
from .env import Download, Env, Output, RandomSource, text_bytes
from .error import MdmError
from .install import UNITS_DIR
from .secret import secret_read

comptime _OPENSSL: String = "/usr/bin/openssl"


def lego_flags() -> List[String]:
    """The flags of `lego run` the certificate unit passes."""
    return [
        "--accept-tos",
        "--email",
        "--server",
        "--path",
        "--key-type",
        "--dns",
        "--domains",
        "--dns.resolvers",
        "--dns.propagation.wait",
    ]


def _help_words(help: String) -> List[String]:
    """The words of `help`, split at white space, commas and equals signs: a flag is found by its whole word."""
    var out = List[String]()
    var word = String()
    for c in help.codepoints():
        var cp = Int(c.to_u32())
        if is_space(cp) or cp == 44 or cp == 61:
            out.append(word)
            word = String()
        else:
            word += String(c)
    out.append(word)
    return out^


def tls_run[
    H: Host & Deinitable, N: Download, R: RandomSource, O: Output
](mut env: Env[H, N, R], c: MdmConfig, acme: Acme, mode: Mode, mut out: O) raises MdmError:
    """Check, then print or carry out the units, the first issuance and the proxy's start."""
    var euid = env.host.euid()
    if euid != 0:
        raise MdmError.needs_root("tls", euid)
    var dns_env = c.etc.as_str() + "/dns.env"
    var vars = acme.provider.vars()
    for i in range(len(vars)):
        _ = secret_read(env.host, dns_env, vars[i])
    say(out, "dns.env: holds " + joined(vars, " ") + " (values not shown)")
    var lego = c.bin.as_str() + "/lego"
    var meta = stat_of(env.host, lego)
    if not meta or meta.value().kind != Kind.FILE:
        raise MdmError.no_lego(lego)
    var help = run_of(env.host, Cmd(lego).arg("run").arg("--help"))
    # Whole words: `--dns` is not there because `--dns.resolvers` is.
    var seen = _help_words(help.stdout + help.stderr)
    var flags = lego_flags()
    for i in range(len(flags)):
        if not contains(seen, flags[i]):
            raise MdmError.lego_flag(lego, flags[i])

    var n = UnitNames.new(c)
    var root = Account.root()
    var p = Planner()
    var changed = List[String]()
    var units: List[Unit]
    try:
        units = render_tls(c, acme)
    except e:
        raise MdmError.template(e)
    for i in range(len(units)):
        var path = UNITS_DIR + "/" + units[i].name
        if plan_file(p, env.host, path, 0o644, root, text_bytes(units[i].text)):
            changed.append(units[i].name)
    if len(changed) > 0:
        p.unit(UnitVerb.DAEMON_RELOAD, List[String]())
    var jobs: List[String] = [n.reload_path, n.cert_timer]
    for i in range(len(jobs)):
        _ = plan_service(p, env.host, jobs[i], contains(changed, jobs[i]))
    # The proxy is planned only with its certificate there: started without it, Caddy fails and restarts every 5 s. A
    # first issuance runs in this plan, so the proxy has a plan of its own after it, planned once the certificate is
    # there.
    var crt = c.state.as_str() + "/lego/certificates/" + c.dns_name + ".crt"
    var issue = not stat_of(env.host, crt)
    if issue:
        p.unit(UnitVerb.START, [n.cert_service])
    execute_plan(p.finish(), mode, env.host, out)
    if issue and mode == Mode.DRY_RUN:
        say(out, "proxy: started once " + crt + " is there")
        return
    if not stat_of(env.host, crt):
        raise MdmError.no_certificate(crt)
    var second = Planner()
    _ = plan_service(second, env.host, n.proxy, False)
    execute_plan(second.finish(), mode, env.host, out)
    if mode == Mode.DRY_RUN:
        return
    var shown = run_of(
        env.host,
        Cmd(_OPENSSL).add_args(["x509", "-noout", "-subject", "-issuer", "-enddate", "-in", crt]),
    )
    if shown.code != 0:
        raise MdmError.not_certificate(crt)
    var shown_lines = lines_of(shown.stdout)
    for i in range(len(shown_lines)):
        say(out, "certificate: " + shown_lines[i])
