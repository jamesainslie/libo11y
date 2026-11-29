"""Shared context manager recording Exception and BaseException without suppressing them."""

from __future__ import annotations

from collections.abc import Callable
from types import TracebackType


class ErrorGuard:
    """Record or handle any Exception or BaseException exiting a block without suppressing it.

    Shared across HTTP, gRPC, Connect, and DB-API instrumentation so every
    integration records ``BaseException`` subclasses such as ``SystemExit`` or
    ``asyncio.CancelledError`` uniformly without duplicating ``__exit__`` guards.
    """

    __slots__ = ("_ignore", "_on_error", "_on_exit", "error")

    def __init__(
        self,
        on_error: Callable[[BaseException], None] | None = None,
        *,
        on_exit: Callable[[BaseException | None], None] | None = None,
        ignore: tuple[type[BaseException], ...] = (),
    ) -> None:
        self._on_error = on_error
        self._on_exit = on_exit
        self._ignore = ignore
        self.error: BaseException | None = None

    def __enter__(self) -> ErrorGuard:
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        del exc_type, tb
        if exc is not None and not isinstance(exc, self._ignore):
            if self.error is None:
                self.error = exc
            if self._on_error is not None:
                self._on_error(exc)
        if self._on_exit is not None:
            self._on_exit(exc)
