# =============================================================================
# test_wire_instances.mojo: the instance list, one instance, the ownership
# marks and a terminate, read from the fixture files by the real client.
#
# The port of crates/js-provider-lambdalabs/tests/fixtures_parse/instances.rs
# for the calls of this slice: the_instance_list_is_read_field_by_field_for_
# every_status, one_instance_is_read_whole_by_its_id, an_empty_list_is_an_empty_
# list, a_list_with_a_page_token_is_incomplete_and_the_client_asks_for_no_
# second_page, the_names_in_the_ownership_fixture_are_the_ones_the_scheduler_
# derives, the_ownership_fixture_keeps_every_tag_and_every_address,
# a_read_by_id_is_present_or_absent_as_the_documented_404_says (as the release
# of the read-back it feeds), a_terminate_answer_gives_the_ids_of_the_
# instances_it_lists, and of the list tests of tests/http/reads.rs (the
# instance list keeps every row in the order given, optional fields may be
# missing and a bad timestamp reads as none, a page token makes the list
# incomplete, an empty or missing page token is a complete list, an answer for
# another instance is malformed). The Rust "the provider lists only the
# instances that carry this scheduler's marks" and the sweep over the fixture
# are `Reader.tagged` and `sweep` here, as the provider's own `list` is not in
# this slice. Each answer is served by the loopback server of the package to a
# real `HttpApi`: the bytes go through the package's own parsers. The fixtures
# are those of the Rust crate, staged by the BUCK file.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_elastic import AcquireId, Held, HostName, HostRef, HostStatus, SchedulerId

from js_provider_lambdalabs import (
    ApiError,
    ApiKey,
    Asked,
    Call,
    CannedServer,
    ErrorCode,
    FakeLambda,
    HttpApi,
    Instance,
    InstanceId,
    Owner,
    Reader,
    Reply,
    Tag,
    sweep,
)

comptime _DIR: String = "src/js_provider_lambdalabs/tests/fixtures/"
comptime _LIST = "GET /api/v1/instances"
comptime _TERMINATE = "POST /api/v1/instance-operations/terminate"
comptime _FIRST = "a1b2c3d4e5f60718293a4b5c6d7e8f90"
comptime _LAUNCHED = "c0ffee00c0ffee00c0ffee00c0ffee01"
comptime _OWNED_1 = "0a1b2c3d4e5f60718293a4b5c6d7e801"
comptime _OWNED_2 = "0a1b2c3d4e5f60718293a4b5c6d7e802"
comptime _OWNED_4 = "0a1b2c3d4e5f60718293a4b5c6d7e804"
comptime _RENAMED = "0a1b2c3d4e5f60718293a4b5c6d7e805"
comptime _PATIENT_MS: Int = 30000


def _fixture(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


def _key_file(name: String) raises -> String:
    var dir = test_tmpdir() + "/" + name
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/key"
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(String("key-one\n").as_bytes())
    fchmod(file.raw(), 0o600)
    file.close()
    return path^


def _connect(server: CannedServer, name: String) raises -> HttpApi:
    """A real client of `server`, holding a key made for the test."""
    var key = ApiKey.from_file(_key_file(name))
    return HttpApi.connect(server.url("http"), key, Optional[String](), _PATIENT_MS)


def _serving(route: String, file: String) raises -> CannedServer:
    """A server that answers `route` with the fixture `file`, status 200."""
    var server = CannedServer.plain()
    server.on(route, Reply.json(200, _fixture(file)))
    return server^


def _err(var asked: Asked) raises -> ApiError:
    """The error a call ended with; fails when it did not end with one."""
    if not asked.error:
        raise Error("the call succeeded")
    return asked.error.take()


def _one(id: String) -> String:
    return "GET /api/v1/instances/" + id


def _tag(key: String, value: String) -> Tag:
    return Tag(key, value)


def _instance(
    id: String, status: HostStatus, region: String, instance_type: String
) raises -> Instance:
    return Instance(
        id=InstanceId.new(id),
        name=Optional[String](),
        status=status.copy(),
        region=region,
        instance_type=instance_type,
        ip=Optional[String](),
        private_ip=Optional[String](),
        hostname=Optional[String](),
        first_healthy=Optional[Int64](),
        tags=List[Tag](),
    )


def _first_instance() raises -> Instance:
    """The first instance of `instances.json`, `instance.json` and
    `instances_page_token.json`: healthy at 2026-10-20T12:30:45Z."""
    var instance = _instance(_FIRST, HostStatus.Active(), "region-a", "gpu_1x_h100_sxm5")
    instance.name = Optional[String]("js-0123abcd-000000000001")
    instance.ip = Optional[String]("198.51.100.7")
    instance.private_ip = Optional[String]("192.0.2.7")
    instance.hostname = Optional[String]("host-7")
    instance.first_healthy = Optional[Int64](Int64(1792499445000))
    instance.tags.append(_tag("jobscheduler:pool", "fixture"))
    return instance^


def test_the_instance_list_is_read_field_by_field_for_every_status() raises:
    """The seven rows of `instances.json` come back whole and in order: one per
    status the client maps, an unknown status kept as unknown, `tags: null` as
    no tags, an unreadable timestamp as none, a fraction of a second kept to
    the millisecond, and the unknown members ignored."""
    var server = _serving(_LIST, "instances.json")
    var api = _connect(server, "wi_list")
    var asked = server.ask(api, Call.ListInstances)
    assert_false(Bool(asked.error))
    var first = _first_instance()
    first.first_healthy = Optional[Int64](Int64(1792499445500))
    first.tags.append(_tag("team", "x"))
    assert_equal(len(asked.instances), 7)
    assert_true(asked.instances[0] == first)
    assert_true(
        asked.instances[1]
        == _instance("b1b2c3d4e5f60718293a4b5c6d7e8f91", HostStatus.Booting(), "region-b", "gpu_1x_h100_sxm5")
    )
    var third = _instance("c1b2c3d4e5f60718293a4b5c6d7e8f92", HostStatus.Terminated(), "region-a", "gpu_8x_h100_sxm5")
    third.name = Optional[String]("renamed by a person")
    third.first_healthy = Optional[Int64](Int64(1792396800000))
    assert_true(asked.instances[2] == third)
    assert_true(
        asked.instances[3]
        == _instance(
            "d1b2c3d4e5f60718293a4b5c6d7e8f93",
            HostStatus.Unknown("paused-for-review"),
            "region-a",
            "gpu_1x_h100_sxm5",
        )
    )
    assert_true(
        asked.instances[4]
        == _instance("e1b2c3d4e5f60718293a4b5c6d7e8f94", HostStatus.Preempted(), "region-a", "gpu_1x_h100_sxm5")
    )
    assert_true(
        asked.instances[5]
        == _instance("f1b2c3d4e5f60718293a4b5c6d7e8f95", HostStatus.Unhealthy(), "region-a", "gpu_1x_h100_sxm5")
    )
    assert_true(
        asked.instances[6]
        == _instance("01b2c3d4e5f60718293a4b5c6d7e8f96", HostStatus.Terminating(), "region-a", "gpu_1x_h100_sxm5")
    )


def test_the_request_is_a_bearer_get_of_the_documented_path_with_no_query() raises:
    """A list is `GET /api/v1/instances` with the key as a bearer token and
    `accept: application/json`, no query and no body."""
    var server = _serving(_LIST, "instances.json")
    var api = _connect(server, "wi_request")
    _ = server.ask(api, Call.ListInstances)
    var seen = server.seen()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].method, "GET")
    assert_equal(seen[0].target, "/api/v1/instances")
    assert_equal(seen[0].header("authorization").value(), "Bearer key-one")
    assert_equal(seen[0].header("accept").value(), "application/json")
    assert_equal(len(seen[0].body), 0)


def test_optional_fields_may_be_missing_and_a_bad_timestamp_reads_as_none() raises:
    """A row with no name, address, hostname or tags is read with each as
    none; a timestamp that is not one does not fail the list."""
    var server = _serving(_LIST, "instances.json")
    var asked = server.ask(_connect(server, "wi_optional"), Call.ListInstances)
    var booting = asked.instances[1].copy()
    assert_false(Bool(booting.name))
    assert_false(Bool(booting.ip))
    assert_false(Bool(booting.private_ip))
    assert_false(Bool(booting.hostname))
    assert_equal(len(booting.tags), 0)
    assert_false(Bool(booting.first_healthy))
    assert_equal(len(asked.instances[2].tags), 0)
    assert_true(Bool(asked.instances[2].first_healthy))
    assert_true(asked.instances[3].status == HostStatus.Unknown("paused-for-review"))
    assert_false(Bool(asked.instances[3].first_healthy))


def test_one_instance_is_read_whole_by_its_id() raises:
    """A read by id asks `GET /api/v1/instances/<id>` and gives the instance
    of `instance.json`."""
    var server = _serving(_one(_FIRST), "instance.json")
    var api = _connect(server, "wi_one")
    var asked = server.ask(api, Call.GetInstance, Optional[InstanceId](InstanceId.new(_FIRST)))
    assert_false(Bool(asked.error))
    var expected = _first_instance()
    assert_true(asked.instance.value() == expected)
    var seen = server.seen()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].target, "/api/v1/instances/" + _FIRST)


def test_an_empty_list_is_an_empty_list() raises:
    """`instances_empty.json` is a list of nothing, and so is an inline
    empty list with a null page token."""
    var server = _serving(_LIST, "instances_empty.json")
    server.on(_LIST, Reply.json(200, '{"data": [], "page_token": null}'))
    var api = _connect(server, "wi_empty")
    var asked = server.ask(api, Call.ListInstances)
    assert_false(Bool(asked.error))
    assert_equal(len(asked.instances), 0)
    var again = server.ask(api, Call.ListInstances)
    assert_false(Bool(again.error))
    assert_equal(len(again.instances), 0)


def test_a_list_with_a_page_token_is_incomplete_and_the_client_asks_for_no_second_page() raises:
    """An answer that carries a page token is not a whole list: the client
    says so, asks once, and does not send the token back."""
    var server = _serving(_LIST, "instances_page_token.json")
    server.on(_LIST, Reply.json(200, _fixture("instances.json")))
    var asked = server.ask(_connect(server, "wi_token"), Call.ListInstances)
    assert_true(asked.error.value() == ApiError.Incomplete())
    var seen = server.seen()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].target, "/api/v1/instances")
    assert_true(seen[0].target.find("EXAMPLE-PAGE-TOKEN-1").or_else(-1) < 0)


def test_an_empty_or_missing_page_token_is_a_complete_list() raises:
    """An empty page token and a missing one are complete lists."""
    var server = CannedServer.plain()
    server.on(_LIST, Reply.json(200, '{"data": [], "page_token": ""}'))
    server.on(_LIST, Reply.json(200, '{"data": []}'))
    var api = _connect(server, "wi_tokens")
    assert_false(Bool(server.ask(api, Call.ListInstances).error))
    assert_false(Bool(server.ask(api, Call.ListInstances).error))


def _acquire_name(scheduler: String, acquire: String) raises -> String:
    return HostName.derive(SchedulerId.new(scheduler), AcquireId.new(acquire)).as_str()


def test_the_names_in_the_ownership_fixture_are_the_ones_the_scheduler_derives() raises:
    """The four names of the scheduler's own instances in
    `instances_by_owner.json` are what `HostName.derive` gives for acquire ids
    `acq-1` to `acq-4`, and the other scheduler's is its own prefix on `acq-1`."""
    var server = _serving(_LIST, "instances_by_owner.json")
    var asked = server.ask(_connect(server, "wi_names"), Call.ListInstances)
    var acquires: List[String] = ["acq-1", "acq-2", "acq-3", "acq-4"]
    for i in range(len(acquires)):
        assert_equal(
            asked.instances[i].name.value(),
            _acquire_name("sched-one", acquires[i]),
            acquires[i],
        )
    assert_equal(asked.instances[5].name.value(), _acquire_name("sched-two", "acq-1"))


def test_the_ownership_fixture_keeps_every_tag_and_every_address() raises:
    """The seven rows keep their tags in order, the addresses and the time of
    the first healthy check; a booting row has no address and no time; the
    other scheduler's marks and an unmarked row with an empty tag list are
    read as they are."""
    var server = _serving(_LIST, "instances_by_owner.json")
    var asked = server.ask(_connect(server, "wi_marks"), Call.ListInstances)
    assert_equal(len(asked.instances), 7)
    var tags = asked.instances[0].tags.copy()
    assert_equal(len(tags), 4)
    assert_true(tags[0] == _tag("jobscheduler:scheduler", "sched-one"))
    assert_true(tags[1] == _tag("jobscheduler:acquire", "acq-1"))
    assert_true(tags[2] == _tag("jobscheduler:pool", "pool-a"))
    assert_true(tags[3] == _tag("jobscheduler:team", "ml"))
    assert_equal(asked.instances[0].ip.value(), "203.0.113.11")
    assert_equal(asked.instances[0].first_healthy.value(), Int64(1792499445000))
    assert_false(Bool(asked.instances[1].ip))
    assert_false(Bool(asked.instances[1].first_healthy))
    assert_true(asked.instances[5].tags[0] == _tag("jobscheduler:scheduler", "sched-two"))
    assert_equal(len(asked.instances[6].tags), 0)
    assert_equal(asked.instances[6].name.value(), "notebook")


def _loaded(asked_instances: List[Instance]) -> FakeLambda:
    """An in-memory account holding the instances a client read."""
    var fake = FakeLambda()
    for instance in asked_instances:
        fake.add_instance(instance.copy())
    return fake^


def _ids(held: List[Held]) -> List[String]:
    var out = List[String]()
    for h in held:
        out.append(h.id.as_str())
    return out^


def test_the_view_over_the_ownership_fixture_keeps_only_this_schedulers_instances() raises:
    """Over `instances_by_owner.json` the view keeps this scheduler's wholly
    marked instances that are not terminated (active, booting, preempted) and
    the renamed one as a suspect; the terminated one, the other scheduler's
    and the unmarked one are left out."""
    var server = _serving(_LIST, "instances_by_owner.json")
    var asked = server.ask(_connect(server, "wi_view"), Call.ListInstances)
    var view = Reader(_loaded(asked.instances), SchedulerId.new("sched-one"))
    var found = view.tagged()
    var ours = _ids(found.ours)
    assert_equal(len(ours), 3)
    assert_equal(ours[0], _OWNED_1)
    assert_equal(ours[1], _OWNED_2)
    assert_equal(ours[2], _OWNED_4)
    var suspects = _ids(found.suspects)
    assert_equal(len(suspects), 1)
    assert_equal(suspects[0], _RENAMED)


def _held(id: String, acquire: String, name: String, status: HostStatus) -> Held:
    return Held(
        id=HostRef(id),
        acquire=acquire,
        name=Optional[String](name),
        offer="gpu_1x_h100_sxm5",
        zone=Optional[String]("region-a"),
        status=status.copy(),
        ends_unix_seconds=Optional[UInt64](),
    )


def test_a_sweep_sorts_the_marked_instances_into_orphans_ending_and_suspects() raises:
    """Over the ownership fixture, with `acq-1` booked: the booting instance
    nobody waits for is the orphan, the preempted one is ending, the renamed
    one is the suspect; the booked one and the terminated one are in no list."""
    var server = _serving(_LIST, "instances_by_owner.json")
    var asked = server.ask(_connect(server, "wi_sweep"), Call.ListInstances)
    var booked = List[AcquireId]()
    booked.append(AcquireId.new("acq-1"))
    var swept = sweep(_loaded(asked.instances), Owner.new(SchedulerId.new("sched-one")), booked)
    assert_equal(len(swept.orphans), 1)
    assert_true(
        swept.orphans[0] == _held(_OWNED_2, "acq-2", _acquire_name("sched-one", "acq-2"), HostStatus.Booting())
    )
    assert_equal(len(swept.ending), 1)
    assert_true(
        swept.ending[0] == _held(_OWNED_4, "acq-4", _acquire_name("sched-one", "acq-4"), HostStatus.Preempted())
    )
    assert_equal(len(swept.suspects), 1)
    assert_true(swept.suspects[0] == _held(_RENAMED, "acq-9", "renamed by a person", HostStatus.Active()))


def test_a_read_by_id_is_present_or_absent_as_the_documented_404_says() raises:
    """A 404 `object-does-not-exist` reads as absent; the generic 404, one with
    no readable body and the right code under another status do not; a 200 is
    the instance."""
    var server = CannedServer.plain()
    server.on(_one(_FIRST), Reply.json(404, _fixture("error_object_does_not_exist.json")))
    server.on(_one(_FIRST), Reply.json(404, _fixture("error_not_found.json")))
    server.on(_one(_FIRST), Reply.json(404, "<html>not json</html>"))
    server.on(_one(_FIRST), Reply.json(500, _fixture("error_object_does_not_exist.json")))
    server.on(_one(_FIRST), Reply.json(200, _fixture("instance.json")))
    var api = _connect(server, "wi_absent")
    var target = Optional[InstanceId](InstanceId.new(_FIRST))
    var gone = _err(server.ask(api, Call.GetInstance, target))
    assert_true(gone.is_absent())
    assert_true(
        gone == ApiError.Api(404, ErrorCode.ObjectDoesNotExist(), Optional[String]("req-object_does_not_exist"))
    )
    var expected = List[ErrorCode]()
    expected.append(ErrorCode.NotFound())
    expected.append(ErrorCode.Unparsed())
    expected.append(ErrorCode.ObjectDoesNotExist())
    for code in expected:
        var err = _err(server.ask(api, Call.GetInstance, target))
        assert_false(err.is_absent(), String(err))
        assert_true(err.code == code, String(err))
    var found = server.ask(api, Call.GetInstance, target)
    assert_true(found.instance.value().status == HostStatus.Active())


def test_an_answer_for_another_instance_than_the_one_asked_for_is_malformed() raises:
    """A read whose answer is for another instance than the one asked for is
    malformed, so a caller that terminates what it read is sure of it; the
    right one still reads."""
    var server = CannedServer.plain()
    var other = "ffffffffffffffffffffffffffffffff"
    server.on(_one(other), Reply.json(200, _fixture("instance.json")))
    server.on(_one(_FIRST), Reply.json(200, _fixture("instance.json")))
    var api = _connect(server, "wi_other")
    var err = _err(server.ask(api, Call.GetInstance, Optional[InstanceId](InstanceId.new(other))))
    assert_equal(err.kind, ApiError.MALFORMED)
    assert_equal(String(err), "the answer cannot be read: the answer is for another instance than the one asked for")
    var found = server.ask(api, Call.GetInstance, Optional[InstanceId](InstanceId.new(_FIRST)))
    assert_equal(found.instance.value().id.as_str(), _FIRST)


def test_a_terminate_answer_gives_the_ids_of_the_instances_it_lists() raises:
    """A terminate posts one id as JSON and reads the ids the answer lists; a
    success that lists nothing is an empty list, not an error and not a
    confirmation. The terminated row carries a field of a newer API and every
    field of an instance; only its id is read."""
    var server = CannedServer.plain()
    server.on(_TERMINATE, Reply.json(200, _fixture("terminate.json")))
    server.on(_TERMINATE, Reply.json(200, _fixture("terminate_none.json")))
    var api = _connect(server, "wi_terminate")
    var id = Optional[InstanceId](InstanceId.new(_LAUNCHED))
    var first = server.ask(api, Call.Terminate, id)
    assert_false(Bool(first.error))
    assert_equal(len(first.ids), 1)
    assert_equal(first.ids[0].as_str(), _LAUNCHED)
    var second = server.ask(api, Call.Terminate, id)
    assert_false(Bool(second.error))
    assert_equal(len(second.ids), 0)
    var seen = server.seen()
    assert_equal(seen[0].method, "POST")
    assert_equal(seen[0].header("content-type").value(), "application/json")
    assert_equal(seen[0].header("authorization").value(), "Bearer key-one")
    assert_equal(String(seen[0].body_text()), '{"instance_ids":["' + _LAUNCHED + '"]}')


def test_a_terminate_of_a_missing_instance_is_the_documented_404() raises:
    """A terminate of an instance the account does not hold reads as
    absent."""
    var server = CannedServer.plain()
    server.on(_TERMINATE, Reply.json(404, _fixture("error_object_does_not_exist.json")))
    var api = _connect(server, "wi_terminate_404")
    var asked = server.ask(api, Call.Terminate, Optional[InstanceId](InstanceId.new(_LAUNCHED)))
    assert_true(asked.error.value().is_absent())


def test_a_terminate_answer_that_is_not_the_documented_shape_is_malformed() raises:
    """A terminated row with an id that is no instance id, a row with no id, a
    data member that is not an object and a body that is not JSON are each
    malformed."""
    var bodies: List[String] = [
        '{"data": {"terminated_instances": [{"id": "has space"}]}}',
        '{"data": {"terminated_instances": [{}]}}',
        '{"data": 5}',
        "not json",
    ]
    for body in bodies:
        var server = CannedServer.plain()
        server.on(_TERMINATE, Reply.json(200, body))
        var api = _connect(server, "wi_terminate_bad")
        var asked = server.ask(api, Call.Terminate, Optional[InstanceId](InstanceId.new(_LAUNCHED)))
        assert_equal(asked.error.value().kind, ApiError.MALFORMED, body)


def test_the_fake_answers_what_the_client_does_for_the_same_data() raises:
    """An in-memory account holding what the real client read gives the same
    list and the same row for each id."""
    var server = _serving(_LIST, "instances.json")
    var api = _connect(server, "wi_fake")
    var real = server.ask(api, Call.ListInstances)
    var fake = _loaded(real.instances)
    var listed = fake.list_instances()
    assert_equal(len(listed), len(real.instances))
    for i in range(len(listed)):
        assert_true(listed[i] == real.instances[i])
        assert_true(fake.get_instance(real.instances[i].id) == real.instances[i])


def main() raises:
    test_the_instance_list_is_read_field_by_field_for_every_status()
    test_the_request_is_a_bearer_get_of_the_documented_path_with_no_query()
    test_optional_fields_may_be_missing_and_a_bad_timestamp_reads_as_none()
    test_one_instance_is_read_whole_by_its_id()
    test_an_empty_list_is_an_empty_list()
    test_a_list_with_a_page_token_is_incomplete_and_the_client_asks_for_no_second_page()
    test_an_empty_or_missing_page_token_is_a_complete_list()
    test_the_names_in_the_ownership_fixture_are_the_ones_the_scheduler_derives()
    test_the_ownership_fixture_keeps_every_tag_and_every_address()
    test_the_view_over_the_ownership_fixture_keeps_only_this_schedulers_instances()
    test_a_sweep_sorts_the_marked_instances_into_orphans_ending_and_suspects()
    test_a_read_by_id_is_present_or_absent_as_the_documented_404_says()
    test_an_answer_for_another_instance_than_the_one_asked_for_is_malformed()
    test_a_terminate_answer_gives_the_ids_of_the_instances_it_lists()
    test_a_terminate_of_a_missing_instance_is_the_documented_404()
    test_a_terminate_answer_that_is_not_the_documented_shape_is_malformed()
    test_the_fake_answers_what_the_client_does_for_the_same_data()
    print("test_wire_instances: PASS")
