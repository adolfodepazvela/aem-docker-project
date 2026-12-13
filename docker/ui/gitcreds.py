"""Git HTTPS credentials managed from the web UI.

Stored in .secrets/git-credentials (git-credentials format, mode 600), which dispatcher deploys
read through scripts/git-credential-file: the most specific line (repository, org, host) wins.
Tokens are write-only here: the UI can list scopes and user names, add, replace and delete,
but never reads a token back.

If the UI was started with --git-credentials FILE (AEMCTL_GIT_CREDENTIALS), that file is used
instead and is read-only in the UI.
"""
import os
import re
import tempfile
import threading
from urllib.parse import quote, unquote, urlsplit

HOST_RE = re.compile(r"^[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$")
PATH_RE = re.compile(r"^[A-Za-z0-9._~/-]{0,300}$")
USER_RE = re.compile(r"^[^\s:@/]{1,100}$")
_LOCK = threading.Lock()


class CredError(Exception):
    pass


class GitCreds:
    def __init__(self, root):
        ext = os.environ.get("AEMCTL_GIT_CREDENTIALS", "")
        self.read_only = bool(ext)
        self.path = ext or os.path.join(root, ".secrets", "git-credentials")

    # --- parsing
    @staticmethod
    def normalize_scope(scope):
        """'github.com/org' or 'https://github.com/org/repo.git/' -> 'https://github.com/org/repo.git'."""
        s = (scope or "").strip()
        if "://" not in s:
            s = "https://" + s
        u = urlsplit(s)
        if u.scheme != "https":
            raise CredError("Only https:// repositories use tokens (SSH uses your ssh-agent).")
        if u.username or u.password or "@" in u.netloc:
            raise CredError("Put the user name and token in their own fields, not in the URL.")
        if u.query or u.fragment or not HOST_RE.match(u.netloc):
            raise CredError("Use a repository, org or host, e.g. github.com/org/site.git or github.com")
        path = u.path.strip("/")
        if not PATH_RE.match(path) or any(p in ("", ".", "..") for p in path.split("/") if path):
            raise CredError("The repository path may only contain letters, digits, . _ ~ - and /")
        return f"https://{u.netloc.lower()}" + (f"/{path}" if path else "")

    @staticmethod
    def _parse(line):
        u = urlsplit(line.strip())
        if not u.scheme or not u.hostname:
            return None
        host = u.hostname + (f":{u.port}" if u.port else "")
        path = u.path.strip("/")
        return {"scope": f"{u.scheme}://{host}" + (f"/{path}" if path else ""),
                "username": unquote(u.username or "")}

    def _lines(self):
        try:
            with open(self.path, encoding="utf-8") as f:
                return [ln.rstrip("\n") for ln in f if ln.strip()]
        except FileNotFoundError:
            return []

    # --- API
    def list(self):
        out = [p for p in (self._parse(ln) for ln in self._lines()) if p]
        # Most specific first, as they are matched.
        out.sort(key=lambda e: (e["scope"].split("/")[2], -e["scope"].count("/"), e["scope"]))
        return {"file": self.path, "read_only": self.read_only, "entries": out}

    def set(self, scope, username, token):
        self._writable()
        scope = self.normalize_scope(scope)
        username = (username or "").strip()
        token = (token or "").strip()
        if not USER_RE.match(username):
            raise CredError("User name is required (GitHub: your user name or any text; GitLab/Bitbucket: see README).")
        if not token or len(token) > 4096 or any(c.isspace() for c in token):
            raise CredError("Token is required (no spaces).")
        host_path = scope[len("https://"):]
        line = f"https://{quote(username, safe='')}:{quote(token, safe='')}@{host_path}"
        with _LOCK:
            kept = [ln for ln in self._lines() if (self._parse(ln) or {}).get("scope") != scope]
            self._write(kept + [line])
        return scope

    def delete(self, scope):
        self._writable()
        scope = self.normalize_scope(scope)
        with _LOCK:
            lines = self._lines()
            kept = [ln for ln in lines if (self._parse(ln) or {}).get("scope") != scope]
            if len(kept) == len(lines):
                raise CredError("No credential for that scope.")
            self._write(kept)

    def _writable(self):
        if self.read_only:
            raise CredError(f"Credentials come from {self.path} (--git-credentials); edit that file instead.")

    def _write(self, lines):
        d = os.path.dirname(self.path)
        os.makedirs(d, mode=0o700, exist_ok=True)
        os.chmod(d, 0o700)
        fd, tmp = tempfile.mkstemp(dir=d, prefix=".git-credentials.")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write("".join(ln + "\n" for ln in lines))
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.path)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
