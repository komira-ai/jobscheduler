# =============================================================================
# test_idempotency.mojo: the checks of recording jobs idempotently,
# on the in-memory fake and on SQLite.
#
# The runner of the checks of crates/js-jobs/src/suite/idempotency.rs: crates/js-jobs/tests/fake_jobs.rs
# and tests/sqlite_jobs.rs run them through the macro `job_store_tests!`; here each check is one test on
# each back end, so a failure names its check and its back end.
#
# Differences from the Rust tests: a check that fails raises an Error whose text starts with its name,
# which the test lets out; the SQLite back end gives each store a directory of its own.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.idempotency_a import (
    a_concurrent_insert_answers_from_the_job_it_made,
    a_priority_only_difference_is_the_same_job,
    a_read_handed_to_the_insert_is_not_made_again,
    a_retry_by_another_client_keeps_the_first,
    same_id_different_job_is_a_conflict,
    same_id_same_job_returns_the_existing_row,
    the_same_job_is_found_by_value_not_by_bytes,
)
from js_jobs_suite.idempotency_b import (
    a_minted_id_collision_is_retried,
    minted_ids_do_not_repeat_across_instances,
    minting_stops_at_its_budget,
)


def test_same_id_same_job_returns_the_existing_row_on_fake() raises:
    """On the in-memory fake: the same id with the same job at another priority, after the job
    moved on, is answered with the stored record as it is now, not created, writes nothing and
    leaves one row; an ended job is answered too, ended. Catches a resubmit that queues the job
    again, takes the new priority or state, rewrites the row, or makes a second row.
    """
    same_id_same_job_returns_the_existing_row(FakeBackend(Flaw.NONE))


def test_same_id_same_job_returns_the_existing_row_on_sqlite() raises:
    """On the SQLite store: the same id with the same job at another priority, after the job moved
    on, is answered with the stored record as it is now, not created, writes nothing and leaves
    one row; an ended job is answered too, ended. Catches a resubmit that queues the job again,
    takes the new priority or state, rewrites the row, or makes a second row.
    """
    same_id_same_job_returns_the_existing_row(SqliteBackend())


def test_the_same_job_is_found_by_value_not_by_bytes_on_fake() raises:
    """On the in-memory fake: a row holding the same job in other bytes (fields in another order,
    an empty list left out) is the same job, and is left as it is. Catches an insert that
    compares the stored bytes with the ones it would write, and so calls the same job a conflict
    or writes it over.
    """
    the_same_job_is_found_by_value_not_by_bytes(FakeBackend(Flaw.NONE))


def test_the_same_job_is_found_by_value_not_by_bytes_on_sqlite() raises:
    """On the SQLite store: a row holding the same job in other bytes (fields in another order, an
    empty list left out) is the same job, and is left as it is. Catches an insert that compares
    the stored bytes with the ones it would write, and so calls the same job a conflict or
    writes it over.
    """
    the_same_job_is_found_by_value_not_by_bytes(SqliteBackend())


def test_same_id_different_job_is_a_conflict_on_fake() raises:
    """On the in-memory fake: the same id with a job that differs in any one field of the spec,
    each changed on its own, is a conflict, and the stored row is untouched. Catches an
    idempotency comparison that leaves a field of the spec out, and a conflict that writes the
    row.
    """
    same_id_different_job_is_a_conflict(FakeBackend(Flaw.NONE))


def test_same_id_different_job_is_a_conflict_on_sqlite() raises:
    """On the SQLite store: the same id with a job that differs in any one field of the spec, each
    changed on its own, is a conflict, and the stored row is untouched. Catches an idempotency
    comparison that leaves a field of the spec out, and a conflict that writes the row.
    """
    same_id_different_job_is_a_conflict(SqliteBackend())


def test_a_priority_only_difference_is_the_same_job_on_fake() raises:
    """On the in-memory fake: a resubmit that differs only in priority is the same job: not
    created, the stored priority kept, the row unwritten. Catches a priority taken as part of
    the job's identity, and a resubmit that changes the stored priority.
    """
    a_priority_only_difference_is_the_same_job(FakeBackend(Flaw.NONE))


def test_a_priority_only_difference_is_the_same_job_on_sqlite() raises:
    """On the SQLite store: a resubmit that differs only in priority is the same job: not created,
    the stored priority kept, the row unwritten. Catches a priority taken as part of the job's
    identity, and a resubmit that changes the stored priority.
    """
    a_priority_only_difference_is_the_same_job(SqliteBackend())


def test_a_retry_by_another_client_keeps_the_first_on_fake() raises:
    """On the in-memory fake: a retry of the same job from another client or from none is answered
    from the stored record with the first client and writes nothing; a job without an id is
    recorded with its client. Catches a retry from another client that conflicts or replaces the
    client, and a minted job that loses its client.
    """
    a_retry_by_another_client_keeps_the_first(FakeBackend(Flaw.NONE))


def test_a_retry_by_another_client_keeps_the_first_on_sqlite() raises:
    """On the SQLite store: a retry of the same job from another client or from none is answered
    from the stored record with the first client and writes nothing; a job without an id is
    recorded with its client. Catches a retry from another client that conflicts or replaces the
    client, and a minted job that loses its client.
    """
    a_retry_by_another_client_keeps_the_first(SqliteBackend())


def test_a_concurrent_insert_answers_from_the_job_it_made_on_fake() raises:
    """On the in-memory fake: a second writer records the id between this insert's read and its
    commit: the same job is answered from the second writer's record, a different one is a
    conflict, and neither writes over it. Catches an insert that overwrites a row that appeared
    after its read, or answers its own job where the stored one differs.
    """
    a_concurrent_insert_answers_from_the_job_it_made(FakeBackend(Flaw.NONE))


def test_a_concurrent_insert_answers_from_the_job_it_made_on_sqlite() raises:
    """On the SQLite store: a second writer records the id between this insert's read and its
    commit: the same job is answered from the second writer's record, a different one is a
    conflict, and neither writes over it. Catches an insert that overwrites a row that appeared
    after its read, or answers its own job where the stored one differs.
    """
    a_concurrent_insert_answers_from_the_job_it_made(SqliteBackend())


def test_a_read_handed_to_the_insert_is_not_made_again_on_fake() raises:
    """On the in-memory fake: a record the caller read of the id and handed to the insert is the
    answer, with no read of the id and no write; a stale read handed as nothing finds the row at
    commit and answers as insert_queued does. Catches an insert that reads the id again after it
    was handed the record, one that answers a handed record that is not the job's, and a stale
    read that overwrites.
    """
    a_read_handed_to_the_insert_is_not_made_again(FakeBackend(Flaw.NONE))


def test_a_read_handed_to_the_insert_is_not_made_again_on_sqlite() raises:
    """On the SQLite store: a record the caller read of the id and handed to the insert is the
    answer, with no read of the id and no write; a stale read handed as nothing finds the row at
    commit and answers as insert_queued does. Catches an insert that reads the id again after it
    was handed the record, one that answers a handed record that is not the job's, and a stale
    read that overwrites.
    """
    a_read_handed_to_the_insert_is_not_made_again(SqliteBackend())


def test_minted_ids_do_not_repeat_across_instances_on_fake() raises:
    """On the in-memory fake: two job stores minting ids over one store, 2000 jobs each, make 4000
    distinct ids of 32 lowercase hex digits and 4000 rows. Catches a minted id that repeats
    across instances, one that is not 32 lowercase hex digits, and an insert that overwrites a
    minted id's row.
    """
    minted_ids_do_not_repeat_across_instances(FakeBackend(Flaw.NONE))


def test_minted_ids_do_not_repeat_across_instances_on_sqlite() raises:
    """On the SQLite store: two job stores minting ids over one store, 2000 jobs each, make 4000
    distinct ids of 32 lowercase hex digits and 4000 rows. Catches a minted id that repeats
    across instances, one that is not 32 lowercase hex digits, and an insert that overwrites a
    minted id's row.
    """
    minted_ids_do_not_repeat_across_instances(SqliteBackend())


def test_a_minted_id_collision_is_retried_on_fake() raises:
    """On the in-memory fake: a minted id that is taken is minted again; a source that only gives
    taken ids is given up on after the minting budget, having written nothing. Catches a
    collision answered as a conflict or as a failure, a source that is never given up on, and a
    give-up that writes.
    """
    a_minted_id_collision_is_retried(FakeBackend(Flaw.NONE))


def test_a_minted_id_collision_is_retried_on_sqlite() raises:
    """On the SQLite store: a minted id that is taken is minted again; a source that only gives
    taken ids is given up on after the minting budget, having written nothing. Catches a
    collision answered as a conflict or as a failure, a source that is never given up on, and a
    give-up that writes.
    """
    a_minted_id_collision_is_retried(SqliteBackend())


def test_minting_stops_at_its_budget_on_fake() raises:
    """On the in-memory fake: the minting budget, draw by draw: a free id on the last allowed draw
    is taken, eight taken draws give up before a ninth, a source or store failure after a
    collision is that failure, an id another writer takes between the draw and the commit is
    drawn past, and a taken id whose row this build cannot read stays taken; nothing is written
    on a failure. Catches a budget off by one either way, a failure after a collision that is
    hidden or retried, a raced id that is overwritten, and an unreadable row taken for a free
    id.
    """
    minting_stops_at_its_budget(FakeBackend(Flaw.NONE))


def test_minting_stops_at_its_budget_on_sqlite() raises:
    """On the SQLite store: the minting budget, draw by draw: a free id on the last allowed draw is
    taken, eight taken draws give up before a ninth, a source or store failure after a collision
    is that failure, an id another writer takes between the draw and the commit is drawn past,
    and a taken id whose row this build cannot read stays taken; nothing is written on a
    failure. Catches a budget off by one either way, a failure after a collision that is hidden
    or retried, a raced id that is overwritten, and an unreadable row taken for a free id.
    """
    minting_stops_at_its_budget(SqliteBackend())


def main() raises:
    test_same_id_same_job_returns_the_existing_row_on_fake()
    test_same_id_same_job_returns_the_existing_row_on_sqlite()
    test_the_same_job_is_found_by_value_not_by_bytes_on_fake()
    test_the_same_job_is_found_by_value_not_by_bytes_on_sqlite()
    test_same_id_different_job_is_a_conflict_on_fake()
    test_same_id_different_job_is_a_conflict_on_sqlite()
    test_a_priority_only_difference_is_the_same_job_on_fake()
    test_a_priority_only_difference_is_the_same_job_on_sqlite()
    test_a_retry_by_another_client_keeps_the_first_on_fake()
    test_a_retry_by_another_client_keeps_the_first_on_sqlite()
    test_a_concurrent_insert_answers_from_the_job_it_made_on_fake()
    test_a_concurrent_insert_answers_from_the_job_it_made_on_sqlite()
    test_a_read_handed_to_the_insert_is_not_made_again_on_fake()
    test_a_read_handed_to_the_insert_is_not_made_again_on_sqlite()
    test_minted_ids_do_not_repeat_across_instances_on_fake()
    test_minted_ids_do_not_repeat_across_instances_on_sqlite()
    test_a_minted_id_collision_is_retried_on_fake()
    test_a_minted_id_collision_is_retried_on_sqlite()
    test_minting_stops_at_its_budget_on_fake()
    test_minting_stops_at_its_budget_on_sqlite()
    print("test_idempotency: PASS")
