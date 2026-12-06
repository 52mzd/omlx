# SPDX-License-Identifier: Apache-2.0
"""Steering policy checks ported from the out-of-tree probe.

The old probe drove a live server, so it could not run as a unit test. These
cases keep the assertions that need no model and drive the middleware directly.
Batch row isolation needs the tiny checkpoint, so it stays with the model-hook
probe, which loads a real model.
"""

import importlib
import json

import pytest

from omlx.steering import State
from omlx.steering.middleware import SteerMiddleware
from omlx.steering.profiles import ProfileStore
from tests.test_steering import _Downstream, _drive, _http  # noqa: F401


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

pytestmark = pytest.mark.integration


def test_override_on_a_stock_model_answers_400(steering):
    _, downstream, middleware = steering(
        {"tiny-ecg": {"base_model": "tiny", "model_type": "tiny"}}
    )

    outgoing = _drive(
        middleware,
        _http("/v1/chat/completions"),
        json.dumps({"model": "tiny", "omlx_steer": {"alpha": 0.5}}).encode(),
    )

    assert outgoing[0]["status"] == 400
    assert (
        json.loads(outgoing[-1]["body"])["error"]["message"]
        == "omlx_steer is only accepted for steering models"
    )
    assert downstream.calls == []


def test_sweep_override_retags_and_still_forwards_the_base_model(steering):
    state, downstream, middleware = steering(
        {"tiny-sweep": {"base_model": "tiny", "model_type": "tiny", "sweep": True}},
        sweep=True,
    )
    state.required["tiny"] = set()

    full = _drive(
        middleware,
        _http("/v1/chat/completions"),
        json.dumps({"model": "tiny-sweep"}).encode(),
    )
    half = _drive(
        middleware,
        _http("/v1/chat/completions"),
        json.dumps({"model": "tiny-sweep", "omlx_steer": {"alpha": 0.5}}).encode(),
    )

    full_tag = dict(full[0]["headers"])[b"x-omlx-ecg"]
    half_tag = dict(half[0]["headers"])[b"x-omlx-ecg"]
    assert full[0]["status"] == half[0]["status"] == 200
    assert full_tag.startswith(b"tiny-sweep@")
    assert full_tag != half_tag
    assert [
        json.loads(message["body"])["model"] for _, message in downstream.calls
    ] == ["tiny", "tiny"]


def test_sweep_override_changes_the_cache_salt(profiles):
    (profiles / "tiny.json").write_text(
        json.dumps({"base_model": "tiny", "sweep": True, "alpha": 1.0})
    )
    store = ProfileStore(profiles, sweep_enabled=True)

    full = store.resolve("tiny")
    half = store.resolve("tiny", {"alpha": 0.5})

    assert full.salt.startswith("omlx-steer:")
    assert full.salt != half.salt


def test_capture_tag_that_escapes_the_folder_answers_400(steering):
    state, downstream, middleware = steering(
        {
            "tiny-capture": {
                "base_model": "tiny",
                "model_type": "tiny",
                "sweep": True,
                "capture": {"dir": "capture"},
            }
        },
        sweep=True,
    )
    state.required["tiny"] = set()

    outgoing = _drive(
        middleware,
        _http("/v1/chat/completions"),
        json.dumps(
            {"model": "tiny-capture", "omlx_steer": {"tag": "../evil"}}
        ).encode(),
    )

    assert outgoing[0]["status"] == 400
    assert "invalid capture tag" in json.loads(outgoing[-1]["body"])["error"]["message"]
    assert downstream.calls == []


def test_model_lookup_by_alias_answers_under_the_alias_id(steering):
    state, downstream, middleware = steering(
        {"tiny-ecg": {"base_model": "tiny", "model_type": "tiny"}},
        answer=json.dumps({"id": "tiny", "object": "model"}).encode(),
    )
    state.required["tiny"] = set()

    outgoing = _drive(middleware, _http("/v1/models/tiny-ecg", "GET"))

    assert outgoing[0]["status"] == 200
    assert json.loads(outgoing[-1]["body"]) == {"id": "tiny-ecg", "object": "model"}
    assert downstream.calls[0][0]["path"] == "/v1/models/tiny"
