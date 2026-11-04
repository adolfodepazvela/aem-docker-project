# aem-base: Oracle Linux + Oracle JDK 21 + tools. Non-root user "aem".
#
# Build context (staged by ./aemctl build): jdk/<one Oracle JDK file>
#   jdk-21.x_linux-<x64|aarch64>_bin.rpm      (preferred, installed with dnf)
#   jdk-21.x_linux-<x64|aarch64>_bin.tar.gz   (fallback, unpacked to /usr/java)
ARG OL_VERSION=8
FROM oraclelinux:${OL_VERSION}

ARG JDK_VERSION=21.0.13.0.3
ARG JDK_ARCH=x64
ARG JDK_FILE=jdk-${JDK_VERSION}_linux-${JDK_ARCH}_bin.rpm

LABEL org.opencontainers.image.title="aem-base" \
      org.opencontainers.image.description="Oracle Linux + Oracle JDK ${JDK_VERSION}" \
      com.oracle.jdk.version="${JDK_VERSION}"

ENV LANG=en_US.UTF-8 \
    JAVA_HOME=/usr/java/jdk-21

COPY jdk/ /tmp/jdk/

SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN set -eux; \
    dnf -y install unzip curl procps-ng jq tar gzip findutils shadow-utils \
                   freetype fontconfig glibc-langpack-en; \
    f="/tmp/jdk/${JDK_FILE}"; \
    test -f "$f"; \
    case "$f" in \
      *.rpm) \
        dnf -y install "$f"; \
        jh="$(dirname "$(dirname "$(readlink -f "$(command -v java)")")")"; \
        [ "$jh" = "$JAVA_HOME" ] || ln -sfn "$jh" "$JAVA_HOME" ;; \
      *.tar.gz) \
        mkdir -p "$JAVA_HOME"; \
        tar -xzf "$f" -C "$JAVA_HOME" --strip-components=1; \
        for bin in "$JAVA_HOME"/bin/*; do \
          alternatives --install "/usr/bin/$(basename "$bin")" "$(basename "$bin")" "$bin" 20000; \
        done ;; \
      *) echo "Unsupported JDK file: $f"; exit 1 ;; \
    esac; \
    ln -sfn "$JAVA_HOME" /usr/java/default; \
    rm -rf /tmp/jdk /var/cache/dnf; \
    dnf clean all; \
    java -Xshare:dump >/dev/null; \
    java -version; \
    # Must be Oracle's JDK, not OpenJDK
    java -XshowSettings:properties -version 2>&1 | grep -q 'java.vendor = Oracle Corporation'; \
    ! java -version 2>&1 | grep -qi openjdk; \
    groupadd -g 1000 aem; \
    useradd -u 1000 -g aem -d /aem -m -s /bin/bash aem

ENV PATH=${JAVA_HOME}/bin:${PATH}
WORKDIR /aem
USER aem
CMD ["java", "-version"]
