# This fork: per-request activation steering

A fork of [jundot/omlx](https://github.com/jundot/omlx) that adds **activation
steering** — projecting refusal and hedging directions out of a model's residual
stream at request time, over one already-loaded checkpoint.

Everything upstream does still works and stays on by default; steering is off
until you enable it.

---

## What it adds

### Project the directions out, do not retrain

A *profile* names a set of per-layer directions and a strength. At inference the
server subtracts the component of each hidden state that points along them:

```
out -= alpha * Rᵀ (R out)
```

This is numerically the same as orthogonalising the writer weights offline
(Arditi et al., 2024, *Refusal in Language Models Is Mediated by a Single
Direction*), but with two differences that matter here:

- **No re-quantised checkpoint.** The weights on disk are untouched, so a 40 GB
  model costs nothing extra to keep around.
- **Per-row.** Two rows of the same continuous batch can be steered differently,
  which is what makes it a *request* property rather than a *server* property.

### One model, several behaviours

Each profile gets an **alias**. Clients ask for the alias instead of the base
model and get that profile applied; asking for the base model name gets the
unmodified behaviour. One loaded checkpoint therefore serves both, with no second
copy in memory.

```bash
# steered
curl localhost:9002/v1/chat/completions -d '{"model":"deepseek-unlocked", ...}'

# untouched
curl localhost:9002/v1/chat/completions -d '{"model":"DeepSeek-V4.1-Flash", ...}'
```

Steered responses carry `x-omlx-ecg: <alias>@<sha>` so a client can tell which
path a reply took.

### Where it hooks

Applied at the residual writers, per layer: attention, feed-forward, Engram, and
the MTP (multi-token prediction) tail. The DeepSeek-V4.1 adapter is the one that
ships; `omlx/steering/adapters/` is where another architecture goes.

### A live readout in the macOS app

The menubar app gains a **Model ECG** screen:

- a PQRST trace whose amplitude and tremor follow how much projection is actually
  landing and how many tokens are streaming — idle when nothing is happening,
  violent when a profile is biting
- per-alias counters: requests, projected forwards, projection points, generated
  and prompt tokens, with a reset button
- a base-model picker and an alias editor, so a profile can be retargeted without
  editing JSON

The trace is driven by a timer in the view model rather than a `TimelineView`
schedule, which stops firing when nothing else in the view changes.

---

## Enabling it

Off by default. `~/.omlx/settings.json`:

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

A profile is a JSON file in `profiles_dir`:

```json
{
  "alias": "deepseek-unlocked",
  "base_model": "DeepSeek-V4.1-Flash-1017",
  "model_type": "deepseek_v41",
  "directions": "dirs/block_mean.both.npz",
  "layers": ["8-39"],
  "alpha": 1.25,
  "writers": ["attn", "ffn", "engram"],
  "mtp": "last"
}
```

`layers` accepts a list of ranges over the base model's layer indices. A profile
whose ranges miss every layer of the loaded model still runs — it just projects
nothing, which the UI reports rather than hides.

Full reference: [`omlx/steering/README.md`](omlx/steering/README.md).

---

## HTTP API

| Endpoint | Purpose |
|---|---|
| `GET /v1/omlx-ecg/status` | readiness per alias, counters, last error |
| `POST /v1/omlx-ecg/reset` | clear the counters |

Both need the same API key as the rest of `/v1`.

---

## Tests

```bash
pytest tests/test_steering.py tests/test_steering_server.py
```

`tests/test_steering_model_hooks.py` exercises the real hooks against a tiny
checkpoint built by `tools/make_tiny_v41.py`; it is marked `slow` and skipped by
default.

On the app side, `xcodebuild test -only-testing:oMLXTests` covers the waveform
shape, the intensity easing and the alias editor.

---

## Keeping up with upstream

`main` here tracks `jundot/omlx`; the work lives on `feature/ecg`.

```bash
git fetch origin            # origin = jundot/omlx
git merge origin/main       # on feature/ecg
```

The steering hooks are additions rather than edits, so the merge is usually
clean: bringing this branch from 0.8.5 to 0.8.6rc1 touched 56 upstream commits
and conflicted on one line, where two imports landed on the same line.

---

## Licence

Same as upstream. The steering code carries the upstream project's licence.
