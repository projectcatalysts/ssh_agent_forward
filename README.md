# SSH agent forwarding for Podman on macOS

Securely expose a macOS SSH agent to Linux containers running in a Podman machine, without copying private keys into the VM or container, disabling SELinux, or running an additional forwarding daemon.

## Background

On macOS, Podman runs Linux containers inside a virtual machine. A Unix domain socket belonging to an SSH agent on macOS cannot simply be bind-mounted into a container through the VM's shared filesystem.

This solution uses OpenSSH remote Unix domain socket forwarding to bridge that boundary. In normal mode, a dedicated SELinux domain confines the forwarding process inside the VM, while Podman's existing container security configuration remains in place. An optional compatibility mode is described below.

## Architecture

```text
macOS                          Podman Linux VM
┌─────────────────┐           ┌──────────────────────────────────────┐
│ SSH agent       │           │ Confined SSH forwarding process      │
│ (private keys)  │◄── SSH ──►│ ssh_agent_forward_t                  │
└─────────────────┘           │             │                        │
                              │ /run/ssh-agent-forward/<name>.sock   │
                              │             │ individual bind mount  │
                              │             ▼                        │
                              │ Container: /ssh-agent                │
                              │ SSH_AUTH_SOCK=/ssh-agent             │
                              └──────────────────────────────────────┘
```

The SSH client establishes a remote Unix domain socket listener within the VM. Requests from the container are forwarded over the SSH connection to the macOS agent. The agent performs cryptographic operations locally; private keys are not transferred.

## Security model (normal mode)

- SELinux remains enforcing, including for the dedicated forwarding domain.
- The forwarding process uses the selectable role `ssh_agent_forward_r` and domain `ssh_agent_forward_t`.
- Forwarded sockets are created under `/run/ssh-agent-forward`, owned by `core:core` with directory mode `0700`.
- SELinux assigns dedicated types to the runtime directory and its sockets.
- Containers receive access through an explicit bind mount of an individual socket. No privileged container, custom MCS categories, `:Z` relabelling or disabled container labelling is required.
- Shell execution, access to the user's home directory and creation of forwarding sockets under `/tmp` have been tested and denied in the forwarding domain.

**Trust boundary:** this is not per-container cryptographic authorisation or per-execution SELinux isolation. A container deliberately granted access to another forwarding socket may use it. Users with sufficient VM or Podman management privileges can bypass the intended mount isolation. An exposed agent can perform signing operations with its available keys, so expose only the identities required by a trusted workload and keep the tunnel lifetime short. Prefer a dedicated agent for each build or execution.

The SSHD setting `StreamLocalBindUnlink yes` applies globally in the VM. It permits replacement of existing socket paths, including those belonging to an active listener. Use unique socket names for concurrent executions and do not mount the entire runtime directory into containers.

## Requirements

- macOS with Podman and an existing, running Linux Podman machine.
- Fedora CoreOS-style VM with the SELinux targeted policy, enforcing mode, OpenSSH, systemd and the `core` account/group.
- Working `podman machine ssh` access with non-interactive `sudo`.
- A running macOS SSH agent with `SSH_AUTH_SOCK` set.

Validated on the Fedora CoreOS Podman environment using Fedora 43 SELinux policy and OpenSSH 10.0p1, including an AMD64 Linux container on the macOS host. An explicitly selected compatibility mode has also been functionally tested on Fedora 45 (see below). Other VM images and policy versions have not been validated.

## Installation

From this directory:

```sh
./install.sh
```

For a specific Podman machine:

```sh
./install.sh podman-machine-default
```

The installer validates the environment, stages the configuration, installs the SELinux module at priority 400, extends the existing login context and default type mappings, configures systemd-tmpfiles, and validates and reloads SSHD. It preserves the existing default SSH login context.

Installation is idempotent and refuses conflicting managed configuration or a different installed policy version. Rollback is best-effort, not transactional. The installer does not install additional packages or change global SELinux enforcement.

Verify the installation:

```sh
podman machine ssh '
    getenforce
    ls -ldZ /run/ssh-agent-forward
    sudo -n semodule -lfull | grep ssh_agent_forward
'
```

Expected: `Enforcing`, a directory owned by `core:core` with mode `0700` and context `system_u:object_r:ssh_agent_forward_dir_t:s0`, and a priority 400 `ssh_agent_forward` module.

The runtime directory is automatically recreated at VM startup by systemd-tmpfiles. The policy grants the tmpfiles domain the permissions required to create and configure it.

## Optional Fedora 45 compatibility mode

On the tested Fedora 45 Podman VM (OpenSSH `10.5p1-1.fc45.aarch64`,
SELinux targeted policy `45.24-1.fc45.noarch`), OpenSSH accepted the
role-qualified username but the forwarding process remained in
`sshd_session_t` instead of transitioning to `ssh_agent_forward_t`.
The normal forwarding policy alone did not work in that environment.

If affected, explicitly opt in:

```sh
./install.sh --compat
# Or target a specific VM:
./install.sh --compat podman-machine-default
```

This installs the unchanged base policy and a separate priority 400
`ssh_agent_forward_compat` module. The latter adds four policy statements:
permissions for `sshd_session_t` to manage forwarding sockets, automatic
socket labelling in the forwarding directory, and permission for
`container_t` to connect to `sshd_session_t` Unix stream sockets.
No client-side changes, additional daemon or disabled container labelling
are required. Repeated installation validates both policies; a normal
installation refuses to silently retain an installed compatibility module.

**Security trade-off:** this mode does not restore the dedicated forwarding
process confinement. On the tested VM, `sshd_session_t` and `sshd_auth_t`
were permissive even though SELinux was globally enforcing. The `connectto`
permission is domain-wide, not restricted to the forwarding directory;
other accessible SSH session sockets may therefore be affected, subject to
filesystem, SELinux and other access controls. The normal-mode restrictions
on the forwarding process (including shell and home-directory access) must
not be assumed in this mode. Use only where these residual risks are accepted.

Mount only an individual, uniquely named socket into a trusted container.
Although the tested container could not enumerate the forwarding directory,
it could access a known socket name when the entire directory was mounted.
Nomination relies on selective bind mounting, not secrecy of socket names or
per-container SELinux isolation. Do not mount the entire directory.

The four policy statements were manually tested on 16 December 2026:
normal container labelling, automatic socket labelling, agent enumeration,
cryptographic signing and verification, denial without a socket mount,
and loss of agent access after disconnect (stale socket files remained).
MIXT's existing Cryptage build also compiled and archived all eight target
variants. Release tagging stopped because the repository was not clean.
Concurrent independent agents and the packaged compatibility installer
have not yet been validated; this is not a comprehensive security audit.

To retire the workaround, stop forwarding connections and containers using
them, then run:

```sh
./uninstall.sh --compat-only
# Or target a specific VM:
./uninstall.sh --compat-only podman-machine-default
```

This removes only the compatibility policy, retaining all normal-mode
configuration. Revalidate the actual SSH process context and normal
forwarding behaviour after an OpenSSH or policy update before relying on
restored confinement. Full uninstallation removes both modules.

## Usage

### 1. Discover the SSH connection parameters

```sh
podman machine inspect --format '{{json .SSHConfig}}'
```

Use the returned `IdentityPath`, `Port` and `RemoteUsername`. The examples below assume the validated local Podman machine configuration with username `core` and a loopback SSH endpoint. The port can change; do not hard-code it in automation.

### 2. Establish the forwarding tunnel

Set `identity_path` and `ssh_port` to the values obtained above:

```sh
identity_path="$HOME/.local/share/containers/podman/machine/machine"
ssh_port=63346  # Example only; use the inspected port.
remote_socket="/run/ssh-agent-forward/agent-$$.sock"

ssh -i "$identity_path" \
    -p "$ssh_port" \
    -o BatchMode=yes \
    -o ExitOnForwardFailure=yes \
    -l core/ssh_agent_forward_r \
    -R "$remote_socket:$SSH_AUTH_SOCK" \
    -N 127.0.0.1
```

The role-qualified username requests the dedicated SELinux context. In normal mode verify that the process actually transitions; compatibility mode does not guarantee this. No explicit MCS categories are needed. Use a trusted SSH host key; do not disable host-key verification. Keep the connection running for the duration of the workload. Note the value of `remote_socket` for use in the next terminal (or export it before launching a managed workload).

### 3. Run a container with the forwarded agent

In another terminal, set `remote_socket` to the exact path used above. Replace `your-build-image` with a trusted image containing the OpenSSH client utilities:

```sh
podman run --rm \
    -v "$remote_socket:/ssh-agent" \
    -e SSH_AUTH_SOCK=/ssh-agent \
    --entrypoint /bin/sh \
    your-build-image \
    -c 'ssh-add -l'
```

The source path is inside the Linux VM, not on macOS. `The agent has no identities.` indicates successful communication with an empty agent (the command returns a nonzero status in that case).

For a cryptographic sign-and-verify test with a loaded agent:

```sh
ssh-add -L | podman run --rm -i \
    -v "$remote_socket:/ssh-agent" \
    -e SSH_AUTH_SOCK=/ssh-agent \
    --entrypoint /bin/sh \
    your-build-image \
    -c 'cat > /tmp/test.pub &&
        ssh-add -l &&
        ssh-add -T /tmp/test.pub &&
        echo "Signing test successful"'
```

Only public keys are transferred for this test. The image must have a functional `PATH`, `cat`, and an OpenSSH version supporting `ssh-add -T`.

### 4. Terminate the tunnel

Stop the container and terminate the SSH connection (Ctrl+C for the foreground example). OpenSSH may leave a stale socket file behind. Reusing a path after the previous tunnel has terminated is supported; a VM reboot also clears the runtime directory. Do not remove or replace a socket belonging to a live tunnel.

For programmatic use, allocate a unique socket name, verify tunnel readiness before starting the container, and manage the SSH subprocess and socket lifetime with the agent. `ExitOnForwardFailure` detects initial forwarding failure but is not by itself a positive readiness notification to a supervising process.

## Uninstallation

Terminate all forwarding connections and containers using the sockets, then run:

```sh
./uninstall.sh
```

Optionally supply the Podman machine name as for installation.

The uninstaller checks for active forwarding processes and sockets, verifies managed configuration against the supplied files, removes only the forwarding-specific context mappings and drop-ins, removes validated stale sockets and the runtime directory, and finally removes the SELinux module(s), including the compatibility module if installed.

The following message from libsemanage is normal when the only installed version of the module is removed:

```text
libsemanage.semanage_direct_remove_key: Removing last ssh_agent_forward module (no other ssh_agent_forward module exists at another priority).
```

Uninstallation is idempotent. Do not initiate new forwarding sessions during removal. Retain the original configuration files for uninstallation; a different policy version requires explicit review.

## Project structure

```text
ssh_agent_forward/
├── README.md
├── LICENSE
├── include.sh
├── install.sh
├── uninstall.sh
└── vm/
    ├── config/
    │   ├── ssh_agent_forward.cil
    │   ├── ssh_agent_forward_compat.cil
    │   ├── 90-ssh-agent-forward.conf
    │   └── ssh-agent-forward.tmpfiles.conf
    └── install/
        ├── vm-include.sh
        ├── vm-install.sh
        └── vm-uninstall.sh
```

The host scripts share staging and SSH orchestration in `include.sh`. The VM scripts share environment and policy validation in `vm-include.sh`. Shared VM code and the selected operation are streamed into a privileged Bash process; scripts do not need to be installed permanently inside the VM.

## Managed VM configuration

| Component | Location or identifier |
| --- | --- |
| SELinux module | `ssh_agent_forward` (priority 400) |
| Optional compatibility module | `ssh_agent_forward_compat` (priority 400) |
| Login context mapping | `/etc/selinux/targeted/contexts/users/unconfined_u` |
| Role default type | `/etc/selinux/targeted/contexts/default_type` |
| SSHD drop-in | `/etc/ssh/sshd_config.d/90-ssh-agent-forward.conf` |
| Tmpfiles drop-in | `/etc/tmpfiles.d/ssh-agent-forward.conf` |
| Runtime directory | `/run/ssh-agent-forward` |

## Validation

The following tests were completed on 1 December 2026:

- Confined forwarding and container access under normal SELinux enforcement and default Podman security settings.
- ED25519 identity enumeration and sign-and-verify through the forwarded agent.
- Stale socket replacement; denial of shell execution, home directory access and socket creation under `/tmp`.
- Uninstallation, verification of complete removal, repeated uninstallation and forwarding failure while uninstalled.
- Clean packaged installation, successful forwarding and signing, repeated installation, reboot persistence and functional retest following reboot.

These tests establish functionality in the tested environment; they are not a comprehensive security audit. Revalidate after changes to Podman, OpenSSH or SELinux policy.

## Troubleshooting

If remote forwarding fails, verify that the runtime directory exists, its ownership and label are correct, and the requested role is available. Inspect the SSHD journal and recent SELinux audit events:

```sh
podman machine ssh '
    sudo -n journalctl -u sshd --since "5 minutes ago" --no-pager
    sudo -n ausearch -if /var/log/audit/audit.log -m AVC,USER_AVC -ts recent
'
```

Check for active or stale sockets and use a fresh unique path when testing. If the container cannot find `ssh-add` or other utilities, check the container image's `PATH` independently of forwarding. Do not disable SELinux to resolve forwarding failures.

## MIXT integration

This configuration is independent of MIXT. The intended MIXT integration is for `SSHAgent` to own the optional forwarding tunnel and expose the VM-side socket path through `SSHAgent.ListenAddress` when forwarding is configured. Native Linux consumers continue to use the local agent socket. This integration is separate from the VM configuration. The existing MIXT integration was functionally exercised with the manually installed compatibility module on 16 December 2026.

## Licence

This project is licensed under the MIT Licence.
See [LICENSE](LICENSE) for details.