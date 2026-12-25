#!/usr/bin/env bash
# Prints the version of every tool in the image, one per line.
# The workflow appends this to the job summary so the image is auditable.
set -u
p() { printf '%-14s %s\n' "$1" "$2"; }
v() { command -v "$1" >/dev/null 2>&1 && "$@" 2>&1 | head -1 || echo "not installed"; }

p nmap        "$(v nmap --version)"
p masscan     "$(v masscan --version)"
p nuclei      "$(v nuclei -version)"
p ffuf        "$(v ffuf -V)"
p gobuster    "$(v gobuster version)"
p sqlmap      "$(v sqlmap --version)"
p nikto       "$(v nikto -Version)"
p semgrep     "$(v semgrep --version)"
p bandit      "$(v bandit --version)"
p trivy       "$(v trivy --version)"
p grype       "$(v grype version)"
p checksec    "$(checksec --version 2>/dev/null | head -1 || echo 'not installed')"
p rizin       "$(v rizin -v)"
p radare2     "$(v radare2 -v)"
p pwntools    "$(python3 -c 'import pwn;print(pwn.__version__)' 2>/dev/null || echo 'not installed')"
p afl-fuzz    "$(v afl-fuzz -V)"
p honggfuzz   "$(v honggfuzz --help)"
p clang       "$(v clang --version)"
p searchsploit "$(v searchsploit -h)"
p seclists    "$(ls /usr/share/seclists 2>/dev/null | wc -l) directories under /usr/share/seclists"
