import logging
from types import SimpleNamespace
from threading import Event
from uuid import uuid4

import pytest
from pydantic import ValidationError

from app import worker
from app.config import Settings
from app.documents.models import Document, DocumentClassification, DocumentStatus
from app.permissions.models import DocumentPermissionSync, PermissionSyncStatus
from app.permissions.synchronization import PermissionSyncResult
from app.tenants.models import Tenant, TenantMembership, TenantRole
from app.users.models import User


class _FakeSession:
    def __init__(self) -> None:
        self.closed = False
        self.rolled_back = False

    def rollback(self) -> None:
        self.rolled_back = True

    def close(self) -> None:
        self.closed = True


class _FakeQdrant:
    def __init__(self, count: int = 2) -> None:
        self._count = count
        self.updates: list[dict] = []

    def count(self, **_kwargs):
        return SimpleNamespace(count=self._count)

    def set_payload(self, **kwargs):
        self.updates.append(kwargs)
        return SimpleNamespace(status="completed")


def test_worker_settings_validation() -> None:
    defaults = Settings(_env_file=None)
    assert defaults.permission_sync_interval_seconds == 10.0
    assert defaults.permission_sync_batch_size == 50

    custom = Settings(_env_file=None, permission_sync_interval_seconds=2.5, permission_sync_batch_size=100)
    assert custom.permission_sync_interval_seconds == 2.5
    assert custom.permission_sync_batch_size == 100

    with pytest.raises(ValidationError, match="PERMISSION_SYNC_INTERVAL_SECONDS"):
        Settings(_env_file=None, permission_sync_interval_seconds=0.5)
    with pytest.raises(ValidationError, match="PERMISSION_SYNC_BATCH_SIZE"):
        Settings(_env_file=None, permission_sync_batch_size=101)


def test_run_sync_cycle_processes_results_and_logs_without_sensitive_data(
    monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture,
) -> None:
    fake_session = _FakeSession()
    captured: dict[str, object] = {}

    def fake_process(session, *, limit: int, client=None):
        captured["session"] = session
        captured["limit"] = limit
        captured["client"] = client
        return [
            PermissionSyncResult(True, PermissionSyncStatus.COMPLETED, 1),
            PermissionSyncResult(False, PermissionSyncStatus.PENDING, 2),
        ]

    monkeypatch.setattr(worker, "process_pending_permission_syncs", fake_process)
    marker_client = object()
    with caplog.at_level(logging.INFO):
        completed, pending = worker.run_sync_cycle(lambda: fake_session, batch_size=25, client=marker_client)

    assert (completed, pending) == (1, 1)
    assert captured == {"session": fake_session, "limit": 25, "client": marker_client}
    assert fake_session.closed is True
    assert "processed=2 completed=1 pending=1" in caplog.text


def test_run_sync_cycle_recovers_from_errors_with_sanitized_logs(
    monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture,
) -> None:
    fake_session = _FakeSession()

    def broken_process(*_args, **_kwargs):
        raise RuntimeError("postgresql://user:example-credential@db.example.test/securerag")

    monkeypatch.setattr(worker, "process_pending_permission_syncs", broken_process)
    with caplog.at_level(logging.WARNING):
        result = worker.run_sync_cycle(lambda: fake_session, batch_size=10)

    assert result == (0, 0)
    assert fake_session.rolled_back is True
    assert fake_session.closed is True
    assert "RuntimeError" in caplog.text
    assert "example-credential" not in caplog.text
    assert "postgresql://" not in caplog.text


def test_run_sync_cycle_rejects_invalid_batch_size() -> None:
    with pytest.raises(ValueError, match="batch size"):
        worker.run_sync_cycle(lambda: _FakeSession(), batch_size=0)


def test_run_worker_handles_stop_event_and_cleans_up_clients(monkeypatch: pytest.MonkeyPatch) -> None:
    fake_sessions = [_FakeSession(), _FakeSession()]
    stop = Event()
    disposed = {"db": 0, "qdrant": 0}
    calls = {"count": 0}

    def fake_process(_session, *, limit: int, client=None):
        calls["count"] += 1
        if calls["count"] >= 2:
            stop.set()
        return []

    monkeypatch.setattr(worker, "process_pending_permission_syncs", fake_process)
    monkeypatch.setattr(worker, "dispose_database_engine", lambda: disposed.__setitem__("db", disposed["db"] + 1))
    monkeypatch.setattr(worker, "close_qdrant_client", lambda: disposed.__setitem__("qdrant", disposed["qdrant"] + 1))

    cycles = worker.run_worker(
        interval_seconds=0.01,
        batch_size=15,
        stop_event=stop,
        session_factory_provider=lambda: (lambda: fake_sessions.pop(0)),
    )

    assert cycles == 2
    assert calls["count"] == 2
    assert disposed == {"db": 1, "qdrant": 1}


def test_run_worker_continues_when_session_factory_temporarily_unavailable(
    monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture,
) -> None:
    disposed = {"db": 0, "qdrant": 0}
    monkeypatch.setattr(worker, "dispose_database_engine", lambda: disposed.__setitem__("db", disposed["db"] + 1))
    monkeypatch.setattr(worker, "close_qdrant_client", lambda: disposed.__setitem__("qdrant", disposed["qdrant"] + 1))

    def unavailable_factory():
        raise ConnectionError("secret-db-host:5432")

    with caplog.at_level(logging.WARNING):
        cycles = worker.run_worker(
            interval_seconds=0.01,
            batch_size=10,
            session_factory_provider=unavailable_factory,
            max_cycles=1,
        )

    assert cycles == 1
    assert "ConnectionError" in caplog.text
    assert "secret-db-host" not in caplog.text
    assert disposed == {"db": 1, "qdrant": 1}


def test_worker_main_once_runs_single_cycle_and_exits_cleanly(monkeypatch: pytest.MonkeyPatch) -> None:
    ran: dict[str, object] = {}

    def fake_run_worker(**kwargs):
        ran.update(kwargs)
        return 1

    monkeypatch.setattr(worker, "get_settings", lambda: Settings(_env_file=None))
    monkeypatch.setattr(worker, "run_worker", fake_run_worker)
    monkeypatch.setattr(worker, "_install_signal_handlers", lambda _ev: None)

    exit_code = worker.main(["--once", "--interval", "3.0", "--batch-size", "20"])
    assert exit_code == 0
    assert ran["interval_seconds"] == 3.0
    assert ran["batch_size"] == 20
    assert ran["max_cycles"] == 1


def test_run_sync_cycle_processes_real_pending_outbox_row(test_session_factory) -> None:
    with test_session_factory() as session:
        user = User(email="worker@example.test", hashed_password="hash", full_name="Worker User")
        tenant = Tenant(name="Worker Tenant", slug="worker-tenant")
        session.add_all([user, tenant])
        session.flush()
        session.add(TenantMembership(tenant_id=tenant.id, user_id=user.id, role=TenantRole.OWNER))
        document = Document(
            tenant_id=tenant.id,
            uploaded_by=user.id,
            filename=f"{uuid4()}.pdf",
            original_filename="worker.pdf",
            file_hash="b" * 64,
            file_size=128,
            content_type="application/pdf",
            page_count=1,
            chunk_count=2,
            status=DocumentStatus.COMPLETED,
            classification=DocumentClassification.INTERNAL.value,
            is_public=False,
            allowed_roles=["HR"],
            allowed_users=[],
        )
        session.add(document)
        session.flush()
        task = DocumentPermissionSync(
            tenant_id=tenant.id,
            document_id=document.id,
            revision=1,
            status=PermissionSyncStatus.PENDING.value,
        )
        session.add(task)
        session.commit()
        task_id = task.id

    qdrant = _FakeQdrant(count=2)
    assert worker.run_sync_cycle(test_session_factory, batch_size=50, client=qdrant) == (1, 0)
    assert len(qdrant.updates) == 1
    assert worker.run_sync_cycle(test_session_factory, batch_size=50, client=qdrant) == (0, 0)

    with test_session_factory() as session:
        refreshed = session.get(DocumentPermissionSync, task_id)
        assert refreshed is not None
        assert refreshed.status == PermissionSyncStatus.COMPLETED.value


def test_worker_module_registers_all_sqlalchemy_mappers_standalone() -> None:
    import subprocess
    import sys
    from pathlib import Path

    backend_dir = str(Path(__file__).resolve().parents[1])
    result = subprocess.run(
        [
            sys.executable,
            "-c",
            "import app.worker; from sqlalchemy.orm import configure_mappers; configure_mappers()",
        ],
        cwd=backend_dir,
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
