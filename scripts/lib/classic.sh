#!/usr/bin/env bash
# AEM flavors and the "classic" (on-premise style) AEM 6.5 / AEM 6.5 LTS image builds.
#
# Flavors (internal key -> CLI name -> drop folder -> Oracle JDK):
#   sdk -> sdk  -> sdk/     -> 21   AEM as a Cloud Service SDK (scripts/lib/sdk.sh)
#   65  -> 6.5  -> aem65/   -> 11   AEM 6.5 + service pack + Forms add-on
#   lts -> lts  -> aemlts/  -> 21   AEM 6.5 LTS + service pack + Forms add-on
#
# A classic drop folder holds:
#   *.jar                     the quickstart (any name, e.g. AEM_6.5_Quickstart.jar)
#   license.properties        required
#   <service pack>.zip        optional; content package named aem-service-pkg (highest version wins)
#   <forms add-on>.zip        optional; content package named adobe-aemfd-linux-pkg
# Zips are recognised by META-INF/vault/properties.xml, not by file name.
#
# Unlike the SDK, the service pack and Forms add-on are installed at IMAGE BUILD time
# (docker/aem/bake.sh): the images ship a ready repository, so `create` is fast.
# shellcheck disable=SC2034

AEM65_DIR="${AEMCTL_AEM65_DIR:-$AEMCTL_ROOT/aem65}"
AEMLTS_DIR="${AEMCTL_AEMLTS_DIR:-$AEMCTL_ROOT/aemlts}"
AEM65_JDK_MAJOR="${AEM65_JDK_MAJOR:-11}"
AEMLTS_JDK_MAJOR="${AEMLTS_JDK_MAJOR:-21}"
BAKE_JVM_OPTS="${AEMCTL_BAKE_JVM_OPTS:--Xms1g -Xmx4g}"
BAKE_TIMEOUT="${AEMCTL_BAKE_TIMEOUT:-5400}"

# flavor_norm INPUT -> sdk | 65 | lts (empty + exit 1 when unknown)
flavor_norm() {
  case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
    sdk|cloud|aemaacs|cs) echo sdk ;;
    6.5|65|aem65|aem-6.5|aem6.5) echo 65 ;;
    lts|6.5-lts|6.5lts|65lts|65-lts|aemlts|aem-lts) echo lts ;;
    *) return 1 ;;
  esac
}
flavor_label() { case "$1" in sdk) echo "AEM SDK" ;; 65) echo "AEM 6.5" ;; lts) echo "AEM 6.5 LTS" ;; esac; }
flavor_cli()   { case "$1" in sdk) echo sdk ;; 65) echo 6.5 ;; lts) echo lts ;; esac; }
flavor_image_prefix() { echo "aem-$1"; }     # aem-sdk | aem-65 | aem-lts
classic_dir() { case "$1" in 65) echo "$AEM65_DIR" ;; lts) echo "$AEMLTS_DIR" ;; esac; }
classic_jdk_major() { case "$1" in 65) echo "$AEM65_JDK_MAJOR" ;; lts) echo "$AEMLTS_JDK_MAJOR" ;; esac; }
classic_state_file() { echo "$BUILD_DIR/current-$1.env"; }

classic_download_help() {
  local key="$1" d
  d="$(classic_dir "$key")"
  echo "Download from Adobe Software Distribution (https://experience.adobe.com/#/downloads):
    - the $(flavor_label "$key") quickstart jar and your license.properties
    - optionally the latest service pack (aem-service-pkg-*.zip)
    - optionally the AEM Forms add-on for Linux (adobe-aemfd-linux-pkg-*.zip) matching that service pack
  and copy them, unchanged, into:
    $d/"
}

# vault_prop ZIP KEY -> value of <entry key="KEY"> in META-INF/vault/properties.xml
vault_prop() {
  unzip -p "$1" META-INF/vault/properties.xml 2>/dev/null \
    | sed -nE "s/.*<entry key=\"$2\">([^<]*)<\/entry>.*/\1/p" | head -n1
}

# Version-ish string in a file name: AEM_6.5_Quickstart.jar -> 6.5, cq-quickstart-6.6.0.jar -> 6.6.0
version_in_name() { basename "$1" | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1; }

# Docker tag-safe string.
tag_safe() { printf '%s' "$1" | tr -c 'A-Za-z0-9_.-' '-' | sed -E 's/^[.-]+//' | cut -c1-120; }

# classic_select KEY -> sets CL_JAR CL_LICENSE CL_SP CL_SP_VERSION CL_FORMS CL_FORMS_VERSION CL_VERSION
# (CL_FORMS is empty when there is no usable add-on). Prints what it found to stderr.
classic_select() {
  local key="$1" dir f name ver jars n list dep
  dir="$(classic_dir "$key")"
  CL_JAR=""; CL_LICENSE=""; CL_SP=""; CL_SP_VERSION=""; CL_FORMS=""; CL_FORMS_VERSION=""; CL_VERSION=""
  [ -d "$dir" ] || die "Folder missing: $dir
  $(classic_download_help "$key")"
  have unzip || die "'unzip' is required (sudo dnf install -y unzip / brew install unzip)."

  # Quickstart jar: highest version in the file name if there are several.
  jars="$(for f in "$dir"/*.jar; do [ -f "$f" ] && printf '%s\t%s\n' "$(version_in_name "$f")" "$f"; done \
          | sort -t"$(printf '\t')" -k1,1V)"
  [ -n "$jars" ] || die "No AEM quickstart jar in $dir.
  $(classic_download_help "$key")"
  n="$(printf '%s\n' "$jars" | wc -l | tr -d ' ')"
  CL_JAR="$(printf '%s\n' "$jars" | tail -n1 | cut -f2)"
  [ "$n" -eq 1 ] || warn "$n jars in $dir - using $(basename "$CL_JAR")"

  # An AEM SDK jar renamed to look like 6.5 unpacks and starts, but service packs cannot install on it.
  local title jver
  title="$(unzip -p "$CL_JAR" META-INF/MANIFEST.MF 2>/dev/null | tr -d '\r' | sed -nE 's/^Implementation-Title: *(.*)$/\1/p' | head -n1)"
  jver="$(unzip -p "$CL_JAR" META-INF/MANIFEST.MF 2>/dev/null | tr -d '\r' | sed -nE 's/^Implementation-Version: *(.*)$/\1/p' | head -n1)"
  case "$title $jver" in
    *"Cloud Service"*|*SDK*|20[0-9][0-9].[0-9]*)
      die "$(basename "$CL_JAR") is an AEM as a Cloud Service SDK quickstart ($title $jver), not $(flavor_label "$key").
  Download the $(flavor_label "$key") quickstart jar from Software Distribution and replace it in $dir/." ;;
  esac
  [ -z "$jver" ] || log "Quickstart manifest: ${title:-?} $jver"

  CL_LICENSE="$dir/license.properties"
  [ -f "$CL_LICENSE" ] || die "$(flavor_label "$key") needs a license: put your license.properties in $dir/"

  # Classify zips by their vault package name.
  list=""
  for f in "$dir"/*.zip; do
    [ -f "$f" ] || continue
    name="$(vault_prop "$f" name)"; ver="$(vault_prop "$f" version)"
    case "$name" in
      aem-service-pkg|*service-pkg*) list="$list${ver:-0}	sp	$f
" ;;
      adobe-aemfd-linux-pkg|adobe-aemfd-*linux*) list="$list${ver:-0}	forms	$f
" ;;
      *) warn "Ignoring $(basename "$f") in $dir (not a service pack or Linux Forms add-on; package name '${name:-?}').
  Project packages belong in packages/." ;;
    esac
  done
  CL_SP="$(printf '%s' "$list" | awk -F'\t' '$2=="sp"' | sort -t"$(printf '\t')" -k1,1V | tail -n1 | cut -f3)"
  CL_FORMS="$(printf '%s' "$list" | awk -F'\t' '$2=="forms"' | sort -t"$(printf '\t')" -k1,1V | tail -n1 | cut -f3)"

  log "$(flavor_label "$key") quickstart: $(basename "$CL_JAR")"
  if [ -n "$CL_SP" ]; then
    CL_SP_VERSION="$(vault_prop "$CL_SP" version)"
    log "Service pack: ${_C_BOLD}$CL_SP_VERSION${_C_OFF} ($(basename "$CL_SP"))"
  else
    warn "No service pack (aem-service-pkg) in $dir - building the plain quickstart."
  fi
  if [ -n "$CL_FORMS" ]; then
    CL_FORMS_VERSION="$(vault_prop "$CL_FORMS" version)"
    dep="$(vault_prop "$CL_FORMS" dependencies | tr ',' '\n' | sed -nE 's/.*service[^:]*:([0-9][0-9.]*)$/\1/p' | head -n1)"
    if [ -n "$dep" ] && [ -z "$CL_SP" ]; then
      warn "Forms add-on $CL_FORMS_VERSION requires service pack $dep, which is not in $dir - skipping Forms."
      CL_FORMS=""; CL_FORMS_VERSION=""
    elif [ -n "$dep" ] && [ "$dep" != "$CL_SP_VERSION" ]; then
      warn "Forms add-on $CL_FORMS_VERSION is made for service pack $dep, but the service pack is $CL_SP_VERSION.
  Mismatched versions can fail to install - download the add-on that matches the service pack."
    fi
    [ -z "$CL_FORMS" ] || log "Forms add-on: ${_C_BOLD}$CL_FORMS_VERSION${_C_OFF} ($(basename "$CL_FORMS"))"
  else
    warn "No AEM Forms add-on (adobe-aemfd-linux-pkg) in $dir - Forms images will not be built."
  fi

  # Image tag: service pack version, else the version in the jar name, else "ga".
  CL_VERSION="$(tag_safe "${CL_SP_VERSION:-$(version_in_name "$CL_JAR")}")"
  [ -n "$CL_VERSION" ] || CL_VERSION=ga
}

# classic_load KEY -> sets CL_VERSION CL_SP_VERSION CL_FORMS_VERSION CL_JDK CL_BASE CL_QUICKSTART
# from the last build; returns 1 if there is no build or its images are gone.
classic_load() {
  local key="$1" f p
  f="$(classic_state_file "$key")"
  CL_VERSION=""; CL_SP_VERSION=""; CL_FORMS_VERSION=""; CL_JDK=""; CL_BASE=""; CL_QUICKSTART=""
  [ -f "$f" ] || return 1
  # shellcheck disable=SC1090
  . "$f"
  p="$(flavor_image_prefix "$key")"
  [ -n "$CL_VERSION" ] && image_exists "$p-author:$CL_VERSION" && image_exists "$p-publish:$CL_VERSION" || return 1
  if [ -n "$CL_FORMS_VERSION" ]; then
    image_exists "$p-author:$CL_VERSION-forms" && image_exists "$p-publish:$CL_VERSION-forms" || CL_FORMS_VERSION=""
  fi
  return 0
}

# Tag of the SDK dispatcher image from the last SDK build (empty when not built).
sdk_dispatcher_tag() {
  local v
  [ -f "$CURRENT_FILE" ] || return 0
  v="$(sed -nE 's/^SDK_VERSION=(.*)$/\1/p' "$CURRENT_FILE" | tail -n1)"
  [ -n "$v" ] && image_exists "aem-sdk-dispatcher:$v" && echo "$v"
  return 0
}

# bake_run NAME IMAGE MOUNT_DIR MODE RUNMODE -> runs bake.sh MODE in container NAME from IMAGE, with
# MOUNT_DIR read-only at /bake, streaming its output. Leaves the stopped container for commit.
# On failure the container is kept and its AEM logs are copied to $BUILD_DIR/bake-logs/NAME/.
bake_run() {
  local name="$1" img="$2" mnt="$3" mode="$4" rm="$5" rc
  $DOCKER rm -f "$name" >/dev/null 2>&1 || true
  log "Running bake.sh $mode in container $name (follow it from another terminal: docker logs -f $name)"
  $DOCKER run -d --name "$name" --label aemctl.bake=1 -v "$mnt:/bake:ro,z" "$img" \
    env AEM_RUNMODE="$rm" BAKE_JVM_OPTS="$BAKE_JVM_OPTS" BAKE_TIMEOUT="$BAKE_TIMEOUT" \
    /aem/bake.sh "$mode" /bake >/dev/null || die "Could not start bake container $name"
  $DOCKER logs -f "$name" 2>&1 | sed 's/^/    /' >&2 || true
  rc="$($DOCKER wait "$name" 2>/dev/null || echo 1)"
  if [ "$rc" != 0 ]; then
    mkdir -p "$BUILD_DIR/bake-logs/$name"
    $DOCKER cp "$name:/aem/crx-quickstart/logs/." "$BUILD_DIR/bake-logs/$name/" >/dev/null 2>&1 || true
    die "bake.sh $mode failed in $name (exit $rc). AEM logs copied to $BUILD_DIR/bake-logs/$name/
  The container is kept for inspection; remove it with: $DOCKER rm $name"
  fi
}

# bake_commit NAME TAG RUNMODE KEY VERSION FORMS_VERSION -> commits the bake container as TAG with
# the runtime image config, then removes the container.
bake_commit() {
  local name="$1" tag="$2" rm="$3" key="$4" ver="$5" fver="$6" forms=false title
  [ -z "$fver" ] || forms=true
  title="aem-$key-$rm${fver:+-forms}"
  log "Committing $name as $tag"
  $DOCKER commit \
    --change 'USER aem' --change 'WORKDIR /aem' \
    --change "ENV AEM_FLAVOR=$key AEM_RUNMODE=$rm AEM_RUNMODES=$rm,local AEM_PORT=4502 AEM_DEBUG=true AEM_DEBUG_PORT=5005 AEM_DEBUG_SUSPEND=n AEM_SDK_VERSION=$ver AEM_FORMS=$forms AEM_FORMS_VERSION=${fver:-none}" \
    --change 'ENV AEM_JVM_OPTS="-Xms1g -Xmx4g"' \
    --change "LABEL org.opencontainers.image.title=$title com.adobe.aem.flavor=$key com.adobe.aem.version=$ver com.adobe.aem.runmode=$rm com.adobe.aem.forms.version=${fver:-none}" \
    --change 'EXPOSE 4502 4503 5005' \
    --change 'VOLUME ["/aem/crx-quickstart/repository", "/aem/crx-quickstart/logs"]' \
    --change 'STOPSIGNAL SIGTERM' --change 'ENTRYPOINT []' --change 'CMD ["/aem/start.sh"]' \
    "$name" "$tag" >/dev/null || die "docker commit of $name failed"
  $DOCKER rm "$name" >/dev/null 2>&1 || true
}

# build_classic KEY [FORMS=true|false]
build_classic() {
  local key="$1" forms="${2:-true}" major ctx prefix rm tag fver="" unpacked c
  classic_select "$key"
  [ "$forms" = "true" ] || { [ -z "$CL_FORMS" ] || log "Skipping the AEM Forms add-on (--no-forms)"; CL_FORMS=""; }
  [ -z "$CL_FORMS" ] || fver="$CL_FORMS_VERSION"
  tag="$CL_VERSION"; prefix="$(flavor_image_prefix "$key")"

  major="$(classic_jdk_major "$key")"
  build_base "$major"

  ctx="$BUILD_DIR/ctx/aem-$key"
  rm -rf "$ctx"; mkdir -p "$ctx/bake/sp" "$ctx/bake/forms"
  stage_file "$CL_JAR" "$ctx/aem-quickstart.jar"
  cp "$CL_LICENSE" "$ctx/license.properties"
  cp "$AEMCTL_ROOT/docker/aem/start.sh" "$AEMCTL_ROOT/docker/aem/forms-native.sh" "$AEMCTL_ROOT/docker/aem/bake.sh" "$ctx/"
  [ -z "$CL_SP" ] || stage_file "$CL_SP" "$ctx/bake/sp/$(basename "$CL_SP")"
  [ -z "$CL_FORMS" ] || stage_file "$CL_FORMS" "$ctx/bake/forms/$(basename "$CL_FORMS")"

  unpacked="$prefix-unpacked:$tag"
  log "Building $unpacked"
  $DOCKER build -t "$unpacked" -f "$AEMCTL_ROOT/docker/aem/Dockerfile.classic" --target unpacked \
    --build-arg BASE_IMAGE="$BASE_IMAGE_BUILT" "$ctx" || die "$unpacked image build failed"

  # Remove bake containers if the build is interrupted.
  trap '$DOCKER rm -f '"$prefix"'-bake-author '"$prefix"'-bake-publish >/dev/null 2>&1; exit 130' INT TERM
  log "AEM is started inside a container per image to install the service pack${fver:+ and Forms} (30-60 min per run mode)."
  for rm in author publish; do
    c="$prefix-bake-$rm"
    log "Building $prefix-$rm:$tag"
    bake_run "$c" "$unpacked" "$ctx/bake/sp" base "$rm"
    if [ -n "$fver" ]; then
      # Stage image WITHOUT the VOLUME config: the Forms bake must write the repository into the
      # container layer (a declared volume would be left out of the next commit).
      $DOCKER commit "$c" "$prefix-$rm:$tag-stage" >/dev/null || die "docker commit of $c failed"
    fi
    bake_commit "$c" "$prefix-$rm:$tag" "$rm" "$key" "$tag" ""
    if [ -n "$fver" ]; then
      log "Building $prefix-$rm:$tag-forms (Forms add-on $fver)"
      $DOCKER build -t "$prefix-$rm:$tag-formslibs" -f "$AEMCTL_ROOT/docker/aem/Dockerfile.classic" --target forms-libs \
        --build-arg BASE_IMAGE="$prefix-$rm:$tag-stage" "$ctx" || die "Forms native libraries layer failed"
      bake_run "$c" "$prefix-$rm:$tag-formslibs" "$ctx/bake/forms" forms "$rm"
      bake_commit "$c" "$prefix-$rm:$tag-forms" "$rm" "$key" "$tag" "$fver"
      $DOCKER image rm "$prefix-$rm:$tag-formslibs" "$prefix-$rm:$tag-stage" >/dev/null 2>&1 || true
    fi
  done
  trap - INT TERM
  if [ "$(engine_arch)" = "aarch64" ] && [ -n "$fver" ]; then
    warn "Docker engine is aarch64: Forms installs, but Forms native features (PDF/XFA rendering) need x86_64."
  fi

  # Keep the Forms state of an earlier build of the same version when this one was --no-forms.
  if [ "$forms" != "true" ] && [ -f "$(classic_state_file "$key")" ]; then
    fver="$(sed -nE 's/^CL_FORMS_VERSION=(.*)$/\1/p' "$(classic_state_file "$key")")"
    image_exists "$prefix-author:$tag-forms" || fver=""
  fi
  mkdir -p "$BUILD_DIR"
  cat > "$(classic_state_file "$key")" <<EOF
CL_VERSION=$tag
CL_SP_VERSION=$CL_SP_VERSION
CL_FORMS_VERSION=$fver
CL_QUICKSTART=$(basename "$CL_JAR")
CL_JDK=$JDK_VERSION_BUILT
CL_BASE=$BASE_IMAGE_BUILT
EOF
  ok "Images ready: $prefix-author:$tag $prefix-publish:$tag ($BASE_IMAGE_BUILT)"
  [ -z "$fver" ] || ok "Forms images ready: $prefix-author:$tag-forms $prefix-publish:$tag-forms (add-on $fver)"
  if [ -z "$(sdk_dispatcher_tag)" ]; then
    warn "No SDK dispatcher image yet: $(flavor_label "$key") environments run without a dispatcher
  until you put an AEM SDK zip in sdk/ and run ./aemctl build --aem sdk."
  fi
}
