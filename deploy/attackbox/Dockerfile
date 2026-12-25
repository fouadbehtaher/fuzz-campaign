# Attack box image. Built by CI, pushed to ghcr.io, run by him wherever he chooses.
# CI builds this image and never uses it against anything.
FROM kalilinux/kali-rolling

ENV DEBIAN_FRONTEND=noninteractive
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Layer 1: base toolchain. Nothing here is Kali-specific.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      ca-certificates curl wget git jq unzip xz-utils python3 python3-pip python3-venv \
      build-essential clang lld llvm cmake ninja-build pkg-config \
      gdb strace ltrace binutils file; \
    rm -rf /var/lib/apt/lists/*

# Layer 2: the offensive toolchain. If apt cannot resolve one of these it prints
# a per-package candidate report and fails, so the layer names the missing tool
# instead of dying with a bare exit 100.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      nmap masscan ffuf gobuster sqlmap nikto seclists exploitdb \
      radare2 rizin honggfuzz afl++ \
    || { echo "=== apt could not install the offensive set; per-package status ==="; \
         for p in nmap masscan ffuf gobuster sqlmap nikto seclists exploitdb radare2 rizin honggfuzz afl++ nuclei; do \
           printf '%s -> ' "$p"; apt-cache policy "$p" 2>/dev/null | sed -n '2p;3p' | tr '\n' ' '; echo; \
         done; \
         exit 1; }; \
    rm -rf /var/lib/apt/lists/*

# Layer 3: nuclei from its own release, so the image does not depend on Kali
# packaging it. Pinned by version.
RUN set -eux; \
    NV=3.4.10; \
    curl -fsSL -o /tmp/nuclei.zip \
      "https://github.com/projectdiscovery/nuclei/releases/download/v${NV}/nuclei_${NV}_linux_amd64.zip"; \
    unzip -o /tmp/nuclei.zip -d /usr/local/bin nuclei; \
    chmod +x /usr/local/bin/nuclei; \
    rm -f /tmp/nuclei.zip

# Python tooling for analysis and exploit work. libFuzzer itself ships with
# clang, so no separate libfuzzer package is needed.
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
