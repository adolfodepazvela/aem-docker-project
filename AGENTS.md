# AGENTS.md

This repository is **AEM Local Lab**: local AEM environments (AEM as a Cloud Service SDK, AEM 6.5,
AEM 6.5 LTS) in Docker, driven by one CLI, `./aemctl`. See README.md for everything.

## Using it (creating and managing AEM environments)

- An MCP server is included: `python3 mcp/aemctl_mcp.py` (stdio; configured for Claude Code in
  `.mcp.json`; setup for other clients in README "AI assistants (MCP)"). Prefer its tools.
- Without MCP: run `./aemctl` from the repo root. `./aemctl help` lists the commands; machine-readable
  output: `./aemctl list --json`, `./aemctl status <name> --json`.
- Workflow and rules: `.claude/skills/aem-local-lab/SKILL.md` (create, status, logs, packages,
  dispatcher deploys, dispatcher cache flush). In short: creating/starting AEM takes 5-20 minutes;
  destroy only after the user confirmed the environment by name; never run the sudo commands (`domains on|sync|trust`) yourself.

## Changing the code

- Bash 3.2 compatible shell (macOS) in `aemctl` and `scripts/lib/*.sh`; Python standard library only
  in `docker/ui/` and `mcp/`; no new dependencies.
- Checks before committing: `bats tests/`, `python3 -m unittest discover -s tests -p 'test_*.py'`,
  `shellcheck -x -S warning aemctl aemctl-docker scripts/lib/*.sh`.
- Never commit `.secrets/`, `envs/`, `.build/` or AEM/JDK binaries.
