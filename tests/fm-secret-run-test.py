"""CLI tests for the wrapper. Every credential and response is a smoke dummy."""

import http.server
import json
import os
from pathlib import Path
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest


ROOT = Path(__file__).resolve().parents[1]
ORIGIN = "https://bbchat-ci.tail7f759.ts.net"
CLIENT_ID = "dummy-smoke-client-id"
CLIENT_SECRET = "dummy-smoke-client-secret"
TOKEN = "dummy-smoke-access-token"
VALUE = "dummy smoke value  =  $not-expanded"
LOGIN = "/api/v1/auth/universal-auth/login"
QUERY = "/api/v3/secrets/raw?workspaceSlug=smoke&environment=dev&secretPath=%2F"


class SmokeAPI(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def respond(self, code, body):
        self.send_response(code)
        if code == 307:
            self.send_header("Location", "/unexpected-redirect")
        self.end_headers()
        try:
            self.wfile.write(json.dumps(body).encode())
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_POST(self):
        self.server.requests.append(self.path)
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.server.login_status != 200:
            self.respond(self.server.login_status, {"message": CLIENT_SECRET})
            return
        if self.path != LOGIN or body != {"clientId": CLIENT_ID, "clientSecret": CLIENT_SECRET}:
            self.respond(401, {"message": CLIENT_SECRET})
            return
        self.respond(200, {"accessToken": TOKEN})

    def do_GET(self):
        self.server.requests.append(self.path)
        if self.path != QUERY or self.headers.get("Authorization") != f"Bearer {TOKEN}":
            self.respond(403, {"message": TOKEN})
            return
        if self.server.stall_fetch:
            self.server.stall.wait(3)
        self.respond(self.server.fetch_status, self.server.fetch_result)


class WrapperTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        auth = self.home / ".config/factory/infisical/sm-platform"
        auth.mkdir(parents=True)
        for name, value in [("client-id", CLIENT_ID), ("client-secret", CLIENT_SECRET)]:
            file = auth / name
            file.write_text(value + "\n")
            file.chmod(0o600)
        self.server = self.enterContext(http.server.HTTPServer(("127.0.0.1", 0), SmokeAPI))
        self.server.requests = []
        self.server.login_status = 200
        self.server.fetch_status = 200
        self.server.fetch_result = {"secrets": [{"secretKey": "SMOKE_DUMMY", "secretValue": VALUE}]}
        self.server.stall = threading.Event()
        self.server.stall_fetch = False
        worker = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.05})
        worker.start()
        self.addCleanup(worker.join)
        self.addCleanup(self.server.shutdown)
        self.addCleanup(self.server.stall.set)
        self.wrapper = self.home / "fm-secret-run"
        shutil.copyfile(ROOT / "bin/fm-secret-trace-policy.json", self.home / "fm-secret-trace-policy.json")
        loopback = f"http://127.0.0.1:{self.server.server_port}"
        source = (ROOT / "bin/fm-secret-run").read_text()
        self.assertIn(ORIGIN, source)
        self.wrapper.write_text(source.replace(ORIGIN, loopback).replace("REQUEST_TIMEOUT = 5", "REQUEST_TIMEOUT = 1"))
        self.wrapper.chmod(0o700)
        self.env = {"HOME": str(self.home), "PATH": os.defpath, "PARENT_DUMMY": "kept"}
        self.probe = self.home / "probe.py"
        self.probe.write_text(
            "import os, sys\n"
            f"assert os.environ['SMOKE_DUMMY'] == {VALUE!r}\n"
            "assert os.environ['PARENT_DUMMY'] == 'kept'\n"
            "assert sys.argv[1:] == ['original', '', 'one argument']\n"
            f"for dummy in {CLIENT_ID, CLIENT_SECRET, TOKEN!r}:\n"
            "    assert not any(dummy in item for item in [*os.environ.values(), *sys.argv])\n"
            "print('smoke variable present')\n"
        )

    def run_wrapper(self, *options, command=None):
        if command is None:
            command = [sys.executable, "-I", str(self.probe), "original", "", "one argument"]
        return subprocess.run(
            [str(self.wrapper), "sm-platform", "smoke", "dev", "/", *options, "--", *command],
            env=self.env, text=True, capture_output=True, timeout=8,
        )

    def test_fetches_one_scope_and_execs_with_only_the_fetched_values(self):
        result = self.run_wrapper()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "smoke variable present\n")
        self.assertEqual(result.stderr, "")
        self.assertEqual(self.server.requests, [LOGIN, QUERY])

    def test_auth_refusal_uses_fallback_and_logs_only_scope_and_reason(self):
        self.server.login_status = 401
        fallback = self.home / "smoke.env"
        fallback.write_text(f"# dummy fixture\nexport SMOKE_DUMMY='{VALUE}'\n")
        result = self.run_wrapper("--fallback-file", str(fallback))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "smoke variable present\n")
        self.assertEqual(result.stderr,
                         'fm-secret-run: home="sm-platform" project="smoke" env="dev" '
                         'path="/" reason=login-http-401;fallback-used\n')
        self.assertEqual(self.server.requests, [LOGIN])

    def test_does_not_follow_redirects_from_auth(self):
        self.server.login_status = 307
        result = self.run_wrapper()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr,
                         'fm-secret-run: home="sm-platform" project="smoke" env="dev" '
                         'path="/" reason=login-http-307\n')
        self.assertEqual(self.server.requests, [LOGIN])

    def test_fetch_failures_use_the_same_fallback_without_logging_response_content(self):
        fallback = self.home / "smoke.env"
        fallback.write_text(f"SMOKE_DUMMY=\"{VALUE}\"\n")
        scenarios = [
            (404, {"message": CLIENT_ID}, False, "fetch-http-404"),
            (503, {"message": VALUE}, False, "fetch-http-503"),
            (200, {"unexpected": TOKEN}, False, "invalid-response"),
            (200, {}, True, "timeout"),
        ]
        for status, body, stall, reason in scenarios:
            with self.subTest(reason=reason):
                self.server.fetch_status = status
                self.server.fetch_result = body
                self.server.stall_fetch = stall
                self.server.requests.clear()
                result = self.run_wrapper("--fallback-file", str(fallback))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, "smoke variable present\n")
                self.assertEqual(result.stderr,
                                 'fm-secret-run: home="sm-platform" project="smoke" env="dev" '
                                 f'path="/" reason={reason};fallback-used\n')
                self.assertEqual(self.server.requests, [LOGIN, QUERY])

    def test_unreachable_uses_fallback_and_missing_fallback_does_not_start_child(self):
        self.server.shutdown()
        self.server.server_close()
        fallback = self.home / "smoke.env"
        missing = self.run_wrapper("--fallback-file", str(fallback))
        self.assertNotEqual(missing.returncode, 0)
        self.assertEqual(missing.stdout, "")
        self.assertEqual(missing.stderr,
                         'fm-secret-run: home="sm-platform" project="smoke" env="dev" '
                         'path="/" reason=connection-error;fallback-unavailable\n')
        fallback.write_text(f"SMOKE_DUMMY={VALUE}\n")
        used = self.run_wrapper("--fallback-file", str(fallback))
        self.assertEqual(used.returncode, 0, used.stderr)
        self.assertEqual(used.stdout, "smoke variable present\n")
        self.assertEqual(used.stderr,
                         'fm-secret-run: home="sm-platform" project="smoke" env="dev" '
                         'path="/" reason=connection-error;fallback-used\n')

    def test_bad_fallback_is_not_executed_or_partially_used(self):
        self.server.login_status = 401
        fallback = self.home / "smoke.env"
        side_effect = self.home / "should-not-exist"
        fallback.write_text(f"SMOKE_DUMMY=$(touch {side_effect})\nnot an assignment\n")
        result = self.run_wrapper("--fallback-file", str(fallback), command=["echo", "child started"])
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr,
                         'fm-secret-run: home="sm-platform" project="smoke" env="dev" '
                         'path="/" reason=login-http-401;fallback-invalid\n')
        self.assertFalse(side_effect.exists())

    def test_missing_credentials_do_not_start_login(self):
        (self.home / ".config/factory/infisical/sm-platform/client-secret").unlink()
        result = self.run_wrapper()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr,
                         'fm-secret-run: home="sm-platform" project="smoke" env="dev" '
                         'path="/" reason=credentials-unavailable\n')
        self.assertEqual(self.server.requests, [])

    def test_does_not_fetch_with_debugging_or_shell_trace_active(self):
        cases = [({"DEBUG": "1"}, ["true"]), ({"SHELLOPTS": "braceexpand:xtrace"}, ["true"]),
                 ({}, ["/bin/bash", "-euxc", "true"]), ({}, ["/bin/sh", "-c", "set -x; true"]),
                 ({}, ["/bin/bash", "-o", "pipefail", "-c", "set -x; true"]),
                 ({}, ["/bin/bash", "-euo", "pipefail", "-c", "set -x; true"]),
                 ({}, ["/bin/bash", "-euo", "xtrace", "-c", "true"]),
                 ({}, ["/bin/sh", "-c", "set -o pipefail -x; true"]),
                 ({}, ["/bin/bash", "-c", "-x", "true"]),
                 ({}, ["/bin/bash", "-co", "pipefail", "set -x; true"]),
                 ({}, ["/bin/bash", "-c", "shopt -so xtrace; true"]),
                 ({}, ["/bin/bash", "-c", "shopt -s -o xtrace && true"]),
                 ({}, ["zsh", "-c", "setopt no_unset X_TRACE; true"]),
                 ({"SHELLOPTS": "braceexpand:verbose"}, ["true"]),
                 ({}, ["env", "/bin/bash", "-x", "-c", "true"]),
                 ({}, ["nice", "-n", "5", "/bin/sh", "-xc", "true"]),
                 ({}, ["/bin/sh", "-c", "true && env bash -euxo pipefail -c true"]),
                 ({}, ["/bin/sh", "-c", "sh -c 'set -x; true'"])]
        for env, command in cases:
            with self.subTest(env=env, command=command):
                self.env = {"HOME": str(self.home), "PATH": os.defpath, **env}
                result = self.run_wrapper(command=command)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertEqual(result.stderr,
                                 'fm-secret-run: home="sm-platform" project="smoke" env="dev" '
                                 'path="/" reason=debug-or-trace\n')
                self.assertEqual(self.server.requests, [])

    def test_trace_policy_matches_shared_command_position_cases(self):
        cases = json.loads((ROOT / "tests/fixtures/fm-secret-trace-cases.json").read_text())
        for case in cases:
            with self.subTest(argv=case["argv"]):
                self.server.requests.clear()
                result = self.run_wrapper(command=case["argv"])
                self.assertEqual(result.stdout, "")
                if case["deny"]:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(result.stderr,
                                     'fm-secret-run: home="sm-platform" project="smoke" env="dev" '
                                     'path="/" reason=debug-or-trace\n')
                    self.assertEqual(self.server.requests, [])
                else:
                    self.assertEqual(result.returncode, 0)
                    self.assertEqual(result.stderr, "")
                    self.assertEqual(self.server.requests, [LOGIN, QUERY])

    def test_shell_options_with_arguments_still_run_the_consumer(self):
        result = self.run_wrapper(command=["/bin/bash", "-euo", "pipefail", "-c", 'exec "$0" "$@"', sys.executable,
                                           "-I", str(self.probe), "original", "", "one argument"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "smoke variable present\n")
        self.assertEqual(self.server.requests, [LOGIN, QUERY])

    def test_shell_that_turns_tracing_off_runs_the_consumer_directly_or_launched(self):
        for launcher in [], ["env"]:
            with self.subTest(launcher=launcher):
                self.server.requests.clear()
                result = self.run_wrapper(command=[*launcher, "/bin/bash", "-c",
                                                   'shopt -u -o xtrace; set +o xtrace; exec "$0" "$@"',
                                                   sys.executable, "-I", str(self.probe), "original", "", "one argument"])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, "smoke variable present\n")
                self.assertEqual(self.server.requests, [LOGIN, QUERY])

    def test_startup_file_variables_are_not_passed_to_consumers(self):
        startup = self.home / "startup.sh"
        startup.write_text("set -x\n")
        # Probe only presence, never expand or print the dummy value.
        self.probe.write_text(
            "import os\n"
            "assert 'BASH_ENV' not in os.environ and 'ENV' not in os.environ\n"
            "assert 'SMOKE_DUMMY' in os.environ and os.environ['PARENT_DUMMY'] == 'kept'\n"
            "print('smoke variable present')\n"
        )
        for shell in (None, "bash", "sh"):
            for fetched in (False, True):
                with self.subTest(shell=shell, fetched=fetched):
                    self.server.requests.clear()
                    self.server.fetch_result = {"secrets": [{"secretKey": "SMOKE_DUMMY", "secretValue": VALUE}]}
                    for key in ("BASH_ENV", "ENV"):
                        self.env.pop(key, None)
                        if fetched:
                            self.server.fetch_result["secrets"].append({"secretKey": key, "secretValue": str(startup)})
                        else:
                            self.env[key] = str(startup)
                    probe = [sys.executable, "-I", str(self.probe)]
                    command = [shell, "-c", 'exec "$0" "$@"', *probe] if shell else probe
                    result = self.run_wrapper(command=command)
                    self.assertEqual(result.returncode, 0)
                    self.assertEqual(result.stdout, "smoke variable present\n")
                    self.assertEqual(result.stderr, "")
                    self.assertEqual(self.server.requests, [LOGIN, QUERY])

    def test_tls_trust_ignores_certificate_environment_overrides(self):
        # A dummy self-signed loopback CA named only by SSL_CERT_FILE and
        # SSL_CERT_DIR must not be trusted, so no credentials are sent.
        openssl = shutil.which("openssl")
        if openssl is None:
            self.skipTest("openssl is not available to create the dummy certificate")
        ca = self.home / "dummy-ca"
        ca.mkdir()
        (ca / "openssl.cnf").write_text(
            "[req]\ndistinguished_name = dn\nx509_extensions = ext\nprompt = no\n"
            "[dn]\nCN = 127.0.0.1\n"
            "[ext]\nsubjectAltName = IP:127.0.0.1\nbasicConstraints = critical, CA:TRUE\n")
        subprocess.run([openssl, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
                        "-config", ca / "openssl.cnf", "-keyout", ca / "key.pem", "-out", ca / "cert.pem"],
                       check=True, capture_output=True, timeout=30)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(ca / "cert.pem", ca / "key.pem")
        server = self.enterContext(http.server.HTTPServer(("127.0.0.1", 0), SmokeAPI))
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        server.requests, server.login_status = [], 200
        server.fetch_status, server.fetch_result = 200, self.server.fetch_result
        server.stall, server.stall_fetch = self.server.stall, False
        worker = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05})
        worker.start()
        self.addCleanup(worker.join)
        self.addCleanup(server.shutdown)
        source = (ROOT / "bin/fm-secret-run").read_text()
        self.wrapper.write_text(source.replace(ORIGIN, f"https://127.0.0.1:{server.server_port}"))
        self.env.update(SSL_CERT_FILE=str(ca / "cert.pem"), SSL_CERT_DIR=str(ca))
        result = self.run_wrapper()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr,
                         'fm-secret-run: home="sm-platform" project="smoke" env="dev" '
                         'path="/" reason=tls-error\n')
        self.assertEqual(server.requests, [])


def live_smoke():
    # Start with a known environment so the single dummy can be detected
    # without knowing, passing, or printing its name or value.
    probe = """
import os
baseline = {'HOME', 'PATH', 'LC_CTYPE', 'FM_SECRET_RUN_ACTIVE'}
if len(os.environ.keys() - baseline) != 1:
    raise SystemExit('expected one smoke variable')
print('smoke variable present')
"""
    os.execve(ROOT / "bin/fm-secret-run",
              ["fm-secret-run", "sm-platform", "smoke", "dev", "/", "--", sys.executable, "-I", "-c", probe],
              {"HOME": str(Path.home()), "PATH": os.defpath})


if __name__ == "__main__":
    if os.environ.get("FM_LIVE_INFISICAL_SMOKE") == "1":
        live_smoke()
    unittest.main()
