#!/usr/bin/env bash

# Shared VM-side definitions. The host streams this file before the
# operation script, so no additional executable file is installed in the VM.

# SELinux policy module and role identifiers.
module=ssh_agent_forward
compat_module=ssh_agent_forward_compat
role=ssh_agent_forward_r

# Existing SELinux configuration files that need to be extended.
context_dir=/etc/selinux/targeted/contexts
users=$context_dir/users/unconfined_u
defaults=$context_dir/default_type

# Configuration files managed by this installer.
sshd_conf=/etc/ssh/sshd_config.d/90-ssh-agent-forward.conf
tmp_conf=/etc/tmpfiles.d/ssh-agent-forward.conf

# Dedicated runtime directory for forwarded SSH agent sockets.
runtime=/run/ssh-agent-forward

# SELinux context mappings required to allow SSH clients to explicitly
# request the forwarding role without changing the default login context.
source_context=system_r:sshd_session_t:s0
target_context=ssh_agent_forward_r:ssh_agent_forward_t:s0
default_mapping=ssh_agent_forward_r:ssh_agent_forward_t


# Report an error and terminate the operation.
fail() {
    echo "Error: $*" >&2
    exit 1
}

# Compare the known configuration directives, ignoring comments and spacing.
# This accepts the equivalent uncommented configuration installed manually.
normalize_conf() {
    awk '{ sub(/#.*/, ""); if (NF) { $1=$1; print } }' "$1"
}
check_dropin() {
    local src=$1 dst=$2
    [[ ! -L "$dst" ]] || fail "Unexpected symlink: $dst"
    if [[ -e "$dst" ]]; then
        [[ -f "$dst" ]] || fail "Not a regular file: $dst"
        [[ $(normalize_conf "$src") == $(normalize_conf "$dst") ]] ||
            fail "Conflicting configuration: $dst"
    fi
}

# Compare the supplied CIL with the installed module, ignoring comments
# and whitespace (valid for the fixed policy distributed with this tool).
normalize() {
    sed 's/;.*//' "$1" | tr -d '[:space:]'
}


# Validate the VM and acquire a lock shared by installation and removal.
# Additional operation-specific command names may be passed as arguments.
validate_environment() {
    local cmd file
    for cmd in getenforce semodule restorecon sshd systemctl awk cmp \
        install flock stat grep sed tr cp cat mktemp rm mkdir id getent "$@"; do
        command -v "$cmd" >/dev/null || fail "Required command unavailable: $cmd"
    done
    [[ $EUID == 0 ]] || fail 'Must execute as root'
    [[ $(getenforce) == Enforcing ]] || fail 'SELinux must be enforcing'
    for file in "$users" "$defaults"; do
        [[ -f "$file" && ! -L "$file" ]] || fail "Unexpected context file: $file"
    done
    id core >/dev/null 2>&1 || fail 'Expected VM account core not found'
    getent group core >/dev/null || fail 'Expected VM group core not found'
    [[ -d /etc/ssh/sshd_config.d && -d /etc/tmpfiles.d ]] ||
        fail 'Expected configuration directories not found'
    systemctl is-active --quiet sshd || fail 'sshd is not active'
    sshd -t || fail 'Existing SSHD configuration is invalid'

    # Descriptor 9 remains open for the lifetime of the operation.
    exec 9>/run/lock/ssh-agent-forward-install.lock
    flock -n 9 || fail 'Another installation or uninstallation is running'
}

# Copy staged inputs into the private root-owned working directory.
# Call only after creating work and registering the operation's cleanup trap.
prepare_configuration() {
    local file
    for file in "$module.cil" "$compat_module.cil" 90-ssh-agent-forward.conf ssh-agent-forward.tmpfiles.conf; do
        install -m 0600 "$stage/$file" "$work/$file"
    done
    check_dropin "$work/90-ssh-agent-forward.conf" "$sshd_conf"
    check_dropin "$work/ssh-agent-forward.tmpfiles.conf" "$tmp_conf"
}

# Reject unexpected policy priorities or a different installed policy.
# Set had_module for the requested module; keep the extracted CIL in work.
# Use a local module identifier so the base module variable is preserved.
validate_policy() {
    local module=$1

    # The forwarding policy is managed at priority 400.
    #
    # Reject an installation at any other priority to avoid introducing
    # multiple versions of the same module or overriding an existing
    # module unintentionally.
    if awk -v m="$module" '
        $2 == m && $1 != 400 { found=1 }
        END { exit !found }
    ' "$work/modules"; then

        fail "Module $module exists at an unexpected priority"
    fi

    # If the policy is already installed, extract its CIL representation
    # and compare it with the supplied policy.
    #
    # Retain an identical installed module. A different policy requires
    # an explicit upgrade decision rather than automatic replacement.
    had_module=0

    if awk -v m="$module" '
        $1 == 400 && $2 == m { found=1 }
        END { exit !found }
    ' "$work/modules"; then

        had_module=1

        (
            cd "$work"
            mkdir -p old
            cd old
            semodule -X 400 --cil -E "$module"
        )

        [[ $(normalize "$work/old/$module.cil") == \
           $(normalize "$work/$module.cil") ]] ||
            fail "Installed policy $module differs from supplied policy; review before installation or removal"
    fi
}

# Validate both modules before modifying the VM, even in default mode.
validate_policies() {
    local base_present
    semodule -lfull > "$work/modules"
    validate_policy "$module"
    base_present=$had_module
    validate_policy "$compat_module"
    had_compat=$had_module
    had_module=$base_present
}

# Validate the runtime directory without modifying it. Uninstallation
# additionally checks its label and each socket before deleting anything.
validate_runtime() {
    [[ ! -L "$runtime" ]] || fail "Unexpected symlink: $runtime"
    if [[ -e "$runtime" ]]; then
        [[ -d "$runtime" && $(stat -c '%U:%G:%a' "$runtime") == core:core:700 ]] ||
            fail 'Unexpected runtime directory ownership or permissions'
    fi
}

# Preserve the original context mappings for operation-specific rollback.
backup_contexts() {
    cp -p -- "$users" "$work/users.old"
    cp -p -- "$defaults" "$work/defaults.old"
}

# Apply prepared mappings while retaining the existing file metadata.
# Set the change flags before writing so rollback can restore partial writes.
apply_contexts() {
    if ! cmp -s "$users" "$work/users.new"; then
        changed_users=1
        cat "$work/users.new" > "$users"
    fi
    if ! cmp -s "$defaults" "$work/defaults.new"; then
        changed_defaults=1
        cat "$work/defaults.new" > "$defaults"
    fi
}
