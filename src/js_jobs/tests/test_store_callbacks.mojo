# =============================================================================
# test_store_callbacks.mojo: the pure helpers of the callback delivery
# (store/callbacks.mojo): the webhook id's encoding, the due entry and the row
# it names, and the operations of a callback's put and delete.
#
# The ported test of crates/js-jobs/src/store/callbacks.rs
# (`a_webhook_id_is_base64url_without_padding`), and tests of the helpers that
# the Rust store's suite reaches through `JobStore` (the row/entry moves).
# Differences from the Rust code: the suite's tests of the store itself (claim,
# answer, boot) are in the js_jobs_suite package; these tests call the helpers
# directly.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import Cond, StoreTime, Txn
from js_types import CallbackAnswer, JobId, SigningKey

from js_jobs import keys
from js_jobs._time import secs_ns
from js_jobs.callback import CallbackKey, JobCallback
from js_jobs.callback_record import CallbackRecord
from js_jobs.store.callbacks import (
    base64url,
    delete_callback,
    entry_of,
    put_callback,
    row_of,
)


def _at(secs: UInt64) -> StoreTime:
    return StoreTime(secs_ns(secs))


def _pending() raises -> CallbackRecord:
    """The armed row of the job `job-1` made due at 100 s, its deadline at 160 s."""
    var key = SigningKey.new(List[UInt8](length=32, fill=UInt8(ord("k"))))
    var asked = JobCallback(
        url="https://hooks.example/js-done/secret-ref?token=t",
        key=CallbackKey.Key(key.copy()),
        deadline_seconds=Optional[UInt32](UInt32(60)),
    )
    var armed = CallbackRecord.armed(
        JobId.parse("job-1"), asked, key^, String("d2ViaG9vaw")
    )
    var due = armed.due(_at(100), _at(10_000))
    assert_true(Bool(due))
    return due.value().copy()


def test_a_webhook_id_is_base64url_without_padding() raises:
    """The base64url of 16 bytes against the reference encodings of RFC 4648's
    alphabet: all zeros, all ones, and bytes that use the last two characters
    (`-` and `_`), which standard base64 writes `+` and `/`.
    Catches the standard alphabet, padding written, and the last byte's two
    characters dropped or extended."""
    assert_equal(
        base64url(List[UInt8](length=16, fill=UInt8(0))),
        String("AAAAAAAAAAAAAAAAAAAAAA"),
    )
    assert_equal(
        base64url(List[UInt8](length=16, fill=UInt8(0xFF))),
        String("_____________________w"),
    )
    var bits = List[UInt8](length=16, fill=UInt8(0xFB))
    bits[15] = UInt8(0xEF)
    assert_equal(base64url(bits), String("-_v7-_v7-_v7-_v7-_v77w"))
    var counted = List[UInt8]()
    for i in range(16):
        counted.append(UInt8(i))
    assert_equal(base64url(counted), String("AAECAwQFBgcICQoLDA0ODw"))


def test_a_due_entry_names_the_row_it_points_at() raises:
    """The row of a pending callback's due entry is its `callback/<id>` row; an
    entry with no id, a bad id, or another space names no row.
    Catches an entry read from the wrong part of its key, and a later build's
    entry that is mistaken for a row."""
    var row = _pending()
    var entry = entry_of(row)
    assert_true(Bool(entry))
    var id = JobId.parse("job-1")
    assert_equal(entry.value(), keys.callback_due(_at(100), id))
    var named = row_of(entry.value())
    assert_true(Bool(named))
    assert_equal(named.value(), keys.callback(id))
    assert_false(Bool(row_of(String("idx/callback/due/0000"))))
    assert_false(Bool(row_of(String("idx/callback/due/0000/bad id"))))
    assert_false(Bool(row_of(String("job/job-1"))))


def test_a_delivered_row_has_no_due_entry() raises:
    """A row that is not pending has no due entry.
    Catches a delivered callback that keeps being claimed."""
    var done = _pending().answered(CallbackAnswer.Delivered(), _at(101))
    assert_false(Bool(entry_of(done)))


def test_a_pending_row_is_put_with_its_due_entry() raises:
    """The put of a pending row writes the row, then its entry (empty, on any
    version), in that order.
    Catches an entry written before its row, and one written with a value."""
    var txn = put_callback(
        Txn(), Optional[CallbackRecord](), _pending(), Cond.any()
    )
    assert_equal(len(txn.ops), 2)
    var id = JobId.parse("job-1")
    assert_true(txn.ops[0].is_put())
    assert_equal(txn.ops[0].key, keys.callback(id))
    assert_true(txn.ops[1].is_put())
    assert_equal(txn.ops[1].key, keys.callback_due(_at(100), id))
    assert_equal(len(txn.ops[1].value), 0)


def test_an_answer_moves_the_due_entry() raises:
    """The put of an answered row writes the row and deletes the entry of the
    row it replaces; a row that stays pending at the same instant keeps its
    entry, written again, and deletes none.
    Catches an entry left behind by a delivery, and an entry deleted and put
    again for a row whose instant did not move."""
    var before = _pending()
    var done = before.copy().answered(CallbackAnswer.Delivered(), _at(101))
    var id = JobId.parse("job-1")
    var moved = put_callback(
        Txn(), Optional[CallbackRecord](before.copy()), done, Cond.any()
    )
    assert_equal(len(moved.ops), 2)
    assert_true(moved.ops[0].is_put())
    assert_true(moved.ops[1].is_delete())
    assert_equal(moved.ops[1].key, keys.callback_due(_at(100), id))
    var same = put_callback(
        Txn(),
        Optional[CallbackRecord](before.copy()),
        before.copy(),
        Cond.any(),
    )
    assert_equal(len(same.ops), 2)
    assert_true(same.ops[0].is_put())
    assert_true(same.ops[1].is_put())


def test_a_deleted_row_takes_its_due_entry_with_it() raises:
    """The delete of a row read as pending also deletes its entry; a row that
    was not read (one this build cannot decode) deletes the row alone.
    Catches an entry that outlives its row."""
    var id = JobId.parse("job-1")
    var key = keys.callback(id)
    var with_entry = delete_callback(
        Txn(), key, Optional[CallbackRecord](_pending()), Cond.any()
    )
    assert_equal(len(with_entry.ops), 2)
    assert_true(with_entry.ops[0].is_delete())
    assert_equal(with_entry.ops[0].key, key)
    assert_equal(with_entry.ops[1].key, keys.callback_due(_at(100), id))
    var alone = delete_callback(
        Txn(), key, Optional[CallbackRecord](), Cond.any()
    )
    assert_equal(len(alone.ops), 1)


def main() raises:
    test_a_webhook_id_is_base64url_without_padding()
    test_a_due_entry_names_the_row_it_points_at()
    test_a_delivered_row_has_no_due_entry()
    test_a_pending_row_is_put_with_its_due_entry()
    test_an_answer_moves_the_due_entry()
    test_a_deleted_row_takes_its_due_entry_with_it()
    print("test_store_callbacks: PASS")
