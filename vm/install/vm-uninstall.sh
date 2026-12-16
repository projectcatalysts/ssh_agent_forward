#!/usr/bin/env bash
set -euo pipefail

# Remove the SSH agent forwarding configuration installed by install.sh.
# Runs as root inside the Podman VM; argument 1 is the staging directory.
stage=$1
mode=${2:-default}
case "$mode" in
    default|compat-only) ;;
    *) fail "Invalid uninstallation mode: $mode" ;;
esac

# Common definitions are supplied by the host before this script.
validate_environment ps ss rmdir
validate_runtime

# Refuse removal while any process occupies the forwarding domain.
# Also check for listeners in the directory, including unconfined tests.
check_idle() {
    local processes listeners
    processes=$(ps -eZ)
    if grep -q ':ssh_agent_forward_t:' <<< "$processes"; then
        fail 'Forwarding processes are still running; terminate them first'
    fi
    listeners=$(ss -xapn)
    if grep -Fq "$runtime/" <<< "$listeners"; then
        fail 'Unix sockets in the forwarding directory are still in use'
    fi
}
check_idle

# ============================================================
# Validate ownership of managed configuration
# ============================================================

work=$(mktemp -d /tmp/ssh-agent-forward-uninstall.XXXXXXXX)

# ============================================================
# Rollback and working directory cleanup
# ============================================================

changed_users=0
changed_defaults=0
removed_sshd=0
removed_tmp=0
removed_runtime=0
committed=0

# Restore configuration on failure before the final policy removal.
# Stale socket files are intentionally not recreated.
cleanup() {
    local rc=$?
    trap - EXIT
    set +e
    if (( rc != 0 && ! committed )); then
        echo 'Uninstallation failed; restoring modified configuration.' >&2
        local rollback_failed=0
        if (( changed_users )); then cat "$work/users.old" > "$users" || rollback_failed=1; fi
        if (( changed_defaults )); then cat "$work/defaults.old" > "$defaults" || rollback_failed=1; fi
        if (( removed_tmp )); then cp -a -- "$work/tmp.old" "$tmp_conf" || rollback_failed=1; fi
        if (( removed_runtime )); then
            install -d -m 0700 -o core -g core "$runtime" && restorecon "$runtime" || rollback_failed=1
        fi
        if (( removed_sshd )); then
            cp -a -- "$work/sshd.old" "$sshd_conf" && sshd -t && systemctl reload sshd || rollback_failed=1
        fi
        if (( rollback_failed )); then
            echo "Rollback incomplete; backups retained in $work" >&2
            exit "$rc"
        fi
    fi
    rm -rf -- "$work"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

prepare_configuration
validate_policies

# Remove the optional policy independently, leaving the original
# policy, context mappings, configuration and runtime directory intact.
if [[ $mode == compat-only ]]; then
    if (( had_compat )); then
        check_idle
        semodule -X 400 -r "$compat_module"
        committed=1
        printf '\nSSH agent forwarding compatibility policy removed.\n'
    else
        committed=1
        printf '\nSSH agent forwarding compatibility policy is not installed.\n'
    fi
    exit 0
fi

# Only remove a directory with the expected ownership and label.
# Accept stale forwarding sockets, but refuse unknown files or labels.
shopt -s nullglob dotglob
if [[ -e "$runtime" ]]; then
    [[ $(stat -c '%C' "$runtime") == system_u:object_r:ssh_agent_forward_dir_t:s0 ]] ||
        fail 'Unexpected runtime directory security label'
    for file in "$runtime"/*; do
        [[ ! -L "$file" && -S "$file" && $(stat -c '%U:%G' "$file") == core:core ]] ||
            fail "Unexpected runtime entry: $file"
        [[ $(stat -c '%C' "$file") == *:object_r:ssh_agent_forward_socket_t:s0 ]] ||
            fail "Unexpected socket security label: $file"
    done
fi

# ============================================================
# Prepare surgical removal of SELinux mappings
# ============================================================

# Remove only our context token from the SSHD session line, preserving
# the other entries and their original order and whitespace.
awk -v src="$source_context" -v dst="$target_context" '
    $1 == src {
        count++
        for (i=2; i<=NF; i++) if ($i == dst) found++
        if (found > 1) exit 2
        if (found) {
            if (match($0, "[[:blank:]]+" dst "([[:blank:]]|$)")) {
                tail=substr($0, RSTART+RLENGTH)
                sep=substr($0, RSTART+RLENGTH-1, 1)
                $0=substr($0, 1, RSTART-1) (tail != "" ? sep tail : "")
            }
        }
    }
    { print }
    END { if (count != 1) exit 2 }
' "$users" > "$work/users.new" || fail 'Unexpected SSHD session context mapping'

# Remove only the exact forwarding role mapping; reject conflicting ones.
awk -v dst="$default_mapping" '
    $1 ~ /^ssh_agent_forward_r:/ {
        if ($1 != dst || NF != 1 || ++found > 1) exit 2
        next
    }
    { print }
' "$defaults" > "$work/defaults.new" || fail 'Conflicting forwarding role default type'

backup_contexts
if [[ -e "$sshd_conf" ]]; then cp -a -- "$sshd_conf" "$work/sshd.old"; fi
if [[ -e "$tmp_conf" ]]; then cp -a -- "$tmp_conf" "$work/tmp.old"; fi

# ============================================================
# Remove configuration and runtime directory
# ============================================================

# Withdraw the selectable login context before removing its policy.
apply_contexts

# Recheck that the forwarding service is idle before removing sockets.
check_idle
if [[ -e "$sshd_conf" ]]; then
    removed_sshd=1
    rm -- "$sshd_conf"
    sshd -t
    systemctl reload sshd
fi
if [[ -e "$tmp_conf" ]]; then
    removed_tmp=1
    rm -- "$tmp_conf"
fi

# Remove only validated stale sockets and then the empty directory.
# Never recursively remove the runtime directory.
if [[ -d "$runtime" ]]; then
    check_idle
    for file in "$runtime"/*; do
        [[ ! -L "$file" && -S "$file" && $(stat -c '%U:%G' "$file") == core:core ]] ||
            fail "Unexpected runtime entry: $file"
        [[ $(stat -c '%C' "$file") == *:object_r:ssh_agent_forward_socket_t:s0 ]] ||
            fail "Unexpected socket security label: $file"
        rm -- "$file"
    done
    rmdir -- "$runtime"
    removed_runtime=1
fi

# Remove both policies last, dependent module first, in one semodule
# transaction so failure cannot leave only part of the policy removed.
# A successful policy removal is the commit point of the uninstallation.
remove_args=()
if (( had_compat )); then
    remove_args+=(-r "$compat_module")
fi
if (( had_module )); then
    remove_args+=(-r "$module")
fi
if (( ${#remove_args[@]} )); then
    echo 'Removing SELinux policy module(s)...'
    echo 'Note: The libsemanage message about removing the last module is normal.'
    semodule -X 400 "${remove_args[@]}"
fi

committed=1
printf '\nSSH agent forwarding uninstalled.\n'
