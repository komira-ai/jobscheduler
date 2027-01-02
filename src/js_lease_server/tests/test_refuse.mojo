# =============================================================================
# test_refuse.mojo: what the program refuses by name (js_lease_server.refuse).
#
# Each refusal is held by its whole text (design 5.2): the flag or key that
# asks for a part the program does not serve, and the fixed reason. A
# configuration that asks for nothing unserved is accepted.
# =============================================================================

from std.testing import assert_equal

from js_config.program import configure
from js_config.refusal import StartupError

from js_lease_server.refuse import refuse_unserved, refuse_verb
from js_lease_server.testing import MemoryFiles, start_args

comptime NOT_SERVED = " is not served by this release yet; the Rust release of js-lease-server serves it"


def _refusal(extra: List[String], listen: String = "127.0.0.1:0") raises -> String:
    """The refusal of a start with `extra` flags, `accepted` when it starts."""
    var config = configure(start_args(extra, listen), String("0.1.0"), MemoryFiles())
    try:
        refuse_unserved(config)
    except refused:
        return String(refused)
    return String("accepted")


def test_a_start_that_asks_for_nothing_unserved_is_accepted() raises:
    """A start with a listen address, a ready and a metrics address is accepted."""
    var extra = List[String]()
    extra.append("--ready-listen")
    extra.append("127.0.0.1:0")
    extra.append("--metrics-listen")
    extra.append("127.0.0.1:0")
    assert_equal(_refusal(extra), "accepted")


def _of(*words: String) -> List[String]:
    """The flags `words`, in order."""
    var out = List[String]()
    for word in words:
        out.append(word)
    return out^


def _tls() -> List[String]:
    return _of("--tls-cert", "/p/cert", "--tls-key", "/p/key")


def test_the_job_service_is_served() raises:
    """`--job-listen` is accepted: the program serves the job service, and
    with it a store (`--store`) and TLS with a client CA for agents."""
    assert_equal(_refusal(_of("--job-listen", "127.0.0.1:0")), "accepted")
    assert_equal(
        _refusal(_of("--job-listen", "127.0.0.1:0", "--store", "/p/store", "--allow-sqlite-store")),
        "accepted",
    )
    var tls = _tls()
    tls.extend(_of("--agent-client-ca", "/p/ca", "--job-listen", "127.0.0.1:0"))
    assert_equal(_refusal(tls), "accepted")


def test_tls_without_a_client_ca_for_agents_is_refused_by_name() raises:
    """`--tls-cert` with no `--agent-client-ca` is refused, with the job
    service or without it: the agent listener asks every client for a
    certificate."""
    assert_equal(_refusal(_tls()), "--tls-cert: TLS without agent client certificates" + NOT_SERVED)
    var with_jobs = _tls()
    with_jobs.extend(_of("--job-listen", "127.0.0.1:0"))
    assert_equal(_refusal(with_jobs), "--tls-cert: TLS without agent client certificates" + NOT_SERVED)


def test_tls_a_client_ca_and_a_store_without_the_job_service_are_refused_by_name() raises:
    """With no job service the program serves the health, readiness and
    metrics routes only: TLS, a client CA and a store are refused by name."""
    var tls = _tls()
    tls.extend(_of("--agent-client-ca", "/p/ca"))
    assert_equal(_refusal(tls), "--tls-cert: TLS without the job service" + NOT_SERVED)
    assert_equal(
        _refusal(_of("--store", "/p/store", "--allow-sqlite-store")),
        "--store: a store without the job service" + NOT_SERVED,
    )


def test_an_ipv6_listen_address_is_refused_naming_its_flag() raises:
    """An IPv6 address of `--listen`, `--job-listen`, `--metrics-listen` or
    `--ready-listen` is refused by the flag that holds it."""
    assert_equal(_refusal(List[String](), "[::1]:0"), "--listen: an IPv6 listen address" + NOT_SERVED)
    var ready = List[String]()
    ready.append("--ready-listen")
    ready.append("[::1]:0")
    assert_equal(_refusal(ready), "--ready-listen: an IPv6 listen address" + NOT_SERVED)
    var metrics = List[String]()
    metrics.append("--metrics-listen")
    metrics.append("[::1]:0")
    assert_equal(_refusal(metrics), "--metrics-listen: an IPv6 listen address" + NOT_SERVED)


def test_the_job_store_verb_is_refused_before_any_flag() raises:
    """The verb `job-store` is refused by name whatever follows it."""
    var args = List[String]()
    args.append("job-store")
    args.append("--not-a-flag")
    var text = String()
    try:
        refuse_verb(args)
    except refused:
        text = String(refused)
    assert_equal(text, "job-store: the job-store cutover" + NOT_SERVED)
    var other = List[String]()
    other.append("--listen")
    refuse_verb(other)
    refuse_verb(List[String]())


def main() raises:
    test_a_start_that_asks_for_nothing_unserved_is_accepted()
    test_the_job_service_is_served()
    test_tls_without_a_client_ca_for_agents_is_refused_by_name()
    test_tls_a_client_ca_and_a_store_without_the_job_service_are_refused_by_name()
    test_an_ipv6_listen_address_is_refused_naming_its_flag()
    test_the_job_store_verb_is_refused_before_any_flag()
    print("test_refuse: PASS")
