# =============================================================================
# logs.mojo: the log lines of the provider, written as lines of this package.
# =============================================================================

import log
from log import ArgStr


def warn(text: String):
    """Writes `text` as a warning of this package."""
    log.warn["{}", "js_provider_ec2"](ArgStr(text))


def error(text: String):
    """Writes `text` as an error of this package."""
    log.error["{}", "js_provider_ec2"](ArgStr(text))


def info(text: String):
    """Writes `text` as information of this package."""
    log.info["{}", "js_provider_ec2"](ArgStr(text))


def debug(text: String):
    """Writes `text` as a debug line of this package."""
    log.debug["{}", "js_provider_ec2"](ArgStr(text))
