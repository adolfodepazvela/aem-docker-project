#!/usr/bin/env bash
# Starts the AEM SDK quickstart in the foreground (container PID 1 via exec).
#
# Env:
#   AEM_RUNMODES     e.g. author,local
#   AEM_PORT         HTTP port inside the container (4502 author, 4503 publish)
#   AEM_JVM_OPTS     heap etc., e.g. "-Xms1g -Xmx4g"
#   AEM_DEBUG        true|false - enable JDWP on AEM_DEBUG_PORT (default 5005)
#   AEM_DEBUG_SUSPEND y|n
#   /packages/*.zip  copied (alphabetical order) into crx-quickstart/install/
set -euo pipefail
cd /aem

# Remove a stale pid file left by a killed container.
rm -f crx-quickstart/conf/cq.pid

# Packages: copy into the install folder; AEM's file installer picks them up on start.
mkdir -p crx-quickstart/install
if [ -d /packages ]; then
  n=0
  for f in $(find /packages -maxdepth 1 -type f -name '*.zip' | LC_ALL=C sort); do
    dest="crx-quickstart/install/$(basename "$f")"
    if [ ! -f "$dest" ] || ! cmp -s "$f" "$dest"; then
      cp "$f" "$dest"
      echo "[start.sh] queued package for install: $(basename "$f")"
    fi
    n=$((n + 1))
  done
  echo "[start.sh] $n package(s) in /packages"
fi

# Java 17/21 flags recommended by Adobe for the AEM SDK.
JAVA_MODULE_OPTS="--add-opens=java.desktop/com.sun.imageio.plugins.jpeg=ALL-UNNAMED \
--add-opens=java.base/sun.net.www.protocol.jrt=ALL-UNNAMED \
--add-opens=java.naming/javax.naming.spi=ALL-UNNAMED \
--add-opens=java.xml/com.sun.org.apache.xerces.internal.dom=ALL-UNNAMED \
--add-opens=java.base/java.lang=ALL-UNNAMED \
--add-opens=java.base/jdk.internal.loader=ALL-UNNAMED \
--add-opens=java.base/java.net=ALL-UNNAMED \
-Dnashorn.args=--no-deprecation-warning"

DEBUG_OPTS=""
if [ "${AEM_DEBUG:-false}" = "true" ]; then
  DEBUG_OPTS="-agentlib:jdwp=transport=dt_socket,server=y,suspend=${AEM_DEBUG_SUSPEND:-n},address=*:${AEM_DEBUG_PORT:-5005}"
fi

echo "[start.sh] AEM SDK ${AEM_SDK_VERSION:-?} runmodes=${AEM_RUNMODES} port=${AEM_PORT} debug=${AEM_DEBUG:-false}"
java -version 2>&1 | sed 's/^/[start.sh] /'

# shellcheck disable=SC2086  # word splitting of option strings is intended
exec java -Djava.awt.headless=true ${AEM_JVM_OPTS:-} ${JAVA_MODULE_OPTS} ${DEBUG_OPTS} \
  -jar aem-quickstart.jar -r "${AEM_RUNMODES}" -p "${AEM_PORT}" -nobrowser -nofork -v
