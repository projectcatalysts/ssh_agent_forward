#!/usr/bin/env bash
set -Eeuo pipefail

# Install the SSH agent forwarding policy and associated configuration
# within the Podman VM.
#
# This script is invoked by the host-side install.sh and executes as root.
# Its first argument identifies the temporary staging directory containing
# the configuration files transferred from the host.

stage=$1
mode=${2:-default}
case "$mode" in
    default|compat) ;;
    *) fail "Invalid installation mode: $mode" ;;
esac

# Common definitions are supplied by the host before this script.
validate_environment systemd-tmpfiles rmdir
validate_runtime

# Prepare a private root-owned working directory and arrange cleanup.
work=$(mktemp -d /tmp/ssh-agent-forward-install.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
prepare_configuration
validate_policies

# Never silently retain a weakened policy on an ordinary installation.
if (( had_compat )) && [[ $mode != compat ]]; then
    fail 'Compatibility policy already installed; use --compat to retain it or uninstall.sh --compat-only to remove it'
fi
if [[ $mode == compat ]]; then
    cat >&2 <<'EOF'
WARNING: Compatibility mode enabled.

OpenSSH's dedicated SELinux forwarding domain transition
is not restored by this workaround.

This mode additionally permits container_t to connect to
sshd_session_t Unix stream sockets, subject to other
applicable access controls.

Use only where these security limitations are acceptable.
EOF
fi

# ============================================================
# Prepare SELinux context mappings
# ============================================================

# Extend the existing SSHD session context mapping to include the
# forwarding role as an explicitly selectable login context.
#
# Append the new context rather than inserting it before the
# existing entries, thereby preserving the default login behaviour.
#
# Require exactly one matching source context and reject duplicate
# forwarding context entries.
#
# Prepare the updated file in the working directory; do not modify
# the live configuration until validation has completed.
awk -v src="$source_context" -v dst="$target_context" '
    $1 == src {
        count++
        found=0

        for (i=2; i<=NF; i++)
            if ($i == dst) found++

        if (found > 1) exit 2
        if (!found) $0=$0 " " dst
    }

    { print }

    END {
        if (count != 1) exit 2
    }
' "$users" > "$work/users.new" ||
    fail 'Expected exactly one SSHD session context mapping'

# Associate the forwarding role with its default process type.
#
# This allows SSH clients to specify the forwarding role without
# explicitly specifying the corresponding process type.
#
# Retain an identical existing mapping, reject conflicting or
# duplicate mappings, and append the mapping if it is absent.
awk -v role="$role" -v dst="$default_mapping" '
    $0 ~ ("^[[:space:]]*" role ":") {
        if ($1 != dst || NF != 1 || ++found > 1) exit 2
    }

    { print }

    END {
        if (!found) print dst
    }
' "$defaults" > "$work/defaults.new" ||
    fail 'Conflicting forwarding role default type'


# ============================================================
# Prepare installation rollback
# ============================================================

# Preserve the original SELinux context files so that their contents
# can be restored if a subsequent installation operation fails.
backup_contexts

# Track which configuration components are created or modified by
# this invocation.
#
# Rollback must preserve components that existed before installation.
new_sshd=0
new_tmp=0
new_module=0
new_compat=0
changed_users=0
changed_defaults=0

had_runtime=0
[[ ! -d "$runtime" ]] || had_runtime=1

# Attempt to reverse changes made by this invocation if an installation
# operation fails.
#
# Disable the ERR trap and automatic termination during rollback so that
# failure of one rollback operation does not prevent subsequent attempts.
rollback() {
    local rc=$1
    local line=$2
    local command=$3

    printf 'Installation failed at line %s (exit status %s): %s\n' \
        "$line" "$rc" "$command" >&2

    trap - ERR
    set +e

    echo 'Installation failed; reverting installer changes.' >&2

    # Remove configuration drop-ins created by this invocation.
    if (( new_sshd )); then
        rm -f -- "$sshd_conf"
    fi

    if (( new_tmp )); then
        rm -f -- "$tmp_conf"
    fi

    # Restore the original SELinux context mappings.
    if (( changed_users )); then
        cat "$work/users.old" > "$users"
    fi

    if (( changed_defaults )); then
        cat "$work/defaults.old" > "$defaults"
    fi

    # Remove a newly created runtime directory, but only if empty.
    # Never recursively remove potentially active forwarding sockets.
    if (( ! had_runtime )); then
        rmdir -- "$runtime" 2>/dev/null
    fi

    # Remove only policy installed by this invocation, in dependency order.
    if (( new_compat )); then
        semodule -X 400 -r "$compat_module"
    fi
    if (( new_module )); then
        semodule -X 400 -r "$module"
    fi

    # Restore the effective SSHD configuration if its drop-in
    # was created and subsequently removed during rollback.
    if (( new_sshd )); then
        sshd -t && systemctl reload sshd
    fi

    echo 'Check the VM configuration if any rollback command failed.' >&2
ƒ
    # Preserve the exit status of the original installation failure.
    exit "$rc"
}

# All subsequent installation operations may modify the VM.
# Activate the rollback mechanism before making these changes.
trap 'rollback "$?" "$LINENO" "$BASH_COMMAND"' ERR

# ============================================================
# Install SELinux policy
# ============================================================

# Install the forwarding policy at priority 400 if it is not
# already present.
#
# The policy defines the forwarding process domain, login role,
# dedicated runtime directory and socket types, and the permissions
# required for confined forwarding and container access.
if (( ! had_module )); then
    echo 'Installing SELinux policy...'
    semodule -X 400 -i "$work/$module.cil"
    new_module=1
fi

# The compatibility module depends on the base policy's types.
if [[ $mode == compat ]] && (( ! had_compat )); then
    echo 'Installing optional SELinux compatibility policy...'
    semodule -X 400 -i "$work/$compat_module.cil"
    new_compat=1
fi


# ============================================================
# Install SELinux context mappings
# ============================================================

# Apply the prepared context mappings only where their contents
# differ from the existing configuration.
#
# Writing into the existing files preserves their ownership,
# permissions and SELinux labels.
apply_contexts


# ============================================================
# Configure the runtime directory
# ============================================================

# Install the systemd-tmpfiles configuration so that the forwarding
# directory is recreated automatically whenever the VM starts.
if [[ ! -e "$tmp_conf" ]]; then
    new_tmp=1

    install -m 0644 \
        "$work/ssh-agent-forward.tmpfiles.conf" "$tmp_conf"

    restorecon "$tmp_conf"
fi

# Create the runtime directory immediately rather than requiring
# a VM restart, then apply the SELinux file context defined by
# the forwarding policy.
systemd-tmpfiles --create "$tmp_conf"
restorecon -v "$runtime"


# ============================================================
# Configure SSHD
# ============================================================

# Install the SSHD configuration drop-in enabling replacement
# of existing Unix domain socket paths.
#
# This allows a new forwarding connection to recover from a
# stale socket left behind by a previous connection.
if [[ ! -e "$sshd_conf" ]]; then
    new_sshd=1

    install -m 0644 \
        "$work/90-ssh-agent-forward.conf" "$sshd_conf"

    restorecon "$sshd_conf"
fi

# Validate the resulting SSHD configuration before activating it.
sshd -t

# Inspect the effective configuration to ensure that the required
# forwarding settings are enabled and have not been overridden
# by another configuration file.
sshd -T > "$work/sshd.effective"

grep -qix 'streamlocalbindunlink yes' "$work/sshd.effective"

grep -Eiq '^allowstreamlocalforwarding (yes|all|remote)$' \
    "$work/sshd.effective"

# Reload SSHD to activate the configuration without restarting
# the service or deliberately terminating existing connections.
systemctl reload sshd


# ============================================================
# Installation verification
# ============================================================

# Verify that the runtime directory has the expected ownership,
# restrictive filesystem permissions and dedicated SELinux type.
[[ $(stat -c '%U:%G:%a' "$runtime") == core:core:700 ]]

[[ $(stat -c '%C' "$runtime") == \
    system_u:object_r:ssh_agent_forward_dir_t:s0 ]]

# Confirm that SELinux remains enforcing.
[[ $(getenforce) == Enforcing ]]

# Installation has completed successfully. Disable rollback;
# the EXIT trap remains active to remove the working directory.
trap - ERR

printf '\nSSH agent forwarding installed.\n'
if [[ $mode == compat ]]; then
    echo 'Compatibility mode enabled; dedicated SSH process confinement is not assured.'
fi
ls -ldZ "$runtime"