#!/usr/bin/env bash
# ==============================================================================
# build_hip.sh - Compile probe_amd.hip using ROCm hipcc
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

if ! command -v hipcc &> /dev/null; then
    echo "[-] Error: 'hipcc' compiler not found in PATH."
    echo "[*] Ensure ROCm is installed (e.g., /opt/rocm/bin/hipcc)."
    exit 1
fi

echo "[*] Compiling probe_amd.hip with hipcc..."
hipcc -O3 -std=c++17 -Wall probe_amd.hip -o probe_amd

echo "[+] Compilation successful: ${SCRIPT_DIR}/probe_amd"
echo "[*] Run via: ./probe_amd"
