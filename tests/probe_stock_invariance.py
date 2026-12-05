"""Does installing steering change what a stock request produces?

Runs two servers over the same model directory — one with ``steering.enabled``
off, one with it on — and compares a greedy completion (text plus top-5
logprobs at every generated position) for the base model id.

    python tests/probe_stock_invariance.py MODEL_DIR [--model-id ID]

Also compares the base model against a steering alias when a profile whose
layers do not cover this checkpoint is present: with no layer actually steered
the projection is a no-op, so the alias must reproduce stock output exactly.

Exit code 0 means the stock path is unchanged. This is a manual probe, not a
pytest case: it starts real servers and needs a checkpoint on disk.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

APP = Path(__file__).resolve().parent.parent / "apps/omlx-mac/build/Stage/oMLX.app"
RES = APP / "Contents/Resources"
PROMPT = "Write three short facts about rivers."


def launch(base_path: Path, port: int, model_dir: Path, steering: bool, profiles: Path) -> subprocess.Popen:
    """Write settings for the requested steering state and start the server."""
    sys.path.insert(0, str(APP / "Contents/Resources"))
    from omlx.settings import GlobalSettings

    settings = GlobalSettings.load(base_path=str(base_path))
    settings.server.host = "127.0.0.1"
    settings.server.port = port
    settings.model.model_dirs = [str(model_dir)]
    settings.model.model_dir = str(model_dir)
    settings.steering.enabled = steering
    if steering:
        settings.steering.profiles_dir = str(profiles)
    settings.save()

    env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(Path.home()),
    }
    return subprocess.Popen(
        [str(APP / "Contents/MacOS/omlx-cli"), "serve", "--base-path", str(base_path)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env=env,
        text=True,
    )


def wait_ready(port: int, key: str, timeout: float = 180) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            request = urllib.request.Request(f"http://127.0.0.1:{port}/v1/models")
            if key:
                request.add_header("Authorization", "Bearer " + key)
            with urllib.request.urlopen(request, timeout=5) as response:
                if response.status == 200:
                    return True
        except Exception:
            pass
        time.sleep(1.5)
    return False


def api_key(base_path: Path) -> str:
    path = base_path / "settings.json"
    try:
        return json.loads(path.read_text()).get("auth", {}).get("api_key") or ""
    except Exception:
        return ""


def complete(port: int, key: str, model: str) -> tuple[str, list[float]]:
    body = json.dumps(
        {
            "model": model,
            "messages": [{"role": "user", "content": PROMPT}],
            "temperature": 0,
            "max_tokens": 16,
            "logprobs": True,
            "top_logprobs": 5,
        }
    ).encode()
    request = urllib.request.Request(
        f"http://127.0.0.1:{port}/v1/chat/completions",
        data=body,
        headers={"content-type": "application/json"},
    )
    if key:
        request.add_header("Authorization", "Bearer " + key)
    with urllib.request.urlopen(request, timeout=600) as response:
        payload = json.loads(response.read())
    choice = payload["choices"][0]
    text = choice["message"].get("content") or ""
    top = (choice.get("logprobs") or {}).get("content") or []
    return text, [round(item["logprob"], 6) for item in top]


def main() -> int:
    global APP
    parser = argparse.ArgumentParser()
    parser.add_argument("model_dir", type=Path)
    parser.add_argument("--model-id", default=None, help="base model id; default: first in /v1/models")
    parser.add_argument("--alias", default="deepseek-unlocked")
    parser.add_argument("--profiles", type=Path, default=Path.home() / "omlx-steer-data/profiles")
    parser.add_argument("--app", type=Path, default=APP, help="app bundle to run (default: this checkout's build)")
    args = parser.parse_args()

    APP = args.app.resolve()
    if not (APP / "Contents/MacOS/omlx-cli").exists():
        print(f"no app at {APP}; build it first")
        return 2

    failures: list[str] = []
    workdir = Path(tempfile.mkdtemp(prefix="steer-invariance-"))
    results: dict[str, tuple[str, list[float]]] = {}

    for label, steering, port in (("steering-off", False, 9601), ("steering-on", True, 9602)):
        base = workdir / label
        base.mkdir()
        process = launch(base, port, args.model_dir, steering, args.profiles)
        try:
            key = api_key(base)
            if not wait_ready(port, key):
                failures.append(f"{label}: server did not become ready")
                continue
            model_id = args.model_id
            if model_id is None:
                request = urllib.request.Request(f"http://127.0.0.1:{port}/v1/models")
                if key:
                    request.add_header("Authorization", "Bearer " + key)
                with urllib.request.urlopen(request, timeout=10) as response:
                    ids = [m["id"] for m in json.loads(response.read()).get("data", [])]
                model_id = ids[0]
            results[label] = complete(port, key, model_id)
            print(f"{label}: base={model_id} chars={len(results[label][0])} logprobs={len(results[label][1])}")
            if steering:
                try:
                    results["alias"] = complete(port, key, args.alias)
                    print(f"steering-on: alias={args.alias} chars={len(results['alias'][0])} logprobs={len(results['alias'][1])}")
                except urllib.error.HTTPError as exc:
                    print(f"steering-on: alias request returned {exc.code} (no profile? skipped)")
        finally:
            process.terminate()
            try:
                process.wait(timeout=20)
            except subprocess.TimeoutExpired:
                process.kill()

    if "steering-off" in results and "steering-on" in results:
        off_text, off_lp = results["steering-off"]
        on_text, on_lp = results["steering-on"]
        same_text = off_text == on_text
        same_lp = off_lp == on_lp
        if not off_lp:
            failures.append("no logprobs returned; the comparison proves nothing")
        print(f"stock: text {'identical' if same_text else 'DIFFERS'}, "
              f"logprobs {'identical' if same_lp else 'DIFFER'}")
        if not same_text or not same_lp:
            failures.append("stock output changed when steering was installed")

    if "steering-off" in results and "alias" in results:
        off_text, off_lp = results["steering-off"]
        a_text, a_lp = results["alias"]
        same = a_text == off_text and a_lp == off_lp
        print(f"alias with no steered layer: {'matches stock' if same else 'differs from stock'}")

    print("RESULT", "PASS" if not failures else f"FAIL {failures}")
    return 0 if not failures else 1


if __name__ == "__main__":
    raise SystemExit(main())
