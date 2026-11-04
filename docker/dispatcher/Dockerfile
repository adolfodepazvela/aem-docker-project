# aem-sdk-dispatcher: the AEMaaCS dispatcher image shipped in the SDK dispatcher tools
# (adobe/aem-cs/dispatcher-publish, loaded from lib/dispatcher-publish-<arch>.tar.gz),
# plus the SDK helper scripts that docker_run.sh normally bind-mounts.
#
# Config is NOT baked in: each environment mounts a dispatcher src folder at /mnt/dev/src
# (flexible mode), exactly like the SDK's docker_run.sh does.
ARG DISPATCHER_IMAGE=adobe/aem-cs/dispatcher-publish:latest
FROM ${DISPATCHER_IMAGE}

ARG SDK_VERSION=unknown
LABEL org.opencontainers.image.title="aem-sdk-dispatcher" \
      com.adobe.aem.sdk.version="${SDK_VERSION}"

# Build context: lib/ = dispatcher-tools/lib without the image tarballs.
COPY lib/ /usr/lib/dispatcher-sdk/
RUN set -eux; \
    cp /usr/lib/dispatcher-sdk/import_sdk_config.sh /docker_entrypoint.d/zzz-import-sdk-config.sh; \
    cp /usr/lib/dispatcher-sdk/dummy_gitinit_metadata.sh /docker_entrypoint.d/zzz-overwrite_gitinit_metadata.sh; \
    chmod 0755 /docker_entrypoint.d/zzz-*.sh; \
    mkdir -p /mnt/dev/src /mnt/var/www

# Same defaults docker_run.sh passes.
ENV AEM_HOST=publish \
    AEM_PORT=4503 \
    HOST_OS=Linux \
    ENVIRONMENT_TYPE=dev \
    ENABLE_MANAGED_REWRITE_MAPS_FLAG=false

EXPOSE 80
