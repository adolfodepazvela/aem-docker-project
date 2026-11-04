#!/usr/bin/env bash
# SDK selection/extraction, Oracle JDK lookup and image builds.

SDK_DOWNLOAD_HELP="Download the AEM SDK from Adobe Software Distribution:
    https://experience.adobe.com/#/downloads/content/software-distribution/en/aemcloud.html
  (Software type: 'AEM SDK'), then copy the zip, unchanged, into:
    $SDK_DIR/"

JDK_DOWNLOAD_HELP="Download Oracle JDK 21 for Linux (RPM or .tar.gz, matching the Docker engine CPU) from:
    https://www.oracle.com/java/technologies/downloads/#java21
  and place it in the repo root or in $AEMCTL_ROOT/jdk/
  (file name like jdk-21.0.x_linux-x64_bin.rpm / jdk-21.0.x_linux-aarch64_bin.tar.gz)."

OL_VERSION="${OL_VERSION:-8}"
CURRENT_FILE="$BUILD_DIR/current.env"

# --- SDK version parsing ---------------------------------------------------
# aem-sdk-2026.10.29251.20261029T165345Z-261000.zip
#   -> full  = 2026.10.29251.20261029T165345Z-261000
#   -> short = 2026.10.29251   (used as image tag)
sdk_full_version() {
  basename "$1" | sed -nE 's/^aem-sdk-([0-9]{4}\.[0-9]{1,2}\.[0-9]+(\.[0-9A-Za-z]+)?(-[0-9]+)?)\.zip$/\1/p'
}
sdk_short_version() {
  echo "$1" | sed -nE 's/^([0-9]{4}\.[0-9]{1,2}\.[0-9]+).*/\1/p'
}

# Sort key "YYYY MM BUILD STAMP" -> numeric sort on each field (semantic, not alphabetical/mtime).
_sdk_sort_key() {
  echo "$1" | awk -F'[.-]' '{ printf "%04d %02d %010d %s\n", $1, $2, $3, $4 }'
}

# sdk_select [ZIP] -> prints path of the chosen SDK zip (highest version in sdk/).
sdk_select() {
  local explicit="${1:-}" f v best=""
  if [ -n "$explicit" ]; then
    [ -f "$explicit" ] || die "SDK zip not found: $explicit"
    [ -n "$(sdk_full_version "$explicit")" ] || die "Cannot parse an AEM SDK version from file name: $(basename "$explicit") (expected aem-sdk-YYYY.MM.BUILD....zip)"
    echo "$explicit"; return 0
  fi
  [ -d "$SDK_DIR" ] || die "SDK folder missing: $SDK_DIR
  $SDK_DOWNLOAD_HELP"
  best="$(
    for f in "$SDK_DIR"/aem-sdk-*.zip; do
      [ -f "$f" ] || continue
      v="$(sdk_full_version "$f")"
      [ -n "$v" ] || continue          # skips e.g. aem-forms-addon-sdk-*.zip
      printf '%s %s\n' "$(_sdk_sort_key "$v")" "$f"
    done | sort -k1,1n -k2,2n -k3,3n -k4,4 | tail -n1 | awk '{print $NF}'
  )"
  [ -n "$best" ] || die "No AEM SDK zip found in $SDK_DIR (looking for aem-sdk-YYYY.MM.BUILD*.zip).
  $SDK_DOWNLOAD_HELP"
  echo "$best"
}

# sdk_extract ZIP -> extracts quickstart jar + dispatcher tools to $BUILD_DIR/sdk/<full>/
# and prints that directory.
sdk_extract() {
  local zip="$1" full dir qs dt
  full="$(sdk_full_version "$zip")"
  dir="$BUILD_DIR/sdk/$full"
  mkdir -p "$dir"
  if ! first_match "$dir"/aem-sdk-quickstart-*.jar >/dev/null || ! first_match "$dir"/aem-sdk-dispatcher-tools-*-unix.sh >/dev/null; then
    log "Extracting quickstart and dispatcher tools from $(basename "$zip")"
    if have unzip; then
      unzip -o -q "$zip" 'aem-sdk-quickstart-*.jar' 'aem-sdk-dispatcher-tools-*-unix.sh' -d "$dir" \
        || die "Could not extract quickstart/dispatcher tools from $zip"
    elif have bsdtar; then
      bsdtar -xf "$zip" -C "$dir" 'aem-sdk-quickstart-*.jar' 'aem-sdk-dispatcher-tools-*-unix.sh'
    else
      die "'unzip' is required to extract the SDK (sudo dnf install -y unzip)."
    fi
  fi
  qs="$(first_match "$dir"/aem-sdk-quickstart-*.jar || true)"
  dt="$(first_match "$dir"/aem-sdk-dispatcher-tools-*-unix.sh || true)"
  [ -f "$qs" ] || die "No aem-sdk-quickstart-*.jar inside $zip"
  [ -f "$dt" ] || die "No aem-sdk-dispatcher-tools-*-unix.sh inside $zip"
  if [ ! -x "$dir/dispatcher-tools/bin/validate.sh" ]; then
    log "Unpacking dispatcher tools $(basename "$dt")"
    rm -rf "$dir/dispatcher-tools"
    sh "$dt" --noexec --quiet --nox11 --target "$dir/dispatcher-tools" >/dev/null \
      || die "Failed to unpack $dt"
    # Same as the SDK's bin/setup, but for the host we are actually on.
    _link_validator "$dir/dispatcher-tools/bin"
  fi
  echo "$dir"
}

_link_validator() {
  local bin="$1" os arch
  case "$(uname -s)" in Linux) os=linux ;; Darwin) os=darwin ;; *) os=linux ;; esac
  case "$(uname -m)" in arm64|aarch64) arch=arm64 ;; *) arch=amd64 ;; esac
  rm -f "$bin/validator" "$bin/setup"
  ln -s "./validator-$os-$arch" "$bin/validator"
}

dispatcher_tools_version() {  # extracted dir
  basename "$(first_match "$1"/aem-sdk-dispatcher-tools-*-unix.sh)" | sed -nE 's/^aem-sdk-dispatcher-tools-(.+)-unix\.sh$/\1/p'
}

# --- Oracle JDK ------------------------------------------------------------
# jdk_find ARCH -> prints path to an Oracle JDK 21 RPM or tarball for ARCH (x64|aarch64).
# Honors JDK_VERSION (exact pin). Prefers RPM over tar.gz for the same version.
jdk_find() {
  local arch="$1" pin="${JDK_VERSION:-}" f v
  {
    for f in "$AEMCTL_ROOT"/jdk-21*_linux-"$arch"_bin.rpm "$AEMCTL_ROOT"/jdk/jdk-21*_linux-"$arch"_bin.rpm \
             "$AEMCTL_ROOT"/jdk-21*_linux-"$arch"_bin.tar.gz "$AEMCTL_ROOT"/jdk/jdk-21*_linux-"$arch"_bin.tar.gz; do
      [ -f "$f" ] || continue
      v="$(jdk_version_of "$f")"
      if [ -n "$pin" ] && [ "$v" != "$pin" ]; then continue; fi
      case "$f" in *.rpm) printf '%s 1 %s\n' "$v" "$f" ;; *) printf '%s 0 %s\n' "$v" "$f" ;; esac
    done
  } | sort -t' ' -k1,1V -k2,2n 2>/dev/null | tail -n1 | awk '{print $3}'
}

jdk_version_of() {
  basename "$1" | sed -nE 's/^jdk-(21[0-9.]*)_linux-.*$/\1/p'
}

# Optional: fetch an Oracle JDK RPM from Oracle's public download site.
# Only versions published under the NFTC licence are downloadable without login.
jdk_download() {
  local arch="$1" ver="${JDK_VERSION:-}" url dest
  have curl || return 1
  mkdir -p "$AEMCTL_ROOT/jdk"
  if [ -n "$ver" ]; then
    url="https://download.oracle.com/java/21/archive/jdk-${ver}_linux-${arch}_bin.rpm"
  else
    url="https://download.oracle.com/java/21/latest/jdk-21_linux-${arch}_bin.rpm"
  fi
  log "No local Oracle JDK found, trying $url"
  dest="$AEMCTL_ROOT/jdk/.download.rpm"
  curl -fL --retry 2 -o "$dest" "$url" || { rm -f "$dest"; return 1; }
  # Name the file after the real version inside the RPM, so it can be pinned later.
  if have rpm; then
    ver="$(rpm -qp --qf '%{VERSION}' "$dest" 2>/dev/null || true)"
  fi
  [ -n "$ver" ] || ver="21"
  mv -f "$dest" "$AEMCTL_ROOT/jdk/jdk-${ver}_linux-${arch}_bin.rpm"
  echo "$AEMCTL_ROOT/jdk/jdk-${ver}_linux-${arch}_bin.rpm"
}

# --- Image builds ----------------------------------------------------------
load_current() {
  [ -f "$CURRENT_FILE" ] || return 1
  # shellcheck disable=SC1090
  . "$CURRENT_FILE"
  [ -n "${SDK_VERSION:-}" ] && image_exists "aem-sdk-author:$SDK_VERSION" \
    && image_exists "aem-sdk-publish:$SDK_VERSION" && image_exists "aem-sdk-dispatcher:$SDK_VERSION"
}

# build_images [SDK_ZIP]
build_images() {
  local zip dir full short dtv arch jdk jdkver base ctx
  zip="$(sdk_select "${1:-}")"
  full="$(sdk_full_version "$zip")"
  short="$(sdk_short_version "$full")"
  log "Selected AEM SDK ${_C_BOLD}$full${_C_OFF} ($(basename "$zip"))"
  dir="$(sdk_extract "$zip")"
  dtv="$(dispatcher_tools_version "$dir")"

  # 1. Base image: Oracle Linux + Oracle JDK 21
  arch="$(engine_arch)"
  jdk="$(jdk_find "$arch")"
  if [ -z "$jdk" ]; then
    jdk="$(jdk_download "$arch" || true)"
    [ -n "$jdk" ] || die "No Oracle JDK 21 for linux-$arch found${JDK_VERSION:+ (pinned JDK_VERSION=$JDK_VERSION)}.
  $JDK_DOWNLOAD_HELP"
  fi
  jdkver="$(jdk_version_of "$jdk")"
  base="aem-base:jdk${jdkver}-ol${OL_VERSION}"
  log "Using Oracle JDK $jdkver ($(basename "$jdk")) on oraclelinux:$OL_VERSION"
  if image_exists "$base" && [ "${AEMCTL_REBUILD:-0}" != "1" ]; then
    ok "base image $base exists"
  else
    ctx="$BUILD_DIR/ctx/base"
    rm -rf "$ctx"; mkdir -p "$ctx/jdk"
    stage_file "$jdk" "$ctx/jdk/$(basename "$jdk")"
    log "Building $base"
    $DOCKER build -t "$base" -f "$AEMCTL_ROOT/docker/base/Dockerfile" \
      --build-arg OL_VERSION="$OL_VERSION" --build-arg JDK_VERSION="$jdkver" \
      --build-arg JDK_ARCH="$arch" --build-arg JDK_FILE="$(basename "$jdk")" "$ctx" \
      || die "Base image build failed"
  fi
  $DOCKER run --rm "$base" java -version 2>&1 | sed 's/^/    /' >&2

  # 2. Author + publish images (one Dockerfile; run mode via build arg)
  ctx="$BUILD_DIR/ctx/aem"
  rm -rf "$ctx"; mkdir -p "$ctx"
  stage_file "$(first_match "$dir"/aem-sdk-quickstart-*.jar)" "$ctx/aem-quickstart.jar"
  cp "$AEMCTL_ROOT/docker/aem/start.sh" "$ctx/start.sh"
  if [ -f "$SDK_DIR/license.properties" ]; then
    cp "$SDK_DIR/license.properties" "$ctx/license.properties"
    log "Including sdk/license.properties"
  fi
  local rm
  for rm in author publish; do
    log "Building aem-sdk-$rm:$short"
    $DOCKER build -t "aem-sdk-$rm:$short" -f "$AEMCTL_ROOT/docker/aem/Dockerfile" \
      --build-arg BASE_IMAGE="$base" --build-arg AEM_RUNMODE="$rm" \
      --build-arg SDK_VERSION="$full" "$ctx" || die "aem-sdk-$rm image build failed"
  done

  # 3. Dispatcher image from the SDK dispatcher tools
  local sdkimg="adobe/aem-cs/dispatcher-publish:$dtv" tar
  if ! image_exists "$sdkimg"; then
    case "$arch" in aarch64) tar="$dir/dispatcher-tools/lib/dispatcher-publish-arm64.tar.gz" ;;
                    *)       tar="$dir/dispatcher-tools/lib/dispatcher-publish-amd64.tar.gz" ;; esac
    [ -f "$tar" ] || die "Dispatcher image archive not found: $tar"
    log "Loading $sdkimg from $(basename "$tar")"
    gunzip -c "$tar" | $DOCKER load >/dev/null || die "docker load failed for $tar"
  fi
  ensure_dispatcher_src "$dir"
  ctx="$BUILD_DIR/ctx/dispatcher"
  rm -rf "$ctx"; mkdir -p "$ctx/lib"
  (cd "$dir/dispatcher-tools/lib" && for f in *; do case "$f" in *.tar.gz) ;; *) cp -R "$f" "$ctx/lib/" ;; esac; done)
  log "Building aem-sdk-dispatcher:$short (from $sdkimg)"
  $DOCKER build -t "aem-sdk-dispatcher:$short" -f "$AEMCTL_ROOT/docker/dispatcher/Dockerfile" \
    --build-arg DISPATCHER_IMAGE="$sdkimg" --build-arg SDK_VERSION="$full" "$ctx" \
    || die "Dispatcher image build failed"
  validate_dispatcher "$dir" "$DISPATCHER_SRC_DEFAULT"

  mkdir -p "$BUILD_DIR"
  cat > "$CURRENT_FILE" <<EOF
SDK_VERSION=$short
SDK_FULL_VERSION=$full
DISPATCHER_TOOLS_VERSION=$dtv
DISPATCHER_TOOLS_DIR=$dir/dispatcher-tools
JDK_VERSION_BUILT=$jdkver
BASE_IMAGE=$base
EOF
  ok "Images ready: aem-sdk-author:$short aem-sdk-publish:$short aem-sdk-dispatcher:$short ($base)"
}

# Populate dispatcher/src from the SDK default config when no project config exists.
ensure_dispatcher_src() {
  local dir="$1"
  if [ ! -f "$DISPATCHER_SRC_DEFAULT/conf.dispatcher.d/dispatcher.any" ]; then
    log "No dispatcher config in dispatcher/src - copying the SDK default config"
    mkdir -p "$DISPATCHER_SRC_DEFAULT"
    cp -Rp "$dir/dispatcher-tools/src/." "$DISPATCHER_SRC_DEFAULT/"
  fi
}

# validate_dispatcher SDK_DIR CONFIG_DIR  (runs the SDK's validate.sh)
validate_dispatcher() {
  local dir="$1" src="$2" out
  if [ "${AEMCTL_SKIP_DISPATCHER_VALIDATE:-0}" = "1" ]; then
    warn "Skipping dispatcher config validation (AEMCTL_SKIP_DISPATCHER_VALIDATE=1)"
    return 0
  fi
  log "Validating dispatcher config $src with the SDK validate.sh"
  out="$BUILD_DIR/validate-dispatcher.log"
  # validate.sh writes a ./cache folder, so run it from the build dir.
  if (cd "$dir" && PATH="$PATH" ./dispatcher-tools/bin/validate.sh "$src") >"$out" 2>&1; then
    ok "dispatcher config is valid (log: $out)"
  else
    tail -n 30 "$out" >&2
    die "Dispatcher config validation failed (full log: $out).
  Fix dispatcher/src, or set AEMCTL_SKIP_DISPATCHER_VALIDATE=1 to bypass."
  fi
}
