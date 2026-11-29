"""service.instance.id derivation matching conformance/vectors/instance-id.json."""

from __future__ import annotations

import os
import threading
import uuid
from typing import Final

INSTANCE_ID_NAMESPACE: Final[uuid.UUID] = uuid.UUID("4d63009a-8d0f-11ee-aad7-4c796ed8e320")

_FALLBACK_LOCK = threading.Lock()
_fallback_pid: int | None = None
_fallback_id: str | None = None


def derive_instance_id(
    pod_uid: str = "",
    pod_name: str = "",
    namespace: str = "",
) -> str | None:
    """Derive a deterministic service.instance.id from Kubernetes pod identity.

    Returns None when neither pod_uid nor pod_name is set; callers then fall back
    to process_instance_id().
    """
    if pod_uid:
        return str(uuid.uuid5(INSTANCE_ID_NAMESPACE, pod_uid))
    if pod_name:
        return str(uuid.uuid5(INSTANCE_ID_NAMESPACE, f"{namespace}/{pod_name}"))
    return None


def random_instance_id() -> str:
    """Generate a random RFC 9562 UUIDv4 service.instance.id."""
    return str(uuid.uuid4())


def process_instance_id() -> str:
    """Return one cached RFC 9562 UUIDv4 per process (SPEC section 2).

    Keying the cache on os.getpid() ensures forked child processes generate a
    distinct fallback instance ID while repeated setups and isolated handles in
    the same process share one.
    """
    global _fallback_pid, _fallback_id
    pid = os.getpid()
    with _FALLBACK_LOCK:
        if pid != _fallback_pid or _fallback_id is None:
            _fallback_pid = pid
            _fallback_id = random_instance_id()
        return _fallback_id
