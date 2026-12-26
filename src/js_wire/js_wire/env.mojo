# =============================================================================
# env.mojo: the one check of an environment.
#
# The port of crates/js-agent-wire/src/env.rs. A run's (`run.env`), a native
# body's (`native.env`) and a job start's (`env`) are held to `check_env`, and
# only the field a refusal names differs. `TextMap` iterates in ascending key
# order, as a `BTreeMap` does, so the first rule broken is the same one.
# =============================================================================

from js_types import TextMap
from js_types.env import env_name_reserved

from .check import At, ascii_alnum, count
from .error import Rule, ValidationError
from .limits import MAX_ENV, MAX_ENV_KEY_LEN, MAX_ENV_TOTAL_BYTES, MAX_ENV_VALUE_LEN
from .refusal import INVALID_ENV


def check_env(field: StaticString, env: TextMap) raises ValidationError:
    """Checks an environment, refusing it `INVALID_ENV` under `field`: at most
    `MAX_ENV` entries; each name non-empty, at most `MAX_ENV_KEY_LEN` bytes of
    `[A-Za-z_][A-Za-z0-9_]*` and not reserved (`js_types.env.env_name_reserved`);
    each value at most `MAX_ENV_VALUE_LEN` bytes without NUL; and at most
    `MAX_ENV_TOTAL_BYTES` bytes of names and values in all. An empty
    environment passes. Raises the first rule broken, naming `field` and never
    a name or a value."""
    var at = At(field, INVALID_ENV)
    count(at, len(env), MAX_ENV)
    var total = 0
    for key in env.keys():
        _env_name(at, key)
        var value = env.get(key).value()
        if value.byte_length() > MAX_ENV_VALUE_LEN:
            raise at.fail(Rule.TooLong)
        for b in value.as_bytes():
            if b == 0:
                raise at.fail(Rule.BadChars)
        total += key.byte_length() + value.byte_length()
    if total > MAX_ENV_TOTAL_BYTES:
        raise at.fail(Rule.TooLong)


def _env_name(at: At, key: String) raises ValidationError:
    """One variable name: non-empty, within the cap, `[A-Za-z_][A-Za-z0-9_]*`,
    and not reserved."""
    var n = key.byte_length()
    if n == 0:
        raise at.fail(Rule.Empty)
    if n > MAX_ENV_KEY_LEN:
        raise at.fail(Rule.TooLong)
    var bytes = key.as_bytes()
    var lead = bytes[0]
    var leads = (lead >= 0x41 and lead <= 0x5A) or (lead >= 0x61 and lead <= 0x7A) or lead == 0x5F
    var inside = True
    for b in bytes:
        if not (ascii_alnum(b) or b == 0x5F):
            inside = False
    if not (leads and inside):
        raise at.fail(Rule.BadChars)
    if env_name_reserved(key):
        raise at.fail(Rule.Reserved)
