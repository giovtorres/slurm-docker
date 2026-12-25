# Multi-stage Dockerfile for all-in-one Slurm container on Rocky Linux 9 or 10
# Stage 1: Build Slurm RPMs
# Stage 2: Runtime image with bash entrypoint
# Privilege dropping uses setpriv (util-linux, part of every EL @core install)

ARG SLURM_VERSION
ARG ROCKY_VERSION=10

# ============================================================================
# Stage 1: Build Slurm RPMs
# ============================================================================
FROM rockylinux/rockylinux:${ROCKY_VERSION} AS builder

ARG SLURM_VERSION
ARG ROCKY_VERSION
ARG TARGETARCH

# Enable CRB and EPEL, install build dependencies
# slurmrestd HTTP parser, per platform:
# - RL9: native http-parser
# - RL10 + Slurm >= 26.05: native llhttp (http_parser/llhttp_parser plugin)
# - RL10 + Slurm < 26.05: EL10 dropped http-parser and llhttp support was not
#   backported to 25.x, so install the EL9 http-parser RPMs as a workaround
#   (https://support.schedmd.com/show_bug.cgi?id=21801)
RUN set -ex \
    && echo -e "retries=10\ntimeout=60" >> /etc/dnf/dnf.conf \
    && RPM_ARCH=$(case "${TARGETARCH}" in \
         amd64) echo "x86_64" ;; \
         arm64) echo "aarch64" ;; \
         *) echo "Unsupported architecture: ${TARGETARCH}" && exit 1 ;; \
       esac) \
    && SLURM_MM=$(echo "${SLURM_VERSION}" | awk -F. '{printf "%d%02d", $1, $2}') \
    && USE_LLHTTP=no \
    && if [ "${ROCKY_VERSION}" = "10" ] && [ "${SLURM_MM}" -ge 2605 ]; then USE_LLHTTP=yes; fi \
    && dnf makecache \
    && dnf -y install dnf-plugins-core epel-release wget \
    && crb enable \
    && dnf makecache \
    && if [ "${ROCKY_VERSION}" = "10" ] && [ "${USE_LLHTTP}" = "no" ]; then \
         dnf -y install \
           https://download.rockylinux.org/pub/rocky/9/AppStream/${RPM_ARCH}/os/Packages/h/http-parser-2.9.4-6.el9.${RPM_ARCH}.rpm \
           https://download.rockylinux.org/pub/rocky/9/CRB/${RPM_ARCH}/os/Packages/h/http-parser-devel-2.9.4-6.el9.${RPM_ARCH}.rpm; \
       fi \
    && dnf -y install \
       $( [ "${ROCKY_VERSION}" = "9" ] && echo "http-parser http-parser-devel" ) \
       $( [ "${USE_LLHTTP}" = "yes" ] && echo "llhttp-devel" ) \
       autoconf \
       automake \
       bzip2 \
       dbus-devel \
       freeipmi-devel \
       gcc \
       gcc-c++ \
       git \
       gtk2-devel \
       hwloc-devel \
       json-c-devel \
       libcurl-devel \
       libyaml-devel \
       lua-devel \
       lz4-devel \
       make \
       mariadb-devel \
       munge \
       munge-devel \
       ncurses-devel \
       numactl-devel \
       openssl-devel \
       pam-devel \
       perl \
       pkgconf \
       pkgconf-pkg-config \
       python3 \
       python3-devel \
       readline-devel \
       rpm-build \
       rpmdevtools \
       libjwt-devel \
       hdf5-devel \
       rrdtool-devel \
       man2html \
    && dnf clean all \
    && rm -rf /var/cache/dnf

RUN rpmdev-setuptree
COPY rpmbuild/slurm.rpmmacros /root/.rpmmacros

# Download and build Slurm RPMs
# Architecture: Docker TARGETARCH (amd64, arm64) -> RPM arch (x86_64, aarch64)
RUN set -ex \
    && RPM_ARCH=$(case "${TARGETARCH}" in \
         amd64) echo "x86_64" ;; \
         arm64) echo "aarch64" ;; \
         *) echo "Unsupported: ${TARGETARCH}" && exit 1 ;; \
       esac) \
    && wget -O /root/rpmbuild/SOURCES/slurm-${SLURM_VERSION}.tar.bz2 \
       https://download.schedmd.com/slurm/slurm-${SLURM_VERSION}.tar.bz2 \
    && rpmbuild -ta /root/rpmbuild/SOURCES/slurm-${SLURM_VERSION}.tar.bz2 \
    && ls -lh /root/rpmbuild/RPMS/${RPM_ARCH}/

# ============================================================================
# Stage 2: Runtime image
# ============================================================================
FROM rockylinux/rockylinux:${ROCKY_VERSION}

LABEL org.opencontainers.image.source="https://github.com/giovtorres/slurm-docker" \
      org.opencontainers.image.title="slurm-docker" \
      org.opencontainers.image.description="All-in-one Slurm Docker container" \
      maintainer="Giovanni Torres"

ARG SLURM_VERSION
ARG ROCKY_VERSION
ARG TARGETARCH

# Install runtime dependencies
# slurmrestd HTTP parser runtime lib, per platform:
# - RL9: native http-parser
# - RL10 + Slurm >= 26.05: native llhttp (AppStream)
# - RL10 + Slurm < 26.05: EL9 http-parser RPM workaround
#   (https://support.schedmd.com/show_bug.cgi?id=21801)
RUN set -ex \
    && echo -e "retries=10\ntimeout=60" >> /etc/dnf/dnf.conf \
    && RPM_ARCH=$(case "${TARGETARCH}" in \
         amd64) echo "x86_64" ;; \
         arm64) echo "aarch64" ;; \
         *) echo "Unsupported: ${TARGETARCH}" && exit 1 ;; \
       esac) \
    && SLURM_MM=$(echo "${SLURM_VERSION}" | awk -F. '{printf "%d%02d", $1, $2}') \
    && USE_LLHTTP=no \
    && if [ "${ROCKY_VERSION}" = "10" ] && [ "${SLURM_MM}" -ge 2605 ]; then USE_LLHTTP=yes; fi \
    && dnf makecache \
    && dnf -y update \
    && dnf -y install dnf-plugins-core epel-release wget \
    && crb enable \
    && dnf makecache \
    && if [ "${ROCKY_VERSION}" = "10" ] && [ "${USE_LLHTTP}" = "no" ]; then \
         dnf -y install \
           https://download.rockylinux.org/pub/rocky/9/AppStream/${RPM_ARCH}/os/Packages/h/http-parser-2.9.4-6.el9.${RPM_ARCH}.rpm; \
       fi \
    && dnf -y install \
       $( [ "${ROCKY_VERSION}" = "9" ] && echo "http-parser" ) \
       $( [ "${USE_LLHTTP}" = "yes" ] && echo "llhttp" ) \
       bash \
       bash-completion \
       bzip2 \
       gcc \
       gettext \
       git \
       hdf5 \
       hwloc \
       json-c \
       jq \
       libaec \
       libyaml \
       lua \
       lz4 \
       mariadb \
       mariadb-server \
       munge \
       numactl \
       perl \
       procps-ng \
       psmisc \
       python3 \
       python3-devel \
       readline \
       util-linux \
       vim-enhanced \
       libjwt \
       openssh-server \
       openssh-clients \
       google-authenticator \
       passwd \
       xz \
    && dnf clean all \
    && rm -rf /var/cache/dnf

# Install Slurm RPMs
COPY --from=builder /root/rpmbuild/RPMS/*/*.rpm /tmp/rpms/
RUN set -ex \
    && dnf -y install \
       /tmp/rpms/slurm-[0-9]*.rpm \
       /tmp/rpms/slurm-perlapi-*.rpm \
       /tmp/rpms/slurm-slurmctld-*.rpm \
       /tmp/rpms/slurm-slurmd-*.rpm \
       /tmp/rpms/slurm-slurmdbd-*.rpm \
       /tmp/rpms/slurm-slurmrestd-*.rpm \
       /tmp/rpms/slurm-contribs-*.rpm \
       /tmp/rpms/slurm-devel-*.rpm \
    && rm -rf /tmp/rpms \
    && dnf clean all

# Create users, munge key, and directories
RUN set -x \
    && groupadd -r --gid=990 slurm \
    && useradd -r -g slurm --uid=990 slurm \
    && groupadd -r --gid=991 slurmrest \
    && useradd -r -g slurmrest --uid=991 slurmrest \
    && chmod 0755 /etc \
    && if [ "${ROCKY_VERSION}" = "10" ]; then /sbin/mungekey --create; else create-munge-key; fi \
    && chown munge:munge /etc/munge/munge.key \
    && chmod 0400 /etc/munge/munge.key \
    && mkdir -m 0755 -p \
        /var/run/slurm \
        /var/spool/slurm \
        /var/lib/slurm \
        /var/log/slurm \
        /etc/slurm \
        /data \
    && chown slurm:slurm \
        /var/run/slurm \
        /var/spool/slurm \
        /var/lib/slurm \
        /var/log/slurm \
        /etc/slurm

# Copy Slurm configuration files (version-specific selection)
COPY config/ /tmp/slurm-config/
RUN set -ex \
    && MAJOR_MINOR=$(echo ${SLURM_VERSION} | cut -d. -f1,2) \
    && echo "Using Slurm config for ${MAJOR_MINOR}" \
    && cp /tmp/slurm-config/${MAJOR_MINOR}/slurm.conf /etc/slurm/slurm.conf \
    && cp /tmp/slurm-config/common/slurmdbd.conf /etc/slurm/slurmdbd.conf \
    && cp /tmp/slurm-config/common/cgroup.conf /etc/slurm/cgroup.conf \
    && chown slurm:slurm /etc/slurm/slurm.conf /etc/slurm/cgroup.conf /etc/slurm/slurmdbd.conf \
    && chmod 644 /etc/slurm/slurm.conf /etc/slurm/cgroup.conf \
    && chmod 600 /etc/slurm/slurmdbd.conf \
    && rm -rf /tmp/slurm-config

# SSH: generate host keys, install default passwordless config, remove root password
COPY config/common/sshd_config /etc/ssh/sshd_config
RUN set -ex \
    && ssh-keygen -A \
    && mkdir -p /run/sshd /root/.ssh \
    && chmod 700 /root/.ssh

COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

EXPOSE 22 6817 6819 6820

WORKDIR /data

VOLUME ["/var/lib/mysql", "/var/log/slurm", "/data"]

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
