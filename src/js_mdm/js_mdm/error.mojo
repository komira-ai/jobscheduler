# =============================================================================
# error.mojo: why a verb refused or failed.
#
# The port of crates/js-mdm/src/error.rs. A refusal (exit 2: fix the input or the host) and a failure (exit 1: a step, a
# download or a check did not work) are one struct, `MdmError`, with the kind and the text of the Rust `#[error(..)]`
# of each variant and the numbers a caller reads (`euid`, `port`, `code`, `mode`, `uid`, `max`).
# =============================================================================

from js_host_step import ExecError, HostError, octal4
from js_mdm_core import ConfigError, PathError, TemplateError, debug_quote

from .archive import ArchiveError


@fieldwise_init
struct MdmErrorKind(Equatable, ImplicitlyCopyable):
    """What an `MdmError` is: one of the values below, one per variant of the Rust crate's error."""

    var _v: Int

    comptime CONFIG = MdmErrorKind(0)
    """The settings file was refused."""
    comptime TEMPLATE = MdmErrorKind(1)
    """A unit template did not render."""
    comptime PATH = MdmErrorKind(2)
    """A path is not an absolute path."""
    comptime ARCHIVE = MdmErrorKind(3)
    """An archive could not be read."""
    comptime EXEC = MdmErrorKind(4)
    """A plan could not be printed or carried out."""
    comptime IO = MdmErrorKind(5)
    """A file or program of the host could not be reached."""
    comptime NO_FILE = MdmErrorKind(6)
    """A file that must be there is not."""
    comptime FETCH_AS_ROOT = MdmErrorKind(7)
    """`fetch` was run as root."""
    comptime IN_GIT_TREE = MdmErrorKind(8)
    """`--dir` is inside a git work tree."""
    comptime KEPT_DIFFERS = MdmErrorKind(9)
    """A kept archive is not the pin."""
    comptime REJECTED = MdmErrorKind(10)
    """A download is not the pin."""
    comptime DOWNLOAD = MdmErrorKind(11)
    """A download failed."""
    comptime NEEDS_ROOT = MdmErrorKind(12)
    """A verb that reads root-only files was run by someone else."""
    comptime NO_ARCHIVE = MdmErrorKind(13)
    """An archive `fetch` should have downloaded is missing."""
    comptime ARCHIVE_DIFFERS = MdmErrorKind(14)
    """An archive is not its pin."""
    comptime IS_LINK = MdmErrorKind(15)
    """A directory the kit owns is a symbolic link."""
    comptime ARCHIVE_TOO_BIG = MdmErrorKind(16)
    """An archive is larger than the cap."""
    comptime SECRET_OTHER = MdmErrorKind(17)
    """A secret file would lose other lines when it is made again."""
    comptime BAD_IGNORE = MdmErrorKind(18)
    """An `--ignore` value that cannot be one whole line."""
    comptime NOT_CARRIED = MdmErrorKind(19)
    """The bind address is on no interface."""
    comptime PORT_HELD = MdmErrorKind(20)
    """A port is held by something that is not the kit."""
    comptime SECRET_MODE = MdmErrorKind(21)
    """A secret file is not a 0600 file of root's."""
    comptime NO_SECRET = MdmErrorKind(22)
    """A secret file lacks a value."""
    comptime SECRET_VALUE = MdmErrorKind(23)
    """A secret value holds a control character."""
    comptime NO_LEGO = MdmErrorKind(24)
    """Lego is not installed."""
    comptime LEGO_FLAG = MdmErrorKind(25)
    """Lego lacks a flag the certificate unit passes."""
    comptime COMMAND = MdmErrorKind(26)
    """A program the verb relies on failed."""
    comptime NO_CERTIFICATE = MdmErrorKind(27)
    """There is no certificate after the issuing unit ran."""
    comptime NOT_CERTIFICATE = MdmErrorKind(28)
    """The certificate file is not one openssl reads."""

    def __eq__(self, other: Self) -> Bool:
        """Whether the kinds are the same."""
        return self._v == other._v


struct MdmError(Copyable, Movable, Writable):
    """Why a verb refused (exit 2: fix the input or the host) or failed (exit 1: a step, a download or a check did not
    work). `text()` is the message; the numbers are the ones the kind has, `0` (or empty) for the rest."""

    var kind: MdmErrorKind
    """What it is."""
    var euid: Int
    """The effective uid (`NEEDS_ROOT`)."""
    var port: Int
    """The port (`PORT_HELD`)."""
    var code: Int
    """The exit status (`COMMAND`)."""
    var mode: Int
    """The mode (`SECRET_MODE`)."""
    var uid: Int
    """The owner (`SECRET_MODE`)."""
    var max: Int
    """The cap in bytes (`ARCHIVE_TOO_BIG`)."""
    var flag: String
    """The flag (`LEGO_FLAG`)."""
    var _text: String
    var _exit: Int

    def __init__(out self, kind: MdmErrorKind, text: String, exit: Int):
        """An error of `kind` worded `text` that exits `exit`, with no numbers."""
        self.kind = kind
        self.euid = 0
        self.port = 0
        self.code = 0
        self.mode = 0
        self.uid = 0
        self.max = 0
        self.flag = String()
        self._text = text
        self._exit = exit

    def text(self) -> String:
        """The message, as the Rust crate words it."""
        return self._text

    def exit_code(self) -> Int:
        """The exit code: 1 when a step, a download or a program failed, 2 when the input or the host was refused."""
        return self._exit

    def write_to(self, mut writer: Some[Writer]):
        """Writes `text()`."""
        writer.write(self._text)

    @staticmethod
    def config(e: ConfigError) -> MdmError:
        """The settings file was refused, as `e` says."""
        return MdmError(MdmErrorKind.CONFIG, String(e), 2)

    @staticmethod
    def template(e: TemplateError) -> MdmError:
        """A unit template did not render, as `e` says."""
        return MdmError(MdmErrorKind.TEMPLATE, String(e), 2)

    @staticmethod
    def path(e: PathError) -> MdmError:
        """A path is not an absolute path, as `e` says."""
        return MdmError(MdmErrorKind.PATH, String(e), 2)

    @staticmethod
    def archive(e: ArchiveError) -> MdmError:
        """An archive could not be read, as `e` says."""
        return MdmError(MdmErrorKind.ARCHIVE, e.text(), 2)

    @staticmethod
    def exec(e: ExecError) -> MdmError:
        """A plan could not be printed or carried out, as `e` says: a failed step or a failed write exits 1."""
        var exit = 2
        if e.is_step() or e.is_write():
            exit = 1
        return MdmError(MdmErrorKind.EXEC, e.text(), exit)

    @staticmethod
    def io(e: HostError) -> MdmError:
        """A file or program of the host could not be reached, as `e` says."""
        return MdmError(MdmErrorKind.IO, e.text(), 1)

    @staticmethod
    def no_file(path: String) -> MdmError:
        """The file `path` that must be there is not."""
        return MdmError(MdmErrorKind.NO_FILE, path + " is not there", 2)

    @staticmethod
    def fetch_as_root() -> MdmError:
        """`fetch` was run as root."""
        return MdmError(
            MdmErrorKind.FETCH_AS_ROOT, "run fetch as yourself, not root: downloads never run as root", 2
        )

    @staticmethod
    def in_git_tree(dir: String, git: String) -> MdmError:
        """`--dir` is inside a git work tree: `git` exists."""
        return MdmError(
            MdmErrorKind.IN_GIT_TREE,
            "--dir "
            + dir
            + " is inside a git work tree ("
            + git
            + " exists): keep archives and keys outside every repository",
            2,
        )

    @staticmethod
    def kept_differs(file: String, got: String, want: String) -> MdmError:
        """The kept archive `file` has the sha256 `got`, not the pin `want`."""
        return MdmError(
            MdmErrorKind.KEPT_DIFFERS,
            file + ": sha256 " + got + " is not the pin " + want + ": delete it and re-run",
            2,
        )

    @staticmethod
    def rejected(tool: String, got: String, want: String, kept: String) -> MdmError:
        """The download of `tool` has the sha256 `got`, not the pin `want`; it is kept as `kept`."""
        return MdmError(
            MdmErrorKind.REJECTED,
            tool
            + ": the download's sha256 "
            + got
            + " is not the pin "
            + want
            + " (kept as "
            + kept
            + " for inspection)",
            1,
        )

    @staticmethod
    def download(url: String, why: String) -> MdmError:
        """The download of `url` failed, for `why`."""
        return MdmError(MdmErrorKind.DOWNLOAD, "download of " + url + " failed: " + why, 1)

    @staticmethod
    def needs_root(verb: String, euid: Int) -> MdmError:
        """`verb` reads root-only files and was run as `euid`."""
        var e = MdmError(
            MdmErrorKind.NEEDS_ROOT,
            verb
            + " reads root-only files: run it as root, even for a dry run (effective uid is "
            + String(euid)
            + ")",
            2,
        )
        e.euid = euid
        return e^

    @staticmethod
    def no_archive(path: String) -> MdmError:
        """The archive `path` that `fetch` should have downloaded is missing."""
        return MdmError(MdmErrorKind.NO_ARCHIVE, path + " is missing (js-mdm fetch --apply downloads it)", 2)

    @staticmethod
    def archive_differs(path: String, got: String, want: String) -> MdmError:
        """The archive `path` has the sha256 `got`, not the pin `want`."""
        return MdmError(MdmErrorKind.ARCHIVE_DIFFERS, path + ": sha256 " + got + " is not the pin " + want, 2)

    @staticmethod
    def is_link(path: String) -> MdmError:
        """The directory `path` is a symbolic link."""
        return MdmError(MdmErrorKind.IS_LINK, path + " is a symbolic link: name the real directory", 2)

    @staticmethod
    def archive_too_big(path: String, max: Int) -> MdmError:
        """The archive `path` is larger than `max` bytes."""
        var e = MdmError(
            MdmErrorKind.ARCHIVE_TOO_BIG,
            path + " is larger than the " + String(max) + " bytes an archive may be",
            2,
        )
        e.max = max
        return e^

    @staticmethod
    def secret_other(path: String, key: String) -> MdmError:
        """The secret file `path` has no value for `key` but holds other lines."""
        return MdmError(
            MdmErrorKind.SECRET_OTHER,
            path
            + " has no value for "
            + key
            + " but holds other lines: remove them or give "
            + key
            + " a value, and run again",
            2,
        )

    @staticmethod
    def bad_ignore(s: String) -> MdmError:
        """The `--ignore` value `s` cannot be one whole line."""
        return MdmError(MdmErrorKind.BAD_IGNORE, "--ignore " + debug_quote(s) + " must be one non-empty line", 2)

    @staticmethod
    def not_carried(addr: String) -> MdmError:
        """No interface carries the bind address `addr`."""
        return MdmError(MdmErrorKind.NOT_CARRIED, "no interface carries MDM_BIND=" + addr + " (ip -4 addr)", 2)

    @staticmethod
    def port_held(port: Int) -> MdmError:
        """The port `port` is held by another process."""
        var n = String(port)
        var e = MdmError(
            MdmErrorKind.PORT_HELD,
            "port " + n + " is held by another process (ss -ltnp 'sport = :" + n + "')",
            2,
        )
        e.port = port
        return e^

    @staticmethod
    def secret_mode(path: String, mode: Int, uid: Int) -> MdmError:
        """The secret file `path` has mode `mode` and owner `uid`, not 0600 and root."""
        var e = MdmError(
            MdmErrorKind.SECRET_MODE,
            path
            + " has mode "
            + octal4(mode)
            + " and uid "
            + String(uid)
            + ", not 0600 and root: chmod 600 "
            + path
            + "; chown root:root "
            + path,
            2,
        )
        e.mode = mode
        e.uid = uid
        return e^

    @staticmethod
    def no_secret(path: String, key: String) -> MdmError:
        """The secret file `path` has no `key=` line with a value."""
        return MdmError(MdmErrorKind.NO_SECRET, path + " has no " + key + "= line with a value", 2)

    @staticmethod
    def secret_value(path: String, key: String) -> MdmError:
        """The value of `key` in `path` holds a control character."""
        return MdmError(
            MdmErrorKind.SECRET_VALUE, path + ": the value of " + key + " holds a control character", 2
        )

    @staticmethod
    def no_lego(path: String) -> MdmError:
        """Lego is not installed at `path`."""
        return MdmError(MdmErrorKind.NO_LEGO, path + " is missing: js-mdm install --apply installs it", 2)

    @staticmethod
    def lego_flag(lego: String, flag: String) -> MdmError:
        """`lego run --help` lists no `flag`."""
        var e = MdmError(
            MdmErrorKind.LEGO_FLAG,
            lego + " run --help lists no " + flag + ": not the lego the pins name",
            2,
        )
        e.flag = flag
        return e^

    @staticmethod
    def command(line: String, code: Int) -> MdmError:
        """The program `line` exited with status `code`."""
        var e = MdmError(MdmErrorKind.COMMAND, line + " exited with status " + String(code), 1)
        e.code = code
        return e^

    @staticmethod
    def no_certificate(path: String) -> MdmError:
        """There is no certificate at `path` after the issuing unit ran."""
        return MdmError(
            MdmErrorKind.NO_CERTIFICATE,
            "no certificate at " + path + " after the certificate unit ran: journalctl -u on its unit",
            1,
        )

    @staticmethod
    def not_certificate(path: String) -> MdmError:
        """The file at `path` is not a PEM certificate."""
        return MdmError(MdmErrorKind.NOT_CERTIFICATE, path + " is there and is not a PEM certificate", 1)
