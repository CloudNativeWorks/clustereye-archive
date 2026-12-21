# Image for scripts/test-upgrade.sh: a server-like base with what install.sh
# leaves behind, plus PostgreSQL (tests/backup.sh starts it), python3, git,
# sudo and systemd-analyze, which only the tests use.
ARG BASE=ubuntu:24.04
FROM ${BASE}
RUN if command -v apt-get >/dev/null; then \
      apt-get update -qq \
      && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
         ca-certificates curl gettext-base git gnupg nginx openssl postgresql procps python3 sudo systemd util-linux \
      && rm -rf /var/lib/apt/lists/*; \
    else \
      dnf install -y -q --allowerasing \
         curl diffutils findutils gettext git gnupg2 nginx openssl postgresql-server procps-ng python3 sudo systemd tar util-linux \
      && dnf clean all; \
    fi \
 && rm -f /etc/nginx/sites-enabled/default \
 && sed -i '/^    server {/,/^    }/d' /etc/nginx/nginx.conf
ENV PATH=/repo/scripts/test-upgrade/fakes:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
