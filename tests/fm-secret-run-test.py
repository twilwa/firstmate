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

    def test_refuses_shells_launchers_and_eval_before_login(self):
        # The names are symlinks to an inert executable; never invoke sudo or a shell.
        dummy = self.home / "dummy"
        dummy.write_text(f"#!{sys.executable}\nprint('unexpected consumer')\n")
        dummy.chmod(0o700)
        for name in ("sh", "bash", "dash", "zsh", "ksh", "fish", "env", "time", "nice",
                     "stdbuf", "xargs", "timeout", "gtimeout", "nohup", "sudo", "eval"):
            (self.home / name).symlink_to(dummy)
        self.env["PATH"] = f"{self.home}{os.pathsep}{self.env['PATH']}"
        renamed = self.home / "renamed"
        # Test the resolved basename independently of argv[0], with an actual shell target.
        renamed.symlink_to(Path(shutil.which("sh", path=os.defpath)).resolve())
        commands = ["sh", "bash", "dash", "zsh", "ksh", "fish", "env", "time", "nice",
                    "stdbuf", "xargs", "timeout", "gtimeout", "nohup", "sudo", "eval",
                    str(self.home / "bash"), "renamed", str(renamed)]
        fallback = self.home / "smoke.env"
        fallback.write_text(f"SMOKE_DUMMY={VALUE}\n")
        for command in commands:
            with self.subTest(command=command):
                self.server.requests.clear()
                result = self.run_wrapper("--fallback-file", str(fallback), command=[command, "-c", "true"])
                self.assertEqual(self.server.requests, [])
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertEqual(result.stderr,
                                 'fm-secret-run: home="sm-platform" project="smoke" env="dev" '
                                 'path="/" reason=direct-consumer-required\n')

    def test_refuses_unlisted_link_to_an_alternatives_shell_before_login(self):
        # Debian and Fedora resolve /usr/bin/ksh through alternatives to ksh93 or mksh.
        # The stand-in is inert; no real shell is invoked.
        target = self.home / "alternatives" / "ksh93"
        target.parent.mkdir()
        target.write_text(f"#!{sys.executable}\nprint('unexpected consumer')\n")
        target.chmod(0o700)
        link = self.home / "k"
        link.symlink_to(target)
        self.env["PATH"] = f"{self.home}{os.pathsep}{self.env['PATH']}"
        for command in ("k", str(link)):
            with self.subTest(command=command):
                self.server.requests.clear()
                result = self.run_wrapper(command=[command, "-x", "-c", "true"])
                self.assertEqual(self.server.requests, [])
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertEqual(result.stderr,
                                 'fm-secret-run: home="sm-platform" project="smoke" env="dev" '
                                 'path="/" reason=direct-consumer-required\n')

    def test_direct_jev_cli_keeps_provider_option_and_shell_like_data_unchanged(self):
        jev = self.home / "jev-cli"
        argv = ["-P", "openrouter", "bash", "-x", "one argument", ""]
        jev.write_text(f"#!{sys.executable}\nimport os, sys\n"
                       f"assert sys.argv[1:] == {argv!r}\n"
                       f"assert os.environ['SMOKE_DUMMY'] == {VALUE!r}\n"
                       "print('smoke variable present')\n")
        jev.chmod(0o700)
        self.env["PATH"] = f"{self.home}{os.pathsep}{self.env['PATH']}"
        result = self.run_wrapper(command=["jev-cli", *argv])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "smoke variable present\n")
        self.assertEqual(result.stderr, "")
        self.assertEqual(self.server.requests, [LOGIN, QUERY])

    def test_fetched_path_does_not_change_the_checked_executable(self):
        selected = self.home / "selected"
        selected.symlink_to(shutil.which("true", path=os.defpath))
        other = self.home / "other"
        other.mkdir()
        (other / "selected").symlink_to(shutil.which("false", path=os.defpath))
        self.env["PATH"] = f"{self.env['PATH']}{os.pathsep}{self.home}"
        self.server.fetch_result = {"secrets": [{"secretKey": "PATH", "secretValue": str(other)}]}
        result = self.run_wrapper(command=["selected"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr, "")
        self.assertEqual(self.server.requests, [LOGIN, QUERY])

    def test_refuses_debugging_or_shell_trace_in_inherited_fetched_and_fallback_values(self):
        cases = [("DEBUG", "1"), ("SHELLOPTS", "braceexpand:xtrace"),
                 ("SHELLOPTS", "errexit:verbose"), ("BASHOPTS", "checkwinsize:extdebug"),
                 ("PS4", "+ dummy trace: ")]
        clean = self.env.copy()
        fallback = self.home / "smoke.env"
        for source in ("inherited", "fetched", "fallback"):
            for key, value in cases:
                with self.subTest(source=source, variable=key):
                    self.env = clean.copy()
                    self.server.requests.clear()
                    self.server.login_status = 401 if source == "fallback" else 200
                    self.server.fetch_result = {"secrets": []}
                    options = []
                    if source == "inherited":
                        self.env[key] = value
                    elif source == "fetched":
                        self.server.fetch_result["secrets"].append({"secretKey": key, "secretValue": value})
                    else:
                        fallback.write_text(f"{key}='{value}'\n")
                        options = ["--fallback-file", str(fallback)]
                    result = self.run_wrapper(*options, command=["true"])
                    self.assertEqual(self.server.requests,
                                     {"inherited": [], "fetched": [LOGIN, QUERY], "fallback": [LOGIN]}[source])
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(result.stdout, "")
                    reason = "login-http-401;fallback-debug-or-trace" if source == "fallback" else "debug-or-trace"
                    self.assertEqual(result.stderr,
                                     'fm-secret-run: home="sm-platform" project="smoke" env="dev" '
                                     f'path="/" reason={reason}\n')

    def test_clears_both_startup_file_variables_regardless_of_source(self):
        fallback = self.home / "smoke.env"
        command = [sys.executable, "-I", "-c",
                   "import os; assert not (os.environ.keys() & {'BASH_ENV', 'ENV'}); print('startup variables absent')"]
        clean = self.env.copy()
        variables = {"BASH_ENV": "/dummy/bash-startup", "ENV": "/dummy/sh-startup"}
        for source in ("inherited", "fetched", "fallback"):
            with self.subTest(source=source):
                self.env = clean.copy()
                self.server.requests.clear()
                self.server.login_status = 401 if source == "fallback" else 200
                self.server.fetch_result = {"secrets": []}
                options = []
                if source == "inherited":
                    self.env.update(variables)
                elif source == "fetched":
                    self.server.fetch_result["secrets"] = [{"secretKey": key, "secretValue": value}
                                                           for key, value in variables.items()]
                else:
                    fallback.write_text("".join(f"{key}={value}\n" for key, value in variables.items()))
                    options = ["--fallback-file", str(fallback)]
                result = self.run_wrapper(*options, command=command)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, "startup variables absent\n")
                self.assertEqual(self.server.requests, [LOGIN] if source == "fallback" else [LOGIN, QUERY])

    def test_help_states_that_only_direct_consumers_are_supported(self):
        result = subprocess.run([str(self.wrapper), "--help"], env=self.env,
                                text=True, capture_output=True, timeout=8)
        self.assertEqual(result.returncode, 0)
        help_text = " ".join(result.stdout.split())
        self.assertIn("direct program", help_text)
        self.assertIn("script you own", help_text)
        self.assertIn("outside the wrapper's view", help_text)
        self.assertEqual(self.server.requests, [])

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
