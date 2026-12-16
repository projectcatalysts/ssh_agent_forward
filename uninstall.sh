#!/usr/bin/env bash
set -euo pipefail

# Remove SSH agent forwarding configuration in a running Podman VM.
# Usage: ./uninstall.sh [--compat-only] [machine-name]
# If no machine name is supplied, use Podman's default machine.

base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$base/include.sh"

execute_vm_script vm-uninstall.sh "$@"
