"""Signal-driven graceful shutdown helpers for synchronous and asyncio programs."""

from __future__ import annotations

import asyncio
import math
import os
import selectors
import signal
import threading
import time
from collections.abc import Awaitable, Callable, Generator, Iterable
from contextlib import contextmanager, suppress
from types import FrameType

from libo11y.telemetry import ShutdownReport, Telemetry

type _SignalHandler = Callable[[int, FrameType | None], object]


def _default_signals() -> tuple[signal.Signals, ...]:
    sigs: list[signal.Signals] = [signal.SIGINT]
    if hasattr(signal, "SIGTERM"):
        sigs.append(signal.SIGTERM)
    return tuple(sigs)


@contextmanager
def _signal_handlers(
    signals: Iterable[signal.Signals] | None,
    trigger: Callable[[], None],
    *,
    has_stop_event: bool,
) -> Generator[None]:
    if threading.current_thread() is not threading.main_thread():
        if not has_stop_event:
            raise RuntimeError("signal shutdown requires the main thread or an explicit stop_event")
        yield
        return

    previous: dict[signal.Signals, _SignalHandler | int] = {}

    def handle(_signum: int, _frame: FrameType | None) -> None:
        trigger()

    try:
        for sig in dict.fromkeys(_default_signals() if signals is None else signals):
            handler = signal.getsignal(sig)
            if handler is None:
                raise RuntimeError(f"the previous handler for {sig.name} cannot be restored")
            signal.signal(sig, handle)
            previous[sig] = handler
        yield
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)


def _budget(telemetry: Telemetry, timeout: float | None) -> float:
    budget = telemetry.shutdown_timeout if timeout is None else timeout
    if not math.isfinite(budget) or budget < 0:
        raise ValueError("timeout must be finite and non-negative")
    return budget


def _wait_for_signal_or_stop(
    signals: Iterable[signal.Signals] | None,
    stop_event: threading.Event | None,
) -> None:
    """Wait without acquiring locks in the signal handler.

    Calling ``threading.Event.set()`` inside a signal handler on the main thread
    can self-deadlock if the signal interrupts ``threading.Event.wait()`` while
    the main thread holds the Event's non-reentrant condition lock. Writing one
    byte to a non-blocking self-pipe is lock-free.
    """
    if threading.current_thread() is not threading.main_thread():
        if stop_event is None:
            raise RuntimeError("signal shutdown requires the main thread or an explicit stop_event")
        stop_event.wait()
        return

    read_fd, write_fd = os.pipe()
    try:
        os.set_blocking(read_fd, False)
        os.set_blocking(write_fd, False)

        def wake() -> None:
            with suppress(OSError):
                os.write(write_fd, b"\x01")

        with (
            _signal_handlers(signals, wake, has_stop_event=stop_event is not None),
            selectors.DefaultSelector() as selector,
        ):
            selector.register(read_fd, selectors.EVENT_READ)
            while True:
                if stop_event is not None and stop_event.is_set():
                    return
                ready = selector.select(0.05 if stop_event is not None else None)
                if ready:
                    with suppress(OSError):
                        os.read(read_fd, 64)
                    return
    finally:
        with suppress(OSError):
            os.close(read_fd)
        with suppress(OSError):
            os.close(write_fd)


def shutdown_on_signals(
    telemetry: Telemetry,
    *,
    signals: Iterable[signal.Signals] | None = None,
    before_shutdown: Callable[[], object] | None = None,
    timeout: float | None = None,
    stop_event: threading.Event | None = None,
) -> ShutdownReport:
    """Wait for a signal or stop event, restore the handlers, and shut down.

    Time spent in before_shutdown reduces the time available for telemetry.
    If the callback raises, telemetry shuts down before the exception propagates.
    """
    budget = _budget(telemetry, timeout)
    _wait_for_signal_or_stop(signals, stop_event)

    deadline = time.monotonic() + budget
    try:
        if before_shutdown is not None:
            before_shutdown()
    finally:
        report = telemetry.shutdown(timeout=max(0.0, deadline - time.monotonic()))
    return report


async def ashutdown_on_signals(
    telemetry: Telemetry,
    *,
    signals: Iterable[signal.Signals] | None = None,
    before_shutdown: Callable[[], object] | None = None,
    timeout: float | None = None,
    stop_event: asyncio.Event | None = None,
) -> ShutdownReport:
    """Wait asynchronously, preserving existing event loop signal registrations."""
    budget = _budget(telemetry, timeout)
    loop = asyncio.get_running_loop()
    triggered = stop_event if stop_event is not None else asyncio.Event()

    def trigger() -> None:
        loop.call_soon_threadsafe(triggered.set)

    try:
        # asyncio does not expose existing loop signal callbacks for restoration.
        with _signal_handlers(signals, trigger, has_stop_event=stop_event is not None):
            await triggered.wait()
    except asyncio.CancelledError:
        await telemetry.ashutdown(timeout=budget)
        raise

    deadline = time.monotonic() + budget
    try:
        if before_shutdown is not None:
            result = before_shutdown()
            if isinstance(result, Awaitable):
                await result
    finally:
        report = await telemetry.ashutdown(timeout=max(0.0, deadline - time.monotonic()))
    return report
