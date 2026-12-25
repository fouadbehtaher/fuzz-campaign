# Attack box image. Built by CI, pushed to ghcr.io, run by him wherever he chooses.
# CI builds this image and never uses it against anything.
FROM kalilinux/kali-rolling

ENV DEBIAN_FRONTEND=noninteractive
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl wget git jq unzip xz-utils python3 python3-pip python3-venv \
      build-essential clang lld llvm cmake ninja-build pkg-config \
      nmap masscan ffuf gobuster sqlmap nikto seclists exploitdb \
      nuclei radare2 rizin honggfuzz afl++ gdb strace ltrace binutils file \
      libfuzzer-19-dev \
 && rm -rf /var/lib/apt/lists/*

# Python tooling for analysis and exploit work.
RUN pip3 install --no-cache-dir --break-system-packages \
      pwntools semgrep bandit checksec pyelftools capstone requests

# Anchore grype and Aqua trivy from their release binaries, pinned by version.
RUN set -eux; \
    GV=0.104.0; TV=0.66.0; \
    curl -fsSL "https://github.com/anchore/grype/releases/download/v${GV}/grype_${GV}_linux_amd64.tar.gz" \
      | tar -xz -C /usr/local/bin grype; \
    curl -fsSL "https://github.com/aquasecurity/trivy/releases/download/v${TV}/trivy_${TV}_Linux-64bit.tar.gz" \
      | tar -xz -C /usr/local/bin trivy; \
    chmod +x /usr/local/bin/grype /usr/local/bin/trivy

# Nuclei templates, pinned to the release that ships with the package.
RUN nuclei -update-templates -silent || true

COPY versions.sh /opt/versions.sh
RUN chmod +x /opt/versions.sh

WORKDIR /work
ENTRYPOINT ["/bin/bash"]
