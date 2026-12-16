---
name: aem-local-lab
description: Create, start, stop, inspect and destroy local AEM environments (AEM as a Cloud Service SDK, AEM 6.5, AEM 6.5 LTS) of AEM Local Lab with ./aemctl or its MCP tools; check readiness and URLs, read logs, install packages, deploy dispatcher config from git. Use when the user asks for a local AEM instance/environment/stack, its status, logs, ports or URLs, or to deploy to it.
---

# AEM Local Lab

Each environment = AEM **author** + **publish** + (usually) a **dispatcher**, in Docker, with its own
network, volumes and ports. Everything goes through `./aemctl` in the repository root (the web UI
and the MCP server use the same CLI).

## How to act

- **MCP tools available** (server `aem-local-lab`): prefer them. `list_environments` first.
- **Otherwise** run `./aemctl` from the repo root with the shell. `--json` outputs:
  `./aemctl list --json`, `./aemctl status <name> --json`, `./aemctl info --json`,
  `./aemctl domains status --json`, `./aemctl logging status --json`.

## Create an environment

1. Pick a name: lowercase letters, digits, dashes (e.g. `dev`, `feature-x`). Check it is free.
2. AEM version: `sdk` (Cloud Service SDK, default), `6.5` or `lts`. `build_info` / `./aemctl info --json`
   shows what is built; a missing build is done automatically on first create (needs the files in
   `sdk/`, `aem65/` or `aemlts/` + the JDK in `jdk/`; they cannot be downloaded for the user).
3. Create:
   - MCP: `create_environment {name, aem, memory?, forms?, dispatcher?}` → `job_id`; poll `get_job`
     every 30-60 s until `done` or `failed` (5-20 minutes; longer when images are built).
   - Shell: `./aemctl create <name> --aem sdk [--memory 4g] [--no-forms] [--no-dispatcher]`. It blocks
     until ready (up to 30 min); run it in the background and check `./aemctl status <name>`.
4. Report the URLs from `environment_status` / `./aemctl status <name>` (login admin/admin).
   With local domains on: `https://author.<name>.local`, `https://publish.<name>.local`,
   `https://<name>.local`. New names need `./aemctl domains sync` once (asks for sudo: the user
   runs it, you cannot).

Memory: about 8 GB per environment at `--memory 4g` (two JVMs). Suggest `--memory 2g` on small machines.

## Other tasks

| Task | MCP tool | CLI |
|---|---|---|
| State, readiness, URLs | `environment_status` | `./aemctl status <name>` |
| Start / restart (waits until ready) | `start_environment`, `restart_environment` (job) | `./aemctl start <name> [author\|publish\|dispatcher]` |
| Stop (content kept) | `stop_environment` | `./aemctl stop <name> [service]` |
| Logs | `environment_logs {name, service, tail, grep}` | `./aemctl logs <name> author --tail 300` |
| Install a package | `install_package {name, package}` (job) | `./aemctl install <name> <file.zip>` |
| Dispatcher config from git | `deploy_dispatcher {name, repo, ref, path}` (job) | `./aemctl dispatcher deploy <name> --repo URL --ref main --path dispatcher/src` |
| Flush the dispatcher cache | `flush_dispatcher_cache {name, path?}` | `./aemctl dispatcher flush <name> [--path /content/site/en]` |
| Logs of all environments in Grafana | `logging_status` | `./aemctl logging on`, then https://logs.local |
| Delete | `destroy_environment` (job) | `./aemctl destroy <name> [--keep-data]` |

## Rules

- **Destroy only after the user confirmed** that environment by name in this conversation; without
  `--keep-data` / `keep_data` its content is gone. Pass `confirm_name` = name.
- Do not run commands that need sudo (`domains on|sync|trust`); tell the user the command.
- A failed job: read the end of its output (`get_job` with a larger `tail`, or the service logs)
  and explain the cause before retrying. Common causes: no SDK zip / JDK file, ports in use, not
  enough Docker memory.
- One long job per environment at a time.
