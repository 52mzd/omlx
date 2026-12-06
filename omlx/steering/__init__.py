"""Per-request activation steering profiles for oMLX.

A profile projects per-layer directions out of the residual writers at runtime,
so one loaded checkpoint can serve several behaviour variants chosen through the
``model`` field. The mechanism is directional ablation (Arditi et al., 2024) done
at inference time: numerically the same as orthogonalising the writer weights,
but per request and without re-quantising the checkpoint.

The hooks are installed by :func:`install`, which oMLX calls during startup when
``settings.steering.enabled`` is true. Because this module ships inside oMLX, the
upstream sources it wraps are pinned by source hash: a mismatch leaves that
module unpatched instead of silently running against changed code.
"""

from __future__ import annotations

import hashlib
import importlib.abc
import importlib.util
import inspect
import json
import logging
import os
import sys
import threading
from pathlib import Path

__version__ = "0.1.0"
logger = logging.getLogger("omlx.steering")

SUPPORTED_OMLX = ("0.8.5",)
PINS_FILE = Path(os.environ.get("OMLX_ECG_PINS") or Path(__file__).with_name("pins.json"))


def _resolve_attr(module, qualname):
    obj = module
    for part in qualname.split("."):
        obj = inspect.getattr_static(obj, part) if inspect.isclass(obj) else getattr(obj, part)
    if isinstance(obj, (staticmethod, classmethod)):
        obj = obj.__func__
    if isinstance(obj, property):
        obj = obj.fget
    return obj


def source_hash(module, qualname) -> str:
    return hashlib.sha256(inspect.getsource(_resolve_attr(module, qualname)).encode()).hexdigest()


class State:
    """Patch bookkeeping shared with the middleware."""

    def __init__(self, store):
        self.store = store
        self.reason = "model code not loaded yet"
        # Chosen in the app; overrides each profile's own base_model when set.
        self.base_model_override: str | None = None
        self.omlx_version = None
        self._lock = threading.Lock()
        self.patched: set[str] = set()
        self.failed: dict[str, str] = {}
        self.required: dict[str, set[str]] = {}

    def ready(self, model_type) -> bool:
        with self._lock:
            if self.failed:
                return False
            need = self.required.get(model_type or "", None)
            if need is None:
                self.reason = f"no steering adapter for model type {model_type!r}"
                return False
            if need - self.patched:
                self.reason = "model code not loaded yet"
                return False
            return True


    def base_for(self, raw: dict) -> str:
        """The model an alias actually resolves to, honouring the app's choice."""
        return self.base_model_override or raw.get("base_model")

    def record_failure(self, name: str, reason: str) -> None:
        with self._lock:
            self.failed[name] = reason
            self.reason = reason

    def record_patch(self, names) -> None:
        with self._lock:
            self.patched.update(names)

    def status(self) -> dict:
        from . import observability as obs

        with self._lock:
            failed = dict(self.failed)
            patched = sorted(self.patched)
        aliases = {}
        for alias, raw in self.store.aliases().items():
            aliases[alias] = {"base_model": self.base_for(raw), "ready": self.ready(raw.get("model_type"))}
        # Only complain about the model when a profile exists to be let down by it.
        # With no profiles at all the actionable problem is the folder, not the model.
        if not aliases:
            reason = f"no steering profiles found in {self.store.root}"
            reason_kind, reason_param = "no_profiles", str(self.store.root)
        elif any(entry["ready"] for entry in aliases.values()):
            reason = None
            reason_kind, reason_param = None, None
        else:
            reason = self.reason
            reason_kind, reason_param = "not_ready", self.reason
        snap = obs.snapshot()
        return {
            "version": __version__,
            "omlx": self.omlx_version,
            "sweep": self.store.sweep_enabled,
            "profiles_dir": str(self.store.root),
            "failed": failed,
            "reason": reason,
            "reason_kind": reason_kind,
            "reason_param": reason_param,
            "patched": patched,
            "aliases": aliases,
            "stats": snap["stats"],
            "started_at": obs.started_at(),
            "log_file": snap["log_file"],
            "recent_errors": snap["recent_errors"],
        }


STATE: State | None = None


def _check_pins(module, names, pins) -> str | None:
    expected = pins.get(module.__name__, {})
    for name in names:
        want = expected.get(name)
        if want is None:
            return f"no pin for {module.__name__}:{name}"
        try:
            got = source_hash(module, name)
        except Exception as exc:
            return f"{module.__name__}:{name} not found ({exc})"
        if got != want:
            return f"{module.__name__}:{name} changed upstream"
    return None


def _plan():
    from . import integration
    from .adapters import deepseek_v41

    plan = {
        "omlx.request": (integration.PINNED["omlx.request"], integration.patch_request),
        "omlx.patches.mlx_lm_mtp.prompt_priming": (
            integration.PINNED["omlx.patches.mlx_lm_mtp.prompt_priming"],
            integration.patch_priming,
        ),
        "omlx.scheduler": (integration.PINNED["omlx.scheduler"], integration.patch_scheduler),
        "omlx.patches.mlx_lm_mtp.batch_generator": (
            integration.PINNED["omlx.patches.mlx_lm_mtp.batch_generator"],
            integration.patch_batch_generator,
        ),
        "omlx.patches.mlx_lm_mtp.fused_batch": (
            integration.PINNED["omlx.patches.mlx_lm_mtp.fused_batch"],
            integration.patch_fused_batch,
        ),
    }
    adapter_modules = list(deepseek_v41.PINNED)
    adapter = {
        # The vendor package is imported as a whole at model load; patch once
        # its last module is in sys.modules.
        "trigger": "omlx.patches.deepseek_v41.loading",
        "modules": adapter_modules,
        "pins": deepseek_v41.PINNED,
        "install": deepseek_v41.install,
        "model_type": deepseek_v41.MODEL_TYPE,
    }
    return plan, adapter


def _apply_module(state, pins, name, module, names, patch):
    from . import observability as obs

    err = _check_pins(module, names, pins)
    if err:
        state.record_failure(name, err)
        obs.event("error", stage="patch", module=name, detail=err)
        logger.error("steering: not patching %s: %s", name, err)
        return
    patch(module)
    state.record_patch([name])
    obs.event("patch", module=name)
    logger.info("steering: patched %s", name)


def _apply_adapter(state, pins, adapter):
    from . import observability as obs

    modules = {}
    for name in adapter["modules"]:
        module = sys.modules.get(name)
        if module is None:
            module = importlib.import_module(name)
        modules[name] = module
        err = _check_pins(module, adapter["pins"][name], pins)
        if err:
            state.record_failure(name, err)
            obs.event("error", stage="adapter", model_type=adapter["model_type"], module=name, detail=err)
            logger.error("steering: adapter %s disabled: %s", adapter["model_type"], err)
            return
    try:
        adapter["install"](modules)
    except Exception as exc:  # a broken adapter must not crash oMLX
        state.record_failure(adapter["model_type"], f"adapter install failed: {exc}")
        obs.event("error", stage="adapter", model_type=adapter["model_type"], detail=str(exc))
        logger.exception("steering: adapter %s install failed", adapter["model_type"])
        return
    state.record_patch(adapter["modules"])
    for name in adapter["modules"]:
        obs.event("patch", module=name)


class _Finder(importlib.abc.MetaPathFinder):
    def __init__(self, hooks):
        self.hooks = hooks  # module name -> callable(module)
        self._busy = set()

    def find_spec(self, fullname, path, target=None):
        hook = self.hooks.get(fullname)
        if hook is None or fullname in self._busy:
            return None
        self._busy.add(fullname)
        try:
            spec = importlib.util.find_spec(fullname)
        finally:
            self._busy.discard(fullname)
        if spec is None or spec.loader is None:
            return spec
        loader = spec.loader
        original = loader.exec_module

        def exec_module(module, _original=original):
            _original(module)
            hook(module)

        loader.exec_module = exec_module
        return spec


def install(
    profiles_dir: str | os.PathLike | None = None,
    *,
    sweep: bool | None = None,
    base_model: str | None = None,
    app=None,
) -> State:
    """Install the steering hooks.

    Call during startup, before the first request is served. When ``app`` is
    given the middleware is attached to it directly; otherwise ``omlx.server``
    is patched as soon as it is imported (the out-of-tree layout).
    """
    global STATE
    from .profiles import ProfileStore

    if profiles_dir is not None:
        root = Path(profiles_dir).expanduser()
    else:
        root = Path.home() / "omlx-ecg-data" / "profiles"
        if not root.is_dir():
            # The folder used to be called omlx-steer-data; keep reading it until it moves.
            legacy = Path.home() / "omlx-steer-data" / "profiles"
            if legacy.is_dir():
                root = legacy
                logger.warning(
                    "steering: reading profiles from %s; move it to %s",
                    legacy, Path.home() / "omlx-ecg-data" / "profiles",
                )
    if sweep is None:
        sweep = False
    state = State(ProfileStore(root, sweep_enabled=sweep))
    STATE = state

    from omlx._version import __version__ as omlx_version

    from . import observability as obs

    state.omlx_version = omlx_version
    obs.event("install", version=__version__, omlx=omlx_version, profiles=str(root), sweep=bool(sweep))

    # The pins below are the gate: a module whose source changed upstream stays
    # unpatched. The version string is only a hint for a rebase.
    if omlx_version not in SUPPORTED_OMLX:
        logger.info(
            "steering: built against %s, running %s",
            SUPPORTED_OMLX, omlx_version,
        )
    try:
        pins = json.loads(PINS_FILE.read_text())
    except (OSError, ValueError) as exc:
        reason = f"cannot read {PINS_FILE}: {exc}"
        state.record_failure("pins", reason)
        obs.event("error", stage="pins", detail=reason)
        logger.error("steering: %s; steering disabled", reason)
        _install_middleware_hook(state, app)
        return state
    plan, adapter = _plan()
    # fused_batch is imported lazily by the first shared MTP verify; it is
    # patched when that happens and is not needed before.
    state.required[adapter["model_type"]] = (set(plan) - {"omlx.patches.mlx_lm_mtp.fused_batch"}) | set(
        adapter["modules"]
    )

    hooks = {}
    for name, (names, patch) in plan.items():
        hooks[name] = lambda module, _n=name, _names=names, _patch=patch: _apply_module(
            state, pins, _n, module, _names, _patch
        )
    hooks[adapter["trigger"]] = lambda module: _apply_adapter(state, pins, adapter)
    for name, hook in list(hooks.items()):
        if name in sys.modules:
            hook(sys.modules[name])
            hooks.pop(name)
    state.base_model_override = base_model or None
    sys.meta_path.insert(0, _Finder(hooks))
    _install_middleware_hook(state, app)
    logger.info("steering %s: profiles in %s, sweep %s", __version__, root, "on" if sweep else "off")
    return state


def _install_middleware_hook(state, app=None):
    if app is not None:
        from .middleware import SteerMiddleware

        app.add_middleware(SteerMiddleware, state=state)
        logger.info("steering: middleware attached")
        return

    def add(module):
        from .middleware import SteerMiddleware

        module.app.add_middleware(SteerMiddleware, state=state)
        logger.info("steering: middleware installed")

    if "omlx.server" in sys.modules:
        add(sys.modules["omlx.server"])
        return
    for finder in sys.meta_path:
        if isinstance(finder, _Finder):
            finder.hooks["omlx.server"] = add
            return
    sys.meta_path.insert(0, _Finder({"omlx.server": add}))
