# =============================================================================
# store.mojo: `TreeStore`: ensure, pin, evict and sweep.
#
# The port of crates/js-treestore/src/store.rs and store/place.rs. See the
# package's `__init__.mojo` for the layout under the directory, the eviction
# rule and the crash safety; this file is the code.
#
# Differences from the Rust code:
#   - One caller. The Mojo store is a value one thread uses (the agent's bundle
#     work runs on a one-worker lane), so it has no mutex and no condition
#     variable, no flight shared between callers of one blob, no placement
#     lock, no reservation of bytes for a tree on its way in, no `doomed` mark
#     and no waiting count, and `TreeStats` has no `in_flight` and no
#     `waiting`. A tree in place that the store holds as current is a hit
#     before a build starts, so the Rust branch of a placement that finds the
#     winner of a race there is not here: a tree in place that the store did
#     not make is always a `Conflict`.
#   - No panic guards. Mojo has no unwinding; a raise is cleaned up where it is
#     caught, which is where Rust's guards did the same for an `Err`.
#   - The extractor is the injected `Unpacker`; the clock is komira's `Clock`
#     (milliseconds are its nanoseconds over a million); the free-space reading
#     and the crash hook are the `SpaceReader` and `CrashHook` values the store
#     owns.
#   - The names of the files made for a tree in flight are `<name>-<n>`: Rust
#     put the process id between, which komira's `libc` cannot read, and the
#     directory's lock makes one store the only user of `tmp/`, `stage/` and
#     `trash/`, which the next start empties.
#   - The lock is an `flock` on `<dir>/lock` through komira's `libc`.
#   - The table is a list searched in order: it is as long as the trees the
#     budget holds.
# =============================================================================

from clock import Clock
from js_bundle import DiffId
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.fd_calls import FlockAnswer, FlockMode, flock_try
from libc.owned_fd import OwnedFd
from libc.path_calls import lstat

from ._disk import (
    create_exclusive,
    exists_path,
    is_dir_path,
    make_dir,
    make_dirs,
    names,
    names_or_none,
    remove_file,
    remove_tree,
    rename_path,
    sync_dir,
    sync_fd,
    write_fd,
)
from .error import ErrorKind, Step, StoreError
from .record import Record
from .sealer import Sealed, Sealer
from .seams import CrashHook, SpaceReader
from .source import BlobRef, LayerSource
from .unpacker import Unpacker
from .values import (
    EXTRACTOR_VERSION,
    Config,
    Ready,
    RunId,
    TreeHandle,
    TreeStats,
    TreeWanted,
    _Entry,
    _Found,
    _PartSink,
)

struct TreeStore[
    C: Clock,
    S: Sealer,
    L: LayerSource,
    U: Unpacker,
    R: SpaceReader,
    H: CrashHook,
](Movable):
    """Sealed trees extracted from layer blobs, within a budget. One caller at
    a time: every method that changes the store takes it mutably."""

    var sealer: Self.S
    """The sealer (public so a test reads its fake's counters)."""
    var source: Self.L
    """The layer source."""
    var unpacker: Self.U
    """The extractor."""
    var space: Self.R
    """The free-space reading."""
    var hook: Self.H
    """The crash hook."""
    var _dir: String
    var _cfg: Config
    var _clock: Self.C
    var _entries: List[_Entry]
    var _next: UInt64
    var _next_seq: UInt64
    # Held for the life of the store: a second open of the directory is refused.
    var _lock: OwnedFd

    def __init__(
        out self,
        *,
        var dir: String,
        var source: Self.L,
        var sealer: Self.S,
        var unpacker: Self.U,
        var clock: Self.C,
        var space: Self.R,
        var hook: Self.H,
        var cfg: Config,
        var lock: OwnedFd,
    ):
        """Assembles a store that holds `lock`; `open` is the way to make one."""
        self.sealer = sealer^
        self.source = source^
        self.unpacker = unpacker^
        self.space = space^
        self.hook = hook^
        self._dir = dir^
        self._cfg = cfg^
        self._clock = clock^
        self._entries = List[_Entry]()
        self._next = 0
        self._next_seq = 0
        self._lock = lock^

    @staticmethod
    def open(
        dir: String,
        var source: Self.L,
        var sealer: Self.S,
        var unpacker: Self.U,
        var clock: Self.C,
        var space: Self.R,
        var hook: Self.H,
        var cfg: Config,
        live: List[RunId],
    ) raises StoreError -> Self:
        """Opens the directory, which one store at a time may hold (a second
        open is refused with `ErrorKind.LOCKED`), and sweeps what a crash left:
        `tmp/`, `stage/` and `trash/` are emptied, a tree without a valid record
        is deleted, pins of runs not in `live` and pin directories of trees that
        are gone are dropped.

        Trees found are ordered by the age of their record (when it was made,
        not when the tree was last used) and all count as just used, so none is
        evictable for the minimum age after a start. Until then a store over its
        budget, or started with a smaller one, answers `NO_SPACE` to a new tree
        rather than evict.

        Raises when a directory cannot be made or read, or the directory is held
        by another store."""
        make_dirs(dir)
        var lock = _take_lock(dir)
        make_dir(dir + "/trees", 0o711)
        for sub in ["tmp", "stage", "trash", "pins"]:
            make_dir(dir + "/" + String(sub), 0o700)
        var store = Self(
            dir=dir,
            source=source^,
            sealer=sealer^,
            unpacker=unpacker^,
            clock=clock^,
            space=space^,
            hook=hook^,
            cfg=cfg^,
            lock=lock^,
        )
        store._sweep(live)
        return store^

    # ---- names -------------------------------------------------------------

    def _now(self) -> UInt64:
        return self._clock.now_ns() // 1_000_000

    def _tree_path(self, diff_id: DiffId) -> String:
        return self._dir + "/trees/" + diff_id.hex()

    def _record_path(self, diff_id: DiffId) -> String:
        return self._dir + "/trees/" + diff_id.hex() + ".sealed"

    def _unique(mut self, parent: String, name: String) -> String:
        """A name no other file of the store uses: the name and a counter."""
        var n = self._next
        self._next += 1
        return self._dir + "/" + parent + "/" + name + "-" + String(n)

    def _reached(mut self, step: Step) raises StoreError:
        if self.hook.stop(step):
            raise StoreError.crashed(step)

    def _find(self, diff_id: DiffId) -> Int:
        for i in range(len(self._entries)):
            if self._entries[i].diff_id == diff_id:
                return i
        return -1

    def _touch(mut self, idx: Int):
        self._next_seq += 1
        self._entries[idx].seq = self._next_seq
        self._entries[idx].last_use_ms = self._now()

    def _used(self) -> UInt64:
        var total = UInt64(0)
        for i in range(len(self._entries)):
            total += self._entries[i].bytes
        return total

    def _kept(self, diff_id: DiffId) -> Bool:
        for i in range(len(self._cfg.keep)):
            if self._cfg.keep[i] == diff_id:
                return True
        return False

    # ---- deleting ----------------------------------------------------------

    def _discard(mut self, path: String):
        """Clears immutability and deletes; failures leave the rest for the
        next start's sweep."""
        try:
            self.sealer.unseal_for_delete(path)
        except:
            pass
        if is_dir_path(path):
            remove_tree(path)
        else:
            remove_file(path)

    def _forget_files(self, diff_id: DiffId):
        """Removes a tree's record and pin directory."""
        remove_file(self._record_path(diff_id))
        remove_tree(self._dir + "/pins/" + diff_id.hex())

    def _seal_again(mut self, tree: String, var error: StoreError) -> StoreError:
        """Puts the seal back on a tree that stays in place after `error`:
        that error, or the two if the seal fails too."""
        try:
            _ = self.sealer.seal(tree)
            return error^
        except again:
            return StoreError.cleanup(error, StoreError.seal(again.message))

    def _trash_tree(mut self, diff_id: DiffId) raises StoreError:
        """Moves a tree out of its place and deletes it with its record and
        pins. A tree that is already gone counts as moved. A tree that will not
        move is unsealed (an immutable directory may refuse to move) and moved
        again; if it still will not move, or could not be unsealed, it is sealed
        again, so that a tree that stays in place stays immutable, and the error
        says so if that fails too. Once the move has happened what is left of
        the deletion is for the next start's sweep."""
        var tree = self._tree_path(diff_id)
        var dest = self._unique("trash", diff_id.hex())
        var first = rename_path(tree, dest)
        if first:
            if not exists_path(tree):
                self._forget_files(diff_id)
                return
            var error = Optional[StoreError]()
            try:
                self.sealer.unseal_for_delete(tree)
            except e:
                error = Optional[StoreError](StoreError.seal(e.message))
            if not error:
                var second = rename_path(tree, dest)
                if second:
                    error = Optional[StoreError](
                        StoreError.io("move tree to trash", second.value())
                    )
            if error:
                raise self._seal_again(tree, error.take())
        self._forget_files(diff_id)
        self._discard(dest)

    def _delete_tree(mut self, diff_id: DiffId) raises StoreError:
        """Deletes a tree and, if that succeeds, takes it out of the table; a
        tree that could not be deleted stays counted."""
        self._trash_tree(diff_id)
        var idx = self._find(diff_id)
        if idx >= 0:
            _ = self._entries.pop(idx)

    def _make_room(mut self, incoming: UInt64) raises StoreError:
        """Makes room for `incoming` more bytes, evicting, least recently used
        first, until they fit the budget and the volume is over the low-water
        mark. Trees that are pinned, kept or used within the minimum age are not
        candidates."""
        while True:
            var used = self._used()
            var sum = used + incoming
            if sum < used:
                sum = UInt64.MAX
            var over_budget = sum > self._cfg.budget_bytes
            var over_free = self.space.free_bytes() < self._cfg.low_water_free_bytes
            if not (over_budget or over_free):
                return
            var now = self._now()
            var victim = -1
            for i in range(len(self._entries)):
                ref entry = self._entries[i]
                var age = UInt64(0)
                if now > entry.last_use_ms:
                    age = now - entry.last_use_ms
                var eligible = (
                    len(entry.pins) == 0
                    and not self._kept(entry.diff_id)
                    and age >= self._cfg.min_age_ms
                )
                if eligible and (victim < 0 or entry.seq < self._entries[victim].seq):
                    victim = i
            if victim < 0:
                raise StoreError.no_space(incoming, used, self._cfg.budget_bytes)
            var id = self._entries[victim].diff_id.copy()
            self._delete_tree(id)

    # ---- pins --------------------------------------------------------------

    def _pin(mut self, diff_id: DiffId, run: RunId) raises StoreError -> TreeHandle:
        """Adds `run`'s pin to a present, current tree."""
        var idx = self._find(diff_id)
        if idx < 0 or self._entries[idx].version != self._cfg.extractor_version:
            raise StoreError.absent(diff_id.as_str())
        for i in range(len(self._entries[idx].pins)):
            if self._entries[idx].pins[i] == run.as_str():
                raise StoreError.already_pinned()
        var dir = self._dir + "/pins/" + diff_id.hex()
        make_dir(dir, 0o700)
        var file = create_exclusive(dir + "/" + run.as_str(), 0o600, "create pin")
        sync_fd(file.raw(), "sync pin")
        _ = file^
        sync_dir(dir)
        self._entries[idx].pins.append(run.as_str())
        self._touch(idx)
        return TreeHandle(
            diff_id=diff_id.copy(), run=run.copy(), path=self._tree_path(diff_id)
        )

    def pin(mut self, diff_id: DiffId, run: RunId) raises StoreError -> TreeHandle:
        """Pins a present tree for a run, durably, before its path is given to
        the run.

        Raises `ABSENT` when the tree is not present or is stale,
        `ALREADY_PINNED` when the run pins it, or an `IO` failure when the pin
        file cannot be made."""
        return self._pin(diff_id, run)

    def unpin(mut self, var tree: TreeHandle):
        """Ends a run's pin."""
        var idx = self._find(tree._diff_id)
        if idx >= 0:
            var kept = List[String]()
            for i in range(len(self._entries[idx].pins)):
                if self._entries[idx].pins[i] != tree._run.as_str():
                    kept.append(self._entries[idx].pins[i])
            self._entries[idx].pins = kept^
        remove_file(
            self._dir + "/pins/" + tree._diff_id.hex() + "/" + tree._run.as_str()
        )

    # ---- making a tree -----------------------------------------------------

    def _write_record(mut self, diff_id: DiffId, record: Record) raises StoreError:
        var final_path = self._record_path(diff_id)
        var temp = self._unique("tmp", "record")
        var file = create_exclusive(temp, 0o600, "create record")
        write_fd(file.raw(), Span(record.to_bytes()), "write record")
        sync_fd(file.raw(), "sync record")
        _ = file^
        var moved = rename_path(temp, final_path)
        if moved:
            raise StoreError.io("place record", moved.value())
        sync_dir(self._dir + "/trees")

    def _fetch(mut self, blob: BlobRef, part: String) raises StoreError:
        """Fetches the blob into `part` and checks that it is exactly the blob
        asked for. Nothing reads the file before this returns."""
        var file = create_exclusive(part, 0o600, "create blob file")
        var sink = _PartSink(file^, blob.size)
        try:
            self.source.fetch(blob, sink)
        except e:
            raise StoreError.fetch(e.message)
        sync_fd(sink.fd.raw(), "sync blob file")
        var got = sink.digest_text()
        if sink.got != blob.size or got != blob.digest.as_str():
            raise StoreError.blob(blob.digest.as_str(), got, sink.got)

    def _seal(mut self, stage: String) raises StoreError -> Sealed:
        try:
            return self.sealer.seal(stage)
        except e:
            raise StoreError.seal(e.message)

    def _build(
        mut self, want: TreeWanted, part: String, stage: String, run: Optional[RunId]
    ) raises StoreError -> Optional[TreeHandle]:
        self._fetch(want.blob, part)
        self._reached(Step.FETCHED)
        make_dir(stage, 0o700)
        self._reached(Step.STAGED)
        try:
            self.unpacker.unpack_layer(
                part, want.encoding, stage, want.diff_id, want.limits
            )
        except e:
            raise StoreError.unpack(e.message)
        self._reached(Step.UNPACKED)
        var sealed = self._seal(stage)
        self._reached(Step.SEALED)
        self._make_room(sealed.bytes)
        return self._place(want, stage, sealed.bytes, run)

    def _check_fits(self, want: TreeWanted) raises StoreError:
        """A tree that cannot fit the budget at all is refused before anything
        is fetched."""
        var expected = UInt64(0)
        if want.expected_bytes:
            expected = want.expected_bytes.value()
        if expected > self._cfg.budget_bytes:
            raise StoreError.no_space(expected, self._used(), self._cfg.budget_bytes)

    def _lead(
        mut self,
        want: TreeWanted,
        stale: Bool,
        run: Optional[RunId],
        stage: String,
        part: String,
    ) raises StoreError -> Optional[TreeHandle]:
        """Replaces a stale tree (it stays in the table, counted, if its
        deletion fails), builds, and cleans up after a failure."""
        var result = Optional[TreeHandle]()
        try:
            if stale:
                self._delete_tree(want.diff_id)
            result = self._build(want, part, stage, run)
        except e:
            if e.kind() == ErrorKind.CRASHED:
                raise e.copy()
            self._clean_up(stage, part)
            raise e.copy()
        self._clean_up(stage, part)
        return result^

    def _clean_up(mut self, stage: String, part: String):
        if exists_path(stage):
            self._discard(stage)
        remove_file(part)

    def _ensure(
        mut self, want: TreeWanted, run: Optional[RunId]
    ) raises StoreError -> Optional[TreeHandle]:
        var idx = self._find(want.diff_id)
        var stale = False
        if idx >= 0:
            if self._entries[idx].version == self._cfg.extractor_version:
                self._touch(idx)
                if run:
                    return Optional[TreeHandle](self._pin(want.diff_id, run.value()))
                return None
            if len(self._entries[idx].pins) > 0:
                raise StoreError.busy()
            stale = True
        self._check_fits(want)
        var stage = self._unique("stage", want.diff_id.hex())
        var part = self._unique("tmp", "part")
        return self._lead(want, stale, run, stage, part)

    def ensure(mut self, want: TreeWanted) raises StoreError -> Ready:
        """The tree for `want`, extracted from its blob if it is not present,
        or was made by an older extractor.

        Trees are named by their diff id alone: a tree that is present answers
        whatever blob digest and limits the caller gives, as the content is the
        same by definition of the diff id. The path is not pinned; use
        `ensure_pinned` to use it.

        Raises when the source fails, the blob is not the one asked for, the
        layer breaks a rule or is not the one the diff id names, sealing or a
        file-system call fails, no room can be made (`NO_SPACE`), the tree is
        stale and pinned (`BUSY`), or a tree this store does not hold is in the
        way (`CONFLICT`)."""
        _ = self._ensure(want, Optional[RunId]())
        return Ready(want.diff_id.copy(), self._tree_path(want.diff_id))

    def ensure_pinned(mut self, want: TreeWanted, run: RunId) raises StoreError -> TreeHandle:
        """As `ensure`, and pins the tree for `run` in the same step, so it
        cannot be evicted between the two. Also raises `ALREADY_PINNED` when the
        run pins it."""
        var handle = self._ensure(want, Optional[RunId](run.copy()))
        if handle:
            return handle.take()
        raise StoreError.absent(want.diff_id.as_str())  # cov: unreachable `_ensure` given a run returns its handle or raises

    def trim(mut self) raises StoreError:
        """Evicts until the budget and the low-water mark hold, as far as it
        can. Raises `NO_SPACE` when what is left is pinned, kept or too
        recently used, or an eviction fails."""
        self._make_room(0)

    def stats(self) -> TreeStats:
        """Counters."""
        var pinned = 0
        for i in range(len(self._entries)):
            if len(self._entries[i].pins) > 0:
                pinned += 1
        return TreeStats(len(self._entries), self._used(), pinned)

    # ---- placing -----------------------------------------------------------

    def _record_placed(mut self, want: TreeWanted, sealed_bytes: UInt64) raises StoreError:
        """The steps between the rename and the table entry."""
        sync_dir(self._dir + "/trees")
        self._reached(Step.RENAMED)
        var record = Record(
            want.diff_id.as_str(),
            want.blob.digest.as_str(),
            self._cfg.extractor_version,
            sealed_bytes,
        )
        self._write_record(want.diff_id, record)
        self._reached(Step.RECORDED)

    def _place(
        mut self,
        want: TreeWanted,
        stage: String,
        sealed_bytes: UInt64,
        run: Optional[RunId],
    ) raises StoreError -> Optional[TreeHandle]:
        """Places the sealed stage as the tree, records it and enters it in the
        table. A tree already in place that this store does not hold is not
        ours to take for the new content: `CONFLICT`."""
        var target = self._tree_path(want.diff_id)
        var moved = Optional[StoreError]()
        var first = rename_path(stage, target)
        if first:
            # A sealed directory may refuse to move (macOS refuses to rename an
            # immutable one).
            if exists_path(stage) and not exists_path(target):
                moved = self._move_unsealed(stage, target)
            else:
                moved = Optional[StoreError](StoreError.io("place tree", first.value()))
        if moved:
            if exists_path(target):
                raise StoreError.conflict(want.diff_id.as_str())
            raise moved.take()
        var failed = Optional[StoreError]()
        try:
            self._record_placed(want, sealed_bytes)
        except e:
            failed = Optional[StoreError](e.copy())
        if failed:
            var error = failed.take()
            if error.kind() == ErrorKind.CRASHED:
                raise error^
            # Out of the way, with its record, so that a retry can place it.
            try:
                self._trash_tree(want.diff_id)
            except cleanup:
                raise StoreError.cleanup(error, cleanup)
            raise error^
        self._next_seq += 1
        self._entries.append(
            _Entry(
                want.diff_id.copy(),
                sealed_bytes,
                self._cfg.extractor_version,
                List[String](),
                self._next_seq,
                self._now(),
            )
        )
        if run:
            return Optional[TreeHandle](self._pin(want.diff_id, run.value()))
        return None

    def _move_unsealed(mut self, stage: String, target: String) -> Optional[StoreError]:
        """Moves a sealed stage that would not move into place `target`:
        unsealed, moved, and sealed again where it now stands, as `Sealer.seal`
        accepts a tree in place. If the unsealing or the second move fails, the
        stage is sealed again where it is (the error says so if that fails too);
        if the seal in place fails, the tree is moved back to the stage and that
        error is returned, so nothing unsealed is ever left in `trees/`."""
        var error = Optional[StoreError]()
        try:
            self.sealer.unseal_for_delete(stage)
        except e:
            error = Optional[StoreError](StoreError.seal(e.message))
        if not error:
            var second = rename_path(stage, target)
            if second:
                error = Optional[StoreError](StoreError.io("place tree", second.value()))
        if error:
            return Optional[StoreError](self._seal_again(stage, error.take()))
        try:
            _ = self.sealer.seal(target)
        except why:
            _ = rename_path(target, stage)
            return Optional[StoreError](StoreError.seal(why.message))
        return None

    # ---- start -------------------------------------------------------------

    def _sweep(mut self, live: List[RunId]) raises StoreError:
        """Empties `tmp/`, `stage/` and `trash/`, deletes trees without a valid
        record, drops pins of runs that are not live, and enters the trees
        found, oldest record first."""
        for scratch in ["tmp", "stage", "trash"]:
            var parent = self._dir + "/" + String(scratch)
            for name in names(parent):
                self._discard(parent + "/" + name)
        var found = List[_Found]()
        for name in names(self._dir + "/trees"):
            self._sweep_one(name, live, found)
        # Oldest record first; equal ages keep the order of the names.
        for i in range(1, len(found)):
            var at = i
            while at > 0 and found[at].made_ns < found[at - 1].made_ns:
                var moved = found[at].copy()
                found[at] = found[at - 1].copy()
                found[at - 1] = moved^
                at -= 1
        var now = self._now()
        var kept = List[String]()
        for i in range(len(found)):
            self._next_seq += 1
            kept.append(found[i].diff_id.hex())
            self._entries.append(
                _Entry(
                    found[i].diff_id.copy(),
                    found[i].record.bytes,
                    found[i].record.extractor_version,
                    found[i].pins.copy(),
                    self._next_seq,
                    now,
                )
            )
        for name in names(self._dir + "/pins"):
            var held = False
            for k in kept:
                if k == name:
                    held = True
            if not held:
                remove_tree(self._dir + "/pins/" + name)

    def _sweep_one(
        mut self, name: String, live: List[RunId], mut found: List[_Found]
    ) raises StoreError:
        """One name under `trees/` at start."""
        var path = self._dir + "/trees/" + name
        if not name.endswith(".sealed"):
            self._sweep_tree(name, live, found)
            return
        # A record is kept for its tree, which is handled under the tree's own
        # name.
        var hex = String(name[byte=0 : name.byte_length() - 7])
        if not is_dir_path(self._dir + "/trees/" + hex):
            remove_file(path)

    def _sweep_tree(
        mut self, name: String, live: List[RunId], mut found: List[_Found]
    ) raises StoreError:
        var path = self._dir + "/trees/" + name
        var diff_id = Optional[DiffId]()
        var record = Optional[Record]()
        try:
            var parsed = DiffId.parse("sha256:" + name)
            record = Record.read(self._record_path(parsed), parsed.as_str())
            diff_id = Optional[DiffId](parsed^)
        except:
            pass
        if not diff_id or not record:
            # Junk, a torn tree (renamed, never recorded) or a record that does
            # not parse: refetching is cheaper than proving it complete.
            try:
                self.sealer.unseal_for_delete(path)
            except:
                pass
            var dest = self._unique("trash", name)
            var moved = rename_path(path, dest)
            if moved:
                raise StoreError.io("move torn tree to trash", moved.value())
            remove_file(self._dir + "/trees/" + name + ".sealed")
            self._discard(dest)
            return
        var id = diff_id.take()
        var pin_dir = self._dir + "/pins/" + id.hex()
        var pins = List[String]()
        for pin in names_or_none(pin_dir):
            var keep = False
            try:
                var run = RunId.new(pin)
                for l in live:
                    if l == run:
                        keep = True
            except:
                pass
            if keep:
                pins.append(pin)
            else:
                remove_file(pin_dir + "/" + pin)
        # A record that vanished since it was read is dated at the epoch: the
        # tree is then the first to go.
        var made = 0
        try:
            var stat = lstat(self._record_path(id))
            if stat:
                made = stat.value().mtime_ns
        except:
            pass
        found.append(_Found(made, id^, record.take(), pins^))


def _take_lock(dir: String) raises StoreError -> OwnedFd:
    """Opens `<dir>/lock` and takes its exclusive `flock` without waiting; a
    store that holds it refuses a second one (`LOCKED`)."""
    var fd = create_lock_file(dir)
    var held = True
    try:
        held = flock_try(fd.raw(), FlockMode.EXCLUSIVE) == FlockAnswer.HELD
    except:
        held = True
    if held:
        raise StoreError.locked(dir)
    return fd^


def create_lock_file(dir: String) raises StoreError -> OwnedFd:
    """Opens the lock file of `dir` for writing, making it with mode 0600
    when it is not there."""
    var text = String()
    var failed = False
    try:
        return openat(
            at_cwd(), dir + "/lock", OpenFlags.WRITE_ONLY | OpenFlags.CREATE, 0o600
        )
    except e:
        text = String(e)
        failed = True
    raise StoreError.io("open lock file", text^)
