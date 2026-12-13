#!/usr/bin/env bats
# OpenFaaS commands: input checks and status without a cluster. No Docker needed.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)"
  export AEMCTL_ROOT="$ROOT"
  export AEMCTL_ENVS_DIR="$BATS_TEST_TMPDIR/envs"
  export AEMCTL_BUILD_DIR="$BATS_TEST_TMPDIR/build"
  export AEMCTL_NO_CONTAINER_PORTS=1 AEMCTL_LISTEN_CMD=true
  # A docker stub: no containers, no images, nothing running.
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/docker"
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  export DOCKER="$BATS_TEST_TMPDIR/bin/docker"
}

@test "faas deploy without a repository asks for one" {
  run "$ROOT/aemctl" faas deploy
  [ "$status" -ne 0 ]
  [[ "$output" == *"--repo URL"* ]]
}

@test "faas deploy checks its inputs before doing anything" {
  run "$ROOT/aemctl" faas deploy --repo "ext::sh -c id" --ref main
  [ "$status" -ne 0 ]; [[ "$output" == *"Invalid repository"* ]]
  run "$ROOT/aemctl" faas deploy --repo https://github.com/o/r.git --ref "--upload-pack=x"
  [ "$status" -ne 0 ]; [[ "$output" == *"Invalid branch"* ]]
  run "$ROOT/aemctl" faas deploy --repo https://github.com/o/r.git --path ../x
  [ "$status" -ne 0 ]; [[ "$output" == *"Invalid folder"* ]]
  run "$ROOT/aemctl" faas deploy --repo https://github.com/o/r.git --file "../stack.yml"
  [ "$status" -ne 0 ]; [[ "$output" == *"--file"* ]]
}

@test "function names are checked for logs and remove" {
  run "$ROOT/aemctl" faas logs "Bad_Name"
  [ "$status" -ne 0 ]; [[ "$output" == *"Usage"* ]]
  run "$ROOT/aemctl" faas remove "x;rm"
  [ "$status" -ne 0 ]; [[ "$output" == *"Usage"* ]]
}

@test "status without a cluster says it is not installed" {
  run "$ROOT/aemctl" faas status --json
  [ "$status" -eq 0 ]
  [ "$(jq -r .state <<<"$output")" = missing ]
  [ "$(jq -r .aem_url <<<"$output")" = "http://openfaas:31112" ]
  [ "$(jq -r '.functions | length' <<<"$output")" = 0 ]
}
