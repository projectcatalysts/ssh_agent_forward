#!/usr/bin/env bash

# Common host-side functionality for installing and uninstalling SSH
# agent forwarding in a Podman VM.
# Source this file from install.sh or uninstall.sh.

# Execute a privileged VM-side script with the supplied configuration.
# The first argument is the VM script filename; remaining arguments
# select the operation mode and optional Podman machine.
# A subshell isolates the operation's variables and EXIT cleanup trap.
execute_vm_script() (
    local script_name=$1
    shift

    local base config_dir vm_script vm_include stage file
    local mode=default machine= arg option usage
    local -a config_files ssh_cmd
    base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

    # Compatibility is an explicit opt-in, never inferred from VM versions.
    case "$script_name" in
        vm-install.sh) option=--compat ;;
        vm-uninstall.sh) option=--compat-only ;;
        *) echo "Unknown VM operation: $script_name" >&2; exit 2 ;;
    esac
    usage="Usage: $0 [$option] [machine-name]"
    for arg in "$@"; do
        case "$arg" in
            "$option")
                [[ $mode == default ]] || { echo "$usage" >&2; exit 2; }
                mode=${arg#--}
                ;;
            -*|'') echo "$usage" >&2; exit 2 ;;
            *)
                [[ -z $machine ]] || { echo "$usage" >&2; exit 2; }
                machine=$arg
                ;;
        esac
    done

    # Resolve configuration paths relative to the host scripts.
    config_dir="$base/vm/config"
    vm_script="$base/vm/install/$script_name"
    vm_include="$base/vm/install/vm-include.sh"

    # Identify the configuration files required by the VM-side operation.
    config_files=(
        ssh_agent_forward.cil
        ssh_agent_forward_compat.cil
        90-ssh-agent-forward.conf
        ssh-agent-forward.tmpfiles.conf
    )

    # Verify that all required files exist and are readable before
    # connecting to or modifying the VM.
    for file in "${config_files[@]}"; do
        [[ -f "$config_dir/$file" && -r "$config_dir/$file" ]] || {
            echo "Missing or unreadable configuration file: $config_dir/$file" >&2
            exit 1
        }
    done

    [[ -f "$vm_script" && -r "$vm_script" ]] || {
        echo "Missing or unreadable VM script: $vm_script" >&2
        exit 1
    }

    [[ -f "$vm_include" && -r "$vm_include" ]] || {
        echo "Missing or unreadable VM include: $vm_include" >&2
        exit 1
    }

    # Verify that Podman is available on the host.
    command -v podman >/dev/null || {
        echo "Podman is not installed or is not on PATH" >&2
        exit 1
    }

    # Construct the SSH command as an array to preserve argument boundaries.
    # Include the machine name if explicitly supplied.
    ssh_cmd=(podman machine ssh)
    if [[ -n $machine ]]; then
        ssh_cmd+=("$machine")
    fi

    # Create a private temporary directory inside the VM to stage the
    # configuration files before executing the VM-side operation.
    stage=$("${ssh_cmd[@]}" 'mktemp -d /tmp/ssh-agent-forward.XXXXXXXX')

    # Validate the returned directory path before incorporating it into
    # remote shell commands, particularly the cleanup command.
    [[ "$stage" =~ ^/tmp/ssh-agent-forward\.[a-zA-Z0-9]+$ ]] || {
        echo "Unexpected staging directory: $stage" >&2
        exit 1
    }

    # Remove the temporary staging directory when the host script exits,
    # regardless of whether installation succeeds or fails.
    cleanup() {
        "${ssh_cmd[@]}" "rm -rf -- '$stage'" >/dev/null 2>&1 ||
            echo "Warning: could not remove VM staging directory $stage" >&2
    }
    trap cleanup EXIT

    # Transfer each configuration file to the VM's staging directory
    # using the established Podman SSH mechanism.
    for file in "${config_files[@]}"; do
        "${ssh_cmd[@]}" "cat > '$stage/$file'" < "$config_dir/$file"
    done

    # Stream the VM-side script directly into Bash running as root
    # inside the VM. Pass the staging directory and operation mode.
    #
    # sudo -n prevents an interactive password prompt.
    # bash -s instructs Bash to read the script from standard input.
    # -- separates Bash options from the script's positional arguments.
    # Stream shared definitions first, then the selected operation.
    { cat "$vm_include" && printf '\n' && cat "$vm_script"; } |
        "${ssh_cmd[@]}" "sudo -n /bin/bash -s -- '$stage' '$mode'"
)
