#!/usr/bin/env bash
set -euo pipefail

# Install SSH agent forwarding configuration in a running Podman VM.
# Usage: ./install.sh [--compat] [machine-name]
# If no machine name is supplied, use Podman's default machine.

base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$base/include.sh"

execute_vm_script vm-install.sh "$@"
