"""Web UI server: Google sign-in flow (against a fake token endpoint) and the git credentials API.

    python3 -m unittest discover -s tests -p 'test_*.py'

No Docker and no network: ./aemctl is replaced by a stub in a temporary repo root.
"""
import base64
import importlib
import json
import os
import shutil
import stat
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UI_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "docker", "ui")
CLIENT_ID = "test-client.apps.googleusercontent.com"


def b64(obj):
    return base64.urlsafe_b64encode(json.dumps(obj).encode()).rstrip(b"=").decode()


class FakeGoogle(BaseHTTPRequestHandler):
    """Token endpoint: returns an ID token built from FakeGoogle.claims (+ the nonce of the request)."""
    claims = {}
    nonce = ""
    last_form = {}

    def log_message(self, *a):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        FakeGoogle.last_form = urllib.parse.parse_qs(self.rfile.read(n).decode())
        c = {"iss": "https://accounts.google.com", "aud": CLIENT_ID, "exp": time.time() + 300,
             "email_verified": True, "nonce": FakeGoogle.nonce, **FakeGoogle.claims}
        body = json.dumps({"id_token": "x." + b64(c) + ".sig", "access_token": "a"}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


class UIServerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = tempfile.mkdtemp()
        stub = os.path.join(cls.root, "aemctl")
        with open(stub, "w") as f:
            f.write("#!/bin/sh\ncase \"$1\" in list) echo '[]' ;; *) echo '{}' ;; esac\n")
        os.chmod(stub, 0o755)
        os.environ["AEMCTL_ROOT"] = cls.root
        os.environ.pop("AEMCTL_GIT_CREDENTIALS", None)
        sys.path.insert(0, UI_DIR)
        cls.auth = importlib.import_module("auth")
        cls.server = importlib.import_module("server")
        cls.google = ThreadingHTTPServer(("127.0.0.1", 0), FakeGoogle)
        threading.Thread(target=cls.google.serve_forever, daemon=True).start()
        cls.auth.TOKEN_URI = f"http://127.0.0.1:{cls.google.server_port}/token"
        cls.httpd = ThreadingHTTPServer(("127.0.0.1", 0), cls.server.Handler)
        cls.port = cls.httpd.server_port
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()
        cls.base = f"http://localhost:{cls.port}"

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.google.shutdown()
        shutil.rmtree(cls.root, ignore_errors=True)

    def setUp(self):
        shutil.rmtree(os.path.join(self.root, ".secrets"), ignore_errors=True)
        FakeGoogle.claims = {"email": "alice@example.com"}

    # --- helpers
    def req(self, path, method="GET", body=None, cookie="", host=None, xrw=True):
        h = {}
        if cookie:
            h["Cookie"] = cookie
        if host:
            h["Host"] = host
        if method != "GET" and xrw:
            h["X-Requested-With"] = "aemctl-ui"
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            h["Content-Type"] = "application/json"
        r = urllib.request.Request(self.base + path, data=data, method=method, headers=h)
        try:
            resp = OPENER.open(r, timeout=10)
        except urllib.error.HTTPError as e:
            resp = e
        text = resp.read().decode()
        return resp.status, resp.headers, text

    def configure(self, **over):
        cfg = {"provider": "google", "client_id": CLIENT_ID, "client_secret": "s3cret",
               "public_url": self.base, "allowed_emails": ["alice@example.com"],
               "allowed_domains": ["corp.example"], "session_key": "k" * 40}
        cfg.update(over)
        os.makedirs(os.path.join(self.root, ".secrets"), exist_ok=True)
        path = os.path.join(self.root, ".secrets", "ui-auth.json")
        with open(path, "w") as f:
            json.dump(cfg, f)
        st = os.stat(path)  # make sure the reload sees a new mtime
        os.utime(path, (st.st_atime, st.st_mtime + time.time() % 1 + 1))

    @staticmethod
    def cookie_of(headers, name):
        for c in headers.get_all("Set-Cookie") or []:
            if c.startswith(name + "="):
                return c.split(";", 1)[0]
        return ""

    def sign_in(self, claims=None):
        """Runs the whole flow; returns (status, headers, body) of the callback."""
        if claims is not None:
            FakeGoogle.claims = claims
        st, h, _ = self.req("/auth/login?next=%2F")
        self.assertEqual(st, 302)
        loc = urllib.parse.urlparse(h["Location"])
        q = urllib.parse.parse_qs(loc.query)
        self.assertEqual(q["redirect_uri"], [self.base + "/auth/callback"])
        self.assertEqual(q["code_challenge_method"], ["S256"])
        FakeGoogle.nonce = q["nonce"][0]
        login = self.cookie_of(h, "aemctl_login")
        self.assertTrue(login)
        return self.req(f"/auth/callback?state={q['state'][0]}&code=abc", cookie=login), q

    # --- tests
    def test_load_balancer_listener_needs_the_secret(self):
        psrv = ThreadingHTTPServer(("127.0.0.1", 0), self.server.Handler)
        psrv.proxy_only = True
        threading.Thread(target=psrv.serve_forever, daemon=True).start()
        try:
            url = f"http://127.0.0.1:{psrv.server_port}/api/envs"
            secret_file = self.server.PROXY_SECRET_FILE
            os.makedirs(os.path.dirname(secret_file), exist_ok=True)

            def get(headers):
                req = urllib.request.Request(url, headers={"Host": "lab.local", **headers})
                try:
                    return OPENER.open(req).status
                except urllib.error.HTTPError as e:
                    return e.code

            if os.path.exists(secret_file):
                os.remove(secret_file)
            self.assertEqual(get({"X-Aemctl-Proxy": ""}), 403)           # no secret file yet
            with open(secret_file, "w") as f:
                f.write("a" * 64 + "\n")
            self.assertEqual(get({}), 403)                               # header missing
            self.assertEqual(get({"X-Aemctl-Proxy": "b" * 64}), 403)     # wrong secret
            self.assertEqual(get({"X-Aemctl-Proxy": "a" * 64}), 200)     # from Traefik
            # The normal listener still refuses that host name (DNS-rebinding guard).
            req = urllib.request.Request(self.base + "/api/envs", headers={"Host": "lab.local"})
            with self.assertRaises(urllib.error.HTTPError) as cm:
                OPENER.open(req)
            self.assertEqual(cm.exception.code, 403)
        finally:
            psrv.shutdown()
            if os.path.exists(self.server.PROXY_SECRET_FILE):
                os.remove(self.server.PROXY_SECRET_FILE)

    def test_no_config_means_no_login(self):
        st, _, body = self.req("/api/me")
        self.assertEqual(st, 200)
        self.assertEqual(json.loads(body), {"auth": False, "email": None})

    def test_requires_sign_in(self):
        self.configure()
        st, _, body = self.req("/api/envs")
        self.assertEqual(st, 401)
        self.assertIn("login", json.loads(body))
        st, h, _ = self.req("/")
        self.assertEqual(st, 302)
        self.assertTrue(h["Location"].startswith("/auth/login"))

    def test_full_sign_in_and_session(self):
        self.configure()
        (st, h, _), q = self.sign_in()
        self.assertEqual(st, 302, "callback should redirect")
        self.assertEqual(h["Location"], "/")
        self.assertEqual(FakeGoogle.last_form["client_secret"], ["s3cret"])
        self.assertIn("code_verifier", FakeGoogle.last_form)
        sess = self.cookie_of(h, "aemctl_session")
        self.assertTrue(sess)
        self.assertIn("HttpOnly", ";".join(h.get_all("Set-Cookie")))
        st, _, body = self.req("/api/me", cookie=sess)
        self.assertEqual(json.loads(body), {"auth": True, "email": "alice@example.com"})
        # The same state cannot be used twice.
        st, _, body = self.req(f"/auth/callback?state={q['state'][0]}&code=abc", cookie=sess)
        self.assertEqual(st, 403)
        # Removed from the allow-list: the session stops working at once.
        self.configure(allowed_emails=["bob@example.com"])
        st, _, _ = self.req("/api/me", cookie=sess)
        self.assertEqual(st, 401)

    def test_workspace_domain_uses_hd_claim(self):
        self.configure()
        (st, h, _), _ = self.sign_in({"email": "carol@corp.example", "hd": "corp.example"})
        self.assertEqual(st, 302)
        # Same address without the Workspace "hd" claim (a consumer account) is refused.
        (st, _, body), _ = self.sign_in({"email": "mallory@corp.example"})
        self.assertEqual(st, 403)
        self.assertIn("not allowed", body)

    def test_refusals(self):
        self.configure()
        for claims, why in (({"email": "eve@evil.example"}, "not allowed"),
                            ({"email": "alice@example.com", "email_verified": False}, "not verified"),
                            ({"email": "alice@example.com", "aud": "other-app"}, "another application"),
                            ({"email": "alice@example.com", "iss": "https://evil.example"}, "wrong issuer"),
                            ({"email": "alice@example.com", "nonce": "replayed"}, "nonce")):
            (st, h, body), _ = self.sign_in(claims)
            self.assertEqual(st, 403, why)
            self.assertIn(why, body)
            self.assertFalse(self.cookie_of(h, "aemctl_session").split("=", 1)[-1], why)

    def test_callback_needs_the_browser_that_started_it(self):
        self.configure()
        st, h, _ = self.req("/auth/login")
        state = urllib.parse.parse_qs(urllib.parse.urlparse(h["Location"]).query)["state"][0]
        st, _, body = self.req(f"/auth/callback?state={state}&code=abc", cookie="aemctl_login=other")
        self.assertEqual(st, 403)
        self.assertIn("browser that started it", body)

    def test_tampered_or_expired_session(self):
        self.configure()
        a = self.auth.Auth(os.path.join(self.root, ".secrets", "ui-auth.json"))
        good = a._sign({"email": "alice@example.com", "exp": time.time() + 60})
        body, mac = good.split(".")
        forged = b64({"email": "alice@example.com", "exp": time.time() + 99999}) + "." + mac
        self.assertEqual(self.req("/api/me", cookie=f"aemctl_session={good}")[0], 200)
        self.assertEqual(self.req("/api/me", cookie=f"aemctl_session={forged}")[0], 401)
        old = a._sign({"email": "alice@example.com", "exp": time.time() - 1})
        self.assertEqual(self.req("/api/me", cookie=f"aemctl_session={old}")[0], 401)

    def test_open_redirect_is_refused(self):
        self.configure()
        self.req("/auth/login?next=%2F%2Fevil.example")  # ignored: falls back to "/"
        (st, h, _), _ = self.sign_in()
        self.assertEqual(h["Location"], "/")

    def test_broken_config_fails_closed(self):
        self.configure(client_secret="")
        st, _, body = self.req("/api/envs")
        self.assertEqual(st, 503)

    def test_dispatcher_flush_checks_the_path(self):
        for bad in ("content/site", "/content/../etc", "/content//x", "/a b", "/x;rm"):
            st, _, body = self.req("/api/envs/demo/dispatcher-flush", "POST", {"path": bad})
            self.assertEqual(st, 400, bad)
        for path, args in (("", "dispatcher flush demo"), ("/", "dispatcher flush demo"),
                           ("/content/site/en", "dispatcher flush demo --path /content/site/en")):
            st, _, body = self.req("/api/envs/demo/dispatcher-flush", "POST", {"path": path})
            self.assertEqual(st, 202, body)
            job = json.loads(body)
            self.assertEqual(job["command"], "./aemctl " + args)
            while self.server.JOBS[job["id"]].status == "running":
                time.sleep(0.05)

    def test_git_credentials_api(self):
        st, _, body = self.req("/api/git-credentials", "POST",
                               {"scope": "github.com/org-a/site.git/", "username": "bot", "token": "tok/with:chars"})
        self.assertEqual(st, 200, body)
        self.assertNotIn("tok", body.replace("token", ""))
        self.req("/api/git-credentials", "POST", {"scope": "https://GitHub.com", "username": "bot", "token": "t2"})
        # Same scope again replaces it.
        self.req("/api/git-credentials", "POST", {"scope": "github.com", "username": "bot2", "token": "t3"})
        st, _, body = self.req("/api/git-credentials")
        data = json.loads(body)
        self.assertEqual([e["scope"] for e in data["entries"]],
                         ["https://github.com/org-a/site.git", "https://github.com"])
        self.assertEqual(data["entries"][1]["username"], "bot2")
        path = os.path.join(self.root, ".secrets", "git-credentials")
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)
        with open(path) as f:
            lines = f.read().splitlines()
        self.assertIn("https://bot:tok%2Fwith%3Achars@github.com/org-a/site.git", lines)
        for bad in ({"scope": "http://github.com", "username": "u", "token": "t"},
                    {"scope": "https://u:p@github.com", "username": "u", "token": "t"},
                    {"scope": "github.com/../x", "username": "u", "token": "t"},
                    {"scope": "github.com", "username": "", "token": "t"},
                    {"scope": "github.com", "username": "u", "token": "a b"}):
            st, _, body = self.req("/api/git-credentials", "POST", bad)
            self.assertEqual(st, 400, (bad, body))
        st, _, _ = self.req("/api/git-credentials/delete", "POST", {"scope": "github.com"})
        self.assertEqual(st, 200)
        st, _, _ = self.req("/api/git-credentials/delete", "POST", {"scope": "github.com"})
        self.assertEqual(st, 400)
        # Without the anti-CSRF header nothing is written.
        st, _, _ = self.req("/api/git-credentials", "POST", {"scope": "x.org", "username": "u", "token": "t"}, xrw=False)
        self.assertEqual(st, 403)

    def test_git_credentials_need_sign_in_when_on(self):
        self.configure()
        st, _, _ = self.req("/api/git-credentials", "POST", {"scope": "github.com", "username": "u", "token": "t"})
        self.assertEqual(st, 401)
        self.assertFalse(os.path.exists(os.path.join(self.root, ".secrets", "git-credentials")))


if __name__ == "__main__":
    unittest.main()
