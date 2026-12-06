# oMLX steering

Per-request activation steering over one loaded checkpoint.

A *profile* projects per-layer directions out of the residual writers at runtime
(`out -= alpha * Rᵀ (R out)`), which is numerically the same as orthogonalising
the writer weights (Arditi et al., 2024) but needs no re-quantised checkpoint and
can differ between rows of one continuous batch.

## Enabling

Off by default; with it off the server behaves exactly as stock.

`~/.omlx/settings.json`:

```json
{
  "steering": {
    "enabled": true,
    "profiles_dir": "~/omlx-ecg-data/profiles",
    "sweep_enabled": false,
    "base_model": null
  }
}
```

`profiles_dir` defaults to `~/omlx-ecg-data/profiles`; `base_model` (unset by
default) overrides the target every profile names. A profile is a JSON file in
that directory:

```json
{
  "alias": "deepseek-unlocked",
  "base_model": "DeepSeek-V4.1-Flash-1017-oQ4e-ngram-mtp",
  "model_type": "deepseek_v41",
  "directions": "dirs/block_mean.both.npz",
  "layers": ["8-39"],
  "alpha": 1.25,
  "writers": ["attn", "ffn", "engram"],
  "mtp": "last"
}
```

`directions` is an `.npz` with `r: float32 [layers + mtp_layers, k, hidden]`
(orthonormal rows per layer, `k <= 4`).

Clients select a variant through the OpenAI `model` field:

```bash
curl localhost:8000/v1/chat/completions -H "Authorization: Bearer $KEY" \
  -H "content-type: application/json" \
  -d '{"model": "deepseek-unlocked", "messages": [{"role": "user", "content": "hi"}]}'
```

Steered responses carry `x-omlx-ecg: <alias>@<sha>`; stock requests do not.

## Guarantees

* Stock requests are bit-for-bit unchanged.
* Steering is per batch row, never a global flag; a stock row inside a mixed
  batch is identical to the same row in an all-stock batch.
* The profile is part of the prefix / SSD cache key.
* `GET /v1/omlx-ecg/status` reports patch state, alias readiness and counters.

## Debugging

Structured events go to `~/omlx-ecg-data/logs/steer.jsonl`
(`OMLX_ECG_LOG_DIR` overrides, `OMLX_ECG_LOG=0` disables).
A module whose source hash no longer matches `pins.json` stays unpatched and
shows up in `failed` on the status route.

## Scope

Adapters exist for the DeepSeek-V4.1 family only (hyper-connections, Engram,
DSpark MTP). Another architecture needs its own adapter.
