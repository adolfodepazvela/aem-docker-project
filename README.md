# AEM Local Lab

AEM Local Lab runs isolated, named AEM environments in Docker — **AEM as a Cloud Service SDK**, **AEM 6.5** or
**AEM 6.5 LTS**, chosen per environment with `--aem sdk|6.5|lts`. Each environment has an
**Author**, a **Publish** and a **Dispatcher** container, its own network and volumes, and
automatically assigned ports, so several environments can run side by side.

- Host: **Oracle Linux 8+** (also tested on macOS with Docker Desktop)
- Images: `oraclelinux:8` + **Oracle JDK 21** (SDK, 6.5 LTS) or **Oracle JDK 11** (AEM 6.5);
  latest AEM SDK found in `sdk/`, or the 6.5 / LTS quickstart + service pack + Forms add-on in `aem65/` / `aemlts/`
- Dispatcher: the AEMaaCS dispatcher image from the same SDK's dispatcher tools
- Optional **AEM Forms add-on** on Author and Publish (SDK `.far`, or the 6.5/LTS `adobe-aemfd-linux-pkg` zip)
- One CLI: `./aemctl`, plus the **AEM Local Lab** web UI at `https://lab.local` (or `http://localhost:9000`)
- Local HTTPS names for every environment (`https://<env>.local`) through a Traefik load balancer
- Dispatcher config deployed from git per environment, and one shared OpenFaaS for all of them
- Log analysis for all environments: Grafana + Loki at `https://logs.local`
- AI assistants can create and manage environments: an MCP server and a Claude Code skill

## Prerequisites

| Need | Notes |
|---|---|
| Docker CE + Compose v2 | `sudo ./scripts/setup-host.sh` installs both on Oracle Linux 8+ |
| `bash`, `jq`, `ss`, `unzip` | installed by `setup-host.sh` (`flock` is used when present) |
| RAM | ~8 GB per environment at the default `--memory 4g` (2 JVMs). Use `--memory 2g` on small hosts |
| Disk | ~7 GB for images + 3–5 GB per environment |
| AEM SDK zip | see below |
| Oracle JDK 21 for Linux | `jdk-21.x_linux-x64_bin.rpm` (or `.tar.gz`; `aarch64` on ARM hosts) |
| Oracle JDK 11 for Linux | only for AEM 6.5: `jdk-11.0.x_linux-x64_bin.tar.gz` (or `.rpm`) in `jdk/` |

Check a host without changing anything: `./scripts/setup-host.sh --check`

### Get the AEM SDK

The SDK needs an Adobe login, so it is never downloaded automatically.

1. Open [Adobe Software Distribution → AEM as a Cloud Service](https://experience.adobe.com/#/downloads/content/software-distribution/en/aemcloud.html)
2. Filter **Software type: AEM SDK**, download the latest `aem-sdk-YYYY.MM.BUILD....zip`
3. Copy the zip **unchanged** into `sdk/`

You may keep several SDK zips in `sdk/`; `aemctl build` picks the **highest version** (parsed from the
file name, not by date or alphabet) and prints which one it chose. Other zips such as the Forms add-on
are ignored. A `sdk/license.properties` is used if present (the SDK does not need one).

### Get the AEM Forms add-on (optional)

On the same Software Distribution page, filter **Software type: AEM Forms add-on** (or search
"Forms add-on") and download the add-on **for the same SDK release**. Put the zip
(`aem-forms-addon-sdk-*.zip`) or the `.far` inside it (`aem-forms-addon-YYYY.MM.DD.00-BUILD-00-RRRRRR.far`)
into `sdk/`. See [AEM Forms add-on](#aem-forms-add-on) below.

### Get Oracle JDK 21

Download *Linux RPM* (preferred) or *Linux Compressed Archive* for your CPU from
[oracle.com/java/technologies/downloads](https://www.oracle.com/java/technologies/downloads/#java21) and put
it in the repo root or in `jdk/`. The build picks the file matching the Docker engine's CPU (x64 / aarch64).
Pin a version with `JDK_VERSION=21.0.13.0.3 ./aemctl build`. The build fails if `java` is not Oracle's.

### AEM 6.5 and AEM 6.5 LTS (optional)

See [AEM 6.5 and AEM 6.5 LTS](#aem-65-and-aem-65-lts) below: put the quickstart jar, `license.properties`,
service pack and Forms add-on in `aem65/` or `aemlts/`, then `./aemctl create <name> --aem 6.5` (or `lts`).

## Install

Steps 1-3 once per computer, then create environments. Each command is run in the project folder.

**1. Docker and the host tools**

- Oracle Linux 8+: `sudo ./scripts/setup-host.sh` (Docker CE, Compose v2, jq, ...). Check only:
  `./scripts/setup-host.sh --check`.
- macOS: install [Docker Desktop](https://www.docker.com/products/docker-desktop/) and give it at least
  8 GB of memory per environment you run at once (*Settings > Resources*); `jq`: `brew install jq`.
  `openssl` comes with macOS.

**2. The AEM and Java files** (they need logins, so they are never downloaded automatically)

```bash
cp ~/Downloads/aem-sdk-*.zip sdk/          # see "Get the AEM SDK"
cp ~/Downloads/jdk-21*_linux-*_bin.* jdk/  # see "Get Oracle JDK 21"
```

AEM 6.5 / 6.5 LTS: see [AEM 6.5 and AEM 6.5 LTS](#aem-65-and-aem-65-lts).

**3. HTTPS names and AEM Local Lab** (recommended)

```bash
./aemctl domains on      # Traefik load balancer + names in /etc/hosts (asks for your password)
./aemctl domains trust   # trust the local HTTPS certificates, once per computer (asks for your password)
./aemctl ui start        # AEM Local Lab, the web UI
```

Open **<https://lab.local>** (also <http://localhost:9000>). Restart the browser if it was open during
`domains trust`; Firefox needs one more setting (see [Local domains](#local-domains-envlocal-https)).
Skip `domains on`/`trust` if you do not want local names: the UI then is on <http://localhost:9000> only.

**4. An environment**

```bash
./aemctl create dev      # builds images on first use, starts, waits until ready (or: New environment in the UI)
./aemctl domains sync    # adds the new names to /etc/hosts (asks for your password)
```

Then open <https://author.dev.local> (admin / admin), <https://publish.dev.local> and <https://dev.local>
(dispatcher). Without local domains: <http://localhost:4502>.

**Optional:** log analysis for all environments: `./aemctl logging on` (see [Log analysis](#log-analysis-grafana--loki)),
private git repositories for dispatcher deploys ([Git credentials](#private-repositories)),
Google sign-in for the UI ([Google sign-in](#google-sign-in)), the shared [OpenFaaS](#openfaas-one-for-all-environments).

**Updating:** `git pull`, then `./aemctl ui restart` (and `./aemctl domains sync` if the release notes say so).

## CLI reference

```
./aemctl build [--aem sdk|6.5|lts] [--sdk <zip>] [--no-forms]   build/refresh images (default sdk)
./aemctl create <name> [--aem sdk|6.5|lts] [--packages DIR] [--no-dispatcher] [--no-forms] [--memory 4g]
                       [--base-port PORT] [--dispatcher-src DIR] [--no-debug] [--no-wait]
./aemctl start|stop|restart <name> [author|publish|dispatcher]   # whole stack, or one service
./aemctl status [<name>]                health of each service + URLs
./aemctl list                           all environments, ports, state
./aemctl logs <name> [author|publish|dispatcher] [-f] [--tail N]
./aemctl install <name> <package.zip>   push a package to a running env (author+publish)
./aemctl dispatcher deploy <name> [--repo URL] [--ref BRANCH|TAG|COMMIT] [--path FOLDER] [--validate-only]
./aemctl dispatcher rollback <name> [--to RELEASE|original]
./aemctl dispatcher history <name> [--json]
./aemctl dispatcher flush <name> [--path /content/...]   clear the cache (all, or one path)
./aemctl ui [start|stop|restart|status|logs] [--port 9000] [--listen 127.0.0.1]
            [--git-ssh] [--git-credentials FILE]
./aemctl ui auth google|allow|deny|status|off            Google sign-in for the web UI
./aemctl domains on [--port 80] [--https-port 443] | off | sync | trust | untrust | status
                                                         https://<env>.local etc. (Traefik)
./aemctl faas up [--port 8080] | stop | delete | status | password   one shared OpenFaaS
./aemctl faas deploy [--repo URL] [--ref REF] [--path FOLDER] [--file stack.yml] [--build]
./aemctl faas remove <function> | logs <function>
./aemctl list --json | status <name> --json | info   machine-readable output
./aemctl destroy <name> [--keep-data]
./aemctl-docker <any aemctl command>      same CLI, run inside a container (host needs only Docker)
./aemctl help
```

- `<name>`: lowercase letters, digits, dashes. It becomes the Compose project `aem-<name>`, the
  network `aem-<name>`, containers `aem-<name>-{author,publish,dispatcher}` and volumes
  `aem-<name>-{author,publish}-{repo,logs}`.
- `create` refuses an existing name (exit code 1, nothing changed). It waits until the login page
  answers, all bundles are active and all packages are installed, printing progress; then prints a
  summary with URLs, debug ports and where the admin credentials are (`envs/<name>/.env`).
- `stop`/`start` keep all content (named volumes). `destroy` removes containers, network and volumes
  and frees the port slot; `--keep-data` keeps the volumes (a new env with the same name reuses them).
- Generated files: `envs/<name>/docker-compose.yml` + `envs/<name>/.env`, registry in `envs/registry.json`.

| Variable | Default | Meaning |
|---|---|---|
| `AEMCTL_TIMEOUT` | `1800` | seconds `create`/`start` wait for readiness |
| `AEMCTL_PKG_TIMEOUT` | `600` | extra seconds for packages after bundles are active |
| `OL_VERSION` | `8` | Oracle Linux major version of the base image (`9` works) |
| `JDK_VERSION` | newest found | pin an exact Oracle JDK version |
| `AEMCTL_RUNTIME` | `docker` | `podman` to try Podman |
| `AEMCTL_SKIP_DISPATCHER_VALIDATE` | `0` | `1` skips `validate.sh` during build and dispatcher deploys |
| `AEMCTL_DISPATCHER_KEEP` | `5` | dispatcher releases kept per environment (plus the active one) |
| `AEMCTL_DISPATCHER_VERIFY_TIMEOUT` | `120` | seconds a deployed dispatcher has to answer before rollback |
| `AEMCTL_GIT_CREDENTIALS` | `.secrets/git-credentials` | git-credentials file for HTTPS repositories (dispatcher deploys); the default is managed in the web UI |
| `AEMCTL_REBUILD` | `0` | `1` rebuilds the base image too |
| `AEMCTL_AEM65_DIR` / `AEMCTL_AEMLTS_DIR` | `aem65/` / `aemlts/` | drop folders for AEM 6.5 / 6.5 LTS |
| `AEM65_JDK_MAJOR` / `AEMLTS_JDK_MAJOR` | `11` / `21` | Oracle JDK major version for 6.5 / LTS images |
| `AEMCTL_BAKE_JVM_OPTS` | `-Xms1g -Xmx4g` | heap while the 6.5/LTS image build runs AEM |
| `AEMCTL_BAKE_TIMEOUT` | `5400` | seconds each wait inside the 6.5/LTS image build may take |

## Web UI: AEM Local Lab

```bash
./aemctl ui            # https://lab.local (with local domains on) and http://localhost:9000
./aemctl ui stop
```

AEM Local Lab is a browser dashboard for the same operations as the CLI: every environment with its state, ports
(links to Author, Publish, Dispatcher: the `.local` name when local domains are on, with `localhost:<port>` under it), Forms and per-service readiness (auto-refresh); **create**
(name, **AEM version: SDK / 6.5 / 6.5 LTS**, heap, packages folder, Forms, dispatcher, debug, base port), **start / stop / restart**
(the whole environment, or one service with the small buttons on each row),
**logs** (author / publish / dispatcher, auto-refresh), **install package** (upload a zip),
**destroy** (type the name to confirm, optional keep-data), **dispatcher config** (deploy from git,
history, rollback; see [Dispatcher pipeline](#dispatcher-pipeline-deploy-from-git)), **flush cache**
(the whole dispatcher cache, or one path; see [Dispatcher cache](#dispatcher-cache-flush)), **git credentials**
(HTTPS tokens for private repositories), **local domains** (see [Local domains](#local-domains-envlocal-https)),
the shared **OpenFaaS** panel (see [OpenFaaS](#openfaas-one-for-all-environments)) and **build images** (pick the AEM version).
The header shows what is built for each AEM version. Each action runs
`./aemctl` as a background job; its output streams live and recent jobs are listed under *Activity*.

How it runs: a small container `aem-sdk-ui` (Docker CLI + Python standard library server,
`docker/ui/`) with the Docker socket and this repo mounted at the same path. On Linux it uses host
networking (so port allocation sees host ports) and runs as your user. No extra host software needed.

**HTTPS at `https://lab.local`:** with [local domains](#local-domains-envlocal-https) on, the Traefik load
balancer serves the UI at `https://lab.local` with the same local certificates, and `http://` redirects
to it. Traefik reaches the UI on a second port (9001, the UI port + 1) on its own network `aem-lab`
(on Linux, that network's gateway address, because the UI uses the host network). On that port the UI
only answers requests carrying a secret header that Traefik adds (`.secrets/ui-proxy-secret`), so
AEM or other containers cannot use the UI by going around Traefik. `http://localhost:9000` keeps
working. Linux with firewalld: allow the `aem-lab` network to reach port 9001 if `lab.local` gives 502.

- **No login by default.** It listens on `127.0.0.1` only (`lab.local` is on `127.0.0.1` too). Turn on [Google sign-in](#google-sign-in)
  before you expose it: without it, anyone who can reach the port can control Docker on the host and
  use the git credentials. Over SSH a tunnel also works: `ssh -L 9000:127.0.0.1:9000 user@server`.
- Basic browser protections: POSTs need an `X-Requested-With` header (blocks cross-site forms), and on
  `127.0.0.1` requests with a foreign `Host` header are refused (DNS rebinding).
- Packages folders offered in *New environment* are `packages/` and its sub-folders (e.g.
  `packages/project-a/`). For folders outside the repo used by CLI-created environments, start the UI
  with `AEMCTL_UI_MOUNTS="/path/one /path/two" ./aemctl ui`.
- `./aemctl ui restart` rebuilds the small UI image; the server code is read from the repo, so
  `git pull` + `./aemctl ui restart` updates it.

### Google sign-in

Only the Google accounts you allow can use the UI; everyone else gets "not allowed". Jobs record who
started them (shown under *Activity* and in `./aemctl ui logs`).

1. In the [Google Cloud console](https://console.cloud.google.com/apis/credentials): *APIs & Services >
   OAuth consent screen* (for a Google Workspace company, choose **Internal**: only your organization
   can sign in), then *Credentials > Create credentials > OAuth client ID*, type **Web application**.
   Under *Authorized redirect URIs* add `<URL of the UI>/auth/callback`, for example
   `http://localhost:9000/auth/callback`.
2. Configure it (the secret is asked for and not echoed; or use `--client-secret-file FILE`):

   ```bash
   ./aemctl ui auth google --client-id 1234-abc.apps.googleusercontent.com \
       --allow alice@example.com --allow example.com --url http://localhost:9000
   ./aemctl ui restart
   ```

   `--allow` takes an e-mail address, or a Google Workspace domain (matched on Google's `hd` claim,
   so a personal Google account that uses a company address is not let in). `--url` is the address
   people type in the browser (default `http://localhost:9000`); it must match the redirect URI.
3. Manage it later, without a restart:

   ```bash
   ./aemctl ui auth allow bob@example.com     # or a domain
   ./aemctl ui auth deny alice@example.com    # signed-in sessions stop working at once
   ./aemctl ui auth status
   ./aemctl ui auth off                       # back to no login (then ./aemctl ui restart)
   ```

With sign-in on, use the sign-in URL (`--url`): Google does not accept `.local` addresses as redirect
URIs, so `https://lab.local` sends you on to that URL.
Google accepts `http://` redirect URIs only for `localhost`. To reach the UI from other machines, put
it behind an HTTPS reverse proxy with a real host name, keep the UI on `127.0.0.1`, and use that name:
`--url https://aem.example.com` (the redirect URI becomes `https://aem.example.com/auth/callback`;
the session cookie is then marked `Secure`). Example with [Caddy](https://caddyserver.com):
`aem.example.com { reverse_proxy 127.0.0.1:9000 }`.

The configuration, including the client secret and the key that signs session cookies, is stored in
`.secrets/ui-auth.json` (mode 600, git-ignored). Sessions last 12 hours (`--session-hours`). Every
signed-in user has full access; there are no roles.

## Local domains (`<env>.local`, HTTPS)

Open the environments by name, over HTTPS, instead of port numbers:

| Name | Goes to |
|------|---------|
| `https://author.<env>.local` | author of `<env>` |
| `https://publish.<env>.local` | publish of `<env>` |
| `https://<env>.local` | dispatcher of `<env>` (your vhosts see a real host name, as in production) |
| `https://gateway.openfaas.local` | the shared [OpenFaaS](#openfaas-one-for-all-environments) gateway |
| `https://traefik.local` | the Traefik dashboard: every route and its state |

```bash
./aemctl domains on        # starts the load balancer, adds the names to /etc/hosts (asks for sudo)
./aemctl domains trust     # once per computer: trust the local HTTPS certificates (asks for sudo)
./aemctl domains status    # names, /etc/hosts and HTTPS state
./aemctl domains sync      # after creating or destroying environments: update /etc/hosts
./aemctl domains off       # removes the load balancer and the names (untrust: domains untrust)
```

Or in the web UI: **Local domains** in the header (turn on/off, the names, and the state of
`/etc/hosts` and HTTPS). The environment cards then link to the names. The UI cannot change your
computer (it runs in a container): when names are missing or the certificates are not trusted yet,
it shows the command to run.

How it works:

- **Load balancer:** one [Traefik](https://traefik.io) container (`aem-proxy`) on `127.0.0.1:80` and
  `:443` only. It joins each environment's network and routes by host name; `http://` redirects to
  `https://`. Its routes come from a file that aemctl rewrites on every change (create, start,
  destroy, OpenFaaS) and Traefik watches, so nothing restarts; Traefik does not get the Docker
  socket. A stopped container answers 502/503. Ports busy? `./aemctl domains on --port 8081
  --https-port 8443` (the names then need `:8443`).
- **HTTPS:** aemctl keeps a local certificate authority in `.secrets/tls/` (key mode 600, git-ignored,
  never leaves this computer). A name constraint limits it to `.local` names, so even if the key
  leaked it could not be used for real websites. It signs one certificate for all the names,
  renewed by itself when names change or 30 days before it expires (valid 397 days).
  `./aemctl domains trust` adds the CA to the macOS System keychain or the Linux trust store
  (Firefox: allow third-party root certificates in its settings, or import `.secrets/tls/ca.crt`).
  Traefik sends `X-Forwarded-Proto: https`, so AEM builds https links.
- **Names:** `/etc/hosts` gets a block between `# >>> aemctl domains` markers, with IPv4 and IPv6
  entries (avoids slow `.local` lookups on macOS); nothing else in the file changes. The names only
  work on this computer.

## Log analysis (Grafana + Loki)

One place to search the logs of every environment and instance:

```bash
./aemctl logging on        # first time: downloads the images (about 600 MB), then starts in seconds
./aemctl logging status    # state, URL and which environments are collected
./aemctl logging off       # stop (logs are kept)        ./aemctl logging delete   # remove containers and stored logs
./aemctl logging password  # Grafana admin password (only needed to change dashboards)
```

Or in AEM Local Lab: the **Log analysis** panel (turn on, stop, delete, open), and **Analyse logs** on each
environment card opens the dashboard filtered to that environment.

Open **<https://logs.local>** (with [local domains](#local-domains-envlocal-https) on; run `./aemctl domains sync`
once so the name is in `/etc/hosts`), or <http://localhost:3300>.

- **What is collected:** every `*.log` of author and publish (`error.log`, `request.log`, `access.log`,
  `audit.log`, `history.log`, custom loggers, ...) and the dispatcher output (Apache access and error
  lines), from all environments, also the ones created later.
- **Labels to filter on:** `env` (environment), `instance` (author / publish / dispatcher), `file`
  (`error.log`, ... or `stdout` for the dispatcher), `level` (ERROR, WARN, INFO, ... when the line has one).
  A stack trace stays with its error entry.
- **Dashboard "AEM logs"** (home page): filters for environment, instance, file and level, a search box
  (regular expression, any case), entries and errors over time, AEM responses by status, slow responses
  (over 1 s, from `request.log`) and the log lines. **Explore** for your own queries, for example:
  ```
  {env="dev", instance="publish", file="error.log"} |= "NullPointerException"
  sum by (env) (count_over_time({level="ERROR"} [5m]))
  ```
- **Kept 7 days** (older logs are deleted): `./aemctl logging on --retention 30d` to change it. Port:
  `--port 3301`.
- **How it runs:** three containers on network `aem-logging`: `aem-loki` (store, volume
  `aem-loki-data`), `aem-grafana` (UI, `127.0.0.1` only) and `aem-alloy` (collector). Alloy reads the
  log volumes read-only; it is recreated when environments are created or destroyed. To read the
  dispatcher output it has the Docker socket (read-only mount). Configs: `docker/logging/`.
- **Access:** anyone who opens Grafana on this computer can search the logs; changing dashboards needs
  the admin login. Grafana does not call home or download plugins.
- **Memory:** about 1 GB together. Logs are read from the start of each file the first time, so a
  big existing `error.log` takes a moment to appear.

## OpenFaaS (one for all environments)

One OpenFaaS gateway shared by every environment: OpenFaaS Community Edition on a small Kubernetes
(k3s) that runs in Docker ([k3d](https://k3d.io)). Nothing to install on the host; the tools (k3d,
helm, faas-cli) run in the `aem-faas-tools` image (`docker/faas/Dockerfile`). It uses about 1 GB of memory.

```bash
./aemctl faas up            # create/start it (first time: downloads images, a few minutes)
./aemctl faas status        # gateway, functions, deploy history
./aemctl faas password      # gateway user is admin
./aemctl faas deploy --repo https://github.com/org/functions.git --ref main --path functions
./aemctl faas logs <function> | remove <function>
./aemctl faas stop          # keeps the functions;  ./aemctl faas delete  removes everything
```

Or in the web UI: the **OpenFaaS** panel (install/start/stop, functions with logs and remove, deploy
from git with history, show password).

| From | Gateway URL |
|------|-------------|
| AEM (any environment) | `http://openfaas:31112/function/<name>` (the OpenFaaS node joins every environment's network as `openfaas`) |
| This computer | `http://127.0.0.1:8080` (UI at `/ui/`; `--port` to change), or `https://gateway.openfaas.local` with local domains on |

**Deploying functions** works like the dispatcher pipeline: **Fetch** one folder of a git repository
(branch, tag or commit) with a `stack.yml` → **Deploy** the functions → **Verify** they run. If they
do not start, the previous release is deployed again. The repository, branch and folder are saved,
and the history keeps the commit and result of each deploy. Private repositories use the same
[git credentials](#dispatcher-pipeline-deploy-from-git) as the dispatcher pipeline.

**Licence and images.** OpenFaaS Community Edition is licensed for personal use or a limited
commercial trial: read the [EULA](https://github.com/openfaas/faas/blob/master/EULA.md) before using it
at a company. CE also runs **only public images**: the `image:` of each function in `stack.yml` must be
pullable by anyone (for example built and published by your CI to a public ghcr.io or Docker Hub
repository). Deploys use those images as they are. `--build` (or *Build the images from source* in
the UI) builds them with `faas-cli build` and loads them into the cluster instead; CE refuses such
images, so this only works with a licensed OpenFaaS (Standard). A refused deploy says so clearly.

## AI assistants (MCP)

Any AI assistant that supports the [Model Context Protocol](https://modelcontextprotocol.io) can create
and manage environments: "create an AEM 6.5 LTS environment called qa with 2 GB heap", "why does
publish of dev not start?", "deploy the dispatcher config from branch develop to dev".

The server is `mcp/aemctl_mcp.py` (Python 3.6+, standard library only, stdio). It runs the same
`./aemctl` as the terminal and the web UI. Tools:

| Tool | What it does |
|---|---|
| `list_environments`, `environment_status`, `build_info` | environments, health, URLs, built versions |
| `create_environment` | name, AEM version (`sdk`, `6.5`, `lts`), memory, Forms, dispatcher, debug, ports, packages |
| `start_environment`, `restart_environment`, `stop_environment` | whole environment or one service |
| `environment_logs` | recent lines of author, publish or dispatcher, optional filter |
| `install_package`, `deploy_dispatcher`, `dispatcher_history`, `build_images` | packages, dispatcher config from git, images |
| `flush_dispatcher_cache` | clear an environment's dispatcher cache (all, or one path) |
| `destroy_environment` | needs `confirm_name` = the name (the assistant has to ask you first) |
| `get_job`, `list_jobs` | progress of long operations |
| `domains_status`, `logging_status` | local HTTPS names, log analysis |

Long operations (create, start, restart, build, install, dispatcher deploy, destroy) run as background
jobs: the tool answers at once with a job id and the assistant follows the job with `get_job`, so a
20-minute AEM start does not hit the client's time limit. Jobs keep running if the assistant
disconnects; their output is in `.build/mcp/jobs/`.

**Claude Code:** nothing to set up. `.mcp.json` registers the server for this project (Claude Code
asks once to allow it) and the skill `.claude/skills/aem-local-lab/` explains the workflows.

**Other clients:** add a stdio server with command `python3` and the absolute path of the script:

```json
{
  "mcpServers": {
    "aem-local-lab": {
      "command": "python3",
      "args": ["/path/to/aem-docker-project/mcp/aemctl_mcp.py"]
    }
  }
}
```

- **Claude Desktop:** *Settings > Developer > Edit config* (`claude_desktop_config.json`), the block above.
- **Cursor:** `.cursor/mcp.json` in the project or `~/.cursor/mcp.json`, the block above.
- **VS Code (Copilot agent mode):** `.vscode/mcp.json` with `{"servers": {"aem-local-lab": {"type": "stdio", "command": "python3", "args": [".../mcp/aemctl_mcp.py"]}}}`.
- **Codex CLI:** `codex mcp add aem-local-lab -- python3 /path/to/mcp/aemctl_mcp.py`.
- **Gemini CLI:** `mcpServers` in `~/.gemini/settings.json`, the block above.

Agents that read `AGENTS.md` (Codex, Copilot, Cursor, ...) find the workflow and rules there.

Safety: the server only runs `./aemctl` with checked arguments (names, versions, git URLs without
credentials, existing `.zip` files); it never runs sudo (local domains still need you in a terminal),
and destroy needs an explicit confirmation. Set `AEMCTL_MCP_CLI=./aemctl-docker` to run the CLI in a
container instead (see below).

## Running the CLI in a container (`./aemctl-docker`)

`./aemctl-docker` runs `./aemctl` inside a throwaway container (the same `aem-sdk-ui:local` image as
the web UI, built on first use), so the host only needs Docker; bash, jq, unzip etc. come from the
image. Every argument is passed through unchanged:

```bash
./aemctl-docker list
./aemctl-docker create myenv --memory 6g --packages ~/work/packages
./aemctl-docker logs myenv author -f
./aemctl-docker ui                      # the web UI works through it too
```

How it works: the Docker socket and this repo are mounted at the **same absolute path** as on the
host, so the bind-mount paths aemctl writes into `envs/*/` are valid for the Docker daemon. The
current directory and every existing path given as an argument (packages folder, package zip) are
mounted at the same path too. `AEMCTL_*`, `JDK_VERSION`, `OL_VERSION` and `AEM_ADMIN_*` variables
are passed through; `AEMCTL_DOCKER_REBUILD=1` rebuilds the image.

- **Linux:** host network (port checks see host ports) and your user id, same as running
  `./aemctl` directly.
- **macOS (Docker Desktop):** paths must be in a shared folder (`/Users`, `/Volumes`, `/private`,
  `/tmp` by default). The registry uses the mkdir lock, so `./aemctl` on the Mac and
  `./aemctl-docker` can be used side by side. Ports in use by Mac apps (not containers) are not
  seen; if a create fails with "port is already allocated", use `--base-port`.

## Ports

Each environment gets the **lowest free slot N**. A slot is free only if it is not in the registry and
none of its ports is listening on the host (`ss -ltn`, `lsof` on macOS) or published by any container.

| Service | Formula | Slot 0 | Slot 1 | Slot 2 |
|---|---|---|---|---|
| Author HTTP | 4502 + 100·N | 4502 | 4602 | 4702 |
| Publish HTTP | 4503 + 100·N | 4503 | 4603 | 4703 |
| Dispatcher HTTP | 8080 + 100·N | 8080 | 8180 | 8280 |
| Author debug (JDWP) | 5005 + 100·N | 5005 | 5105 | 5205 |
| Publish debug (JDWP) | 5006 + 100·N | 5006 | 5106 | 5206 |

`--base-port P` skips the slot logic and uses author = P with the same layout
(publish P+1, dispatcher P+3578, debug P+503 / P+504). Allocation is guarded by `flock`
(or a lock directory where `flock` is missing), so parallel `create`s never get the same slot.

Debugging: attach your IDE to `localhost:<debug port>` (remote JVM debug, socket attach).
Disable with `--no-debug`.

## Packages

Every `*.zip` in `packages/` (or the folder given with `--packages DIR`) is installed on **both**
Author and Publish:

1. The folder is mounted read-only at `/packages` in both containers.
2. On every container start, `start.sh` copies new or changed zips into `crx-quickstart/install/`;
   AEM's file installer installs them.
3. `create`/`start` read each package's `META-INF/vault/properties.xml` and check
   `/crx/packmgr/list.jsp`; any package not installed is reported by name.

**Order**: files are processed in alphabetical file-name order (`LC_ALL=C`). Prefix names to control it:
`01-core.zip`, `02-content.zip`, `10-config.zip`.

To add a package to a running environment without restarting:
`./aemctl install dev ./my-package.zip` (uploads and installs through Package Manager on both).

## AEM Forms add-on

| | |
|---|---|
| Source | `sdk/aem-forms-addon-*.far`, or the `.far` inside `sdk/aem-forms-addon-sdk-*.zip` (extracted to `.build/forms/`) |
| Selection | the add-on whose release id (last part, e.g. `-261000`) equals the SDK's (`aem-sdk-2026.10.29251.20261029T165345Z-261000`). If none matches, the **latest** add-on is used and a warning is printed — mismatched versions can fail at startup |
| Images | `aem-sdk-author:<sdk>-forms` / `aem-sdk-publish:<sdk>-forms`, built from the plain images' layers (target `forms` in `docker/aem/Dockerfile`) |
| Install | the `.far` is copied into `crx-quickstart/install/` **at image build time**, so it installs on the first start on both Author and Publish. `start.sh` copies `packages/` only **after** the Forms bundles are active, so your packages can depend on Forms |
| Native libraries | `docker/aem/forms-native.sh`: Adobe's list of 64-bit + 32-bit (`i686`) libraries (expat, fontconfig, freetype, glibc, libcurl, libICE, libicu, libSM, libuuid, libX11, libXau, libxcb, libXext, libXinerama, libXrandr, libXrender, nss-softokn-freebl, zlib) and the `libcurl.so` / `libcrypto.so` / `libssl.so` symlinks in `/usr/lib`. Source in `docs/REFERENCE_NOTES.md` |
| Readiness | `create`/`start` check `/system/console/bundles.json` on Author and Publish: every bundle whose symbolic name contains `forms` must be Active (or Fragment), and the add-on's forms-foundation bundle must exist. Bundles that are not active are listed by name |
| Without Forms | `./aemctl create <name> --no-forms` uses the plain images. `./aemctl build --no-forms` skips the Forms images. With no add-on in `sdk/`, the build continues without Forms and warns |

- `./aemctl list` shows a FORMS column; `./aemctl status` shows the add-on version.
- **ARM hosts** (Apple Silicon, aarch64): 32-bit `i686` libraries do not exist there. The add-on installs
  and its bundles start, but Forms native features (PDF/XFA rendering, Document of Record) need x86_64.
- The `aem-forms-addon-sdk-*.zip` also contains a separate Docker-based Document-of-Record
  microservices SDK (`forms-native-sdk`, `forms-java-sdk`); it is not used by this project.
- Forms adds memory use; keep `--memory 4g` per instance where possible.

## AEM 6.5 and AEM 6.5 LTS

`--aem 6.5` and `--aem lts` create the same Author + Publish + Dispatcher layout from an on-premise
quickstart instead of the SDK. Everything else (ports, packages, `start/stop/logs/install/destroy`,
web UI) works the same.

| | AEM 6.5 | AEM 6.5 LTS |
|---|---|---|
| Drop folder | `aem65/` | `aemlts/` |
| Java | Oracle JDK **11** | Oracle JDK **21** |
| Images | `aem-65-{author,publish}:<sp>[-forms]` | `aem-lts-{author,publish}:<sp>[-forms]` |

**What goes in the folder** (all from [Adobe Software Distribution](https://experience.adobe.com/#/downloads),
copied unchanged):

| File | Required | Detected by |
|---|---|---|
| quickstart jar (any name, e.g. `AEM_6.5_Quickstart.jar`) | yes | `*.jar`; several → highest version in the name |
| `license.properties` | yes | file name |
| service pack, e.g. `aem-service-pkg-6.5.23.0.zip` | no | package name `aem-service-pkg` in `META-INF/vault/properties.xml`; several → highest version |
| Forms add-on for Linux, e.g. `adobe-aemfd-linux-pkg-6.0.1360.zip` | no | package name `adobe-aemfd-linux-pkg` |

Other zips are ignored with a warning (project packages belong in `packages/`). The Forms add-on
declares the service pack it needs; the build warns if it differs from the one in the folder and skips
Forms if there is no service pack at all.

**Service pack and Forms are installed while the images are built**, unlike the SDK:

1. `docker build` unpacks the quickstart (`aem-65-unpacked:<sp>`, shared by Author and Publish).
2. For each run mode, a normal container `aem-65-bake-<author|publish>` runs `docker/aem/bake.sh`: it
   starts AEM with the run mode (`author,local` / `publish,local`), waits until all bundles are active,
   installs the service pack through Package Manager, waits until it and the bundles have settled,
   **restarts AEM** (bundles updated by a service pack often finish only after a restart), checks that
   every bundle is active, and stops AEM cleanly. The container is then committed as the image.
3. For the `-forms` images: the Forms native OS libraries are added, the add-on is installed the same way
   (including its sub-packages), Adobe's mandatory post-install steps are applied — `sun.util.calendar`
   in the Deserialization Firewall allowlist and the RSA/BouncyCastle `sling.bootdelegation` lines in
   `sling.properties` — AEM is restarted once more and committed.

AEM runs in a normal container (not inside `docker build`) so you can watch it:
`docker logs -f aem-65-bake-author`, or `docker exec aem-65-bake-author tail -f crx-quickstart/logs/error.log`.
If a step fails, the build stops, lists bundles that are not active and why (unresolved imports),
keeps the container, and copies AEM's logs to `.build/bake-logs/<container>/`.

The image tag is the service pack version (e.g. `aem-65-author:6.5.23.0`). The finished repository is
in the image; each environment copies it into its own volume on first start, so `create` takes
minutes instead of the service-pack install time. The build itself is slow (30–60 minutes per run mode
with Forms) and the images are large (several GB each).

```bash
cp ~/Downloads/AEM_6.5_Quickstart.jar ~/Downloads/license.properties \
   ~/Downloads/aem-service-pkg-6.5.23.0.zip ~/Downloads/adobe-aemfd-linux-pkg-6.0.1360.zip aem65/
cp ~/Downloads/jdk-11.0.*_linux-x64_bin.tar.gz jdk/
./aemctl build --aem 6.5          # optional: create builds on first use
./aemctl create site65 --aem 6.5
./aemctl create lts1 --aem lts --no-forms
```

Notes:
- **Dispatcher**: 6.5/LTS environments reuse the AEMaaCS dispatcher image and `dispatcher/src` config
  from the SDK build (it fronts the environment's Publish the same way). It needs `./aemctl build --aem sdk`
  to have run once; without it the environment is created without a dispatcher, with a warning.
- **Admin password**: `admin` / `admin`, as on a fresh 6.5 quickstart.
- **Run modes** are fixed when the repository is created, which is why Author and Publish are separate
  bakes. Sample content (We.Retail) is kept.
- **ARM hosts**: same limitation as the SDK for Forms native features; AEM 6.5 itself runs on Oracle
  JDK 11 for aarch64.
- **New service pack**: drop it in the folder (the old one may stay) and run `./aemctl build --aem 6.5`;
  new environments get the new tag, existing ones keep theirs.

## Dispatcher configuration

`dispatcher/src` holds a flexible-mode AEMaaCS dispatcher config (the SDK default, copied from the
SDK's dispatcher tools on the first build). Each environment mounts it read-only at `/mnt/dev/src`;
the container applies it the same way the SDK's `docker_run.sh` does, with `AEM_HOST=publish` and
`AEM_PORT=4503`, so it always fronts that environment's Publish.

- Replace it with your project's `dispatcher/src` (from your AEM project's `dispatcher` module), or use
  `./aemctl create <name> --dispatcher-src ../my-project/dispatcher/src` for one environment.
- `./aemctl build` validates `dispatcher/src` with the SDK's `validate.sh`
  (validator, `httpd -t` in the image, immutability check). Log: `.build/validate-dispatcher.log`.
- After editing the config: `./aemctl restart <name>` (or `docker restart aem-<name>-dispatcher`).
- Do not edit files marked "DO NOT EDIT" (immutable); the validator rejects changes to them.

### Dispatcher cache (flush)

The dispatcher caches pages in its docroot (`/mnt/var/www/html` in the container). To clear it, use
**Flush cache** on the environment card in the web UI, the `flush_dispatcher_cache` MCP tool, or:

```bash
./aemctl dispatcher flush myenv                          # delete the whole cache
./aemctl dispatcher flush myenv --path /content/site/en  # en.html, en.model.json, en/ ... only
```

A path removes that path, its folder and its selector/extension variants. The dispatcher must be
running; the cache refills from publish on the next requests.

### Dispatcher pipeline (deploy from git)

Like the Cloud Manager web tier config pipeline, per environment, from the CLI or from the
**Dispatcher config** button on each environment card in the web UI:

```bash
# first time: say where the config lives (saved for this environment)
./aemctl dispatcher deploy myenv --repo git@github.com:org/site.git --ref develop --path dispatcher/src
# later: the saved repo, branch and folder are reused
./aemctl dispatcher deploy myenv
./aemctl dispatcher deploy myenv --ref v1.4.0          # a tag or a commit works too
./aemctl dispatcher deploy myenv --validate-only       # check a branch without deploying it
./aemctl dispatcher history myenv
./aemctl dispatcher rollback myenv                     # previous deployed config
./aemctl dispatcher rollback myenv --to original       # the folder the env was created with
```

| Stage | What happens | On failure |
|---|---|---|
| 1 Fetch | shallow, sparse checkout of only that folder at that branch/tag/commit | nothing changes |
| 2 Validate | SDK `validate.sh`: validator, `httpd -t` in the dispatcher image, immutability check | nothing changes |
| 3 Deploy | the folder becomes release `envs/<name>/dispatcher/releases/<time>-<commit>`; the env's `DISPATCHER_SRC` points at it and only the dispatcher container is recreated | - |
| 4 Verify | the dispatcher must keep running and answer HTTP | previous config is put back automatically |
| 5 Record | result, commit, author and message in the history (`envs/registry.json`) | - |

- Author and Publish keep running; the dispatcher is down for a few seconds.
- If the environment is stopped, the release is *staged* and used on the next start.
- If Publish is still starting (AEM not answering on 4503 yet), the SDK dispatcher waits for it: the
  deploy is recorded as deployed but "not verified live".
- Releases are immutable folders, so rollback is instant; the last 5 are kept (`AEMCTL_DISPATCHER_KEEP`).
- Validation needs the SDK dispatcher tools from `./aemctl build --aem sdk` (6.5/LTS environments use them too).
- Repositories: `https://`, `ssh://`, `git@host:org/repo.git`; from the CLI also `file://` or a local folder.

**Private repositories.** The CLI uses your normal git setup (ssh-agent, credential helper). For the
web UI (and the CLI too), the simplest is the **Git credentials** button in the UI header: add a
repository, org or host, a user name and a read-only token. Tokens are saved in
`.secrets/git-credentials` (mode 600, git-ignored) and are never shown again; the UI can only list,
replace and remove them. Alternatives, when you start the UI:

```bash
ssh-add                                   # load your key in the agent first
./aemctl ui start --git-ssh               # forwards the ssh-agent; keys never leave the host
./aemctl ui start --git-credentials ~/.aemctl/git-credentials   # your own file, mounted read-only
```

With `--git-credentials FILE` that file replaces `.secrets/git-credentials` and the UI shows it
read-only.

The credentials file uses the git format, one URL per line, with no comments. A line can cover one
repository, an org/group, or a whole host. The most specific line wins, so stacks that deploy from
different repositories can use different tokens:

```
https://<user>:<token-A>@github.com/org-a/site-a.git
https://<user>:<token-B>@github.com/org-b
https://<user>:<token-C>@github.com
https://<user>:<token-D>@gitlab.example.com
```

Here `site-a` uses token A, every other repository under `org-b` uses token B, any other GitHub
repository uses token C, and GitLab uses token D. A trailing `.git` is optional. Use read-only tokens,
`chmod 600` the file and keep it out of the repo. After editing it, run
`./aemctl ui restart --git-credentials FILE` (a single-file mount may not see an editor's new copy).

With SSH, every stack uses the keys loaded in your agent. One key with read access to all the
repositories works. Separate GitHub deploy keys (one per repository) do not, because GitHub accepts
the first key offered and then refuses the repository; use HTTPS tokens for that case.
With `--git-ssh`, `~/.ssh/known_hosts` is used and unknown hosts are trusted on first use
(stored in `.build/ssh_known_hosts`). For `./aemctl-docker`, set `AEMCTL_GIT_SSH=1` or
`AEMCTL_GIT_CREDENTIALS=FILE`. The UI has no login: while it holds git credentials, anyone who can
reach it can fetch from those repositories, so keep it on `127.0.0.1` and prefer a read-only deploy key.

## Troubleshooting

- **Out of memory / container exits with 137**: lower the heap with `--memory 2g`, or run fewer
  environments. Docker Desktop: raise the memory limit in Settings → Resources.
- **Slow first start**: the first start of a new repository takes 3–10 minutes (indexing, package
  install). Later starts are faster. Watch with `./aemctl logs <name> author -f`. Raise
  `AEMCTL_TIMEOUT` on slow hosts.
- **SELinux denials** (`Permission denied` reading `/packages` or `/mnt/dev/src`): mounts use `:z`
  (shared label). Check `ausearch -m avc -ts recent`. Folders on NFS/CIFS cannot be relabelled; copy
  them to a local disk.
- **Podman**: Oracle Linux 8 ships Podman, not Docker. `setup-host.sh` installs Docker CE (it removes
  `podman-docker`/`buildah`/`runc` that conflict with `containerd.io`). To try Podman instead:
  `AEMCTL_RUNTIME=podman ./aemctl ...` — needs `podman compose`; not tested.
- **Port already in use**: `aemctl` skips busy slots automatically; `./aemctl list` shows what is used.
- **Packages reported as not installed**: check `error.log` (`./aemctl logs <name> author`) and
  `http://localhost:<author>/crx/packmgr`. Packages for AEM 6.5 do not work on the Cloud SDK.
- **Dispatcher returns 404**: the default filters only allow typical site paths (`/content/...`, clientlibs).
  Add allow rules in `dispatcher/src/conf.dispatcher.d/filters/filters.any`.
- **Stale lock**: if a run was killed, `envs/.registry.lock(.d)` is cleaned automatically.

## Upgrading to a newer SDK

1. Drop the new `aem-sdk-*.zip` in `sdk/` (old ones may stay), plus the matching Forms add-on if you use Forms.
2. `./aemctl build` → new images tagged with the new version (e.g. `aem-sdk-author:2026.11.30000`).
3. New environments use the new version. Existing environments keep the version they were created
   with (see `./aemctl list`). AEM SDK repositories cannot be upgraded in place; to move an
   environment: `./aemctl destroy <name> && ./aemctl create <name>`.
4. If you use your own dispatcher config, refresh its immutable files from the new SDK's
   `dispatcher-tools/src` when `validate.sh` reports immutability errors.
5. Remove old images when no environment uses them: `docker image rm aem-sdk-author:<old> ...`.

## Repository layout

```
aemctl                       CLI
aemctl-docker                the same CLI, run inside a container
docker/base/Dockerfile       Oracle Linux + Oracle JDK (11 or 21) + tools, user aem
docker/aem/Dockerfile        SDK author/publish image (run mode build arg)
docker/aem/Dockerfile.classic AEM 6.5 / LTS unpack + Forms native libraries layers
docker/aem/bake.sh           installs service pack / Forms in a container; committed as the 6.5/LTS image
docker/aem/start.sh          container entrypoint (packages, Forms ordering, JVM/debug options)
docker/aem/forms-native.sh   native OS libraries for the AEM Forms add-on
docker/dispatcher/Dockerfile SDK dispatcher image + SDK helper scripts
docker/ui/                   AEM Local Lab web UI: Dockerfile, server.py, auth.py (Google sign-in), gitcreds.py, index.html
                             (Python standard library only)
dispatcher/src/              default dispatcher config (flexible mode)
templates/docker-compose.yml.tmpl
scripts/setup-host.sh        host prerequisites for Oracle Linux 8+
scripts/lib/*.sh             common, ports, registry, sdk/build, classic (6.5/LTS), health checks,
                             dispatcher (config pipeline from git)
tests/*.bats                 unit tests (bats tests/)
tests/test_ui_server.py      web UI sign-in and git credentials tests (python3 -m unittest)
docker/faas/Dockerfile       aem-faas-tools: k3d, helm, faas-cli (OpenFaaS)
docker/logging/              Loki, Alloy and Grafana configs, the "AEM logs" dashboard
scripts/lib/logging.sh       log analysis: Grafana + Loki + Alloy
mcp/aemctl_mcp.py            MCP server for AI assistants (.mcp.json, .claude/skills/aem-local-lab/, AGENTS.md)
scripts/lib/domains.sh       local domains: Traefik routes, local CA / HTTPS, /etc/hosts block
scripts/lib/faas.sh          shared OpenFaaS: cluster, install, deploy from git
scripts/git-credential-file  read-only git credential helper (per repository, org or host)
.secrets/                    git credentials and sign-in config (created on use, git-ignored)
sdk/  packages/  jdk/        drop folders: SDK zip + Forms add-on, packages, Oracle JDK (git-ignored)
aem65/  aemlts/              drop folders: 6.5 / LTS quickstart, license, service pack, Forms (git-ignored)
envs/                        generated per environment (git-ignored)
docs/REFERENCE_NOTES.md      notes on the earlier aem-docker repo
```

## Development

```bash
shellcheck -x aemctl scripts/*.sh scripts/lib/*.sh docker/aem/start.sh docker/aem/bake.sh
bats tests/
python3 -m unittest discover -s tests -p 'test_*.py'
```

Adobe and Oracle binaries are licensed: `.gitignore` keeps SDK zips, jars, `.far` files, JDK files,
`license.properties`, packages and `envs/` out of git.

## License

The code of this project is released under the [MIT License](LICENSE).

It does not cover third-party material, which stays under its owners' terms:

- `dispatcher/src`: the default dispatcher configuration, copied from Adobe's AEM SDK.
- AEM, AEM Forms and JDK files: not included; you need your own licensed copies from Adobe and Oracle.
- Software downloaded when images are built or services are started (Traefik, Grafana, Loki, Alloy, OpenFaaS, ...).

This is an independent project, not affiliated with or endorsed by Adobe or Oracle.
