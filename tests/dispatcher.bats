#!/usr/bin/env bats
# Dispatcher config pipeline: input checks, git fetch of one folder, releases, history.
# No Docker needed (validate/deploy/verify run against containers and are not covered here).
#   bats tests/

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)"
  export AEMCTL_ROOT="$ROOT"
  export AEMCTL_ENVS_DIR="$BATS_TEST_TMPDIR/envs"
  export AEMCTL_BUILD_DIR="$BATS_TEST_TMPDIR/build"
  export AEMCTL_NO_CONTAINER_PORTS=1 AEMCTL_LISTEN_CMD=true
  unset DOCKER
  # shellcheck source=/dev/null
  . "$ROOT/scripts/lib/common.sh"
  . "$ROOT/scripts/lib/ports.sh"
  . "$ROOT/scripts/lib/registry.sh"
  . "$ROOT/scripts/lib/dispatcher.sh"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=Tester GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=Tester GIT_COMMITTER_EMAIL=t@example.invalid
}

# make_repo DIR: git repo with a dispatcher config in dispatcher/src and other files around it.
make_repo() {
  local r="$1"
  mkdir -p "$r/dispatcher/src/conf.dispatcher.d" "$r/dispatcher/src/conf.d/available_vhosts" \
           "$r/dispatcher/src/conf.d/enabled_vhosts" "$r/core/src"
  echo '$include "farms"' > "$r/dispatcher/src/conf.dispatcher.d/dispatcher.any"
  echo '<VirtualHost *:80></VirtualHost>' > "$r/dispatcher/src/conf.d/available_vhosts/site.vhost"
  ln -s ../available_vhosts/site.vhost "$r/dispatcher/src/conf.d/enabled_vhosts/site.vhost"
  echo 'class X {}' > "$r/core/src/X.java"
  git -C "$r" init -q -b main
  git -C "$r" add -A
  git -C "$r" commit -q -m "First dispatcher config"
}

# --- input checks -------------------------------------------------------------------

@test "cache flush paths are checked" {
  disp_valid_flush_path /
  disp_valid_flush_path /content/site/en
  disp_valid_flush_path /etc.clientlibs/site
  run disp_valid_flush_path content/site; [ "$status" -ne 0 ]
  run disp_valid_flush_path /content/../etc; [ "$status" -ne 0 ]
  run disp_valid_flush_path /content/./x; [ "$status" -ne 0 ]
  run disp_valid_flush_path /content//x; [ "$status" -ne 0 ]
  run disp_valid_flush_path '/a b'; [ "$status" -ne 0 ]
  run disp_valid_flush_path '/x;rm'; [ "$status" -ne 0 ]
}

@test "repository URLs are checked" {
  disp_valid_repo https://github.com/org/site.git
  disp_valid_repo ssh://git@github.com:22/org/site.git
  disp_valid_repo git@github.com:org/site.git
  disp_valid_repo file:///tmp/x
  disp_valid_repo "$BATS_TEST_TMPDIR"
  ! disp_valid_repo ""
  ! disp_valid_repo "--upload-pack=touch /tmp/x"
  ! disp_valid_repo "ext::sh -c touch% /tmp/x"
  ! disp_valid_repo "http://github.com/org/site.git"
  ! disp_valid_repo "https://github.com/org/site.git x"
  ! disp_valid_repo /does/not/exist
  # the web UI does not allow local repositories
  ! disp_valid_repo file:///tmp/x 0
  ! disp_valid_repo "$BATS_TEST_TMPDIR" 0
}

@test "branch, tag and commit names are checked" {
  disp_valid_ref main
  disp_valid_ref release/2026.12
  disp_valid_ref v1.2.3
  disp_valid_ref 0123456789abcdef0123456789abcdef01234567
  ! disp_valid_ref ""
  ! disp_valid_ref -main
  ! disp_valid_ref "a..b"
  ! disp_valid_ref "feature/"
  ! disp_valid_ref "/main"
  ! disp_valid_ref "a b"
  ! disp_valid_ref 'main;rm'
}

@test "dispatcher folder must stay inside the repository" {
  disp_valid_path dispatcher/src
  disp_valid_path .
  disp_valid_path my-site.dispatcher/src
  ! disp_valid_path ""
  ! disp_valid_path /etc
  ! disp_valid_path ../x
  ! disp_valid_path dispatcher/../../x
  ! disp_valid_path .git
  ! disp_valid_path -x
  [ "$(disp_norm_path ./dispatcher/src/)" = dispatcher/src ]
  [ "$(disp_norm_path ./)" = . ]
}

# --- fetch ------------------------------------------------------------------------------

@test "fetch copies only the dispatcher folder, keeps symlinks, records the commit" {
  make_repo "$BATS_TEST_TMPDIR/repo"
  disp_fetch "$BATS_TEST_TMPDIR/repo" main dispatcher/src "$BATS_TEST_TMPDIR/rel"
  local d="$BATS_TEST_TMPDIR/rel/$DISP_RELEASE"
  [[ "$DISP_RELEASE" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{10}$ ]]
  [ -f "$d/conf.dispatcher.d/dispatcher.any" ]
  [ -L "$d/conf.d/enabled_vhosts/site.vhost" ]
  [ ! -e "$d/core" ] && [ ! -e "$d/dispatcher" ] && [ ! -e "$d/.git" ]
  [ "$DISP_COMMIT" = "$(git -C "$BATS_TEST_TMPDIR/repo" rev-parse HEAD)" ]
  [ "$DISP_SUBJECT" = "First dispatcher config" ]
  [ "$DISP_AUTHOR" = Tester ]
  # no work folders left behind
  [ "$(ls -A "$BATS_TEST_TMPDIR/rel")" = "$DISP_RELEASE" ]
}

@test "fetch by tag and by older commit" {
  local r="$BATS_TEST_TMPDIR/repo"
  make_repo "$r"
  first="$(git -C "$r" rev-parse HEAD)"
  git -C "$r" tag v1
  echo '# changed' >> "$r/dispatcher/src/conf.dispatcher.d/dispatcher.any"
  git -C "$r" commit -qam "Second"
  disp_fetch "file://$r" v1 dispatcher/src "$BATS_TEST_TMPDIR/rel"
  [ "$DISP_COMMIT" = "$first" ]
  disp_fetch "file://$r" main dispatcher/src "$BATS_TEST_TMPDIR/rel"
  [ "$DISP_SUBJECT" = Second ]
  grep -q changed "$BATS_TEST_TMPDIR/rel/$DISP_RELEASE/conf.dispatcher.d/dispatcher.any"
  disp_fetch "file://$r" "$first" dispatcher/src "$BATS_TEST_TMPDIR/rel"
  [ "$DISP_COMMIT" = "$first" ]
  [ "$(disp_releases "$BATS_TEST_TMPDIR/rel" | wc -l | tr -d ' ')" = 3 ]
}

@test "fetch fails cleanly for a missing branch, folder or dispatcher config" {
  local r="$BATS_TEST_TMPDIR/repo"
  make_repo "$r"
  run disp_fetch "$r" nope dispatcher/src "$BATS_TEST_TMPDIR/rel"
  [ "$status" -ne 0 ]
  [[ "$output" == *"git fetch failed"* ]]
  run disp_fetch "$r" main missing/src "$BATS_TEST_TMPDIR/rel"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not exist"* ]]
  run disp_fetch "$r" main core/src "$BATS_TEST_TMPDIR/rel"
  [ "$status" -ne 0 ]
  [[ "$output" == *"No conf.dispatcher.d/dispatcher.any"* ]]
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/rel")" ]
}

@test "a folder that is a symlink out of the repository is refused" {
  local r="$BATS_TEST_TMPDIR/repo" outside="$BATS_TEST_TMPDIR/outside"
  make_repo "$r"
  mkdir -p "$outside/conf.dispatcher.d"; touch "$outside/conf.dispatcher.d/dispatcher.any"
  ln -s "$outside" "$r/evil"
  git -C "$r" add evil; git -C "$r" commit -qm evil
  run disp_fetch "$r" main evil "$BATS_TEST_TMPDIR/rel"
  [ "$status" -ne 0 ]
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/rel")" ]
}

@test "prune keeps the newest releases and the ones asked for" {
  local d="$BATS_TEST_TMPDIR/rel" i
  for i in 1 2 3 4 5 6 7; do mkdir -p "$d/2026120${i}T100000Z-abcdef012$i"; done
  mkdir -p "$d/not-a-release"
  disp_prune "$d" 3 20261201T100000Z-abcdef0121
  [ "$(disp_releases "$d" | tr '\n' ' ')" = "20261207T100000Z-abcdef0127 20261206T100000Z-abcdef0126 20261205T100000Z-abcdef0125 20261201T100000Z-abcdef0121 " ]
  [ -d "$d/not-a-release" ]
}

# --- history ---------------------------------------------------------------------------

@test "history entries are recorded newest first and capped" {
  registry_allocate e1 2026.10.1 >/dev/null
  DISP_REPO=git@github.com:org/site.git DISP_REF=main DISP_PATH=dispatcher/src
  DISP_COMMIT=abc DISP_SUBJECT="one" disp_record e1 deploy deployed 20261201T100000Z-abc0000001
  DISP_COMMIT=def DISP_SUBJECT="two" disp_record e1 deploy validation-failed "" "validation failed"
  [ "$(registry_get e1 '.dispatcher_deploy.history[0].subject')" = two ]
  [ "$(registry_get e1 '.dispatcher_deploy.history[1].status')" = deployed ]
  for i in $(seq 1 35); do DISP_SUBJECT="n$i" disp_record e1 deploy deployed ""; done
  [ "$(registry_get e1 '.dispatcher_deploy.history | length')" = "$DISP_HISTORY_MAX" ]
  [ "$(registry_get e1 '.dispatcher_deploy.history[0].subject')" = n35 ]
}

@test "aemctl dispatcher history shows the saved source and marks pruned releases" {
  registry_allocate e2 2026.10.1 >/dev/null
  mkdir -p "$AEMCTL_ENVS_DIR/e2/dispatcher/releases/20261202T100000Z-bbbbbbbbbb"
  touch "$AEMCTL_ENVS_DIR/e2/docker-compose.yml"
  printf 'ENV_NAME=e2\nDISPATCHER_ENABLED=true\nDISPATCHER_SRC=%s\n' \
    "$AEMCTL_ENVS_DIR/e2/dispatcher/releases/20261202T100000Z-bbbbbbbbbb" > "$AEMCTL_ENVS_DIR/e2/.env"
  disp_cfg_update e2 '.repo = "git@github.com:org/site.git" | .ref = "main" | .path = "dispatcher/src" | .active = "20261202T100000Z-bbbbbbbbbb"'
  DISP_SUBJECT=old disp_record e2 deploy deployed 20261201T100000Z-aaaaaaaaaa
  DISP_SUBJECT=new disp_record e2 deploy deployed 20261202T100000Z-bbbbbbbbbb
  run "$ROOT/aemctl" dispatcher history e2 --json
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .active)" = 20261202T100000Z-bbbbbbbbbb ]
  [ "$(echo "$output" | jq -r '.history[0].available')" = true ]
  [ "$(echo "$output" | jq -r '.history[1].available')" = false ]
  run "$ROOT/aemctl" dispatcher history e2
  [ "$status" -eq 0 ]
  [[ "$output" == *"git@github.com:org/site.git @ main, folder dispatcher/src"* ]]
  [[ "$output" == *"old  (pruned)"* ]]
}

@test "deploy without a saved repository asks for --repo" {
  mkdir -p "$AEMCTL_ENVS_DIR/e3"; touch "$AEMCTL_ENVS_DIR/e3/docker-compose.yml"
  printf 'ENV_NAME=e3\nDISPATCHER_ENABLED=true\n' > "$AEMCTL_ENVS_DIR/e3/.env"
  echo '{"envs":{"e3":{"slot":0}}}' > "$AEMCTL_ENVS_DIR/registry.json"
  DOCKER=true run "$ROOT/aemctl" dispatcher deploy e3
  [ "$status" -ne 0 ]
  [[ "$output" == *"Pass --repo URL"* ]]
  DOCKER=true run "$ROOT/aemctl" dispatcher deploy e3 --repo "ext::sh -c x"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Invalid repository"* ]]
}

@test "environments without a dispatcher are refused" {
  mkdir -p "$AEMCTL_ENVS_DIR/e4"; touch "$AEMCTL_ENVS_DIR/e4/docker-compose.yml"
  printf 'ENV_NAME=e4\nDISPATCHER_ENABLED=false\n' > "$AEMCTL_ENVS_DIR/e4/.env"
  run "$ROOT/aemctl" dispatcher deploy e4 --repo git@github.com:o/r.git
  [ "$status" -ne 0 ]
  [[ "$output" == *"has no dispatcher"* ]]
}

@test "git credentials match per repository, then per org, then per host" {
  local f="$BATS_TEST_TMPDIR/creds"
  printf '%s\n' https://u:TA@github.com/org-a/site-a.git https://u:TB@github.com/org-b \
    https://u:TC@github.com https://u:TE@git.example.com/grp/proj > "$f"
  export AEMCTL_GIT_CREDENTIALS="$f"
  fill() { printf 'url=%s\n\n' "$1" | _disp_git credential fill 2>/dev/null </dev/stdin | sed -n 's/^password=//p'; }
  [ "$(fill https://github.com/org-a/site-a.git </dev/null)" = TA ]
  [ "$(fill https://github.com/org-a/site-a </dev/null)" = TA ]
  [ "$(fill https://github.com/org-b/other.git </dev/null)" = TB ]
  [ "$(fill https://github.com/org-a/other.git </dev/null)" = TC ]
  # No host-wide line for git.example.com: another repo there gets nothing (git would prompt / fail).
  [ -z "$(GIT_TERMINAL_PROMPT=0 fill https://git.example.com/grp/x.git </dev/null)" ]
  # The helper never writes to the file.
  printf 'protocol=https\nhost=new.example.com\nusername=a\npassword=b\n\n' |
    _disp_git credential approve
  ! grep -q new.example.com "$f"
}
