"""Exercise the existing tunnel launcher with a fake SSH executable and no network."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "prod/tunnel.sh"


class TunnelTests(unittest.TestCase):
    def launch(self, *, port=None, config=None, primary=255, standby=0, disable=False, standard=False):
        with tempfile.TemporaryDirectory() as root:
            work = Path(root)
            if config is not None:
                (work / "tunnel-fallback.port").write_text(config)
            fake = work / "ssh"
            fake.write_text(
                '#!/bin/sh\n'
                'printf "%s\\n" "$*" >>"$HOME/calls"\n'
                'case "$*" in *HostKeyAlias=*) exit "$STANDBY" ;; *) exit "$PRIMARY" ;; esac\n'
            )
            if disable:
                fake.write_text(fake.read_text().replace('case "$*"', 'rm -f "$HOME/tunnel-fallback.port"\ncase "$*"'))
            fake.chmod(0o700)
            env = {
                "PATH": root + os.pathsep + os.defpath, "HOME": root, "RELAY_CLOUD_PROD_DIR": root,
                "RELAY_TUNNEL_ACCOUNT": "service", "RELAY_TUNNEL_HOST": "relay.example.invalid",
                "RELAY_TUNNEL_KEY": "/test/service", "PRIMARY": str(primary), "STANDBY": str(standby)
            }
            if port is not None:
                env["RELAY_TUNNEL_FALLBACK_PORT"] = port
            args = ["/bin/sh", str(SCRIPT)]
            if standard:
                args.append("--standard-only")
                env.update(RELAY_TUNNEL_REMOTE_STANDARD="18977", RELAY_TUNNEL_KNOWN_HOSTS="/test/known_hosts")
            result = subprocess.run(args, env=env, capture_output=True, timeout=5)
            calls = (work / "calls").read_text().splitlines()
            for call in calls:
                self.assertIn("-i /test/service ", call)
                for opt in ("IdentitiesOnly", "BatchMode", "StrictHostKeyChecking", "ExitOnForwardFailure"):
                    self.assertIn("-o " + opt + "=yes", call)
                if standard:
                    self.assertIn("-F /dev/null -T", call)
                    for option in ("IdentityAgent=none", "UpdateHostKeys=no", "UserKnownHostsFile=/test/known_hosts",
                                   "HostKeyAlgorithms=ssh-ed25519"):
                        self.assertIn("-o " + option, call)
                mappings = ("18977:127.0.0.1:8975",) if standard else ("18975:127.0.0.1:8975", "18976:127.0.0.1:8976")
                self.assertEqual(call.count("-R "), len(mappings))
                for mapping in mappings:
                    self.assertIn("-R 127.0.0.1:" + mapping, call)
            self.assertTrue(calls[0].endswith("service@relay.example.invalid"))
            return result.returncode, calls

    def test_unchanged_without_a_valid_port(self):
        for port in (None, "", "-p 24", "0", "01234", "65536", "22", "1" * 60, "localhost:2000"):
            with self.subTest(port=port):
                code, calls = self.launch(port=port)
                self.assertEqual((code, len(calls)), (255, 1))
                self.assertIn("ConnectTimeout=15", calls[0])

    def test_no_second_listener_after_success(self):
        code, calls = self.launch(primary=0, config="21000\n")
        self.assertEqual((code, len(calls)), (0, 1))

    def test_disabling_backup_while_connected_takes_effect_on_failure(self):
        code, calls = self.launch(config="21000", disable=True)
        self.assertEqual((code, len(calls)), (255, 1))

    def test_same_host_and_identity_on_fallback(self):
        code, calls = self.launch(config="21000\n")
        self.assertEqual((code, len(calls)), (0, 2))
        self.assertIn("HostKeyAlias=relay.example.invalid", calls[1])
        self.assertTrue(calls[1].endswith("-p 21000 service@127.0.0.1"))

    def test_reports_failure_to_supervisor(self):
        code, calls = self.launch(config="21000", port="22000", standby=255)
        self.assertEqual((code, len(calls)), (255, 2))
        self.assertIn("-p 22000 ", calls[1])

    def test_standard_keeps_one_listener_and_the_same_pin(self):
        code, calls = self.launch(standard=True, config="21000\n")
        self.assertEqual((code, len(calls)), (0, 2))
        self.assertIn("HostKeyAlias=relay.example.invalid", calls[1])
        self.assertTrue(calls[1].endswith("-p 21000 service@127.0.0.1"))
        for port, primary, expected in ((None, 255, 255), ("invalid", 255, 255), ("21000", 0, 0)):
            code, calls = self.launch(standard=True, config=port, primary=primary)
            self.assertEqual((code, len(calls)), (expected, 1))

    def test_standard_refuses_incomplete_settings_before_ssh(self):
        with tempfile.TemporaryDirectory() as root:
            result = subprocess.run(["/bin/sh", str(SCRIPT), "--standard-only"], env={"HOME": root, "PATH": root},
                                    capture_output=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b"missing service directory", result.stderr)


if __name__ == "__main__":
    unittest.main()
