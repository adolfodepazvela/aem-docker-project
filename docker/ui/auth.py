"""Google sign-in (OpenID Connect, authorization code flow + PKCE) for the aemctl web UI.

Python standard library only. Configured by .secrets/ui-auth.json (written by
`./aemctl ui auth google ...`); with no such file the UI has no login, as before.

  {
    "provider": "google",
    "client_id": "....apps.googleusercontent.com",
    "client_secret": "...",
    "public_url": "http://localhost:9000",          # what users type in the browser
    "allowed_emails": ["alice@example.com"],        # exact addresses
    "allowed_domains": ["example.com"],             # Google Workspace domains (the "hd" claim)
    "session_hours": 12,
    "session_key": "<random, generated>"            # signs the session cookie
  }

The ID token comes straight from Google's token endpoint over TLS, in exchange for our client
secret, so (OpenID Connect Core 3.1.3.7) its signature does not need a separate check; the
issuer, audience, expiry, nonce and verified e-mail are checked. The allow-list is checked again
on every request, so removing someone takes effect at once.
"""
import base64
import hashlib
import hmac
import json
import os
import secrets
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

AUTH_URI = "https://accounts.google.com/o/oauth2/v2/auth"
TOKEN_URI = "https://oauth2.googleapis.com/token"
ISSUERS = ("https://accounts.google.com", "accounts.google.com")
SESSION_COOKIE = "aemctl_session"
LOGIN_COOKIE = "aemctl_login"
LOGIN_TTL = 600  # seconds to finish signing in


def _b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def _unb64(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


class AuthError(Exception):
    pass


class Auth:
    """Loads the config (reloaded when the file changes) and handles login, callback and sessions."""

    def __init__(self, path):
        self.path = path
        self._mtime = None
        self.cfg = None
        self._pending = {}  # state -> {nonce, verifier, next, expires}
        self._lock = threading.Lock()
        self.reload()

    # --- config
    def reload(self):
        try:
            mtime = os.stat(self.path).st_mtime
        except FileNotFoundError:
            self.cfg, self._mtime = None, None
            return
        if mtime == self._mtime:
            return
        with open(self.path, encoding="utf-8") as f:
            cfg = json.load(f)
        for k in ("client_id", "client_secret", "session_key"):
            if not cfg.get(k):
                raise AuthError(f"{self.path}: '{k}' is missing")
        if not (cfg.get("allowed_emails") or cfg.get("allowed_domains")):
            raise AuthError(f"{self.path}: nobody is allowed (allowed_emails / allowed_domains)")
        cfg["public_url"] = (cfg.get("public_url") or "http://localhost:9000").rstrip("/")
        cfg["allowed_emails"] = [e.lower() for e in cfg.get("allowed_emails") or []]
        cfg["allowed_domains"] = [d.lower().lstrip("@") for d in cfg.get("allowed_domains") or []]
        self.cfg, self._mtime = cfg, mtime

    @property
    def enabled(self):
        self.reload()
        return self.cfg is not None

    @property
    def public_url(self):
        return self.cfg["public_url"]

    @property
    def public_host(self):
        return urllib.parse.urlparse(self.public_url).hostname or ""

    @property
    def secure(self):
        return self.public_url.startswith("https://")

    def allowed(self, email, hd=""):
        email = (email or "").lower()
        if email in self.cfg["allowed_emails"]:
            return True
        return bool(hd) and hd.lower() in self.cfg["allowed_domains"]

    # --- cookies
    def _cookie(self, name, value, max_age):
        parts = [f"{name}={value}", "Path=/", "HttpOnly", "SameSite=Lax", f"Max-Age={max_age}"]
        if self.secure:
            parts.append("Secure")
        return "; ".join(parts)

    @staticmethod
    def cookies(header):
        out = {}
        for part in (header or "").split(";"):
            if "=" in part:
                k, v = part.split("=", 1)
                out[k.strip()] = v.strip()
        return out

    def _sign(self, payload):
        body = _b64(json.dumps(payload, separators=(",", ":")).encode())
        mac = hmac.new(self.cfg["session_key"].encode(), body.encode(), hashlib.sha256).digest()
        return body + "." + _b64(mac)

    def _unsign(self, value):
        try:
            body, mac = value.split(".", 1)
            want = hmac.new(self.cfg["session_key"].encode(), body.encode(), hashlib.sha256).digest()
            if not hmac.compare_digest(_unb64(mac), want):
                return None
            return json.loads(_unb64(body))
        except (ValueError, json.JSONDecodeError):
            return None

    # --- session
    def user(self, cookie_header):
        """The signed-in user ({email, name}) or None. Re-checks the allow-list every time."""
        s = self._unsign(self.cookies(cookie_header).get(SESSION_COOKIE, ""))
        if not s or s.get("exp", 0) < time.time():
            return None
        if not self.allowed(s.get("email"), s.get("hd", "")):
            return None
        return {"email": s["email"], "name": s.get("name", "")}

    def logout_cookie(self):
        return self._cookie(SESSION_COOKIE, "", 0)

    # --- login
    def login_redirect(self, next_path="/"):
        """Returns (location, set-cookie) that start the Google sign-in."""
        state, nonce, verifier = secrets.token_urlsafe(24), secrets.token_urlsafe(24), secrets.token_urlsafe(48)
        now = time.time()
        with self._lock:
            self._pending = {k: v for k, v in self._pending.items() if v["expires"] > now}
            if len(self._pending) > 1000:
                raise AuthError("Too many sign-ins in progress; try again in a few minutes.")
            self._pending[state] = {"nonce": nonce, "verifier": verifier, "next": next_path,
                                    "expires": now + LOGIN_TTL}
        params = {
            "client_id": self.cfg["client_id"],
            "redirect_uri": self.public_url + "/auth/callback",
            "response_type": "code",
            "scope": "openid email profile",
            "state": state,
            "nonce": nonce,
            "code_challenge": _b64(hashlib.sha256(verifier.encode()).digest()),
            "code_challenge_method": "S256",
            "prompt": "select_account",
        }
        if len(self.cfg["allowed_domains"]) == 1 and not self.cfg["allowed_emails"]:
            params["hd"] = self.cfg["allowed_domains"][0]  # pre-selects the account; checked again on return
        # The state is also kept in a cookie: the callback must come back to the same browser.
        return AUTH_URI + "?" + urllib.parse.urlencode(params), self._cookie(LOGIN_COOKIE, state, LOGIN_TTL)

    def callback(self, query, cookie_header):
        """Finishes the sign-in. Returns (user, next_path, [set-cookie...]); raises AuthError."""
        if query.get("error"):
            raise AuthError(f"Google sign-in was cancelled or refused ({query['error'][0]}).")
        state = (query.get("state") or [""])[0]
        code = (query.get("code") or [""])[0]
        with self._lock:
            pending = self._pending.pop(state, None)
        if not state or not pending or pending["expires"] < time.time():
            raise AuthError("This sign-in link has expired. Please sign in again.")
        if not hmac.compare_digest(self.cookies(cookie_header).get(LOGIN_COOKIE, ""), state):
            raise AuthError("Sign-in must finish in the browser that started it. Please sign in again.")
        if not code:
            raise AuthError("Google did not return an authorization code.")
        tok = self._token(code, pending["verifier"])
        claims = self._claims(tok.get("id_token", ""), pending["nonce"])
        email, hd = claims.get("email", ""), claims.get("hd", "")
        if not self.allowed(email, hd):
            raise AuthError(f"{email} is not allowed to use this UI. Ask an administrator to add it.")
        exp = int(time.time() + 3600 * float(self.cfg.get("session_hours") or 12))
        session = self._sign({"email": email.lower(), "name": claims.get("name", ""), "hd": hd, "exp": exp})
        cookies = [self._cookie(SESSION_COOKIE, session, exp - int(time.time())), self._cookie(LOGIN_COOKIE, "", 0)]
        nxt = pending["next"] if pending["next"].startswith("/") and not pending["next"].startswith("//") else "/"
        return {"email": email.lower(), "name": claims.get("name", "")}, nxt, cookies

    def _token(self, code, verifier):
        data = urllib.parse.urlencode({
            "code": code, "client_id": self.cfg["client_id"], "client_secret": self.cfg["client_secret"],
            "redirect_uri": self.public_url + "/auth/callback", "grant_type": "authorization_code",
            "code_verifier": verifier,
        }).encode()
        req = urllib.request.Request(TOKEN_URI, data=data, method="POST",
                                     headers={"Content-Type": "application/x-www-form-urlencoded",
                                              "Accept": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                return json.loads(r.read())
        except urllib.error.HTTPError as e:
            try:
                detail = json.loads(e.read()).get("error_description") or ""
            except (ValueError, OSError):
                detail = ""
            raise AuthError(f"Google refused the sign-in (HTTP {e.code}). {detail}".strip()) from e
        except (urllib.error.URLError, OSError, ValueError) as e:
            raise AuthError(f"Could not reach Google to finish the sign-in: {e}") from e

    def _claims(self, id_token, nonce):
        try:
            c = json.loads(_unb64(id_token.split(".")[1]))
        except (IndexError, ValueError):
            raise AuthError("Google returned an invalid ID token.") from None
        if c.get("iss") not in ISSUERS:
            raise AuthError("ID token: wrong issuer.")
        aud = c.get("aud")
        if aud != self.cfg["client_id"] and not (isinstance(aud, list) and self.cfg["client_id"] in aud):
            raise AuthError("ID token: issued for another application.")
        if float(c.get("exp", 0)) < time.time() - 60:
            raise AuthError("ID token: expired.")
        if not hmac.compare_digest(str(c.get("nonce", "")), nonce):
            raise AuthError("ID token: nonce mismatch.")
        if c.get("email_verified") not in (True, "true"):
            raise AuthError("Your Google account e-mail is not verified.")
        return c
