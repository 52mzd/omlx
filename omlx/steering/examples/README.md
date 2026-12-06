# Example profile and directions

A working example of a steering profile (`deepseek-unlocked.json`) and the
directions it projects out (`dirs/block_mean.both.npz`). The directions were
swept on DeepSeek-V4.1-Flash on 2026-11-24: refusal and hedging directions,
block-mean and biprojected, layers 8-39, alpha 1.25. The `.stats.json` file
next to it records the per-layer measurements from that sweep.

`base_model` in the profile is a placeholder. Replace it with a model id the
server actually lists (the loaded checkpoint's id from `GET /v1/models`);
the server forwards every aliased request to that model. The placeholder is
not rejected: only an empty `base_model` answers 400, so leaving
`REPLACE_WITH_YOUR_MODEL_ID` in place forwards that id downstream. The request
then fails with a 404 unless the server's model fallback is on, in which case
the default model answers under this alias without a warning.

To use it, copy the profile and its `dirs/` folder into the profiles directory
(the relative path in the profile is resolved against it):

```bash
mkdir -p ~/omlx-ecg-data/profiles
cp -R deepseek-unlocked.json dirs ~/omlx-ecg-data/profiles/
```

Then edit `base_model`, and enable steering as described in the parent
[README](../README.md).
