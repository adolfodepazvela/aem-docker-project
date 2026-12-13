# aem-sdk-ui: tools to run ./aemctl and the web UI server inside a container
# (git + ssh: dispatcher config deploys from a git repository; ca-certificates: Google sign-in).
# The repo itself is bind-mounted at the SAME absolute path as on the host (so compose bind mounts
# written by aemctl stay valid for the Docker daemon); server.py and aemctl are read from that mount.
FROM docker:28.4.0-cli

RUN apk add --no-cache bash jq python3 coreutils findutils grep sed gawk util-linux iproute2 \
                       curl unzip tar gzip ncurses \
                       git openssh-client ca-certificates openssl

ENV HOME=/tmp \
    UI_PORT=9000 \
    UI_LISTEN=127.0.0.1

ENTRYPOINT []
CMD ["sh", "-c", "exec python3 -u \"$AEMCTL_ROOT/docker/ui/server.py\""]
