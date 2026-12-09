"""Periodic permission-synchronization worker.

Runs ``process_pending_permission_syncs`` on a configurable interval. Safe to
run with multiple instances because task claiming uses row-level locking with
``SKIP LOCKED`` and expiring processing leases. Logging omits tenant, user,
document, and credential details.
"""

from __future__ import annotations

import argparse
from collections.abc import Callable
import logging
import signal
from threading import Event

from qdrant_client import QdrantClient
from sqlalchemy.orm import Session

from app.audit import models as _audit_models  # noqa: F401
from app.config import get_settings
from app.database.postgres import dispose_database_engine, get_session_factory
from app.database.qdrant import close_qdrant_client
from app.documents import models as _document_models  # noqa: F401
from app.permissions import models as _permission_models  # noqa: F401
from app.permissions.synchronization import MAX_SYNC_BATCH, process_pending_permission_syncs
from app.tenants import models as _tenant_models  # noqa: F401
from app.users import models as _user_models  # noqa: F401

logger = logging.getLogger(__name__)


def run_sync_cycle(
    session_factory: Callable[[], Session],
    *,
    batch_size: int,
    client: QdrantClient | None = None,
) -> tuple[int, int]:
    """Run one permission sync batch; return (completed_count, pending_count)."""
    if not 1 <= batch_size <= MAX_SYNC_BATCH:
        raise ValueError("Invalid permission synchronization batch size")

    session = session_factory()
    try:
        results = process_pending_permission_syncs(session, limit=batch_size, client=client)
    except Exception as exc:
        try:
            session.rollback()
        except Exception:
            pass
        logger.warning("Permission sync cycle failed (%s)", type(exc).__name__)
        return (0, 0)
    finally:
        session.close()

    completed = sum(1 for item in results if item.synchronized)
    pending = len(results) - completed
    if results:
        logger.info("Permission sync cycle processed=%d completed=%d pending=%d", len(results), completed, pending)
    return (completed, pending)


def run_worker(
    *,
    interval_seconds: float,
    batch_size: int,
    stop_event: Event | None = None,
    session_factory_provider: Callable[[], Callable[[], Session]] = get_session_factory,
    client: QdrantClient | None = None,
    max_cycles: int | None = None,
) -> int:
    """Run the periodic sync loop until ``stop_event`` is set or ``max_cycles`` finish."""
    if interval_seconds <= 0:
        raise ValueError("Worker interval must be positive")
    if not 1 <= batch_size <= MAX_SYNC_BATCH:
        raise ValueError("Invalid permission synchronization batch size")

    shutdown = stop_event or Event()
    logger.info(
        "Starting permission sync worker (interval_seconds=%.1f, batch_size=%d)",
        interval_seconds,
        batch_size,
    )
    cycles = 0
    try:
        while not shutdown.is_set():
            try:
                factory = session_factory_provider()
            except Exception as exc:
                logger.warning("Worker database session factory unavailable (%s)", type(exc).__name__)
            else:
                run_sync_cycle(factory, batch_size=batch_size, client=client)
            cycles += 1
            if max_cycles is not None and cycles >= max_cycles:
                break
            if shutdown.wait(timeout=interval_seconds):
                break
    finally:
        try:
            close_qdrant_client()
        except Exception as exc:
            logger.warning("Failed to close Qdrant client during worker shutdown (%s)", type(exc).__name__)
        try:
            dispose_database_engine()
        except Exception as exc:
            logger.warning("Failed to dispose database engine during worker shutdown (%s)", type(exc).__name__)
        logger.info("Stopped permission sync worker (cycles=%d)", cycles)
    return cycles


def _install_signal_handlers(stop_event: Event) -> None:
    def _request_shutdown(signum: int, _frame: object) -> None:
        logger.info("Received shutdown signal (%d)", signum)
        stop_event.set()

    signal.signal(signal.SIGINT, _request_shutdown)
    if hasattr(signal, "SIGTERM"):
        signal.signal(signal.SIGTERM, _request_shutdown)


def main(argv: list[str] | None = None) -> int:
    settings = get_settings()
    logging.basicConfig(
        level=getattr(logging, settings.log_level.upper(), logging.INFO),
        format="%(asctime)s %(levelname)s %(name)s %(message)s",
    )

    parser = argparse.ArgumentParser(description="SecureRAG permission synchronization worker")
    parser.add_argument("--interval", type=float, default=settings.permission_sync_interval_seconds)
    parser.add_argument("--batch-size", type=int, default=settings.permission_sync_batch_size)
    parser.add_argument("--once", action="store_true", help="Run a single sync cycle and exit")
    args = parser.parse_args(argv)

    stop_event = Event()
    _install_signal_handlers(stop_event)
    run_worker(
        interval_seconds=args.interval,
        batch_size=args.batch_size,
        stop_event=stop_event,
        max_cycles=1 if args.once else None,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
