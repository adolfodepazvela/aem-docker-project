# aem-sdk-author / aem-sdk-publish: AEM SDK quickstart on aem-base.
# One Dockerfile for both; the run mode comes from the AEM_RUNMODE build arg.
#
# Targets:
#   aem    plain SDK                        -> aem-sdk-<runmode>:<sdk>
#   forms  SDK + AEM Forms add-on (.far)    -> aem-sdk-<runmode>:<sdk>-forms
#          + native OS libraries Forms needs (docker/aem/forms-native.sh)
#
# Heavy layers (jar, unpack, Forms libs) come before AEM_RUNMODE so author and publish share them.
ARG BASE_IMAGE=aem-base:latest

# ---------------------------------------------------------------- shared core
FROM ${BASE_IMAGE} AS core
USER aem
WORKDIR /aem
# license.properties is optional (the SDK does not need it); the glob makes COPY not fail without it.
COPY --chown=aem:aem aem-quickstart.jar license.propertie[s] /aem/
# Unpack at build time so the first start is faster.
RUN set -eux; \
    java -jar aem-quickstart.jar -unpack -nobrowser; \
    mkdir -p crx-quickstart/repository crx-quickstart/logs crx-quickstart/install; \
    test -d crx-quickstart/app
COPY --chown=aem:aem --chmod=0755 start.sh /aem/start.sh

# ---------------------------------------------------------------- Forms core
FROM core AS forms-core
USER root
COPY --chmod=0755 forms-native.sh /tmp/forms-native.sh
RUN /tmp/forms-native.sh && rm -f /tmp/forms-native.sh
USER aem
# In install/ at build time -> installed on the first start, before any /packages content
# (start.sh only copies packages after the Forms bundles are active).
COPY --chown=aem:aem forms/ /aem/crx-quickstart/install/

# ---------------------------------------------------------------- plain image
FROM core AS aem
ARG SDK_VERSION=unknown
ARG AEM_RUNMODE=author
ENV AEM_RUNMODE=${AEM_RUNMODE} \
    AEM_RUNMODES="${AEM_RUNMODE},local" \
    AEM_PORT=4502 \
    AEM_DEBUG=true \
    AEM_DEBUG_PORT=5005 \
    AEM_DEBUG_SUSPEND=n \
    AEM_JVM_OPTS="-Xms1g -Xmx4g" \
    AEM_SDK_VERSION=${SDK_VERSION} \
    AEM_FORMS=false
LABEL org.opencontainers.image.title="aem-sdk-${AEM_RUNMODE}" \
      com.adobe.aem.sdk.version="${SDK_VERSION}" \
      com.adobe.aem.runmode="${AEM_RUNMODE}" \
      com.adobe.aem.forms.version="none"
EXPOSE 4502 4503 5005
VOLUME ["/aem/crx-quickstart/repository", "/aem/crx-quickstart/logs"]
STOPSIGNAL SIGTERM
CMD ["/aem/start.sh"]

# ---------------------------------------------------------------- Forms image
FROM forms-core AS forms
ARG SDK_VERSION=unknown
ARG FORMS_VERSION=unknown
ARG AEM_RUNMODE=author
ENV AEM_RUNMODE=${AEM_RUNMODE} \
    AEM_RUNMODES="${AEM_RUNMODE},local" \
    AEM_PORT=4502 \
    AEM_DEBUG=true \
    AEM_DEBUG_PORT=5005 \
    AEM_DEBUG_SUSPEND=n \
    AEM_JVM_OPTS="-Xms1g -Xmx4g" \
    AEM_SDK_VERSION=${SDK_VERSION} \
    AEM_FORMS=true \
    AEM_FORMS_VERSION=${FORMS_VERSION}
LABEL org.opencontainers.image.title="aem-sdk-${AEM_RUNMODE}-forms" \
      com.adobe.aem.sdk.version="${SDK_VERSION}" \
      com.adobe.aem.runmode="${AEM_RUNMODE}" \
      com.adobe.aem.forms.version="${FORMS_VERSION}"
EXPOSE 4502 4503 5005
VOLUME ["/aem/crx-quickstart/repository", "/aem/crx-quickstart/logs"]
STOPSIGNAL SIGTERM
CMD ["/aem/start.sh"]
