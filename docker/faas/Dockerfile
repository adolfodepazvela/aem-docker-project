# aem-faas-tools: k3d, helm and faas-cli for the shared OpenFaaS (./aemctl faas ...).
# Runs with the Docker socket mounted, so the host needs only Docker. Versions are pinned;
# downloads are checked against the checksums published with each release.
FROM docker:28.4.0-cli

ARG K3D_VERSION=v5.7.4
ARG FAAS_CLI_VERSION=0.16.38
ARG TARGETARCH

RUN apk add --no-cache bash curl git jq yq helm ca-certificates coreutils

RUN set -eu; \
    arch="${TARGETARCH:-$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')}"; \
    cd /tmp; \
    curl -fsSLo k3d "https://github.com/k3d-io/k3d/releases/download/${K3D_VERSION}/k3d-linux-${arch}"; \
    curl -fsSLo k3d.sum "https://github.com/k3d-io/k3d/releases/download/${K3D_VERSION}/checksums.txt"; \
    grep " _dist/k3d-linux-${arch}\$\| k3d-linux-${arch}\$" k3d.sum | awk '{print $1"  k3d"}' | sha256sum -c -; \
    install -m 0755 k3d /usr/local/bin/k3d; \
    case "$arch" in amd64) f=faas-cli ;; *) f="faas-cli-$arch" ;; esac; \
    curl -fsSLo faas-cli "https://github.com/openfaas/faas-cli/releases/download/${FAAS_CLI_VERSION}/$f"; \
    curl -fsSLo faas-cli.sum "https://github.com/openfaas/faas-cli/releases/download/${FAAS_CLI_VERSION}/$f.sha256"; \
    echo "$(awk '{print $1}' faas-cli.sum)  faas-cli" | sha256sum -c -; \
    install -m 0755 faas-cli /usr/local/bin/faas-cli; \
    rm -f /tmp/k3d* /tmp/faas-cli*; \
    k3d version; faas-cli version --short-version; helm version --short

ENV HOME=/tmp
ENTRYPOINT []
CMD ["bash"]
