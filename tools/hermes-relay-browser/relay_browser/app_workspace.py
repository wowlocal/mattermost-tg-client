"""Read and write Relay app files in the terminal tool's workspace."""

from __future__ import annotations

import base64
import json
from pathlib import Path
import shlex
import sys

MAX_APP_BYTES = 2 << 20
SKIP_DIRS = {"node_modules", "__pycache__"}


def _read_folder(folder: Path) -> dict:
    if not folder.is_dir():
        return {"missing": True, "error": f"no folder {folder}: write the app's files there first"}
    files = {}
    total = 0
    for path in sorted(folder.rglob("*")):
        relative = path.relative_to(folder)
        if any(part in SKIP_DIRS or part.startswith(".") for part in relative.parts):
            continue
        if not path.is_file() or folder not in path.resolve().parents:
            continue
        with path.open("rb") as source:
            data = source.read(MAX_APP_BYTES - total + 1)
        total += len(data)
        if total > MAX_APP_BYTES:
            return {"error": "the folder holds more than 2048 KB; apps are at most 2 MB"}
        files[relative.as_posix()] = base64.b64encode(data).decode()
    if "index.html" not in files:
        try:
            manifest = json.loads(base64.b64decode(files.get("relay.json", "")))
        except ValueError:
            manifest = None
        if not isinstance(manifest, dict) or manifest.get("page") is not False:
            return {"error": f'{folder} has no index.html at its top (a widget-only app says "page": false in relay.json)'}
    return {"folder": str(folder), "files": files, "bytes": total}


def _write_folder(folder: Path, files: dict[str, str]) -> dict:
    entries = {}
    for relative, encoded in files.items():
        target = (folder / relative).resolve()
        if folder in target.parents:
            entries[relative] = (target, base64.b64decode(encoded))
    folder.mkdir(parents=True, exist_ok=True)
    for target, data in entries.values():
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
    return {"folder": str(folder), "files": sorted(entries)}


def _perform(command: dict) -> dict:
    try:
        folder = Path(command["folder"]).expanduser()
        if command["action"] == "read":
            return _read_folder(folder.resolve())
        if command["action"] == "locate":
            for candidate in command["candidates"]:
                path = Path(candidate).expanduser()
                if path.is_dir():
                    return {"folder": str(path)}
            return {"folder": str(folder)}
        return _write_folder(folder.resolve(), command["files"])
    except (OSError, ValueError, RuntimeError) as error:
        return {"error": str(error)}


def execute(action: str, folder: str, *, task_id: str | None = None,
            files: dict[str, str] | None = None, candidates: list[str] | None = None) -> dict:
    """Use the same backend and working directory as the caller's file tools."""
    command = {"action": action, "folder": folder, "files": files, "candidates": candidates or []}
    try:
        from tools.environments.base import env_uses_host_filesystem
        from tools.file_tools import _get_file_ops

        operations = _get_file_ops(task_id or "default")
        environment = operations.env
        cwd = getattr(environment, "cwd", None) or operations.cwd
        if env_uses_host_filesystem(environment):
            command["folder"] = str(Path(cwd) / Path(folder).expanduser())
            command["candidates"] = [str(Path(cwd) / Path(path).expanduser()) for path in command["candidates"]]
            return _perform(command)

        # The guest receives this helper and app data through Hermes's exec channel.
        # Passing the JSON on stdin keeps a large app out of the shell argument list.
        code = Path(__file__).read_text(encoding="utf-8")
        result = environment.execute(
            "python3 -c " + shlex.quote(code), cwd=cwd,
            stdin_data=json.dumps(command), timeout=30,
        )
        if result.get("returncode") == 0:
            response = json.loads(result["output"])
            if isinstance(response, dict):
                return response
    except ModuleNotFoundError as error:
        # The plugin's stand-alone tests run without the Hermes package.
        if task_id is None and error.name in {"tools", "tools.environments"}:
            return _perform(command)
    except (ImportError, OSError, ValueError, RuntimeError):
        pass
    return {"error": f"could not {action} {folder!r} in the active terminal environment"}


if __name__ == "__main__":
    print(json.dumps(_perform(json.load(sys.stdin))))
