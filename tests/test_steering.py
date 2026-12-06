# SPDX-License-Identifier: Apache-2.0
"""Tests for omlx.steering: per-row scopes and install wiring."""

import asyncio
import importlib
import json
import sys
import types
from pathlib import Path

import pytest

from omlx.steering import State, rows
from omlx.steering.middleware import SteerMiddleware
from omlx.steering.profiles import ProfileError, ProfileStore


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

    state = steering.install(profiles_dir="~/omlx-ecg-test/profiles", app=app)

    expected = Path("~/omlx-ecg-test/profiles").expanduser()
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

    # The hooks load at the server's next start, so a save is not a runtime
    # change and must not be reported as one.
    assert "steering" not in result["runtime_applied"]
    assert settings.steering.enabled is False
    assert settings.steering.profiles_dir == "/profiles"

    saved = settings_mod.GlobalSettings.load(base_path=tmp_path)
    assert saved.steering.enabled is False
    assert saved.steering.profiles_dir == "/profiles"


def test_admin_save_without_steering_leaves_it_alone(tmp_path, monkeypatch):
    admin_routes = importlib.import_module("omlx.admin.routes")
    settings_mod = importlib.import_module("omlx.settings")
    settings = settings_mod.GlobalSettings(base_path=tmp_path)
    settings.steering.enabled = True
    settings.steering.profiles_dir = "/profiles"
    monkeypatch.setattr(admin_routes, "_get_global_settings", lambda: settings)

    async def _save(current):
        current.save()

    monkeypatch.setattr(admin_routes, "_save_global_settings_async", _save)

    request = admin_routes.GlobalSettingsRequest(ui_language="ja")
    asyncio.run(admin_routes.update_global_settings(request, is_admin=True))

    saved = settings_mod.GlobalSettings.load(base_path=tmp_path)
    assert saved.ui.language == "ja"
    assert saved.steering.enabled is True
    assert saved.steering.profiles_dir == "/profiles"


def test_status_reason_names_the_folder_when_no_profiles_exist(tmp_path):
    from omlx.steering import State
    from omlx.steering.profiles import ProfileStore

    state = State(ProfileStore(tmp_path))
    reason = state.status()["reason"]

    assert str(tmp_path) in reason
    assert "model code" not in reason


class _Downstream:
    """The app behind the steering middleware: records what reached it."""

    def __init__(self, body: bytes = b"{}"):
        self.body = body
        self.calls = []

    async def __call__(self, scope, receive, send):
        message = await receive()
        self.calls.append((scope, message))
        await send(
            {
                "type": "http.response.start",
                "status": 200,
                "headers": [(b"content-type", b"application/json")],
            }
        )
        await send({"type": "http.response.body", "body": self.body})


def _http(path, method="POST"):
    return {"type": "http", "path": path, "method": method, "headers": [], "query_string": b""}


def _drive(middleware, scope, body=b""):
    incoming = [{"type": "http.request", "body": body, "more_body": False}]
    outgoing = []

    async def receive():
        return incoming.pop(0)

    async def send(message):
        outgoing.append(message)

    asyncio.run(middleware(scope, receive, send))
    return outgoing


@pytest.fixture
def profiles(tmp_path, monkeypatch):
    """A profile folder, with the event log kept out of $HOME."""
    observability = importlib.import_module("omlx.steering.observability")
    monkeypatch.setattr(observability, "LOG_DIR", tmp_path / "logs")
    monkeypatch.setattr(observability, "LOG_FILE", tmp_path / "logs" / "steer.jsonl")
    root = tmp_path / "profiles"
    root.mkdir()
    return root


@pytest.fixture
def steering(profiles):
    """Build a middleware over a fresh profile folder."""

    def build(
        aliases: dict[str, dict], *, answer: bytes = b"{}", sweep: bool = False
    ):
        for name, raw in aliases.items():
            (profiles / f"{name}.json").write_text(json.dumps(raw))
        state = State(ProfileStore(profiles, sweep_enabled=sweep))
        app = _Downstream(answer)
        return state, app, SteerMiddleware(app, state=state)

    return build


def test_alias_request_forwards_the_base_model_and_tags_the_response(steering):
    state, downstream, middleware = steering(
        {"tiny-ecg": {"base_model": "tiny", "model_type": "tiny"}}
    )
    state.required["tiny"] = set()

    outgoing = _drive(
        middleware,
        _http("/v1/chat/completions"),
        json.dumps({"model": "tiny-ecg", "messages": []}).encode(),
    )

    _, request = downstream.calls[0]
    assert json.loads(request["body"])["model"] == "tiny"
    headers = dict(outgoing[0]["headers"])
    assert headers[b"x-omlx-ecg"].decode().startswith("tiny-ecg@")


def test_stock_request_passes_through_untagged(steering):
    state, downstream, middleware = steering(
        {"tiny-ecg": {"base_model": "tiny", "model_type": "tiny"}}
    )
    state.required["tiny"] = set()

    outgoing = _drive(
        middleware,
        _http("/v1/chat/completions"),
        json.dumps({"model": "tiny", "messages": []}).encode(),
    )

    assert outgoing[0]["status"] == 200
    assert all(key != b"x-omlx-ecg" for key, _ in outgoing[0]["headers"])
    _, request = downstream.calls[0]
    assert json.loads(request["body"])["model"] == "tiny"


def test_alias_whose_adapter_is_not_ready_answers_503(steering):
    state, downstream, middleware = steering(
        {"tiny-ecg": {"base_model": "tiny", "model_type": "tiny"}}
    )
    state.required["tiny"] = {"omlx.scheduler"}

    outgoing = _drive(
        middleware,
        _http("/v1/chat/completions"),
        json.dumps({"model": "tiny-ecg", "messages": []}).encode(),
    )

    assert outgoing[0]["status"] == 503
    assert json.loads(outgoing[-1]["body"])["error"]["type"] == "omlx_steer"
    assert downstream.calls == []


def test_sweep_override_that_the_profile_forbids_answers_400(steering):
    state, _, middleware = steering(
        {"tiny-ecg": {"base_model": "tiny", "model_type": "tiny"}}
    )
    state.required["tiny"] = set()

    outgoing = _drive(
        middleware,
        _http("/v1/chat/completions"),
        json.dumps({"model": "tiny-ecg", "omlx_steer": {"alpha": 2}}).encode(),
    )

    assert outgoing[0]["status"] == 400
    assert "profile error" in json.loads(outgoing[-1]["body"])["error"]["message"]


def test_models_appends_the_alias_after_its_base_model(steering):
    state, _, middleware = steering(
        {"tiny-ecg": {"base_model": "tiny", "model_type": "tiny"}},
        answer=json.dumps({"data": [{"id": "tiny"}]}).encode(),
    )
    state.required["tiny"] = set()

    outgoing = _drive(middleware, _http("/v1/models", "GET"))

    listed = json.loads(outgoing[-1]["body"])["data"]
    assert [entry["id"] for entry in listed] == ["tiny", "tiny-ecg"]


def test_base_for_prefers_the_saved_override(profiles):
    state = State(ProfileStore(profiles))
    raw = {"base_model": "from-profile"}
    assert state.base_for(raw) == "from-profile"

    state.base_model_override = "from-settings"
    assert state.base_for(raw) == "from-settings"


def test_install_applies_the_saved_base_model_to_the_request(tmp_path, monkeypatch):
    """The app's saved target reaches the model field through install."""
    steering = importlib.import_module("omlx.steering")
    observability = importlib.import_module("omlx.steering.observability")
    monkeypatch.setattr(observability, "event", lambda *args, **kwargs: None)
    monkeypatch.setattr(steering, "STATE", None)
    monkeypatch.setattr(sys, "meta_path", list(sys.meta_path))
    adapter = {
        "trigger": "tests.unused_steering_trigger",
        "modules": [],
        "pins": {},
        "install": lambda modules: None,
        "model_type": "tiny",
    }
    monkeypatch.setattr(steering, "_plan", lambda: ({}, adapter))
    profiles = tmp_path / "profiles"
    profiles.mkdir()
    (profiles / "tiny-ecg.json").write_text(
        json.dumps({"base_model": "from-profile", "model_type": "tiny"})
    )

    state = steering.install(
        profiles_dir=profiles, base_model="from-settings", app=_FakeApp()
    )

    assert state.base_model_override == "from-settings"
    downstream = _Downstream()
    middleware = SteerMiddleware(downstream, state=state)
    outgoing = _drive(
        middleware,
        _http("/v1/chat/completions"),
        json.dumps({"model": "tiny-ecg", "messages": []}).encode(),
    )

    assert outgoing[0]["status"] == 200
    _, request = downstream.calls[0]
    assert json.loads(request["body"])["model"] == "from-settings"


def test_alias_without_a_base_model_answers_400_instead_of_forwarding_null(steering):
    state, downstream, middleware = steering({"tiny-ecg": {"model_type": "tiny"}})
    state.required["tiny"] = set()

    outgoing = _drive(
        middleware,
        _http("/v1/chat/completions"),
        json.dumps({"model": "tiny-ecg", "messages": []}).encode(),
    )

    assert outgoing[0]["status"] == 400
    assert "no base model" in json.loads(outgoing[-1]["body"])["error"]["message"]
    assert downstream.calls == []


def test_status_reports_the_effective_base_and_the_profiles_folder(profiles):
    (profiles / "tiny.json").write_text(json.dumps({"base_model": "from-profile"}))
    state = State(ProfileStore(profiles))
    state.base_model_override = "from-settings"

    payload = state.status()

    assert payload["profiles_dir"] == str(profiles)
    assert payload["aliases"]["tiny"]["base_model"] == "from-settings"


def test_resolve_pins_the_same_sha_for_the_same_profile_file(profiles):
    (profiles / "tiny.json").write_text(json.dumps({"base_model": "tiny"}))

    first = ProfileStore(profiles).resolve("tiny")
    second = ProfileStore(profiles).resolve("tiny")

    assert first.sha == second.sha
    assert first.salt == f"omlx-steer:{first.sha}"


def test_profile_alias_must_match_its_file_name(profiles):
    (profiles / "tiny.json").write_text(
        json.dumps({"alias": "other", "base_model": "tiny"})
    )

    assert ProfileStore(profiles).aliases() == {}


def test_profile_alias_rejects_a_reserved_character(profiles):
    (profiles / "tiny.json").write_text(
        json.dumps({"alias": "tiny:name", "base_model": "tiny"})
    )

    assert ProfileStore(profiles).aliases() == {}


def test_directions_must_live_under_the_profiles_folder(profiles):
    (profiles.parent / "x.npz").write_bytes(b"not an npz")
    (profiles / "tiny.json").write_text(
        json.dumps({"base_model": "tiny", "directions": "../x.npz"})
    )

    with pytest.raises(ProfileError):
        ProfileStore(profiles).resolve("tiny")


def test_saved_base_model_is_read_back_by_the_settings_response(tmp_path, monkeypatch):
    admin_routes = importlib.import_module("omlx.admin.routes")
    settings_mod = importlib.import_module("omlx.settings")
    settings = settings_mod.GlobalSettings(base_path=tmp_path)
    monkeypatch.setattr(admin_routes, "_get_global_settings", lambda: settings)

    async def _save(current):
        current.save()

    monkeypatch.setattr(admin_routes, "_save_global_settings_async", _save)

    request = admin_routes.GlobalSettingsRequest(
        steering=admin_routes.SteeringSettingsRequest(base_model="tiny")
    )
    asyncio.run(admin_routes.update_global_settings(request, is_admin=True))

    response = admin_routes._global_settings_response(settings)
    assert response["steering"]["base_model"] == "tiny"


def test_clearing_the_base_model_returns_to_the_profiles_own_value(tmp_path, monkeypatch):
    admin_routes = importlib.import_module("omlx.admin.routes")
    settings_mod = importlib.import_module("omlx.settings")
    settings = settings_mod.GlobalSettings(base_path=tmp_path)
    settings.steering.base_model = "tiny"
    monkeypatch.setattr(admin_routes, "_get_global_settings", lambda: settings)

    async def _save(current):
        current.save()

    monkeypatch.setattr(admin_routes, "_save_global_settings_async", _save)

    request = admin_routes.GlobalSettingsRequest(
        steering=admin_routes.SteeringSettingsRequest(base_model="")
    )
    asyncio.run(admin_routes.update_global_settings(request, is_admin=True))

    assert settings.steering.base_model is None


def test_packed_prefill_of_a_steered_request_falls_back_to_single_chunks():
    integration = importlib.import_module("omlx.steering.integration")
    forwarded: list = []

    class Scheduler:
        def _forward_prefill_chunk(self, plan):
            forwarded.append(plan)

        def _do_external_prefill(self, request, *args, **kwargs):
            pass

        def _forward_packed_prefill(self, plans):
            raise AssertionError("a steered row must not reach the packed forward")

    class PromptProcessingBatch:
        def prompt(self, tokens):
            pass

    module = types.SimpleNamespace(
        _unregister_uid_row=lambda model, uid: None,
        _unregister_uid_rows_for_model=lambda model: None,
        Scheduler=Scheduler,
        PromptProcessingBatch=PromptProcessingBatch,
    )
    integration.patch_scheduler(module)

    steered = types.SimpleNamespace(_omlx_steer="a-profile")
    stock = types.SimpleNamespace(_omlx_steer=None)
    plans = [
        types.SimpleNamespace(state=types.SimpleNamespace(request=stock)),
        types.SimpleNamespace(state=types.SimpleNamespace(request=steered)),
    ]

    module.Scheduler()._forward_packed_prefill(plans)

    assert forwarded == plans
    assert steered.packed_prefill_excluded is True
