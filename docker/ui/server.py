#!/usr/bin/env python3
"""AEM Local Lab: the aemctl web UI, a small HTTP server that drives ./aemctl.

Every action runs the aemctl CLI (same code path as the terminal), as a background
"job" whose output the browser polls. Python standard library only.

Env:
  AEMCTL_ROOT      repo root (contains ./aemctl)
  UI_LISTEN        bind address (default 127.0.0.1)
  UI_PORT          port (default 9000)
  UI_PUBLIC_HOSTS  extra Host header names accepted when bound to loopback (comma separated)
  UI_PROXY_LISTEN, UI_PROXY_PORT  second listener for the Traefik load balancer (https://lab.local).
                   Only requests carrying the secret header Traefik adds are served there
                   (secret in .secrets/ui-proxy-secret), so other containers that can reach that
                   address cannot use the UI.

Sign-in: Google, when .secrets/ui-auth.json exists (./aemctl ui auth google ...); see auth.py.
Git HTTPS credentials: managed in the UI, stored in .secrets/git-credentials; see gitcreds.py.
"""
import hmac
import html
import json
import os
import re
import shutil
import subprocess
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, urlparse

from auth import Auth, AuthError
from gitcreds import CredError, GitCreds

ROOT = os.path.realpath(os.environ.get("AEMCTL_ROOT", os.path.join(os.path.dirname(__file__), "..", "..")))
AEMCTL = os.path.join(ROOT, "aemctl")
STATIC = os.path.dirname(os.path.realpath(__file__))
LISTEN = os.environ.get("UI_LISTEN", "127.0.0.1")
PORT = int(os.environ.get("UI_PORT", "9000"))
UPLOADS = os.path.join(ROOT, ".build", "uploads")
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,39}$")
MEM_RE = re.compile(r"^[0-9]+[mMgG]$")
SERVICES = ("author", "publish", "dispatcher")
AEM_VERSIONS = ("sdk", "6.5", "lts")
MAX_UPLOAD = 2 * 1024 * 1024 * 1024  # 2 GB
ANSI = re.compile(r"\x1b\[[0-9;]*m")
# Dispatcher pipeline inputs (same rules as scripts/lib/dispatcher.sh; no local paths from the UI).
GIT_URL_RE = re.compile(r"^(https://[^\s:]+(:[0-9]+)?/\S+|ssh://\S+|[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:[A-Za-z0-9._~/-]+)$")
GIT_REF_RE = re.compile(r"^[A-Za-z0-9._/+-]{1,200}$")
GIT_PATH_RE = re.compile(r"^[A-Za-z0-9._/@+-]{1,300}$")
FN_RE = re.compile(r"^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$")
STACK_FILE_RE = re.compile(r"^[A-Za-z0-9._-]+\.ya?ml$")
FLUSH_PATH_RE = re.compile(r"^/[A-Za-z0-9._~@+/-]{0,300}$")
RELEASE_RE = re.compile(r"^([0-9]{8}T[0-9]{6}Z-[0-9a-f]{4,40}(-[0-9]+)?|original)$")

# Host-header check (DNS-rebinding guard) when the UI is only meant for this machine.
LOOPBACK = os.environ.get("UI_HOST_CHECK", "1" if LISTEN in ("127.0.0.1", "localhost", "::1") else "0") == "1"
ALLOWED_HOSTS = {"localhost", "127.0.0.1", "[::1]", "::1"} | {
    h.strip() for h in os.environ.get("UI_PUBLIC_HOSTS", "").split(",") if h.strip()}

PROXY_LISTEN = os.environ.get("UI_PROXY_LISTEN", "")
PROXY_PORT = int(os.environ.get("UI_PROXY_PORT", "0") or 0)
PROXY_SECRET_FILE = os.path.join(os.environ.get("AEMCTL_SECRETS_DIR") or os.path.join(ROOT, ".secrets"), "ui-proxy-secret")
PROXY_HEADER = "X-Aemctl-Proxy"

AUTH = Auth(os.path.join(ROOT, ".secrets", "ui-auth.json"))
CREDS = GitCreds(ROOT)
FAAS_JOB = "~openfaas"    # job "environment" keys: one OpenFaaS / domains job at a time
DOMAINS_JOB = "~domains"
LOGGING_JOB = "~logging"
REQUEST = threading.local()  # .user of the request being handled (recorded on the jobs it starts)


# --------------------------------------------------------------------------- jobs
class Job:
    def __init__(self, kind, env, args, cleanup=None):
        self.id = uuid.uuid4().hex[:12]
        self.kind, self.env, self.args = kind, env, args
        self.lines, self.status, self.code = [], "running", None
        self.started, self.ended = time.time(), None
        self.cleanup = cleanup
        self.user = getattr(REQUEST, "user", None)

    def to_json(self, since=0):
        return {"id": self.id, "kind": self.kind, "env": self.env, "status": self.status, "user": self.user,
                "code": self.code, "started": self.started, "ended": self.ended,
                "command": "./aemctl " + " ".join(self.args),
                "lines": self.lines[since:], "next": len(self.lines)}


JOBS = {}
JOBS_LOCK = threading.Lock()


def running_jobs():
    return [j for j in JOBS.values() if j.status == "running"]


def start_job(kind, env, args, cleanup=None):
    """Start ./aemctl <args> in the background. One job per environment; build is exclusive."""
    with JOBS_LOCK:
        busy = running_jobs()
        if any(j.kind == "build" for j in busy):
            raise Conflict("An image build is running; wait for it to finish.")
        if kind == "build" and busy:
            raise Conflict("Other jobs are running; wait for them before building.")
        if env and any(j.env == env for j in busy):
            raise Conflict(f"'{env}' already has a running job.")
        job = Job(kind, env, args, cleanup)
        JOBS[job.id] = job
        # keep the last 50 jobs
        for old in sorted(JOBS.values(), key=lambda j: j.started)[:-50]:
            if old.status != "running":
                JOBS.pop(old.id, None)
    print(f"job {job.id} by {job.user or 'anonymous'}: ./aemctl {' '.join(args)}", flush=True)
    threading.Thread(target=_run, args=(job,), daemon=True).start()
    return job


def _run(job):
    env = dict(os.environ, TERM="dumb")
    try:
        proc = subprocess.Popen([AEMCTL] + job.args, cwd=ROOT, env=env, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, text=True, bufsize=1)
        for line in proc.stdout:
            job.lines.append(ANSI.sub("", line.rstrip("\n")))
        job.code = proc.wait()
        job.status = "ok" if job.code == 0 else "failed"
    except Exception as e:  # noqa: BLE001 - report anything to the user
        job.lines.append(f"error: {e}")
        job.status, job.code = "failed", -1
    finally:
        job.ended = time.time()
        if job.cleanup:
            job.cleanup()


def aemctl_json(*args, timeout=120):
    out = subprocess.run([AEMCTL, *args], cwd=ROOT, capture_output=True, text=True, timeout=timeout)
    if out.returncode != 0:
        raise Failed(ANSI.sub("", (out.stderr or out.stdout).strip()) or "aemctl failed")
    return json.loads(out.stdout or "null")


class Conflict(Exception):
    pass


class Failed(Exception):
    pass


class BadRequest(Exception):
    pass


def packages_dirs():
    """Folders the UI may offer as --packages: packages/ and its sub-folders."""
    base = os.path.join(ROOT, "packages")
    dirs = []
    for d, subdirs, files in os.walk(base):
        subdirs[:] = sorted(s for s in subdirs if not s.startswith("."))
        rel = os.path.relpath(d, ROOT)
        dirs.append({"path": rel, "zips": sorted(f for f in files if f.endswith(".zip"))})
        if d.count(os.sep) - base.count(os.sep) >= 2:
            subdirs[:] = []
    return dirs


def safe_repo_dir(rel):
    path = os.path.realpath(os.path.join(ROOT, rel))
    if not (path == ROOT or path.startswith(ROOT + os.sep)) or not os.path.isdir(path):
        raise BadRequest(f"Folder must exist inside the repository: {rel}")
    return path


# --------------------------------------------------------------------------- HTTP
class Handler(BaseHTTPRequestHandler):
    server_version = "aemctl-ui"

    def log_message(self, fmt, *args):  # quieter log: one line per API call
        if "/api/jobs/" not in self.path:
            print("%s %s" % (self.address_string(), fmt % args), flush=True)

    # --- helpers
    def send_json(self, obj, code=200):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def send_error_json(self, code, msg):
        self.send_json({"error": msg}, code)

    def read_json(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n > 1_000_000:
            raise BadRequest("Request too large")
        try:
            return json.loads(self.rfile.read(n) or b"{}")
        except json.JSONDecodeError as e:
            raise BadRequest(f"Invalid JSON: {e}") from e

    def proxy_ok(self):
        """Requests on the load balancer listener must carry the secret Traefik adds."""
        try:
            with open(PROXY_SECRET_FILE, encoding="utf-8") as f:
                secret = f.read().strip()
        except OSError:
            return False
        got = self.headers.get(PROXY_HEADER) or ""
        return len(secret) >= 32 and hmac.compare_digest(got.encode(), secret.encode())

    def host_ok(self):
        if getattr(self.server, "proxy_only", False):
            return self.proxy_ok()
        if not LOOPBACK:
            return True
        host = self.headers.get("Host") or ""
        host = host.split("]")[0] + "]" if host.startswith("[") else host.split(":")[0]
        return host in ALLOWED_HOSTS

    def dispatch(self, method):
        REQUEST.user = None
        if not self.host_ok():  # DNS-rebinding guard while bound to loopback
            return self.send_error_json(403, "Host not allowed")
        # Custom header = browsers must preflight cross-site requests, which we never allow.
        if method != "GET" and self.headers.get("X-Requested-With") != "aemctl-ui":
            return self.send_error_json(403, "Missing X-Requested-With header")
        url = urlparse(self.path)
        parts = [p for p in url.path.split("/") if p]
        q = parse_qs(url.query)
        try:
            auth_on = AUTH.enabled
        except (AuthError, OSError, ValueError) as e:  # broken config: fail closed
            print(f"sign-in config error: {e}", flush=True)
            return self.send_error_json(503, f"Sign-in is misconfigured: {e}")
        if parts[:1] == ["auth"]:
            return self.auth_route(method, parts[1:], q, auth_on)
        if auth_on:
            if self.req_host() != AUTH.public_host and method == "GET" and parts[:1] != ["api"]:
                # Same host as the sign-in redirect, so the session cookie is sent back.
                return self.redirect(AUTH.public_url + self.path)
            user = AUTH.user(self.headers.get("Cookie"))
            if not user:
                if parts[:1] == ["api"]:
                    return self.send_json({"error": "Sign in required", "login": "/auth/login"}, 401)
                return self.redirect("/auth/login?next=" + quote(self.path, safe=""))
            REQUEST.user = user["email"]
        try:
            if method == "GET":
                return self.get(parts, q)
            return self.post(parts, q)
        except BadRequest as e:
            self.send_error_json(400, str(e))
        except Conflict as e:
            self.send_error_json(409, str(e))
        except Failed as e:
            self.send_error_json(500, str(e))
        except subprocess.TimeoutExpired:
            self.send_error_json(504, "aemctl timed out")
        except CredError as e:
            self.send_error_json(400, str(e))

    def req_host(self):
        host = self.headers.get("Host") or ""
        return host.split("]")[0] + "]" if host.startswith("[") else host.split(":")[0]

    def redirect(self, location, cookies=()):
        self.send_response(302)
        self.send_header("Location", location)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        for c in cookies:
            self.send_header("Set-Cookie", c)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def auth_page(self, code, title, message, link="/auth/login", link_text="Sign in with Google", cookies=()):
        body = AUTH_PAGE.format(title=html.escape(title), message=html.escape(message),
                                link=html.escape(link), link_text=html.escape(link_text)).encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        for c in cookies:
            self.send_header("Set-Cookie", c)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def auth_route(self, method, r, q, auth_on):
        if not auth_on:
            return self.redirect("/")
        if r == ["login"] and method == "GET":
            if self.req_host() != AUTH.public_host:
                return self.redirect(AUTH.public_url + self.path)
            nxt = (q.get("next") or ["/"])[0]
            try:
                loc, cookie = AUTH.login_redirect(nxt if nxt.startswith("/") and not nxt.startswith("//") else "/")
            except AuthError as e:
                return self.auth_page(503, "Sign-in unavailable", str(e))
            return self.redirect(loc, [cookie])
        if r == ["callback"] and method == "GET":
            try:
                user, nxt, cookies = AUTH.callback(q, self.headers.get("Cookie"))
            except AuthError as e:
                print(f"sign-in refused: {e}", flush=True)
                return self.auth_page(403, "Sign-in failed", str(e), link_text="Try again")
            print(f"signed in: {user['email']}", flush=True)
            return self.redirect(nxt, cookies)
        if r == ["logout"] and method == "POST":
            self.send_response(204)
            self.send_header("Set-Cookie", AUTH.logout_cookie())
            self.send_header("Content-Length", "0")
            self.end_headers()
            return None
        if r == ["signed-out"] and method == "GET":
            return self.auth_page(200, "Signed out", "You have signed out of the AEM environments UI.")
        return self.send_error_json(404, "Not found")

    def do_GET(self):
        self.dispatch("GET")

    def do_POST(self):
        self.dispatch("POST")

    # --- routes
    def get(self, parts, q):
        if not parts or parts == ["index.html"]:
            return self.static("index.html", "text/html; charset=utf-8")
        if parts[0] != "api":
            return self.send_error_json(404, "Not found")
        r = parts[1:]
        if r == ["me"]:
            return self.send_json({"auth": AUTH.enabled, "email": REQUEST.user})
        if r == ["git-credentials"]:
            return self.send_json(CREDS.list())
        if r == ["info"]:
            return self.send_json(aemctl_json("info"))
        if r == ["domains"]:
            return self.send_json(aemctl_json("domains", "status", "--json", timeout=60))
        if r == ["logging"]:
            data = aemctl_json("logging", "status", "--json", timeout=60)
            data["job"] = next((j.id for j in running_jobs() if j.env == LOGGING_JOB), None)
            return self.send_json(data)
        if r == ["faas"]:
            data = aemctl_json("faas", "status", "--json", timeout=60)
            data["job"] = next((j.id for j in running_jobs() if j.env == FAAS_JOB), None)
            return self.send_json(data)
        if r == ["faas", "password"]:
            out = subprocess.run([AEMCTL, "faas", "password"], cwd=ROOT, capture_output=True, text=True, timeout=60)
            if out.returncode != 0:
                raise Failed(ANSI.sub("", out.stderr).strip() or "OpenFaaS is not running")
            return self.send_json({"user": "admin", "password": out.stdout.strip()})
        if r == ["faas", "logs"]:
            fn = (q.get("function") or [""])[0]
            if not FN_RE.match(fn):
                raise BadRequest("Invalid function name")
            out = subprocess.run([AEMCTL, "faas", "logs", fn, "--tail", "300"], cwd=ROOT,
                                 capture_output=True, text=True, timeout=60)
            return self.send_json({"function": fn, "text": ANSI.sub("", out.stdout + out.stderr)})
        if r == ["envs"]:
            envs = aemctl_json("list", "--json")
            busy = {j.env: j.id for j in running_jobs() if j.env}
            for e in envs:
                e["job"] = busy.get(e["name"])
            return self.send_json(envs)
        if len(r) == 3 and r[0] == "envs" and r[2] == "status":
            return self.send_json(aemctl_json("status", self.name(r[1]), "--json"))
        if len(r) == 3 and r[0] == "envs" and r[2] == "dispatcher":
            return self.send_json(aemctl_json("dispatcher", "status", self.name(r[1]), "--json"))
        if len(r) == 3 and r[0] == "envs" and r[2] == "logs":
            name = self.name(r[1])
            svc = (q.get("service") or ["author"])[0]
            if svc not in SERVICES:
                raise BadRequest("service must be author, publish or dispatcher")
            tail = (q.get("tail") or ["300"])[0]
            if not tail.isdigit() or int(tail) > 5000:
                raise BadRequest("tail must be a number up to 5000")
            out = subprocess.run([AEMCTL, "logs", name, svc, "--tail", tail], cwd=ROOT,
                                 capture_output=True, text=True, timeout=60)
            return self.send_json({"service": svc, "text": ANSI.sub("", out.stdout + out.stderr)})
        if r == ["jobs"]:
            jobs = sorted(JOBS.values(), key=lambda j: j.started, reverse=True)
            return self.send_json([{k: v for k, v in j.to_json().items() if k != "lines"} for j in jobs])
        if len(r) == 2 and r[0] == "jobs":
            job = JOBS.get(r[1])
            if not job:
                return self.send_error_json(404, "No such job")
            since = int((q.get("since") or ["0"])[0] or 0)
            return self.send_json(job.to_json(since))
        if r == ["packages-dirs"]:
            return self.send_json(packages_dirs())
        return self.send_error_json(404, "Not found")

    def post(self, parts, q):
        if not parts or parts[0] != "api":
            return self.send_error_json(404, "Not found")
        r = parts[1:]
        if r == ["build"]:
            body = self.read_json()
            args = ["build", "--aem", self.aem(body)] + ([] if body.get("forms", True) else ["--no-forms"])
            return self.send_json(start_job("build", None, args).to_json(), 202)
        if r == ["envs"]:
            return self.send_json(self.create(self.read_json()).to_json(), 202)
        if r[:1] == ["domains"] and len(r) == 2 and r[1] in ("on", "off"):
            return self.send_json(start_job("domains", DOMAINS_JOB, ["domains", r[1]]).to_json(), 202)
        if r[:1] == ["logging"] and len(r) == 2 and r[1] in ("on", "off", "delete"):
            return self.send_json(start_job("logging", LOGGING_JOB, ["logging", r[1]]).to_json(), 202)
        if r[:1] == ["faas"] and len(r) == 2:
            act = r[1]
            if act in ("up", "stop", "delete"):
                return self.send_json(start_job("faas", FAAS_JOB, ["faas", act]).to_json(), 202)
            if act == "deploy":
                return self.send_json(start_job("faas", FAAS_JOB, self.faas_deploy(self.read_json())).to_json(), 202)
            if act == "remove":
                body = self.read_json()
                fn = str((body.get("function") if isinstance(body, dict) else "") or "")
                if not FN_RE.match(fn):
                    raise BadRequest("Invalid function name")
                return self.send_json(start_job("faas", FAAS_JOB, ["faas", "remove", fn]).to_json(), 202)
        if r in (["git-credentials"], ["git-credentials", "delete"]):
            body = self.read_json()
            if not isinstance(body, dict):
                raise BadRequest("Expected a JSON object")
            if r[-1] == "delete":
                CREDS.delete(str(body.get("scope") or ""))
                print(f"git credential removed by {REQUEST.user or 'anonymous'}: {body.get('scope')}", flush=True)
            else:
                scope = CREDS.set(str(body.get("scope") or ""), str(body.get("username") or ""),
                                  str(body.get("token") or ""))
                print(f"git credential saved by {REQUEST.user or 'anonymous'}: {scope}", flush=True)
            return self.send_json(CREDS.list())
        if len(r) == 3 and r[0] == "envs":
            name, action = self.name(r[1]), r[2]
            if action in ("start", "stop", "restart"):
                body = self.read_json()
                svc = str((body.get("service") if isinstance(body, dict) else "") or "")
                if svc and svc not in ("author", "publish", "dispatcher"):
                    raise BadRequest("Unknown service (author, publish or dispatcher)")
                return self.send_json(start_job(action, name, [action, name] + ([svc] if svc else [])).to_json(), 202)
            if action == "destroy":
                body = self.read_json()
                args = ["destroy", name] + (["--keep-data"] if body.get("keep_data") else [])
                return self.send_json(start_job("destroy", name, args).to_json(), 202)
            if action == "install":
                return self.send_json(self.install(name, q).to_json(), 202)
            if action == "dispatcher-deploy":
                return self.send_json(start_job("dispatcher", name, self.disp_deploy(name, self.read_json())).to_json(), 202)
            if action == "dispatcher-flush":
                body = self.read_json()
                args = ["dispatcher", "flush", name]
                path = str((body.get("path") if isinstance(body, dict) else "") or "").strip()
                if path and path != "/":
                    segs = path.rstrip("/").split("/")[1:]
                    if not FLUSH_PATH_RE.match(path) or any(x in ("", ".", "..") for x in segs):
                        raise BadRequest("Cache path must be absolute, like /content/site/en")
                    args += ["--path", path]
                return self.send_json(start_job("flush", name, args).to_json(), 202)
            if action == "dispatcher-rollback":
                body = self.read_json()
                args = ["dispatcher", "rollback", name]
                to = str(body.get("to") or "")
                if to:
                    if not RELEASE_RE.match(to):
                        raise BadRequest("Invalid release id")
                    args += ["--to", to]
                return self.send_json(start_job("dispatcher", name, args).to_json(), 202)
        return self.send_error_json(404, "Not found")

    # --- actions
    @staticmethod
    def name(n):
        if not NAME_RE.match(n or ""):
            raise BadRequest("Invalid name: use lowercase letters, digits and dashes (max 40).")
        return n

    @staticmethod
    def aem(b):
        v = str(b.get("aem") or "sdk")
        if v not in AEM_VERSIONS:
            raise BadRequest("AEM version must be sdk, 6.5 or lts")
        return v

    def create(self, b):
        name = self.name(b.get("name", ""))
        args = ["create", name, "--aem", self.aem(b)]
        mem = str(b.get("memory") or "4g")
        if not MEM_RE.match(mem):
            raise BadRequest("Memory must look like 2g or 4096m")
        args += ["--memory", mem]
        if not b.get("forms", True):
            args.append("--no-forms")
        if not b.get("dispatcher", True):
            args.append("--no-dispatcher")
        if not b.get("debug", True):
            args.append("--no-debug")
        if b.get("packages"):
            args += ["--packages", safe_repo_dir(b["packages"])]
        if b.get("base_port"):
            bp = str(b["base_port"])
            if not bp.isdigit():
                raise BadRequest("Base port must be a number")
            args += ["--base-port", bp]
        return start_job("create", name, args)

    @staticmethod
    def disp_deploy(name, b):
        repo, ref, path = Handler.git_source(b)
        args = ["dispatcher", "deploy", name, "--repo", repo, "--ref", ref, "--path", path]
        if b.get("validate_only"):
            args.append("--validate-only")
        return args

    @staticmethod
    def faas_deploy(b):
        repo, ref, path = Handler.git_source(b)
        args = ["faas", "deploy", "--repo", repo, "--ref", ref, "--path", path]
        f = str(b.get("file") or "").strip()
        if f:
            if not STACK_FILE_RE.match(f):
                raise BadRequest("Stack file must be a .yml file name, e.g. stack.yml")
            args += ["--file", f]
        if b.get("build"):
            args.append("--build")
        return args

    @staticmethod
    def git_source(b):
        if not isinstance(b, dict):
            raise BadRequest("Expected a JSON object")
        repo = str(b.get("repo") or "").strip()
        ref = str(b.get("ref") or "").strip()
        path = str(b.get("path") or "").strip().strip("/") or "."
        if path.startswith("./"):
            path = path[2:] or "."
        if not GIT_URL_RE.match(repo) or repo.startswith("-") or "::" in repo:
            raise BadRequest("Repository must look like https://host/org/repo.git, ssh://... or git@host:org/repo.git")
        if not GIT_REF_RE.match(ref) or ref.startswith(("-", "/")) or ref.endswith("/") or ".." in ref \
                or "//" in ref or ref.endswith(".lock"):
            raise BadRequest("Invalid branch, tag or commit")
        segs = path.split("/")
        if path != "." and (not GIT_PATH_RE.match(path) or path.startswith("-")
                            or any(x in ("", ".", "..", ".git") for x in segs)):
            raise BadRequest("Folder must be a relative path inside the repository, e.g. dispatcher/src")
        return repo, ref, path

    def install(self, name, q):
        fname = os.path.basename((q.get("filename") or [""])[0])
        if not re.match(r"^[A-Za-z0-9._+-]+\.zip$", fname):
            raise BadRequest("Upload a .zip package (letters, digits, . _ + - in the name)")
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0 or n > MAX_UPLOAD:
            raise BadRequest("Empty or too large upload (max 2 GB)")
        d = os.path.join(UPLOADS, uuid.uuid4().hex[:12])
        os.makedirs(d, exist_ok=True)
        path = os.path.join(d, fname)
        with open(path, "wb") as f:
            left = n
            while left > 0:
                chunk = self.rfile.read(min(left, 1 << 20))
                if not chunk:
                    break
                f.write(chunk)
                left -= len(chunk)
        return start_job("install", name, ["install", name, path],
                         cleanup=lambda: shutil.rmtree(d, ignore_errors=True))

    def static(self, fname, ctype):
        with open(os.path.join(STATIC, fname), "rb") as f:
            body = f.read()
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


AUTH_PAGE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title} · AEM Local Lab</title>
<style>
  body {{ font: 15px/1.5 system-ui, -apple-system, Segoe UI, sans-serif; margin: 0; min-height: 100vh;
         display: grid; place-items: center; background: #f6f7f9; color: #1d2330; }}
  main {{ background: #fff; border: 1px solid #dfe3ea; border-radius: 12px; padding: 28px 32px; max-width: 420px; }}
  h1 {{ font-size: 18px; margin: 0 0 8px; }}
  p {{ color: #5b6474; margin: 0 0 20px; }}
  a {{ display: inline-block; background: #2d5bd7; color: #fff; text-decoration: none; padding: 8px 16px;
       border-radius: 7px; font-weight: 600; }}
  @media (prefers-color-scheme: dark) {{
    body {{ background: #14171c; color: #e7eaf0; }} main {{ background: #1c2027; border-color: #2c323c; }}
    p {{ color: #9aa3b2; }} }}
</style></head>
<body><main><h1>{title}</h1><p>{message}</p><a href="{link}">{link_text}</a></main></body></html>
"""


def main():
    if not os.access(AEMCTL, os.X_OK):
        raise SystemExit(f"aemctl not found at {AEMCTL}")
    if AUTH.enabled:  # raises on a broken config: better not to start than to start open
        ALLOWED_HOSTS.add(AUTH.public_host)
        n = len(AUTH.cfg["allowed_emails"]) + len(AUTH.cfg["allowed_domains"])
        print(f"Google sign-in on, {n} allow-list entries, public URL {AUTH.public_url}", flush=True)
    else:
        print("No sign-in (no .secrets/ui-auth.json)", flush=True)
    srv = ThreadingHTTPServer((LISTEN, PORT), Handler)
    print(f"AEM Local Lab on http://{LISTEN}:{PORT}  (repo {ROOT})", flush=True)
    if PROXY_LISTEN and PROXY_PORT:
        psrv = ThreadingHTTPServer((PROXY_LISTEN, PROXY_PORT), Handler)
        psrv.proxy_only = True
        threading.Thread(target=psrv.serve_forever, daemon=True).start()
        print(f"load balancer listener on {PROXY_LISTEN}:{PROXY_PORT} (needs the {PROXY_HEADER} secret)", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
