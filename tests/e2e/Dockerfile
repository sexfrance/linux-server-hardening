# A throwaway "server" for the end-to-end test: systemd as PID 1, an SSH
# server, and expect to drive the interactive questions. Used by run.sh only.
ARG BASE=debian:12
FROM ${BASE}

RUN if command -v apt-get >/dev/null 2>&1; then \
      export DEBIAN_FRONTEND=noninteractive \
      && apt-get update \
      && apt-get install -y --no-install-recommends systemd systemd-sysv dbus openssh-server \
         openssh-client iproute2 procps expect sudo ca-certificates curl \
      && apt-get clean; \
    else \
      dnf -y install systemd openssh-server openssh-clients iproute procps-ng expect sudo \
      && dnf clean all; \
    fi

# Make the container look like a KVM virtual machine to velo-harden, so the
# firewall and fail2ban steps run instead of taking their container path.
# RHEL-family images also set container=oci for PID 1; clear it.
ENV container=""
RUN printf '#!/bin/sh\nif [ "$1" = "-c" ]; then echo none; exit 1; fi\necho kvm\n' \
      >/usr/local/bin/systemd-detect-virt \
    && chmod 755 /usr/local/bin/systemd-detect-virt

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
