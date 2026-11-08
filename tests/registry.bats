#!/usr/bin/env bats
# Unit tests for port allocation, registry and SDK selection. No Docker needed.
#   bats tests/

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)"
  export AEMCTL_ROOT="$ROOT"
  export AEMCTL_ENVS_DIR="$BATS_TEST_TMPDIR/envs"
  export AEMCTL_BUILD_DIR="$BATS_TEST_TMPDIR/build"
  export AEMCTL_SDK_DIR="$BATS_TEST_TMPDIR/sdk"
  export AEMCTL_NO_CONTAINER_PORTS=1      # do not look at real containers
  export AEMCTL_LISTEN_CMD="true"         # pretend nothing listens, unless a test says otherwise
  unset DOCKER
  # shellcheck source=/dev/null
  . "$ROOT/scripts/lib/common.sh"
  . "$ROOT/scripts/lib/ports.sh"
  . "$ROOT/scripts/lib/registry.sh"
  . "$ROOT/scripts/lib/sdk.sh"
  . "$ROOT/scripts/lib/classic.sh"
  export AEMCTL_AEM65_DIR="$BATS_TEST_TMPDIR/aem65"
  AEM65_DIR="$AEMCTL_AEM65_DIR"
}

teardown() {
  if [ -n "${LISTENER_PID:-}" ]; then kill "$LISTENER_PID" 2>/dev/null || true; wait "$LISTENER_PID" 2>/dev/null || true; fi
}

alloc_slot() { registry_allocate "$1" 2026.10.1 "${2:-}" | awk '{print $1}'; }

# --- port formula -------------------------------------------------------------

@test "slot ports follow the 100*N formula" {
  [ "$(slot_ports 0)" = "4502 4503 8080 5005 5006" ]
  [ "$(slot_ports 1)" = "4602 4603 8180 5105 5106" ]
  [ "$(slot_ports 3)" = "4802 4803 8380 5305 5306" ]
}

@test "base port keeps the same layout" {
  [ "$(base_port_ports 14502)" = "14502 14503 18080 15005 15006" ]
}

# --- allocation -----------------------------------------------------------------

@test "first environments get slots 0 and 1" {
  [ "$(alloc_slot a)" = 0 ]
  [ "$(alloc_slot b)" = 1 ]
  [ "$(registry_get a .ports.author)" = 4502 ]
  [ "$(registry_get b .ports.dispatcher)" = 8180 ]
  [ "$(registry_get b .sdk_version)" = 2026.10.1 ]
}

@test "slot is reused after destroy (registry_free)" {
  alloc_slot a; alloc_slot b; alloc_slot c
  registry_free b
  ! registry_has b
  [ "$(alloc_slot d)" = 1 ]
  [ "$(alloc_slot e)" = 3 ]
}

@test "duplicate name is rejected with exit 3 and registry unchanged" {
  alloc_slot a
  before="$(cat "$REGISTRY_FILE")"
  run registry_allocate a 2026.10.1
  [ "$status" -eq 3 ]
  [ "$before" = "$(cat "$REGISTRY_FILE")" ]
}

@test "slot is skipped when one of its ports is listening (simulated)" {
  export AEMCTL_LISTEN_CMD="printf '22\n5006\n'"   # slot 0's publish debug port
  [ "$(alloc_slot a)" = 1 ]
}

@test "slot is skipped when a real process listens on its port" {
  command -v python3 >/dev/null || skip "python3 not available"
  unset AEMCTL_LISTEN_CMD
  if used_host_ports | grep -qx 4502; then skip "port 4502 already busy on this host"; fi
  python3 -c 'import socket,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", 4502)); s.listen(1); time.sleep(60)' &
  LISTENER_PID=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do used_host_ports | grep -qx 4502 && break; sleep 0.3; done
  used_host_ports | grep -qx 4502
  slot="$(alloc_slot a)"
  [ "$slot" != 0 ]
}

@test "--base-port is used as given and conflicts are refused" {
  run registry_allocate a 2026.10.1 14502
  [ "$status" -eq 0 ]
  [ "$output" = "custom 14502 14503 18080 15005 15006" ]
  [ "$(registry_get a .slot)" = null ]
  # Overlaps a's ports (14503 = new author port + 1 ... same set)
  run registry_allocate b 2026.10.1 14502
  [ "$status" -eq 4 ]
  # A normal env still gets slot 0
  [ "$(alloc_slot c)" = 0 ]
}

@test "slot allocation skips ports owned by a custom base-port env" {
  registry_allocate custom 2026.10.1 4602 >/dev/null   # occupies slot 1's ports
  [ "$(alloc_slot a)" = 0 ]
  [ "$(alloc_slot b)" = 2 ]
}

_parallel() {
  local i
  for i in 1 2 3 4 5 6; do
    ( registry_allocate "p$i" 2026.10.1 > "$BATS_TEST_TMPDIR/out.$i" ) &
  done
  wait
  [ "$(jq '.envs | length' "$REGISTRY_FILE")" -eq 6 ]
  # all slots distinct and = 0..5
  [ "$(cat "$BATS_TEST_TMPDIR"/out.* | awk '{print $1}' | sort -n | tr '\n' ' ')" = "0 1 2 3 4 5 " ]
}

@test "parallel creates get distinct slots (default lock)" {
  _parallel
}

@test "parallel creates get distinct slots (mkdir lock fallback)" {
  export AEMCTL_FORCE_MKDIR_LOCK=1
  _parallel
  [ ! -d "$AEMCTL_ENVS_DIR/.registry.lock.d" ]
}

@test "stale mkdir lock from a dead process is recovered" {
  export AEMCTL_FORCE_MKDIR_LOCK=1
  mkdir -p "$AEMCTL_ENVS_DIR/.registry.lock.d"
  echo 999999 > "$AEMCTL_ENVS_DIR/.registry.lock.d/pid"
  [ "$(alloc_slot a)" = 0 ]
}

# --- names -----------------------------------------------------------------------

@test "environment names are validated" {
  valid_name test1
  valid_name my-env-2
  ! valid_name ""
  ! valid_name Test
  ! valid_name "a_b"
  ! valid_name "-x"
  ! valid_name "a b"
  ! valid_name "a.b"
}

# --- SDK selection ------------------------------------------------------------------

@test "highest SDK version wins (semantic, not alphabetical or mtime)" {
  mkdir -p "$AEMCTL_SDK_DIR"
  touch "$AEMCTL_SDK_DIR/aem-sdk-2026.10.29251.20261029T165345Z-261000.zip"
  sleep 1
  # newer mtime and alphabetically larger, but lower build number
  touch "$AEMCTL_SDK_DIR/aem-sdk-2026.10.9999.20261001T000000Z-261000.zip"
  touch "$AEMCTL_SDK_DIR/aem-sdk-2026.9.30000.20260901T000000Z-260900.zip"
  touch "$AEMCTL_SDK_DIR/aem-sdk-2025.12.40000.20251201T000000Z-251200.zip"
  touch "$AEMCTL_SDK_DIR/aem-forms-addon-sdk-2027.01.26.00-1-00-270100.zip"
  run sdk_select
  [ "$status" -eq 0 ]
  [ "$(basename "$output")" = "aem-sdk-2026.10.29251.20261029T165345Z-261000.zip" ]
}

@test "month 10 beats month 9 and 2027 beats 2026" {
  mkdir -p "$AEMCTL_SDK_DIR"
  touch "$AEMCTL_SDK_DIR/aem-sdk-2026.9.99999.20260901T000000Z-260900.zip"
  touch "$AEMCTL_SDK_DIR/aem-sdk-2026.10.1.20261001T000000Z-261000.zip"
  [ "$(basename "$(sdk_select)")" = "aem-sdk-2026.10.1.20261001T000000Z-261000.zip" ]
  touch "$AEMCTL_SDK_DIR/aem-sdk-2027.1.5.20270101T000000Z-270100.zip"
  [ "$(basename "$(sdk_select)")" = "aem-sdk-2027.1.5.20270101T000000Z-270100.zip" ]
}

@test "version strings are parsed from file names" {
  [ "$(sdk_full_version /x/aem-sdk-2026.10.29251.20261029T165345Z-261000.zip)" = "2026.10.29251.20261029T165345Z-261000" ]
  [ "$(sdk_short_version 2026.10.29251.20261029T165345Z-261000)" = "2026.10.29251" ]
  [ -z "$(sdk_full_version /x/aem-forms-addon-sdk-2026.10.26.00-28607-00-261000.zip)" ]
}

@test "empty sdk/ fails with download instructions" {
  mkdir -p "$AEMCTL_SDK_DIR"
  run sdk_select
  [ "$status" -ne 0 ]
  [[ "$output" == *"No AEM SDK zip found"* ]]
  [[ "$output" == *"experience.adobe.com"* ]]
}

@test "JDK lookup picks the engine arch and honors JDK_VERSION" {
  local r="$BATS_TEST_TMPDIR/root"
  mkdir -p "$r/jdk"
  touch "$r/jdk-21.0.13.0.3_linux-x64_bin.tar.gz" "$r/jdk-21.0.13.0.3_linux-aarch64_bin.tar.gz" \
        "$r/jdk/jdk-21.0.9_linux-x64_bin.rpm"
  AEMCTL_ROOT="$r"
  [ "$(basename "$(jdk_find aarch64)")" = "jdk-21.0.13.0.3_linux-aarch64_bin.tar.gz" ]
  [ "$(basename "$(jdk_find x64)")" = "jdk-21.0.13.0.3_linux-x64_bin.tar.gz" ]
  JDK_VERSION=21.0.9
  [ "$(basename "$(jdk_find x64)")" = "jdk-21.0.9_linux-x64_bin.rpm" ]
  [ -z "$(jdk_find aarch64)" ]
}

# --- AEM Forms add-on selection ----------------------------------------------------

SDK_FULL=2026.10.29251.20261029T165345Z-261000

@test "Forms add-on matching the SDK release is selected" {
  mkdir -p "$AEMCTL_SDK_DIR"
  touch "$AEMCTL_SDK_DIR/aem-forms-addon-2026.09.20.00-27000-00-260900.far"
  touch "$AEMCTL_SDK_DIR/aem-forms-addon-2026.10.26.00-28607-00-261000.far"
  touch "$AEMCTL_SDK_DIR/aem-forms-addon-2026.11.10.00-29000-00-261100.far"   # newer, other release
  run forms_select "$SDK_FULL"
  [ "$status" -eq 0 ]
  [ "$(basename "$output")" = "aem-forms-addon-2026.10.26.00-28607-00-261000.far" ]
  [[ "$output" != *warn* ]]
}

@test "no matching Forms add-on: latest is used with a warning" {
  mkdir -p "$AEMCTL_SDK_DIR"
  touch "$AEMCTL_SDK_DIR/aem-forms-addon-2026.08.01.00-26000-00-260800.far"
  touch "$AEMCTL_SDK_DIR/aem-forms-addon-2026.09.20.00-27000-00-260900.far"
  run forms_select "$SDK_FULL"
  [ "$status" -eq 0 ]
  [[ "$output" == *"No AEM Forms add-on matches SDK"* ]]
  [ "$(basename "$(printf '%s\n' "$output" | tail -n1)")" = "aem-forms-addon-2026.09.20.00-27000-00-260900.far" ]
}

@test "no Forms add-on: warning, empty result, success" {
  mkdir -p "$AEMCTL_SDK_DIR"
  touch "$AEMCTL_SDK_DIR/aem-sdk-$SDK_FULL.zip"
  run forms_select "$SDK_FULL"
  [ "$status" -eq 0 ]
  [[ "$output" == *"continuing WITHOUT Forms"* ]]
  [ -z "$(forms_select "$SDK_FULL" 2>/dev/null)" ]
}

@test "Forms .far is extracted from the add-on zip" {
  command -v zip >/dev/null || skip "zip not available"
  mkdir -p "$AEMCTL_SDK_DIR" "$BATS_TEST_TMPDIR/z"
  echo far > "$BATS_TEST_TMPDIR/z/aem-forms-addon-2026.10.26.00-28607-00-261000.far"
  echo other > "$BATS_TEST_TMPDIR/z/aem-forms-addon-sdk-10.0.454.zip"
  (cd "$BATS_TEST_TMPDIR/z" && zip -q "$AEMCTL_SDK_DIR/aem-forms-addon-sdk-2026.10.26.00-28607-00-261000.zip" ./*)
  f="$(forms_select "$SDK_FULL" 2>/dev/null)"
  [ "$f" = "$AEMCTL_BUILD_DIR/forms/aem-forms-addon-2026.10.26.00-28607-00-261000.far" ]
  [ -f "$f" ]
  # the Forms add-on zip is never taken for an AEM SDK zip
  run sdk_select
  [ "$status" -ne 0 ]
}

@test "JDK lookup by major version (11 for AEM 6.5)" {
  local r="$BATS_TEST_TMPDIR/root"
  mkdir -p "$r/jdk"
  touch "$r/jdk/jdk-11.0.25_linux-x64_bin.tar.gz" "$r/jdk/jdk-11.0.27_linux-x64_bin.tar.gz" \
        "$r/jdk-21.0.13.0.3_linux-x64_bin.tar.gz"
  AEMCTL_ROOT="$r"
  [ "$(basename "$(jdk_find x64 11)")" = "jdk-11.0.27_linux-x64_bin.tar.gz" ]
  [ "$(basename "$(jdk_find x64 21)")" = "jdk-21.0.13.0.3_linux-x64_bin.tar.gz" ]
  JDK_VERSION=11.0.25
  [ "$(basename "$(jdk_find x64 11)")" = "jdk-11.0.25_linux-x64_bin.tar.gz" ]
  # a pin for another major does not filter this one
  [ "$(basename "$(jdk_find x64 21)")" = "jdk-21.0.13.0.3_linux-x64_bin.tar.gz" ]
}

# --- AEM 6.5 / LTS ---------------------------------------------------------------

# fake_pkg FILE NAME VERSION [DEPENDENCIES]: content package zip with a vault properties.xml
fake_pkg() {
  python3 - "$@" <<'EOF'
import sys, zipfile
f, name, ver = sys.argv[1:4]
dep = sys.argv[4] if len(sys.argv) > 4 else ""
xml = ('<?xml version="1.0"?>\n<properties>\n<entry key="name">%s</entry>\n<entry key="version">%s</entry>\n'
       '<entry key="dependencies">%s</entry>\n<entry key="group">g</entry>\n</properties>\n') % (name, ver, dep)
with zipfile.ZipFile(f, "w") as z:
    z.writestr("META-INF/vault/properties.xml", xml)
EOF
}

@test "AEM version names are normalised" {
  [ "$(flavor_norm sdk)" = sdk ]
  [ "$(flavor_norm 6.5)" = 65 ]
  [ "$(flavor_norm 65)" = 65 ]
  [ "$(flavor_norm LTS)" = lts ]
  [ "$(flavor_norm 6.5-lts)" = lts ]
  ! flavor_norm 6.4
  [ "$(flavor_label lts)" = "AEM 6.5 LTS" ]
}

@test "6.5 folder: jar, license, highest service pack and Forms are picked by package metadata" {
  local d="$AEM65_DIR"; mkdir -p "$d"
  touch "$d/AEM_6.5_Quickstart.jar" "$d/license.properties"
  fake_pkg "$d/aem-service-pkg-6.5.22.0.zip" aem-service-pkg 6.5.22.0
  fake_pkg "$d/sp23-renamed.zip" aem-service-pkg 6.5.23.0
  fake_pkg "$d/adobe-aemfd-linux-pkg-6.0.1360.zip" adobe-aemfd-linux-pkg 6.0.1360 \
    "day/cq60/product:cq-dam-content:2.3.0,adobe/cq650/servicepack:aem-service-pkg:6.5.23.0"
  fake_pkg "$d/something-else.zip" my-site 1.0
  classic_select 65 2>"$BATS_TEST_TMPDIR/err"
  [ "$(basename "$CL_JAR")" = AEM_6.5_Quickstart.jar ]
  [ "$(basename "$CL_SP")" = sp23-renamed.zip ]
  [ "$CL_SP_VERSION" = 6.5.23.0 ]
  [ "$CL_FORMS_VERSION" = 6.0.1360 ]
  [ "$CL_VERSION" = 6.5.23.0 ]
  grep -q "Ignoring something-else.zip" "$BATS_TEST_TMPDIR/err"
  ! grep -q "made for service pack" "$BATS_TEST_TMPDIR/err"
}

@test "6.5: Forms add-on for another service pack warns; without a service pack it is skipped" {
  local d="$AEM65_DIR"; mkdir -p "$d"
  touch "$d/AEM_6.5_Quickstart.jar" "$d/license.properties"
  fake_pkg "$d/sp.zip" aem-service-pkg 6.5.22.0
  fake_pkg "$d/forms.zip" adobe-aemfd-linux-pkg 6.0.1360 "adobe/cq650/servicepack:aem-service-pkg:6.5.23.0"
  classic_select 65 2>"$BATS_TEST_TMPDIR/err"
  grep -q "made for service pack 6.5.23.0" "$BATS_TEST_TMPDIR/err"
  [ -n "$CL_FORMS" ]
  rm "$d/sp.zip"
  classic_select 65 2>"$BATS_TEST_TMPDIR/err"
  [ -z "$CL_FORMS" ]
  [ "$CL_VERSION" = 6.5 ]
  grep -q "skipping Forms" "$BATS_TEST_TMPDIR/err"
}

@test "6.5: missing jar or license fails with instructions" {
  mkdir -p "$AEM65_DIR"
  run classic_select 65
  [ "$status" -ne 0 ]
  [[ "$output" == *"No AEM quickstart jar"* ]]
  [[ "$output" == *"aem65"* ]]
  touch "$AEM65_DIR/AEM_6.5_Quickstart.jar"
  run classic_select 65
  [ "$status" -ne 0 ]
  [[ "$output" == *"license.properties"* ]]
}

@test "6.5: an AEM SDK jar renamed as 6.5 is refused" {
  mkdir -p "$AEM65_DIR"; touch "$AEM65_DIR/license.properties"
  python3 - "$AEM65_DIR/AEM_6.5_Quickstart.jar" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("META-INF/MANIFEST.MF", "Manifest-Version: 1.0\r\nImplementation-Title: Adobe AEM Cloud Service/SDK\r\nImplementation-Version: 2023.4.11873.20230421T153841Z-230200\r\n")
PY
  run classic_select 65
  [ "$status" -ne 0 ]
  [[ "$output" == *"Cloud Service SDK quickstart"* ]]
}
