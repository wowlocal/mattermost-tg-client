"""Use the persistent Kido guest assigned to the active Hermes profile."""

from pathlib import Path

from agent.terminal_env_provider import TerminalEnvironmentProvider
from hermes_constants import get_hermes_home
from tools.environments.base import BaseEnvironment
from tools.environments.base_output import _popen_bash

HOST_HOME = Path.home()
KIDO_ROOT = HOST_HOME / ".local/share/hermes-kido"
KIDO = KIDO_ROOT / "kido-0.6.0/bin/kido"
GUEST_TOOLCHAIN = "/opt/hermes-toolchain"
GUEST_BY_PROFILE = {f"kido{number}": f"hermes-kido-{number}" for number in range(1, 5)}


class KidoEnvironment(BaseEnvironment):
    cleanup_stops_processes = False

    def __init__(self, *, guest, cwd, timeout):
        self.guest = guest
        super().__init__(cwd=cwd, timeout=timeout)

    def _run_bash(self, cmd_string, *, login=False, timeout=120, stdin_data=None):
        cmd = [str(KIDO), "exec", "-w", "/"]
        if stdin_data is not None:
            cmd.append("-i")
        cmd.extend([
            self.guest,
            f"{GUEST_TOOLCHAIN}/python/bin/python3",
            f"{GUEST_TOOLCHAIN}/run-command.py",
            str(timeout),
            "/usr/local/bin/bash",
            "-lc" if login else "-c",
            cmd_string,
        ])
        return _popen_bash(cmd, stdin_data, env={
            "HOME": str(HOST_HOME),
            "KIDO_HOME": str(KIDO_ROOT / "state"),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        })

    def cleanup(self):
        self.stop_all_processes()


class KidoProvider(TerminalEnvironmentProvider):
    name = "kido_execution"
    display_name = "Kido"

    @property
    def default_cwd(self):
        return "/workspace"

    @property
    def env_description(self):
        return "a dedicated KidoDarwin ARM64 guest"

    def is_available(self):
        return KIDO.is_file() and get_hermes_home().name in GUEST_BY_PROFILE

    def create_environment(self, *, cwd, timeout, **kwargs):
        guest = GUEST_BY_PROFILE.get(get_hermes_home().name)
        if guest is None:
            raise RuntimeError("The active Hermes profile has no assigned Kido guest.")
        return KidoEnvironment(guest=guest, cwd=cwd or self.default_cwd, timeout=timeout)


def register(ctx):
    ctx.register_terminal_environment_provider(KidoProvider())
