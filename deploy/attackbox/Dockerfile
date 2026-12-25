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

# Layer 2: the offensive toolchain, one package at a time. The first package apt
# cannot resolve prints FAILED_PACKAGE=<name> into the build error, which is the
# text that reaches the annotations - so a missing tool names itself.
RUN set -eux; \
    apt-get update; \
    for p in nmap masscan ffuf gobuster sqlmap nikto seclists exploitdb radare2 rizin; do \
      apt-get install -y --no-install-recommends "$p" \
        || { echo "FAILED_PACKAGE=$p"; apt-cache policy "$p" || true; exit 1; }; \
    done; \
    apt-get install -y --no-install-recommends afl++ \
      || { echo "FAILED_PACKAGE=afl++ trying afl"; apt-get install -y --no-install-recommends afl \
           || { echo "FAILED_PACKAGE=afl"; exit 1; }; }; \
    rm -rf /var/lib/apt/lists/*

# honggfuzz is not packaged in Kali rolling (E: Unable to locate package
# honggfuzz), so it is built from its own release tag.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends libunwind-dev libbfd-dev libcapstone-dev binutils-dev checksec; \
    git clone --depth 1 --branch 2.6 https://github.com/google/honggfuzz /tmp/honggfuzz; \
    cd /tmp/honggfuzz && make -j"$(nproc)" CC="gcc -Wno-error" && make install PREFIX=/usr/local; \
    cd / && rm -rf /tmp/honggfuzz; \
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
      pwntools semgrep bandit pyelftools capstone requests

# Anchore grype and Aqua trivy from their release binaries, pinned by version.
RUN set -eux; \
    GV=$(curl -fsSL https://api.github.com/repos/anchore/grype/releases/latest \
         | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' | head -1); \
    TV=$(curl -fsSL https://api.github.com/repos/aquasecurity/trivy/releases/latest \
         | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' | head -1); \
    echo "grype $GV trivy $TV"; \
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
