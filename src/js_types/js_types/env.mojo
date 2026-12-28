# =============================================================================
# env.mojo: the environment names a job or a bundle may not set: one list for
# every crate that checks a name, so an addition is made once.
#
# The port of `js_types::env` (crates/js-types/src/env.rs).
#
# This holds the reserved list only. The grammar of a name
# (`[A-Za-z_][A-Za-z0-9_]*`) and what to do with a refusal stay with each
# caller, which has its own error type. The Rust arrays `RESERVED_ENV_PREFIXES`,
# `SHELL_ENV_NAMES` and `OWNED_ENV_NAMES` are the private lists
# `_reserved_env_prefixes()`, `_shell_env_names()` and `_owned_env_names()`,
# each with its length constant.
# =============================================================================

# How many name prefixes are reserved.
comptime RESERVED_ENV_PREFIXES_LEN: Int = 9
# How many names a shell reads before its first command are reserved.
comptime SHELL_ENV_NAMES_LEN: Int = 8
# How many names the agent owns.
comptime OWNED_ENV_NAMES_LEN: Int = 6

# The longest environment variable name, in bytes.
comptime MAX_ENV_NAME_LEN: Int = 128


def _reserved_env_prefixes() -> List[String]:
    """Name prefixes that are reserved: the dynamic loader's (`DYLD_`, `LD_`),
    the sandbox's (`SANDBOX_`), the agent's own (`JS_`), launchd's (`__XPC_`),
    the allocator's debug switches (`MALLOC` covers `MALLOC_*`, `Malloc`
    covers `MallocStackLogging` and `MallocLogFile`, which make the allocator
    write files) and the Objective-C runtime's (`OBJC_`), and a shell's
    imported functions (`BASH_FUNC_`, as in `BASH_FUNC_ulimit%%`, which a
    shell started by a job would run)."""
    var out: List[String] = [
        "DYLD_",
        "LD_",
        "SANDBOX_",
        "JS_",
        "__XPC_",
        "MALLOC",
        "Malloc",
        "OBJC_",
        "BASH_FUNC_",
    ]
    return out^


def _shell_env_names() -> List[String]:
    """Names a shell reads before its first command: its options
    (`SHELLOPTS`, `BASHOPTS`), the file it sources (`BASH_ENV`, `ENV`), a
    prompt it evaluates (`PS4` under `xtrace`, `PROMPT_COMMAND`) and what
    steers its word splitting and `cd` (`IFS`, `CDPATH`). The agent no longer
    starts a shell of its own in front of a run, but the program a job names
    may be one, so a job may not set them."""
    var out: List[String] = [
        "SHELLOPTS",
        "BASHOPTS",
        "BASH_ENV",
        "ENV",
        "PS4",
        "PROMPT_COMMAND",
        "IFS",
        "CDPATH",
    ]
    return out^


def _owned_env_names() -> List[String]:
    """Names the agent owns: it sets each for every run, so no job or bundle
    may."""
    var out: List[String] = [
        "HOME",
        "TMPDIR",
        "CFFIXED_USER_HOME",
        "XDG_CACHE_HOME",
        "CLANG_MODULE_CACHE_PATH",
        "DEVELOPER_DIR",
    ]
    return out^


def env_name_reserved(name: String) -> Bool:
    """Whether `name` starts with a reserved prefix or is one of the names the
    agent owns or a shell reads. The comparison is exact and case-sensitive."""
    for prefix in _reserved_env_prefixes():
        if name.startswith(prefix):
            return True
    for kept in _owned_env_names():
        if name == kept:
            return True
    for shell in _shell_env_names():
        if name == shell:
            return True
    return False
