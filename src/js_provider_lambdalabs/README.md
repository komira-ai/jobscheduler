# js_provider_lambdalabs

The part of the Lambda Cloud provider that the watcher uses, in Mojo (`docs/design/mojo-jobscheduler.md`, step J33): the
port of the items of the Rust crate `js-provider-lambdalabs` that the Rust crate `js-watch` builds on. The watcher reads
what a scheduler has running in a Lambda account and, when told to, stops it; this package is how it reads and how it
stops, and nothing else of the provider.

- **The API key** `ApiKey`: read from a file that only its owner can use (`ApiKey.from_file`: a regular file owned by the
  user running the program, no group or other bit, one key of printable ASCII, at most 4096 bytes), opened without
  blocking so a named pipe is refused, a symbolic link followed. It prints as `ApiKey(<redacted>)`; `authorization()` is
  `Bearer <key>`. A refusal is a `KeyFileError` that names the file and never quotes it.
- **The types**: `InstanceId`, `Tag`, `Region`, `Architecture`, `InstanceTypeOffer`, `Instance`; `ApiError` (`Api`,
  `RateLimited`, `Transport`, `Malformed`, `Incomplete`) and `ErrorCode`, which keeps Lambda's `code` and never its
  `message` or `suggestion`.
- **The wire** (`js_provider_lambdalabs.wire`): the JSON of the three reads and the terminate, an unknown member ignored, a
  required one missing or of another kind `Malformed`, a list with a page token `Incomplete`.
- **The client** `HttpApi`: one request per call, bound by a limit, no proxy, no redirect, at most 8 MiB read;
  `https` trusts the bundled public roots or the one bundle the caller names, never the host's store; plain `http` is
  accepted for a loopback address only. `LambdaRead` (the two reads) is what `Reader` needs; `LambdaApi` adds the
  `get_instance` and `terminate` of the aborter.
- **The ownership marks** `Owner`: an instance is the scheduler's only with its scheduler tag, an acquire tag and its name
  prefix; some of the marks make it a suspect, which still bills and is never touched.
- **The view** `Reader`: what a scheduler holds (`tagged`: ours and suspects, in every region, no terminated one) and the
  prices by type name. Its type cannot name a terminate.
- **The abort** `Aborter`: `plan` (what runs and what is partial, with the price of each) and `stop` (terminates one
  instance that is wholly the scheduler's and reads it back), on `release` and `sweep`.
- **The doubles** `FakeLambda`, an account in memory that fails a call as scripted, and `CannedServer`, a server on
  loopback that answers canned replies by route and records what it was asked.

What differs from the Rust crate: an `Aborter` takes no clock (nothing it does reads one); `Instance.first_healthy` is
milliseconds since the Unix epoch; a handle that is shared (`FakeLambda`) is a copy over one state. Not ported, and left
to step J30: launch, firewall rulesets, ssh keys, the catalog and its table, the options, the first launch, the
configuration and the provider itself.

The examples below are built and run as tests with the package.

## The key file

A key file that other users can read is refused, naming the file and its mode, and the key stays out of the text:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from libc.process_calls import geteuid
from runtime_paths import test_tmpdir

from js_provider_lambdalabs import ApiKey, KeyFileError

var dir = test_tmpdir() + "/readme_key"
_ = mkdirat(at_cwd(), dir, 0o700)
var path = dir + "/key"
var file = RawWriteFd.open_truncate(path)
file.write_bytes(String("SECRET-KEY\n").as_bytes())
fchmod(file.raw(), 0o644)
file.close()
var refused = String()
try:
    _ = ApiKey.from_file(path)
except e:
    refused = String(e)
assert_true(refused.find("SECRET") < 0)
assert_equal(
    refused,
    path
    + ": must be a regular file owned by you that nobody else can read or write, not mode 0644 owned by uid "
    + String(Int(geteuid())),
)
```

## Stopping what a scheduler launched

An account holds one instance of the scheduler `sched-one` and one of somebody else. The plan names the first and
leaves the second out; a stop ends the first, and refuses the second:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_elastic import AcquireId, HostName, HostStatus, SchedulerId

from js_provider_lambdalabs import (
    ACQUIRE_TAG,
    SCHEDULER_TAG,
    Aborter,
    FakeLambda,
    Instance,
    InstanceId,
    Tag,
)

var scheduler = SchedulerId.new("sched-one")
var name = HostName.derive(scheduler, AcquireId.new("acq-1")).as_str()
var marks = List[Tag]()
marks.append(Tag(SCHEDULER_TAG, "sched-one"))
marks.append(Tag(ACQUIRE_TAG, "acq-1"))
var fake = FakeLambda()
fake.add_instance(
    Instance(
        id=InstanceId.new("ours"),
        name=Optional[String](name),
        status=HostStatus.Active(),
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ip=Optional[String](),
        private_ip=Optional[String](),
        hostname=Optional[String](),
        first_healthy=Optional[Int64](),
        tags=marks^,
    )
)
fake.add_instance(
    Instance(
        id=InstanceId.new("theirs"),
        name=Optional[String]("notebook"),
        status=HostStatus.Active(),
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ip=Optional[String](),
        private_ip=Optional[String](),
        hostname=Optional[String](),
        first_healthy=Optional[Int64](),
        tags=List[Tag](),
    )
)
var aborter = Aborter(fake.copy(), scheduler^)
var plan = aborter.plan()
assert_equal(len(plan.running), 1)
assert_equal(plan.running[0].id, "ours")
assert_equal(len(plan.partial), 0)
aborter.stop("ours")
assert_true(fake.instances()[0].status == HostStatus.Terminating())
var refused = String()
try:
    aborter.stop("theirs")
except e:
    refused = String(e)
assert_equal(refused, "refused: the instance is not wholly the scheduler's (Foreign)")
```

## Not ported

Every test of the Rust crate that has no Mojo test is left to step J30 (the provider, the catalog, the launch, the
first launch, the options, the records) or has no Mojo form. By file, all of its tests:

- `src/catalog_tests.rs` (5 tests)
- `src/first_launch.rs` (2 tests)
- `src/provider.rs` (1 tests)
- `src/select_tests.rs` (6 tests)
- `tests/first_launch/args.rs` (16 tests)
- `tests/first_launch/durable.rs` (5 tests)
- `tests/first_launch/existing.rs` (8 tests)
- `tests/first_launch/go.rs` (15 tests)
- `tests/first_launch/limits.rs` (8 tests)
- `tests/first_launch/stop.rs` (7 tests)
- `tests/first_launch/teardown.rs` (8 tests)
- `tests/http/inputs.rs` (8 tests)
- `tests/http/scratch.rs` (4 tests)
- `tests/live_cloud.rs` (9 tests)
- `tests/logging.rs` (1 tests)
- `tests/no_live_host.rs` (2 tests)
- `tests/offline/acquire.rs` (30 tests)
- `tests/offline/checks.rs` (7 tests)
- `tests/offline/config.rs` (4 tests)
- `tests/offline/conformance.rs` (6 tests)
- `tests/offline/host_prep.rs` (7 tests)
- `tests/offline/inputs.rs` (19 tests)
- `tests/offline/kind.rs` (9 tests)
- `tests/offline/lagging.rs` (16 tests)
- `tests/offline/options.rs` (9 tests)
- `tests/offline/panicking.rs` (1 tests)
- `tests/offline/records.rs` (16 tests)
- `tests/user_data_logging.rs` (1 tests)

By name, in files that are ported in part (the others of those files are):

- `tests/fixtures_parse/directory.rs`: `fixtures_are_all_named_by_a_test`, `a_fixture_no_test_names_is_reported`
- `tests/fixtures_parse/errors.rs`: `each_error_fixture_becomes_the_launch_answer_the_provider_gives_for_it`, `a_429_with_a_retry_after_is_still_an_unknown_launch`, `a_launch_answer_fixture_is_accepted_with_the_instance_it_lists`
- `tests/fixtures_parse/instance_types.rs`: `the_catalog_converts_vcpus_gib_and_cents_into_the_offers_units`, `the_catalog_offers_a_type_in_each_region_that_has_capacity_and_none_otherwise`
- `tests/fixtures_parse/instances.rs`: `the_provider_lists_only_the_instances_that_carry_this_schedulers_marks`, `a_launch_answer_gives_the_ids_it_lists`, `a_firewall_ruleset_answer_gives_id_name_region_and_the_number_of_rules`, `an_ssh_key_answer_gives_id_and_name_and_a_made_key_keeps_no_private_half`
- `tests/http/fixtures.rs`: `ruleset_and_key_fixtures_carry_the_documented_fields`
- `tests/http/launch.rs`: `a_launch_posts_the_documented_body_with_one_ssh_key_and_no_quantity`, `a_terminate_posts_one_id_and_reads_the_ids_the_answer_lists`, `launch_and_terminate_answers_that_are_not_the_documented_shape_are_malformed`, `a_launch_error_keeps_its_code_and_request_id_and_drops_the_text`, `the_provider_lists_then_launches_with_the_ownership_tags_and_name`, `statuses_and_codes_of_a_launch_become_the_provider_answers`, `a_launch_that_never_answers_is_unknown_at_the_limit`, `a_list_that_cannot_be_read_stops_the_launch`, `a_list_with_a_page_token_is_not_taken_for_everything`, `a_release_over_http_reads_terminates_one_id_and_reads_back`, `a_launch_posts_the_user_data_and_the_ruleset_ids_it_was_given`, `a_missing_ruleset_is_made_with_no_rules_in_the_region_and_attached_with_the_payload`, `a_ruleset_of_our_name_in_another_region_does_not_count_and_one_with_rules_is_refused`, `an_account_with_no_key_gets_one_made_by_the_api_and_the_private_half_is_not_kept`, `an_account_with_several_keys_and_none_named_is_refused_before_any_write`
- `tests/offline/fake.rs`: `a_launch_starts_a_booting_instance_with_the_name_and_tags_asked_for`, `a_launch_the_real_api_would_refuse_fails_here_too`, `a_ruleset_is_made_with_no_rules_once_per_name_and_region`, `a_key_is_made_once_per_name`, `a_launch_may_attach_only_rulesets_the_region_holds_and_the_log_hides_the_user_data`, `the_new_calls_are_recorded_and_can_be_scripted_to_fail`
- `tests/offline/own.rs`: `a_launch_is_tagged_with_scheduler_acquire_and_pool_and_one_tag_per_label`, `the_name_is_a_prefix_per_scheduler_and_a_hash_per_acquire`, `a_host_name_without_this_schedulers_prefix_is_refused_and_nothing_is_launched`, `labels_that_could_collide_or_overflow_are_refused_not_rewritten`, `the_number_of_tags_is_capped`
- `tests/offline/release.rs`: `is_gone_is_only_a_trusted_404_on_a_read_by_id`, `unresolved_names_the_launches_that_got_no_answer`, `list_returns_ours_with_their_states_and_an_error_is_not_an_empty_list`, `candidates_come_cheapest_first_then_fewest_gpus_then_name_then_region`, `the_choice_is_the_same_whatever_order_the_api_lists_in`, `a_type_that_does_not_fit_or_has_no_capacity_is_left_out`, `cpu_memory_and_class_must_fit`, `a_failed_read_of_the_types_is_an_error_and_not_an_empty_choice`, `the_catalog_has_one_offer_per_region_with_capacity_and_the_facts_of_the_type`, `lambda_offers_still_state_on_demand_and_no_quota`, `the_catalog_carries_every_architecture_and_leaves_the_choice_to_the_demand`, `a_catalog_that_cannot_be_read_is_an_error_and_not_an_empty_catalog`, `the_provider_prepares_the_host_and_names_its_payload_limit`, `the_provider_is_usable_through_the_trait_object`

The four tests of `tests/http/reads.rs` that have no same-named Mojo test (the instance list, the page token, one instance, the
404 code) are ported under the names of `test_wire_instances.mojo`. The tests of `tests/offline/key.rs`,
`tests/offline/model.rs`, `tests/offline/read.rs`, `src/http.rs` and `src/key.rs` are ported by name.
