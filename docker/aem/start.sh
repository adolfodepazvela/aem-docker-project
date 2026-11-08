#!/usr/bin/env bash
# Starts the AEM quickstart (SDK, 6.5 or 6.5 LTS) in the foreground (container PID 1 via exec).
# Also used by bake.sh to start AEM during the 6.5/LTS image builds.
#
# Env:
#   AEM_RUNMODES     e.g. author,local
#   AEM_PORT         HTTP port inside the container (4502 author, 4503 publish)
#   AEM_JVM_OPTS     heap etc., e.g. "-Xms1g -Xmx4g"
#   AEM_DEBUG        true|false - enable JDWP on AEM_DEBUG_PORT (default 5005)
#   AEM_DEBUG_SUSPEND y|n
#   AEM_FORMS        true in the -forms images: the .far is already in install/; packages are
#                    copied only after the Forms bundles are active (max AEM_FORMS_WAIT s)
#   /packages/*.zip  copied (alphabetical order) into crx-quickstart/install/
set -euo pipefail
cd /aem

# Remove a stale pid file left by a killed container.
rm -f crx-quickstart/conf/cq.pid

# Packages: copy into the install folder; AEM's file installer picks them up
# (it also watches the folder while AEM runs).
mkdir -p crx-quickstart/install
copy_packages() {
  [ -d /packages ] || return 0
  local n=0 f dest
  for f in $(find /packages -maxdepth 1 -type f -name '*.zip' | LC_ALL=C sort); do
    dest="crx-quickstart/install/$(basename "$f")"
    if [ ! -f "$dest" ] || ! cmp -s "$f" "$dest"; then
      cp "$f" "$dest"
      echo "[start.sh] queued package for install: $(basename "$f")"
    fi
    n=$((n + 1))
  done
  echo "[start.sh] $n package(s) in /packages"
}

# Forms add-on bundles: symbolic name contains "forms" (same rule as aemctl's readiness check).
# Ready = the add-on's foundation bundle exists and no "forms" bundle is in another state.
forms_bundles_active() {
  curl -s --max-time 15 -u "${AEM_ADMIN_USER:-admin}:${AEM_ADMIN_PASSWORD:-admin}" \
      "http://localhost:${AEM_PORT}/system/console/bundles.json" 2>/dev/null \
    | jq -e '[.data[] | select(.symbolicName | test("forms"; "i"))] as $f
             | ($f | map(select(.symbolicName | test("forms.foundation"; "i"))) | length) > 0
               and ($f | map(select(.state != "Active" and .state != "Fragment")) | length) == 0' \
      >/dev/null 2>&1
}

if [ "${AEM_FORMS:-false}" = "true" ] && ls crx-quickstart/install/*.far >/dev/null 2>&1; then
  echo "[start.sh] AEM Forms add-on ${AEM_FORMS_VERSION:-?}: $(cd crx-quickstart/install && ls ./*.far)"
  # Install packages only after the Forms add-on is active, so packages can depend on it.
  (
    waited=0 max="${AEM_FORMS_WAIT:-1200}"
    until forms_bundles_active; do
      if [ "$waited" -ge "$max" ]; then
        echo "[start.sh] WARNING: Forms bundles not active after ${max}s - installing packages anyway"
        break
      fi
      sleep 10; waited=$((waited + 10))
    done
    [ "$waited" -lt "$max" ] && echo "[start.sh] Forms bundles active after ${waited}s"
    copy_packages
  ) &
else
  copy_packages
fi

# Flags Adobe documents for AEM on Java 11/17/21 (SDK, 6.5 on Java 11, 6.5 LTS).
# disableZip64ExtraFieldValidation: needed by AEM 6.5 on JDK 11.0.20+ (package installs fail otherwise).
JAVA_MODULE_OPTS="--add-opens=java.desktop/com.sun.imageio.plugins.jpeg=ALL-UNNAMED \
--add-opens=java.base/sun.net.www.protocol.jrt=ALL-UNNAMED \
--add-opens=java.naming/javax.naming.spi=ALL-UNNAMED \
--add-opens=java.xml/com.sun.org.apache.xerces.internal.dom=ALL-UNNAMED \
--add-opens=java.base/java.lang=ALL-UNNAMED \
--add-opens=java.base/jdk.internal.loader=ALL-UNNAMED \
--add-opens=java.base/java.net=ALL-UNNAMED \
-Dnashorn.args=--no-deprecation-warning \
-Djdk.util.zip.disableZip64ExtraFieldValidation=true"

DEBUG_OPTS=""
if [ "${AEM_DEBUG:-false}" = "true" ]; then
  DEBUG_OPTS="-agentlib:jdwp=transport=dt_socket,server=y,suspend=${AEM_DEBUG_SUSPEND:-n},address=*:${AEM_DEBUG_PORT:-5005}"
fi

case "${AEM_FLAVOR:-sdk}" in 65) label="AEM 6.5" ;; lts) label="AEM 6.5 LTS" ;; *) label="AEM SDK" ;; esac
echo "[start.sh] $label ${AEM_SDK_VERSION:-?} runmodes=${AEM_RUNMODES} port=${AEM_PORT} debug=${AEM_DEBUG:-false}"
java -version 2>&1 | sed 's/^/[start.sh] /'

# shellcheck disable=SC2086  # word splitting of option strings is intended
exec java -Djava.awt.headless=true ${AEM_JVM_OPTS:-} ${JAVA_MODULE_OPTS} ${DEBUG_OPTS} \
  -jar aem-quickstart.jar -r "${AEM_RUNMODES}" -p "${AEM_PORT}" -nobrowser -nofork -v
