#!/usr/bin/env python3
"""AEM Local Lab MCP server: lets AI assistants drive ./aemctl (create, start, stop, status, logs, ...).

Model Context Protocol over stdio (newline-delimited JSON-RPC 2.0). Python standard library only.

    python3 mcp/aemctl_mcp.py            (clients start it; see README "AI assistants (MCP)")

Every tool runs the same ./aemctl CLI as the terminal and the web UI. Long operations (create,
start, restart, build, install, dispatcher deploy, destroy) run as background jobs: the tool returns
a job id at once and get_job shows progress, so no client times out on a 20-minute AEM start.
Jobs keep running if the client disconnects; their output is in .build/mcp/jobs/.

Env:
  AEMCTL_ROOT     repo root (default: the folder above this file)
  AEMCTL_MCP_CLI  command to run instead of ./aemctl, e.g. ./aemctl-docker
"""
import json
import os
import re
import shlex
import subprocess
import sys
import time
import uuid

ROOT = os.path.realpath(os.environ.get("AEMCTL_ROOT") or os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
CLI = shlex.split(os.environ.get("AEMCTL_MCP_CLI", "./aemctl"))
JOBS_DIR = os.path.join(ROOT, ".build", "mcp", "jobs")
VERSION = "1.1.0"
PROTOCOLS = ("2025-06-18", "2025-03-26", "2024-11-05")
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,39}$")
MEM_RE = re.compile(r"^[0-9]+[mMgG]$")
GIT_URL_RE = re.compile(r"^(https://[^\s:@]+(:[0-9]+)?/\S+|ssh://\S+|[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:[A-Za-z0-9._~/-]+)$")
GIT_REF_RE = re.compile(r"^[A-Za-z0-9._/+-]{1,200}$")
GIT_PATH_RE = re.compile(r"^[A-Za-z0-9._/@+-]{1,300}$")
FLUSH_PATH_RE = re.compile(r"^/[A-Za-z0-9._~@+/-]{0,300}$")
ANSI = re.compile(r"\x1b\[[0-9;]*m")
SERVICES = ["author", "publish", "dispatcher"]

INSTRUCTIONS = """AEM Local Lab runs isolated AEM environments (AEM as a Cloud Service SDK, AEM 6.5, AEM 6.5 LTS) in Docker,
each with an author, a publish and usually a dispatcher, managed by ./aemctl.
- Call list_environments first. Environment names: lowercase letters, digits, dashes.
- create_environment, start/restart, build_images, install_package, deploy_dispatcher and destroy_environment
  return a job id: poll get_job (every 30-60 s) until status is done or failed. Creating or starting AEM takes
  5-20 minutes; the first create also builds the images.
- destroy_environment deletes the environment and (unless keep_data) its content: ask the user first, then pass
  confirm_name equal to the name.
- URLs and credentials (admin/admin) are in environment_status. With local domains on:
  https://author.<name>.local, https://publish.<name>.local, https://<name>.local (dispatcher)."""


class ToolError(Exception):
    pass


# --------------------------------------------------------------------------- running aemctl
def clean(text):
    return ANSI.sub("", text or "")


def run(args, timeout=120):
    try:
        # Python 3.6 compatible (Oracle Linux 8): no capture_output / text.
        p = subprocess.run(CLI + args, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           universal_newlines=True, timeout=timeout,
                           env=dict(os.environ, NO_COLOR="1"), stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired as e:
        raise ToolError(f"aemctl {' '.join(args)} timed out after {timeout}s") from e
    out = clean(p.stdout) + clean(p.stderr)
    if p.returncode != 0:
        raise ToolError(out.strip() or f"aemctl {' '.join(args)} failed (exit {p.returncode})")
    return clean(p.stdout), clean(p.stderr)


def run_json(args, timeout=120):
    out, _ = run(args, timeout)
    try:
        return json.loads(out)
    except json.JSONDecodeError as e:
        raise ToolError(f"Unexpected output from aemctl {' '.join(args)}: {out[:500]}") from e


# --------------------------------------------------------------------------- background jobs
def job_paths(jid):
    return (os.path.join(JOBS_DIR, f"{jid}.json"), os.path.join(JOBS_DIR, f"{jid}.log"),
            os.path.join(JOBS_DIR, f"{jid}.exit"))


def job_info(jid, tail=60):
    meta_f, log_f, exit_f = job_paths(jid)
    if not re.fullmatch(r"[0-9a-f]{12}", jid or "") or not os.path.exists(meta_f):
        raise ToolError(f"Unknown job: {jid}")
    with open(meta_f, encoding="utf-8") as f:
        meta = json.load(f)
    code = None
    if os.path.exists(exit_f):
        try:
            with open(exit_f, encoding="utf-8") as f:
                code = int(f.read().strip() or "1")
        except ValueError:
            code = 1
    status = "running" if code is None else ("done" if code == 0 else "failed")
    if status == "running" and not pid_alive(meta.get("pid")):
        status, code = "failed", -1    # the job's process disappeared (e.g. the machine restarted)
    lines = []
    if os.path.exists(log_f):
        with open(log_f, encoding="utf-8", errors="replace") as f:
            lines = clean(f.read()).splitlines()
    return {"job_id": jid, "kind": meta["kind"], "env": meta.get("env"), "command": "./aemctl " + " ".join(meta["args"]),
            "status": status, "exit_code": code, "started": meta["started"],
            "elapsed_s": int(time.time() - meta["started"]) if status == "running" else None,
            "output_tail": "\n".join(lines[-tail:]) if tail else ""}


def pid_alive(pid):
    if not pid:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def all_jobs():
    if not os.path.isdir(JOBS_DIR):
        return []
    out = []
    for f in os.listdir(JOBS_DIR):
        if f.endswith(".json"):
            try:
                out.append(job_info(f[:-5], tail=0))
            except (ToolError, OSError, ValueError, KeyError):
                pass
    return sorted(out, key=lambda j: j["started"], reverse=True)


def start_job(kind, env, args):
    if env:
        busy = [j for j in all_jobs() if j["env"] == env and j["status"] == "running"]
        if busy:
            raise ToolError(f"A job is already running on '{env}' ({busy[0]['kind']}, job {busy[0]['job_id']}). "
                            "Wait for it with get_job.")
    os.makedirs(JOBS_DIR, exist_ok=True)
    jid = uuid.uuid4().hex[:12]
    meta_f, log_f, exit_f = job_paths(jid)
    # The shell writes the exit code when aemctl ends; own session so it outlives this server.
    script = 'cd "$1" && shift && "$@"; echo $? > "$EXIT_FILE"'
    with open(log_f, "w") as log:
        p = subprocess.Popen(["sh", "-c", script, "sh", ROOT] + CLI + args, stdout=log, stderr=subprocess.STDOUT,
                             stdin=subprocess.DEVNULL, start_new_session=True,
                             env=dict(os.environ, NO_COLOR="1", EXIT_FILE=exit_f))
    with open(meta_f, "w", encoding="utf-8") as f:
        json.dump({"kind": kind, "env": env, "args": args, "pid": p.pid, "started": time.time()}, f)
    return {"job_id": jid, "status": "running", "command": "./aemctl " + " ".join(args),
            "next": "Poll get_job with this job_id until status is done or failed."}


# --------------------------------------------------------------------------- argument checks
def name_arg(a, key="name"):
    n = a.get(key)
    if not isinstance(n, str) or not NAME_RE.match(n):
        raise ToolError(f"'{key}' must be lowercase letters, digits and dashes (max 40), starting with a letter or digit")
    return n


def existing_env(a):
    n = name_arg(a)
    if n not in {e["name"] for e in run_json(["list", "--json"])}:
        raise ToolError(f"No environment named '{n}'. Use list_environments.")
    return n


def service_arg(a):
    s = a.get("service")
    if s in (None, "", "all"):
        return []
    if s not in SERVICES:
        raise ToolError("'service' must be author, publish or dispatcher")
    return [s]


# --------------------------------------------------------------------------- tools
def t_list(a):
    envs = run_json(["list", "--json"])
    return {"environments": envs, "count": len(envs)}


def t_status(a):
    return run_json(["status", existing_env(a), "--json"])


def t_info(a):
    return run_json(["info", "--json"])


def t_create(a):
    n = name_arg(a)
    args = ["create", n]
    aem = a.get("aem", "sdk")
    if aem not in ("sdk", "6.5", "lts"):
        raise ToolError("'aem' must be sdk, 6.5 or lts")
    args += ["--aem", aem]
    if a.get("memory"):
        if not MEM_RE.match(str(a["memory"])):
            raise ToolError("'memory' must look like 2g or 4096m")
        args += ["--memory", str(a["memory"])]
    if a.get("forms") is False:
        args.append("--no-forms")
    if a.get("dispatcher") is False:
        args.append("--no-dispatcher")
    if a.get("debug") is False:
        args.append("--no-debug")
    if a.get("base_port") is not None:
        bp = a["base_port"]
        if not isinstance(bp, int) or not 1024 <= bp <= 65000:
            raise ToolError("'base_port' must be a number between 1024 and 65000")
        args += ["--base-port", str(bp)]
    if a.get("packages"):
        d = os.path.realpath(os.path.join(ROOT, a["packages"]))
        if not os.path.isdir(d):
            raise ToolError(f"Packages folder not found: {a['packages']}")
        args += ["--packages", d]
    if n in {e["name"] for e in run_json(["list", "--json"])}:
        raise ToolError(f"An environment named '{n}' already exists.")
    return start_job("create", n, args)


def t_lifecycle(action):
    def f(a):
        n = existing_env(a)
        args = [action, n] + service_arg(a)
        if action == "stop":
            out, err = run(args, timeout=300)
            return {"result": "stopped", "output": (out + err).strip()[-3000:]}
        return start_job(action, n, args)
    return f


def t_logs(a):
    n = existing_env(a)
    svc = service_arg(a)
    if not svc:
        raise ToolError("'service' is required: author, publish or dispatcher")
    tail = a.get("tail", 200)
    if not isinstance(tail, int) or not 1 <= tail <= 5000:
        raise ToolError("'tail' must be between 1 and 5000")
    out, err = run(["logs", n] + svc + ["--tail", str(tail)], timeout=60)
    text = out + err
    if a.get("grep"):
        try:
            rx = re.compile(a["grep"], re.I)
        except re.error as e:
            raise ToolError(f"Invalid grep pattern: {e}") from e
        text = "\n".join(line for line in text.splitlines() if rx.search(line))
    return {"service": svc[0], "lines": text[-60000:]}


def t_install(a):
    n = existing_env(a)
    p = a.get("package")
    if not isinstance(p, str) or not p.endswith(".zip"):
        raise ToolError("'package' must be the path of a .zip content package")
    path = os.path.realpath(os.path.join(ROOT, os.path.expanduser(p)))
    if not os.path.isfile(path):
        raise ToolError(f"Package not found: {p}")
    return start_job("install", n, ["install", n, path])


def t_build(a):
    aem = a.get("aem", "sdk")
    if aem not in ("sdk", "6.5", "lts"):
        raise ToolError("'aem' must be sdk, 6.5 or lts")
    return start_job("build", None, ["build", "--aem", aem] + (["--no-forms"] if a.get("forms") is False else []))


def t_dispatcher(a):
    n = existing_env(a)
    args = ["dispatcher", "deploy", n]
    for key, flag, rx in (("repo", "--repo", GIT_URL_RE), ("ref", "--ref", GIT_REF_RE), ("path", "--path", GIT_PATH_RE)):
        v = a.get(key)
        if v:
            if not isinstance(v, str) or not rx.match(v) or v.startswith("-") or ".." in v.split("/"):
                raise ToolError(f"Invalid '{key}' (repo: https or ssh git URL without credentials; ref and path: plain names)")
            args += [flag, v]
    if a.get("validate_only"):
        args.append("--validate-only")
    return start_job("dispatcher", n, args)


def t_flush(a):
    n = existing_env(a)
    args = ["dispatcher", "flush", n]
    path = a.get("path") or ""
    if not isinstance(path, str):
        raise ToolError("'path' must be a string")
    path = path.strip()
    if path and path != "/":
        segs = path.rstrip("/").split("/")[1:]
        if not FLUSH_PATH_RE.match(path) or any(x in ("", ".", "..") for x in segs):
            raise ToolError("'path' must be an absolute cache path like /content/site/en")
        args += ["--path", path]
    out, err = run(args, timeout=60)
    return {"output": (out + err).strip()}


def t_dispatcher_history(a):
    out, err = run(["dispatcher", "history", existing_env(a)], timeout=60)
    return {"history": (out + err).strip()}


def t_destroy(a):
    n = existing_env(a)
    if a.get("confirm_name") != n:
        raise ToolError("Destroying deletes the environment" + ("" if a.get("keep_data") else " and all its content")
                        + ". Ask the user to confirm, then call again with confirm_name set to the environment name.")
    return start_job("destroy", n, ["destroy", n] + (["--keep-data"] if a.get("keep_data") else []))


def t_get_job(a):
    tail = a.get("tail", 60)
    if not isinstance(tail, int) or not 0 <= tail <= 2000:
        raise ToolError("'tail' must be between 0 and 2000")
    return job_info(str(a.get("job_id", "")), tail)


def t_list_jobs(a):
    return {"jobs": all_jobs()[:30]}


def t_domains(a):
    return run_json(["domains", "status", "--json"])


def t_logging(a):
    return run_json(["logging", "status", "--json"])


NAME = {"type": "string", "description": "Environment name (lowercase letters, digits, dashes)", "pattern": NAME_RE.pattern}
SERVICE = {"type": "string", "enum": SERVICES, "description": "One service; omit for the whole environment"}
RO = {"readOnlyHint": True, "openWorldHint": False}
CHANGE = {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": False}


def tool(name, title, description, fn, props=None, required=(), annotations=None):
    return {"name": name, "title": title, "description": description, "fn": fn,
            "inputSchema": {"type": "object", "properties": props or {}, "required": list(required),
                            "additionalProperties": False},
            "annotations": {"title": title, **(annotations or RO)}}


TOOLS = [
    tool("list_environments", "List environments",
         "All AEM environments with AEM version, ports, slot and container states.", t_list),
    tool("environment_status", "Environment status",
         "Health and readiness of author, publish and dispatcher of one environment, with URLs.", t_status,
         {"name": NAME}, ["name"]),
    tool("build_info", "Built images",
         "Which AEM versions have images built (SDK / 6.5 / LTS), SDK and JDK versions.", t_info),
    tool("create_environment", "Create environment",
         "Create and start a new AEM environment (author + publish + dispatcher). Background job: returns a job_id; "
         "poll get_job. Takes 5-20 min (first time longer: builds images).", t_create,
         {"name": NAME,
          "aem": {"type": "string", "enum": ["sdk", "6.5", "lts"], "default": "sdk",
                  "description": "sdk = AEM as a Cloud Service SDK, 6.5, or lts = 6.5 LTS"},
          "memory": {"type": "string", "description": "Max JVM heap per AEM instance, e.g. 2g or 4g (default 4g)"},
          "forms": {"type": "boolean", "default": True, "description": "Install the AEM Forms add-on"},
          "dispatcher": {"type": "boolean", "default": True, "description": "Run a dispatcher container"},
          "debug": {"type": "boolean", "default": True, "description": "Open the JDWP debug ports"},
          "base_port": {"type": "integer", "description": "Author HTTP port instead of the automatic slot"},
          "packages": {"type": "string", "description": "Packages folder (relative to the repo) installed at start"}},
         ["name"], CHANGE),
    tool("start_environment", "Start environment",
         "Start an environment or one service and wait until ready. Background job: poll get_job.",
         t_lifecycle("start"), {"name": NAME, "service": SERVICE}, ["name"], CHANGE),
    tool("stop_environment", "Stop environment",
         "Stop an environment or one service (content is kept). Returns when stopped.",
         t_lifecycle("stop"), {"name": NAME, "service": SERVICE}, ["name"], CHANGE),
    tool("restart_environment", "Restart environment",
         "Restart an environment or one service and wait until ready. Background job: poll get_job.",
         t_lifecycle("restart"), {"name": NAME, "service": SERVICE}, ["name"], CHANGE),
    tool("environment_logs", "Service logs",
         "Recent log lines of one service (author/publish: AEM output; dispatcher: Apache). Optional grep filter.",
         t_logs, {"name": NAME, "service": SERVICE,
                  "tail": {"type": "integer", "default": 200, "minimum": 1, "maximum": 5000},
                  "grep": {"type": "string", "description": "Only lines matching this regular expression (any case)"}},
         ["name", "service"]),
    tool("install_package", "Install package",
         "Upload and install a content package (.zip) on author and publish. Background job: poll get_job.",
         t_install, {"name": NAME, "package": {"type": "string", "description": "Path of the .zip (absolute or relative to the repo)"}},
         ["name", "package"], CHANGE),
    tool("build_images", "Build images",
         "Build or refresh the images for an AEM version from the files in sdk/, aem65/ or aemlts/. Background job.",
         t_build, {"aem": {"type": "string", "enum": ["sdk", "6.5", "lts"], "default": "sdk"},
                   "forms": {"type": "boolean", "default": True}}, [], CHANGE),
    tool("deploy_dispatcher", "Deploy dispatcher config",
         "Fetch the dispatcher config from git, validate, deploy and verify (automatic rollback). Omitted repo/ref/path "
         "reuse the environment's saved settings. Background job: poll get_job.", t_dispatcher,
         {"name": NAME, "repo": {"type": "string", "description": "git URL (https or ssh), no credentials in it"},
          "ref": {"type": "string", "description": "Branch, tag or commit"},
          "path": {"type": "string", "description": "Folder of the dispatcher config in the repo, e.g. dispatcher/src"},
          "validate_only": {"type": "boolean", "default": False}}, ["name"], CHANGE),
    tool("flush_dispatcher_cache", "Flush dispatcher cache",
         "Delete cached files from an environment's dispatcher: the whole cache, or one path (its folder and its "
         "selector/extension variants, e.g. /content/site/en -> en.html, en.model.json, en/). Returns when done.",
         t_flush, {"name": NAME, "path": {"type": "string", "description": "Optional cache path, e.g. /content/site/en; "
                                                                        "omit to flush everything"}},
         ["name"], CHANGE),
    tool("dispatcher_history", "Dispatcher deploy history",
         "Deployed dispatcher config releases and their results.", t_dispatcher_history, {"name": NAME}, ["name"]),
    tool("destroy_environment", "Destroy environment",
         "Delete an environment: containers, network and (unless keep_data) its content volumes. Ask the user first; "
         "confirm_name must equal name. Background job.", t_destroy,
         {"name": NAME, "confirm_name": {"type": "string", "description": "Must equal name, after the user confirmed"},
          "keep_data": {"type": "boolean", "default": False, "description": "Keep the content volumes"}},
         ["name", "confirm_name"], {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": False}),
    tool("get_job", "Job progress",
         "Status (running, done, failed) and last output lines of a background job.", t_get_job,
         {"job_id": {"type": "string"}, "tail": {"type": "integer", "default": 60, "minimum": 0, "maximum": 2000}},
         ["job_id"]),
    tool("list_jobs", "Recent jobs", "Recent background jobs started through this server.", t_list_jobs),
    tool("domains_status", "Local domains",
         "Local HTTPS names (https://<env>.local etc.), whether /etc/hosts and the certificates are set up.", t_domains),
    tool("logging_status", "Log analysis",
         "State and URL of the shared Grafana + Loki log analysis.", t_logging),
]
BY_NAME = {t["name"]: t for t in TOOLS}


# --------------------------------------------------------------------------- MCP / JSON-RPC
def handle(msg):
    method, mid, params = msg.get("method"), msg.get("id"), msg.get("params") or {}
    if mid is None:   # notification (initialized, cancelled, ...)
        return None
    if method == "initialize":
        want = params.get("protocolVersion")
        return ok(mid, {"protocolVersion": want if want in PROTOCOLS else PROTOCOLS[0],
                        "capabilities": {"tools": {"listChanged": False}},
                        "serverInfo": {"name": "aem-local-lab", "title": "AEM Local Lab", "version": VERSION},
                        "instructions": INSTRUCTIONS})
    if method == "ping":
        return ok(mid, {})
    if method == "tools/list":
        return ok(mid, {"tools": [{k: v for k, v in t.items() if k != "fn"} for t in TOOLS]})
    if method == "tools/call":
        t = BY_NAME.get(params.get("name"))
        if not t:
            return err(mid, -32602, f"Unknown tool: {params.get('name')}")
        args = params.get("arguments") or {}
        if not isinstance(args, dict):
            return err(mid, -32602, "arguments must be an object")
        unknown = set(args) - set(t["inputSchema"]["properties"])
        try:
            if unknown:
                raise ToolError(f"Unknown argument(s): {', '.join(sorted(unknown))}")
            data = t["fn"](args)
            return ok(mid, {"content": [{"type": "text", "text": json.dumps(data, indent=2)}],
                            "structuredContent": data, "isError": False})
        except ToolError as e:
            return ok(mid, {"content": [{"type": "text", "text": str(e)}], "isError": True})
        except Exception as e:  # noqa: BLE001 - report, keep serving
            print(f"tool {t['name']} crashed: {e!r}", file=sys.stderr, flush=True)
            return ok(mid, {"content": [{"type": "text", "text": f"Internal error: {e}"}], "isError": True})
    return err(mid, -32601, f"Method not found: {method}")


def ok(mid, result):
    return {"jsonrpc": "2.0", "id": mid, "result": result}


def err(mid, code, message):
    return {"jsonrpc": "2.0", "id": mid, "error": {"code": code, "message": message}}


def main():
    if not os.path.exists(os.path.join(ROOT, "aemctl")):
        print(f"aemctl not found in {ROOT} (set AEMCTL_ROOT)", file=sys.stderr)
        sys.exit(1)
    print(f"AEM Local Lab MCP server {VERSION} (repo {ROOT})", file=sys.stderr, flush=True)
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            reply = err(None, -32700, "Parse error")
        else:
            reply = handle(msg) if isinstance(msg, dict) else err(None, -32600, "Batches are not supported")
        if reply is not None:
            sys.stdout.write(json.dumps(reply) + "\n")
            sys.stdout.flush()


if __name__ == "__main__":
    main()
