# SPDX-License-Identifier: Apache-2.0
"""Tests for omlx.steering: per-row scopes and install wiring."""

import asyncio
import importlib
from pathlib import Path

import pytest

from omlx.steering import rows


class _FakeApp:
    """Records the middleware a FastAPI app would gain."""

    def __init__(self):
        self.middleware = []

    def add_middleware(self, middleware_class, **kwargs):
        self.middleware.append(middleware_class)


def test_resolve_returns_stock_rows_without_scope():
    assert rows.resolve(3) == (None, None, None)


def test_resolve_broadcasts_a_uniform_scope():
    profile = object()
    with rows.scope((profile,)):
        assert rows.resolve(4) == (profile,) * 4


def test_resolve_keeps_a_mixed_scope_in_row_order():
    steered = object()
    with rows.scope((steered, None)):
        assert rows.resolve(2) == (steered, None)
        with pytest.raises(rows.AmbiguousRows):
            rows.resolve(3)


def test_resolve_draft_mismatch_runs_stock_instead_of_raising():
    steered = object()
    with rows.scope((steered, None)):
        assert rows.resolve(3, draft=True) == (None, None, None)


def test_install_expands_home_and_attaches_middleware_on_failure(
    tmp_path, monkeypatch
):
    steering = importlib.import_module("omlx.steering")
    observability = importlib.import_module("omlx.steering.observability")
    monkeypatch.setattr(steering, "PINS_FILE", tmp_path / "missing-pins.json")
    monkeypatch.setattr(observability, "event", lambda *args, **kwargs: None)
    monkeypatch.setattr(steering, "STATE", None)
    app = _FakeApp()

    state = steering.install(profiles_dir="~/omlx-steer-test/profiles", app=app)

    expected = Path("~/omlx-steer-test/profiles").expanduser()
    assert state.store.root == expected
    assert expected.is_absolute()
    assert "pins" in state.failed
    assert app.middleware == [steering.middleware.SteerMiddleware]


def test_admin_patch_keeps_unspecified_steering_fields(tmp_path, monkeypatch):
    admin_routes = importlib.import_module("omlx.admin.routes")
    settings_mod = importlib.import_module("omlx.settings")
    settings = settings_mod.GlobalSettings(base_path=tmp_path)
    settings.steering.enabled = True
    settings.steering.profiles_dir = "/profiles"
    monkeypatch.setattr(admin_routes, "_get_global_settings", lambda: settings)

    async def _save(current):
        current.save()

    monkeypatch.setattr(admin_routes, "_save_global_settings_async", _save)

    request = admin_routes.GlobalSettingsRequest(
        steering=admin_routes.SteeringSettingsRequest(enabled=False)
    )
    result = asyncio.run(admin_routes.update_global_settings(request, is_admin=True))

    assert "steering" in result["runtime_applied"]
    assert settings.steering.enabled is False
    assert settings.steering.profiles_dir == "/profiles"

    saved = settings_mod.GlobalSettings.load(base_path=tmp_path)
    assert saved.steering.enabled is False
    assert saved.steering.profiles_dir == "/profiles"
