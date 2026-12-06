# SPDX-License-Identifier: Apache-2.0
"""Mixed-batch row isolation on the tiny DeepSeek-V4.1 checkpoint.

Installs the steering hooks, then decodes two requests in one batch: one with a
profile and one stock. The stock row must stay bit for bit what the same batch
produces with no steered row, and the steered row must match the same request
decoded alone. Needs a DeepSeek-V4.1 checkpoint at ``.work/dev/models/tiny``,
which ``tools/make_tiny_v41.py`` builds from a real tokenizer;
skipped without it.
"""

import importlib
import json
import sys
from pathlib import Path

import mlx.core as mx
import numpy as np
import pytest

import omlx.steering as steering
from omlx.steering import rows

CHECKPOINT = Path(__file__).resolve().parents[3] / ".work/dev/models/tiny"
P1 = [1, 400, 500, 600, 700, 800, 900, 1000] * 5 + [42]
P2 = [1, 1200, 1300, 77, 1500, 1600, 1700] * 6 + [43]

pytestmark = [
    pytest.mark.slow,
    pytest.mark.skipif(not CHECKPOINT.is_dir(), reason=f"needs {CHECKPOINT}"),
]


class _App:
    """Stands in for the server app so install attaches no live middleware."""

    def add_middleware(self, *args, **kwargs):
        pass


@pytest.fixture(scope="module")
def loaded(tmp_path_factory):
    from omlx.patches.deepseek_v41 import apply_patch, loading
    from omlx.patches.deepseek_v41.cache import DeepseekV41Cache

    observability = importlib.import_module("omlx.steering.observability")
    profiles = tmp_path_factory.mktemp("steering-profiles")
    patch = pytest.MonkeyPatch()
    patch.setattr(observability, "LOG_DIR", profiles / "logs")
    patch.setattr(observability, "LOG_FILE", profiles / "logs" / "steer.jsonl")
    saved_path = list(sys.meta_path)
    saved_state = steering.STATE
    state = steering.install(profiles, app=_App())
    apply_patch()
    model, _ = loading.load(CHECKPOINT)

    cfg = model.language_model._config
    rng = np.random.default_rng(1)
    dirs = np.zeros((cfg.n_layers + cfg.n_mtp_layers, 2, cfg.dim), np.float32)
    for layer in range(len(dirs)):
        q, _ = np.linalg.qr(rng.standard_normal((cfg.dim, 2)))
        dirs[layer] = q.T
    (profiles / "dirs").mkdir()
    np.savez(profiles / "dirs" / "t.npz", r=dirs)
    (profiles / "tiny-steer.json").write_text(
        json.dumps(
            {
                "alias": "tiny-steer",
                "base_model": "tiny",
                "model_type": "deepseek_v41",
                "directions": "dirs/t.npz",
                "layers": "all",
                "alpha": 1.0,
            }
        )
    )

    yield model, state.store.resolve("tiny-steer"), DeepseekV41Cache

    sys.meta_path[:] = saved_path
    steering.STATE = saved_state
    patch.undo()


def _prefill(model, ids):
    cache = model.language_model.make_cache()
    logits = model(mx.array([ids]), cache=cache)
    mx.eval(logits)
    return logits[:, -1], cache


def _decode(model, token, cache):
    logits = model(mx.array([[token]]), cache=cache)
    mx.eval(logits)
    return logits[:, -1]


def _batched(model, cache_cls, tokens, caches):
    merged = [
        cache_cls.merge([cache[i] for cache in caches])
        for i in range(len(caches[0]))
    ]
    logits = model(mx.array([[token] for token in tokens]), cache=merged)
    mx.eval(logits)
    return logits[:, -1]


def test_mixed_batch_keeps_the_stock_row_bit_identical(loaded):
    model, profile, cache_cls = loaded

    stock1, _ = _prefill(model, P1)
    stock2, _ = _prefill(model, P2)
    first, second = int(mx.argmax(stock1)), int(mx.argmax(stock2))
    stock = _batched(
        model,
        cache_cls,
        [first, second],
        [_prefill(model, P1)[1], _prefill(model, P2)[1]],
    )

    with rows.scope((profile,)):
        steered1, steered_cache = _prefill(model, P1)
        steered_first = int(mx.argmax(steered1))
        alone = _decode(model, steered_first, steered_cache)
        steered_cache = _prefill(model, P1)[1]

    # A no-op projection would make the isolation assertion below empty.
    assert not bool(mx.array_equal(steered1, stock1))

    stock_cache2 = _prefill(model, P2)[1]
    with rows.scope((profile, None)):
        mixed = _batched(
            model,
            cache_cls,
            [steered_first, second],
            [steered_cache, stock_cache2],
        )

    assert bool(mx.array_equal(mixed[1], stock[1]))
    delta = float(
        mx.max(mx.abs(mixed[0].astype(mx.float32) - alone[0].astype(mx.float32)))
    )
    assert delta < 1e-2
