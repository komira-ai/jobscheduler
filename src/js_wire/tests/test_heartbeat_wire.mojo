# =============================================================================
# test_heartbeat_wire.mojo: how a heartbeat reads and writes JSON (the golden
# texts are the compact serde JSON of the Rust type), what it does with
# members it does not know or cannot read, and the text it prints.
#
# Ports the wire parts of crates/js-agent-wire/tests/golden.rs, decode.rs,
# beat_seq_and_process.rs, providers_down.rs, log_fields.rs, agent_running.rs
# and the shared fixtures agent/heartbeat*.json.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.codec import DecodeError, text_of
from js_wire.heartbeat import Heartbeat
from js_wire.held import HeldRun
from js_wire.load import NodeLoad
from js_wire.log_sink import LogGrantState
from js_wire.per_job import HeldJob, JobResult
from js_wire.run_result import ExclusiveRefusal, RefusalReason, RunResult, Taint
from js_wire.vocab import HeldState, LogTail, Outcome, Phase

comptime SECRET = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"


def fx_heartbeat() -> String:
    return '{"host_id":"mac-01","epoch":9,"session":"session-0001","phase":"draining","held":[{"run_id":"run-1","state":"starting"},{"run_id":"run-2","state":"running"},{"run_id":"run-3","state":"exited_unacked"},{"run_id":"run-4","state":"unknown"}],"results":[{"run_id":"run-5","lease_id":"1-1","outcome":"succeeded","exit_code":0,"detail":"finished","log_tail":{"stdout":"ok\\n","stderr":"","truncated":false}},{"run_id":"run-6","lease_id":"1-1","outcome":"failed","exit_code":2},{"run_id":"run-7","lease_id":"1-1","outcome":"killed","exit_code":137,"detail":"killed by the operator"},{"run_id":"run-8","lease_id":"1-1","outcome":"timed_out","detail":"wall limit"},{"run_id":"run-9","lease_id":"1-1","outcome":"out_of_memory","exit_code":137},{"run_id":"run-10","lease_id":"1-1","outcome":"failed_to_start","exit_code":127,"detail":"no such program"},{"run_id":"run-11","lease_id":"1-1","outcome":"unknown"}],"taint":{"reason":"cleanup-failed","run_id":"run-1","check":"new_mount"},"taint_cleared":{"reason":"cleaned","run_id":"run-1","check":"new_mount"},"tainted":true,"exclusive_ready":"7-1","load":{"seq":7,"mono_usec":9000000,"cpu_usage_usec":4500000,"host_cpu_usec":40500000,"host_cpu_pressure_some_usec":120000,"actions_oom_events":2,"working_set_bytes":3221225472,"active_file_bytes":1048576,"host_nonfile_bytes":6442450944,"host_swap_used_bytes":536870912,"jobs_memory_bytes":2147483648,"nonjob_memory_bytes":1073741824,"agent_rss_bytes":67108864,"actions_cpu_limited":true,"covered":["3-4","3-5"],"clocks":[{"lease_id":"3-4","started_mono_usec":1000000},{"lease_id":"3-5","started_mono_usec":2000000}],"minutes":[{"lease_id":"3-4","minute":2,"cpu_mean_millis":1500,"cpu_peak_window_millis":2500,"ws_max_bytes":2147483648},{"lease_id":"3-5","minute":63,"cpu_mean_millis":800,"cpu_peak_window_millis":800,"ws_max_bytes":1073741824}],"second_cpu_millis":[0,500,1500,4000],"second_cpu_pressure_some_permille":[0,250,1000]},"disk_gib":500,"providers_down":["mirror","vault-1"],"jobs":[{"job_id":"job-1","state":"running","memory_bytes":1073741824},{"job_id":"job-2","state":"exited_unacked","result":{"job_id":"job-2","allocation_id":"fedcba9876543210fedcba9876543210","outcome":"failed_to_start","exit_code":1,"detail":"the input was not there","log_tail":{"stdout":"line one\\nline two\\n","stderr":"error: \\"x\\" \\\\ failed\\n","truncated":true},"logs":{"stdout_bytes":4096,"stderr_bytes":512,"stdout_dropped":100,"stderr_dropped":0},"input_failure":"input-unavailable","usage":{"peak_memory_bytes":2147483648,"cpu_usage_usec":12000000,"cpu_throttle":{"periods":5597,"throttled_periods":5585},"cpu_pressure_some_usec":250000,"cpu_peak":{"millicores":3500,"window_usec":1000000},"peak_swap_bytes":1048576,"peak_open_files":1024},"cpu_series":{"granularity_secs":4,"points":[0,120,1600,65535],"run_usec":12000000,"partial":true},"memory_series":{"granularity_secs":8,"points":[0,512,2048,4294967295],"run_usec":24000000,"partial":true,"counts_swap":true},"host_memory":true},"memory_bytes":2147483648},{"job_id":"job-3","state":"exited_unacked","result":{"job_id":"job-3","allocation_id":"00112233445566778899aabbccddeeff","outcome":"succeeded"}},{"job_id":"job-4","state":"starting"}],"retired_jobs":["job-0","job-9"],"log_grant_state":{"stale":true,"until_ms":123456},"seq":42,"swap_bytes":68719476736,"zswap":false}'


def fx_minimal() -> String:
    return '{"host_id":"mac-01","epoch":1,"session":"","phase":"serving","held":[],"results":[]}'


def fx_exclusive_refused() -> String:
    return '{"host_id":"mac-01","epoch":9,"session":"session-0001","phase":"preparing","held":[],"results":[],"exclusive_refused":{"lease_id":"7-1","code":"not-quiet","detail":"the host is not quiet"},"log_grant_state":{"stale":false}}'


def _result() -> RunResult:
    return RunResult(
        "run-1",
        "1-1",
        Outcome.TimedOut,
        Optional[Int32](Int32(137)),
        Optional[String](String("wall limit")),
        None,
    )


def _beat() -> Heartbeat:
    var b = Heartbeat("mac-01", 3, "s3cret-0", Phase.Draining)
    b.held.append(HeldRun("run-1", HeldState.ExitedUnacked))
    b.results.append(_result())
    b.taint = Taint("cleanup-failed", Optional[String](String("run-1")), Optional[String](String("new_mount")))
    return b^


def _bare() -> Heartbeat:
    var b = _beat()
    b.held = List[HeldRun]()
    b.results = List[RunResult]()
    b.taint = None
    return b^


def _head() -> String:
    return '{"host_id":"mac-01","epoch":3,"session":"s3cret-0","phase":"draining","held":[],"results":[]'


def _decode_error(text: String) -> Optional[DecodeError]:
    try:
        _ = Heartbeat.decode(text)
    except e:
        return e^
    return None


def test_heartbeat_with_result_wire_form() raises:
    """A heartbeat that carries a held run, a run result and a taint writes
    the exact JSON the Rust type writes, and reads back to the same text."""
    var want = '{"host_id":"mac-01","epoch":3,"session":"s3cret-0","phase":"draining","held":[{"run_id":"run-1","state":"exited_unacked"}],"results":[{"run_id":"run-1","lease_id":"1-1","outcome":"timed_out","exit_code":137,"detail":"wall limit"}],"taint":{"reason":"cleanup-failed","run_id":"run-1","check":"new_mount"}}'
    assert_equal(_beat().encode(), want)
    assert_equal(Heartbeat.decode(want).encode(), want)


def test_heartbeat_decodes_from_literal_text() raises:
    """A body with the phase spelled `memory-pressure` and a held run reads
    those members as the design spells them."""
    var b = Heartbeat.decode('{"host_id":"mac-01","epoch":3,"phase":"memory-pressure",\n"held":[{"run_id":"run-1","state":"starting"}]}')
    assert_true(b.phase == Phase.MemoryPressure)
    assert_true(b.held[0].state == HeldState.Starting)


def test_exclusive_wire_form() raises:
    """A heartbeat that reports an exclusive lease ready, and one that
    refuses it, write fixed texts, and the report that is none is not
    written."""
    var ready = _bare()
    ready.exclusive_ready = String("7-1")
    var want = _head() + ',"exclusive_ready":"7-1"}'
    assert_equal(ready.encode(), want)
    assert_equal(Heartbeat.decode(want).encode(), want)
    var refused = _bare()
    refused.exclusive_refused = ExclusiveRefusal("7-1", RefusalReason.NoiseOverBound, "p99 4ms")
    want = _head() + ',"exclusive_refused":{"lease_id":"7-1","code":"noise-over-bound","detail":"p99 4ms"}}'
    assert_equal(refused.encode(), want)
    var back = Heartbeat.decode(want)
    assert_true(back.exclusive_refused.value().code == RefusalReason.NoiseOverBound)
    assert_false(Bool(back.exclusive_ready))


def test_a_body_from_before_the_exclusive_fields_still_decodes() raises:
    """A body with neither exclusive report decodes with both none and
    writes neither."""
    var text = _beat().encode()
    assert_false("exclusive" in text)
    var b = Heartbeat.decode(text)
    assert_false(Bool(b.exclusive_ready))
    assert_false(Bool(b.exclusive_refused))
    assert_equal(b.encode(), text)


def test_taint_cleared_wire_form() raises:
    """A cleared taint writes after `results` and reads back; absent, it is
    not written and reads as none."""
    var b = _bare()
    b.taint_cleared = Taint("residue", Optional[String](String("run-1")), Optional[String](String("daemonised-child")))
    var want = _head() + ',"taint_cleared":{"reason":"residue","run_id":"run-1","check":"daemonised-child"}}'
    assert_equal(b.encode(), want)
    var back = Heartbeat.decode(want)
    assert_equal(back.taint_cleared.value().reason, "residue")
    assert_false(Bool(back.taint))
    back.validate()
    assert_false(Bool(Heartbeat.decode(_beat().encode()).taint_cleared))


def test_tainted_wire_form() raises:
    """`tainted` writes true and false (false is kept), is left out when
    none, and reads back as written."""
    var b = _bare()
    b.tainted = True
    assert_equal(b.encode(), _head() + ',"tainted":true}')
    b.tainted = False
    assert_equal(b.encode(), _head() + ',"tainted":false}')
    assert_true(Heartbeat.decode(b.encode()).tainted.value() == False)
    b.tainted = None
    assert_equal(b.encode(), _head() + "}")
    assert_false(Bool(Heartbeat.decode(b.encode()).tainted))


def test_a_message_without_seq_decodes_with_none_and_writes_no_key() raises:
    """A heartbeat without `seq` decodes with none and writes no `seq`."""
    var text = _beat().encode()
    assert_false('"seq"' in text)
    assert_false(Bool(Heartbeat.decode(text).seq))


def test_seq_is_a_plain_counter() raises:
    """`seq` written as 0, 1 and the largest `u64` reads back and validates;
    a body from an agent before the field with `seq` 9 decodes."""
    var seqs: List[UInt64] = [0, 1, UInt64.MAX]
    for s in seqs:
        var b = _beat()
        b.seq = s
        var text = b.encode()
        assert_true(text.endswith(',"seq":' + String(s) + "}"))
        var back = Heartbeat.decode(text)
        assert_equal(back.seq.value(), s)
        back.validate()
    var one = Heartbeat.decode('{"host_id":"mac-01","epoch":3,"phase":"serving","seq":9}')
    assert_equal(one.seq.value(), 9)


def test_minimal_heartbeat_takes_defaults() raises:
    """A body of its three required members decodes with an empty session,
    empty lists and every optional member none."""
    var b = Heartbeat.decode('{"host_id":"a","epoch":1,"phase":"serving"}')
    assert_equal(b.session, "")
    assert_equal(len(b.held), 0)
    assert_equal(len(b.results), 0)
    assert_equal(len(b.jobs), 0)
    assert_equal(len(b.retired_jobs), 0)
    assert_false(Bool(b.taint))
    assert_false(Bool(b.taint_cleared))
    assert_false(Bool(b.tainted))
    assert_false(Bool(b.load))
    assert_false(Bool(b.disk_gib))
    assert_false(Bool(b.providers_down))
    assert_false(Bool(b.log_grant_state))
    assert_false(Bool(b.seq))
    assert_equal(b.encode(), '{"host_id":"a","epoch":1,"session":"","phase":"serving","held":[],"results":[]}')


def test_unknown_phase_reads_quarantined() raises:
    """A phase text this version does not know reads as quarantined, and the
    underscore spelling of memory pressure is not the design's."""
    assert_true(Heartbeat.decode('{"host_id":"a","epoch":1,"phase":"something-new"}').phase == Phase.Quarantined)
    assert_true(Heartbeat.decode('{"host_id":"a","epoch":1,"phase":""}').phase == Phase.Quarantined)
    assert_true(Heartbeat.decode('{"host_id":"a","epoch":1,"phase":"memory_pressure"}').phase == Phase.Quarantined)


def test_unknown_states_and_outcomes_read_unknown() raises:
    """A held state and an outcome this version does not know read as
    `Unknown` with the rest of the heartbeat intact."""
    var b = Heartbeat.decode(
        '{"host_id":"a","epoch":1,"phase":"serving","held":[{"run_id":"r","state":"paused"}],"results":[{"run_id":"r","lease_id":"1-1","outcome":"preempted"}]}'
    )
    assert_true(b.held[0].state == HeldState.Unknown)
    assert_true(b.results[0].outcome == Outcome.Unknown)
    assert_equal(b.results[0].run_id, "r")


def test_unknown_members_are_ignored() raises:
    """A member the heartbeat does not name, at the top and nested, is
    ignored; a member named twice is refused."""
    var b = Heartbeat.decode('{"host_id":"a","epoch":1,"phase":"serving","extra":[1,2],"taint":{"reason":"x","new":true}}')
    assert_equal(b.taint.value().reason, "x")
    var e = _decode_error('{"host_id":"a","host_id":"b","epoch":1,"phase":"serving"}')
    assert_true(Bool(e))
    assert_true("duplicate field" in e.value().message)


def test_refusal_codes_and_unknown_read_setup_failed() raises:
    """Each refusal code of an exclusive refusal reads back; a code this
    version does not know reads as `setup-failed`."""
    var codes: List[String] = ["not-quiet", "noise-over-bound", "setup-failed", "host-unsafe", "unsupported", "from-the-future", ""]
    for c in codes:
        var b = Heartbeat.decode(
            '{"host_id":"a","epoch":1,"phase":"preparing","exclusive_refused":{"lease_id":"1-1","code":"' + c + '"}}'
        )
        var got = b.exclusive_refused.value().code
        assert_true(got == RefusalReason.parse(c))
        assert_equal(b.exclusive_refused.value().detail, "")
    assert_true(Heartbeat.decode('{"host_id":"a","epoch":1,"phase":"preparing","exclusive_refused":{"lease_id":"1","code":"x"}}').exclusive_refused.value().code == RefusalReason.SetupFailed)


def test_a_body_that_does_not_fit_is_refused() raises:
    """A missing required member, a member of the wrong JSON type, a `null`
    for a list or a text, a number outside `u64` and a body that is not an
    object are refused with a decode error."""
    var bad: List[String] = [
        '{"epoch":1,"phase":"serving"}',
        '{"host_id":"a","phase":"serving"}',
        '{"host_id":"a","epoch":1}',
        '{"host_id":1,"epoch":1,"phase":"serving"}',
        '{"host_id":"a","epoch":-1,"phase":"serving"}',
        '{"host_id":"a","epoch":1.5,"phase":"serving"}',
        '{"host_id":"a","epoch":1,"phase":"serving","session":null}',
        '{"host_id":"a","epoch":1,"phase":"serving","held":null}',
        '{"host_id":"a","epoch":1,"phase":"serving","held":{}}',
        '{"host_id":"a","epoch":1,"phase":"serving","held":[{"run_id":"r"}]}',
        '{"host_id":"a","epoch":1,"phase":"serving","results":[1]}',
        '{"host_id":"a","epoch":1,"phase":"serving","taint":{}}',
        '{"host_id":"a","epoch":1,"phase":"serving","taint_cleared":3}',
        '{"host_id":"a","epoch":1,"phase":"serving","tainted":"yes"}',
        '{"host_id":"a","epoch":1,"phase":"serving","exclusive_ready":7}',
        '{"host_id":"a","epoch":1,"phase":"serving","exclusive_refused":{"lease_id":"1"}}',
        '{"host_id":"a","epoch":1,"phase":"serving","disk_gib":"5"}',
        '{"host_id":"a","epoch":1,"phase":"serving","providers_down":"x"}',
        '{"host_id":"a","epoch":1,"phase":"serving","providers_down":[1]}',
        '{"host_id":"a","epoch":1,"phase":"serving","jobs":null}',
        '{"host_id":"a","epoch":1,"phase":"serving","jobs":[{}]}',
        '{"host_id":"a","epoch":1,"phase":"serving","retired_jobs":null}',
        '{"host_id":"a","epoch":1,"phase":"serving","retired_jobs":[3]}',
        '{"host_id":"a","epoch":1,"phase":"serving","seq":"7"}',
        "[1]",
        "",
    ]
    for text in bad:
        assert_true(Bool(_decode_error(text)), text)


def test_null_optionals_read_as_none() raises:
    """An optional member given as `null` reads as none."""
    var b = Heartbeat.decode(
        '{"host_id":"a","epoch":1,"phase":"serving","taint":null,"taint_cleared":null,"tainted":null,"exclusive_ready":null,"exclusive_refused":null,"load":null,"disk_gib":null,"providers_down":null,"log_grant_state":null,"seq":null}'
    )
    assert_false(Bool(b.taint) or Bool(b.taint_cleared) or Bool(b.tainted) or Bool(b.exclusive_ready))
    assert_false(Bool(b.exclusive_refused) or Bool(b.load) or Bool(b.disk_gib) or Bool(b.providers_down))
    assert_false(Bool(b.log_grant_state) or Bool(b.seq))


def test_a_load_that_does_not_read_is_none_and_never_fails_the_heartbeat() raises:
    """A `load` that is not a well-formed load reads as none, and one that is
    well-formed is kept and written back."""
    var pre = '{"host_id":"a","epoch":1,"phase":"serving","load":'
    var bad: List[String] = ["1", '"x"', "[]", "{}", '{"seq":"x"}', "null"]
    for v in bad:
        assert_false(Bool(Heartbeat.decode(pre + v + "}").load), v)
    var good = '{"seq":7,"mono_usec":9000000,"cpu_usage_usec":4500000,"working_set_bytes":3221225472,"actions_cpu_limited":true}'
    var b = Heartbeat.decode(pre + good + "}")
    assert_equal(b.load.value().seq, 7)
    var buf = List[UInt8]()
    b.load.value().write_json(buf)
    assert_true(b.encode().endswith('"load":' + text_of(buf) + "}"))


def test_a_log_grant_state_that_does_not_read_is_none() raises:
    """A `log_grant_state` that is not a state reads as none and never fails
    the heartbeat; an empty object reads as not stale, and a state is
    written back."""
    var pre = '{"host_id":"a","epoch":1,"phase":"serving","log_grant_state":'
    var bad: List[String] = ["1", '"x"', "[]", '{"stale":"yes"}', "null"]
    for v in bad:
        assert_false(Bool(Heartbeat.decode(pre + v + "}").log_grant_state), v)
    var empty = Heartbeat.decode(pre + "{}}")
    assert_false(empty.log_grant_state.value().stale)
    assert_false(Bool(empty.log_grant_state.value().until_ms))
    var b = Heartbeat.decode(pre + '{"stale":true,"until_ms":123456}}')
    assert_true(b.log_grant_state.value().stale)
    assert_equal(b.log_grant_state.value().until_ms.value(), 123456)
    assert_true(b.encode().endswith('"log_grant_state":{"stale":true,"until_ms":123456}}'))
    b.validate()


def test_providers_down_wire_form() raises:
    """`providers_down` is written when present, an empty list included, and
    left out when none."""
    var b = _bare()
    b.providers_down = List[String]()
    assert_equal(b.encode(), _head() + ',"providers_down":[]}')
    assert_equal(len(Heartbeat.decode(b.encode()).providers_down.value()), 0)
    var listed: List[String] = ["mirror", "vault-1"]
    b.providers_down = listed^
    assert_equal(b.encode(), _head() + ',"providers_down":["mirror","vault-1"]}')
    assert_equal(Heartbeat.decode(b.encode()).providers_down.value()[1], "vault-1")
    assert_false(Bool(Heartbeat.decode(_head() + "}").providers_down))


def test_disk_and_jobs_wire_form() raises:
    """`disk_gib` is written when present, `jobs` and `retired_jobs` only when
    not empty, and each reads back."""
    var b = _bare()
    b.disk_gib = UInt64(500)
    b.jobs.append(_job_running("job-1"))
    b.retired_jobs.append("job-0")
    b.retired_jobs.append("job-9")
    var want = _head() + ',"disk_gib":500,"jobs":[{"job_id":"job-1","state":"running"}],"retired_jobs":["job-0","job-9"]}'
    assert_equal(b.encode(), want)
    var back = Heartbeat.decode(want)
    assert_equal(back.disk_gib.value(), 500)
    assert_equal(back.jobs[0].job_id, "job-1")
    assert_equal(back.retired_jobs[1], "job-9")
    back.validate()


def _job_running(id: String) -> HeldJob:
    return HeldJob(id, HeldState.Running, None, None)


def test_shared_fixtures_read_and_write_the_same_text() raises:
    """Each shared agent heartbeat fixture decodes, validates (the minimal one
    has an empty session, which is accepted) and writes back to its own
    text."""
    var texts: List[String] = [fx_heartbeat(), fx_minimal(), fx_exclusive_refused()]
    for text in texts:
        var b = Heartbeat.decode(text)
        b.validate()
        assert_equal(b.encode(), text)
    var full = Heartbeat.decode(fx_heartbeat())
    assert_equal(full.seq.value(), 42)
    assert_equal(len(full.held), 4)
    assert_equal(len(full.results), 7)
    assert_equal(len(full.jobs), 4)
    assert_equal(full.disk_gib.value(), 500)
    assert_equal(full.providers_down.value()[0], "mirror")
    assert_true(full.tainted.value())
    assert_equal(full.exclusive_ready.value(), "7-1")
    assert_equal(full.load.value().seq, 7)
    assert_true(full.log_grant_state.value().stale)
    var refused = Heartbeat.decode(fx_exclusive_refused())
    assert_true(refused.exclusive_refused.value().code == RefusalReason.NotQuiet)
    assert_false(refused.log_grant_state.value().stale)


def test_heartbeat_debug_does_not_print_the_session_secret() raises:
    """The printed text of a heartbeat keeps the other members and shows the
    session as `".."`, never the secret."""
    var b = _beat()
    b.session = SECRET
    var text = String(b)
    assert_false(SECRET in text)
    assert_true("mac-01" in text and 'session: ".."' in text)
    assert_equal(
        text,
        'Heartbeat { host_id: "mac-01", epoch: 3, session: "..", phase: Draining, held: [HeldRun { run_id: "run-1", state: ExitedUnacked }], results: [RunResult { run_id: "run-1", lease_id: "1-1", outcome: TimedOut, exit_code: Some(137), detail: Some("wall limit"), log_tail: None }], taint: Some(Taint { reason: "cleanup-failed", run_id: Some("run-1"), check: Some("new_mount") }), taint_cleared: None, tainted: None, exclusive_ready: None, exclusive_refused: None, load: None, disk_gib: None, providers_down: None, jobs: [], retired_jobs: [], log_grant_state: None, swap_bytes: None, zswap: None }',
    )


def test_heartbeat_debug_shows_exclusive_and_hides_session() raises:
    """The exclusive reports show in the printed text while the session stays
    hidden."""
    var b = _beat()
    b.session = SECRET
    b.exclusive_ready = String("lease-ready-7")
    b.exclusive_refused = ExclusiveRefusal("lease-refused-8", RefusalReason.HostUnsafe, "why")
    var text = String(b)
    assert_false(SECRET in text)
    assert_true("lease-ready-7" in text and "lease-refused-8" in text)
    assert_true('Some(ExclusiveRefusal { lease_id: "lease-refused-8", code: HostUnsafe, detail: "why" })' in text)


def test_the_debug_text_names_the_providers_down() raises:
    """The printed text names the providers down and still hides the session."""
    var b = _bare()
    var listed: List[String] = ["tierstore"]
    b.providers_down = listed^
    var text = String(b)
    assert_true('providers_down: Some(["tierstore"])' in text, text)
    assert_false("s3cret-0" in text)


def test_the_debug_text_of_every_optional_member() raises:
    """Every optional member prints as Rust prints it: tainted, a log tail, a
    load, a held job, a retired job and a log grant state."""
    var b = _bare()
    b.taint_cleared = Taint("r", None, None)
    b.tainted = True
    b.results.append(RunResult("r2", "1-1", Outcome.Failed, None, None, Optional[LogTail](LogTail("o\n", "e", True))))
    b.load = NodeLoad(1, 2, 3, 4)
    b.disk_gib = UInt64(9)
    b.jobs.append(_job_running("job-1"))
    b.retired_jobs.append("job-0")
    b.log_grant_state = LogGrantState(True, Optional[UInt64](UInt64(5)))
    var text = String(b)
    assert_true('taint_cleared: Some(Taint { reason: "r", run_id: None, check: None })' in text, text)
    assert_true("tainted: Some(true)" in text, text)
    assert_true('log_tail: Some(LogTail { stdout: "o\\n", stderr: "e", truncated: true })' in text, text)
    assert_true("load: Some(NodeLoad { .. })" in text, text)
    assert_true("disk_gib: Some(9)" in text, text)
    assert_true('jobs: [HeldJob { job_id: "job-1", state: Running, result: None, memory_bytes: None }]' in text, text)
    assert_true('retired_jobs: ["job-0"]' in text, text)
    assert_true("log_grant_state: Some(LogGrantState { stale: true, until_ms: Some(5) })" in text, text)
    b.tainted = False
    b.jobs[0].result = Optional[JobResult](JobResult("job-1", "a", Outcome.Succeeded, None, None, None, None, None, None, None, None, False))
    var again = String(b)
    assert_true("tainted: Some(false)" in again, again)
    assert_true("result: Some(JobResult { .. })" in again, again)


def main() raises:
    test_heartbeat_with_result_wire_form()
    test_heartbeat_decodes_from_literal_text()
    test_exclusive_wire_form()
    test_a_body_from_before_the_exclusive_fields_still_decodes()
    test_taint_cleared_wire_form()
    test_tainted_wire_form()
    test_a_message_without_seq_decodes_with_none_and_writes_no_key()
    test_seq_is_a_plain_counter()
    test_minimal_heartbeat_takes_defaults()
    test_unknown_phase_reads_quarantined()
    test_unknown_states_and_outcomes_read_unknown()
    test_unknown_members_are_ignored()
    test_refusal_codes_and_unknown_read_setup_failed()
    test_a_body_that_does_not_fit_is_refused()
    test_null_optionals_read_as_none()
    test_a_load_that_does_not_read_is_none_and_never_fails_the_heartbeat()
    test_a_log_grant_state_that_does_not_read_is_none()
    test_providers_down_wire_form()
    test_disk_and_jobs_wire_form()
    test_shared_fixtures_read_and_write_the_same_text()
    test_heartbeat_debug_does_not_print_the_session_secret()
    test_heartbeat_debug_shows_exclusive_and_hides_session()
    test_the_debug_text_names_the_providers_down()
    test_the_debug_text_of_every_optional_member()
    print("test_heartbeat_wire: PASS")
