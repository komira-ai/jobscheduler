# =============================================================================
# job_thread.mojo: the job port, served on a thread of its own.
#
# A request on the job port can wait on the store (a row lock another session
# holds, up to the store's statement timeout). Served from the thread that
# also watches the signals, such a request would keep SIGTERM from being seen
# until it ended; Rust serves the job port on a task of its own, beside the
# signal handling (crates/js-lease-server/src/server.rs, the `tokio::spawn`
# of `serve_both`), each connection on a task too. So the port steps on the
# thread `job-port` until it is told to stop, then drains there: the requests
# that run finish and are answered, no new one is taken, and `stop` returns
# once the drain is over.
#
# The thread serves the port's connections one request at a time.
# =============================================================================

from std.memory import ArcPointer

from async_rt.runtime.named_thread import NamedThread, ThreadBody
from atomic_alias import AtomicI32
from clock import Clock
from http_server.dispatch import CtxRequestDispatcher
from http_core.transport.grpc_emit import GrpcDispatch, GrpcStreamDispatch
from js_server.port import JobPort

comptime THREAD_NAME = "job-port"
"""The name of the thread that serves the job port."""


struct _Serve[D: CtxRequestDispatcher, G: GrpcDispatch & GrpcStreamDispatch, C: Clock & Copyable](ThreadBody):
    """The body of the thread: steps the port until `stop` holds 1, then
    drains it."""

    var port: JobPort[Self.D, Self.G, Self.C]
    var stop: ArcPointer[AtomicI32]
    var clock: Self.C
    var step_us: Int32

    def __init__(
        out self,
        var port: JobPort[Self.D, Self.G, Self.C],
        stop: ArcPointer[AtomicI32],
        clock: Self.C,
        step_us: Int32,
    ):
        self.port = port^
        self.stop = stop.copy()
        self.clock = clock.copy()
        self.step_us = step_us

    def run(mut self) raises:
        """Steps the port until told to stop, then drains it. A step that
        raises ends the stepping: the port is drained all the same, and the
        step's error is raised after the drain, for `stop` to raise."""
        var failure = Optional[String]()
        while self.stop[].load() == Int32(0):
            try:
                _ = self.port.step(self.step_us)
            except e:
                failure = String(e)
                break
        _ = self.port.drain(self.clock, self.step_us)
        if failure:
            raise Error("the job port: " + failure.value())


struct JobThread[D: CtxRequestDispatcher, G: GrpcDispatch & GrpcStreamDispatch, C: Clock & Copyable](Movable):
    """The job port on the thread `job-port`."""

    var _thread: Optional[NamedThread[_Serve[Self.D, Self.G, Self.C]]]
    var _stop: ArcPointer[AtomicI32]

    def __init__(out self, var port: JobPort[Self.D, Self.G, Self.C], clock: Self.C, step_us: Int32) raises:
        """Starts serving `port`, each step waiting up to `step_us`
        microseconds for an event; its drain reads `clock`. Raises when the
        thread cannot be started."""
        self._stop = ArcPointer[AtomicI32](AtomicI32(Int32(0)))
        self._thread = Optional(
            NamedThread[_Serve[Self.D, Self.G, Self.C]](
                String(THREAD_NAME), _Serve[Self.D, Self.G, Self.C](port^, self._stop, clock, step_us)
            )
        )

    def stop(mut self) raises:
        """Tells the thread to stop taking requests and waits while it drains
        the port (the requests that run are answered). Raises what serving or
        draining the port raised. A second call does nothing."""
        if not self._thread:
            return
        self._stop[].store(Int32(1))
        var thread = self._thread.take()
        _ = thread.join()
