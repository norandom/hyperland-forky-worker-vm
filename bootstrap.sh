#!/usr/bin/env bash
# bootstrap.sh: local deployment. Prepares THIS machine so the pyinfra deploy can target itself
# over SSH, then runs the deploy. Idempotent; safe to re-run. See README.md, "Local deployment".
#
# Steps: prerequisites (apt) -> uv -> SSH key login to yourself -> passwordless sudo -> uv sync ->
# deploy. Everything is done as the invoking user; sudo is used only for apt, the sshd service and
# (after a y/N question) one /etc/sudoers.d drop-in.
#
# A default Debian install has neither sudo nor openssh-server, and when a root password was set
# during installation the first user is NOT given sudo. Then there is no sudo to install things with:
# step 1 falls back to root via one `su -c` (root password asked once) that installs the packages,
# starts sshd and gives the user sudo (passwordless drop-in after a y/N question, else group sudo).
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: ./bootstrap.sh [options] [pyinfra options]

Prepares this machine for a local deployment (the deploy runs over SSH to the machine itself),
then runs: uv run pyinfra inventory.py deploy.py [pyinfra options]

Steps, each one skipped when already fine:
  1. apt prerequisites: openssh-server openssh-client curl ca-certificates sudo; sshd enabled + running.
     Without sudo rights (a Debian install with a root password set leaves the first user without
     sudo) all of this is done as root through one `su -c` (root password asked once), which also
     gives you sudo
  2. uv in ~/.local/bin (Astral installer, as tasks/user_tools.py does it on targets)
  3. SSH key login to yourself: key in ~/.ssh, authorized_keys, known_hosts; proven with BatchMode
  4. passwordless sudo (the deploy needs it); offers a validated /etc/sudoers.d drop-in
  5. uv sync, then the deploy (after a confirmation)

Options:
  --no-deploy   prepare only; do not run the deploy
  -y, --yes     answer yes to the sudo drop-in and to the deploy question (also passes --yes to pyinfra)
  -h, --help    this text
Any other option goes to pyinfra, e.g. ./bootstrap.sh --dry   (no confirmation, changes nothing)

Environment:
  TARGET_HOSTS  an address of THIS machine, one only (default: 127.0.0.1)
  TARGET_USER   the account to deploy to (default: you; must be you)
EOF
}

# --- output ------------------------------------------------------------------------------------
say() { printf '%-5s  %s\n' "$1" "$2"; }       # tags: ok (already fine), done (changed), note
warn() { printf 'warn   %s\n' "$*" >&2; }
die() { printf 'bootstrap.sh: %s\n' "$*" >&2; exit 1; }

# --- arguments ---------------------------------------------------------------------------------
no_deploy=0
assume_yes=0
pyinfra_args=()
while (($#)); do
    case $1 in
        -h|--help) usage; exit 0 ;;
        --no-deploy) no_deploy=1 ;;
        -y|--yes) assume_yes=1 ;;
        --) shift; pyinfra_args+=("$@"); break ;;
        *) pyinfra_args+=("$1") ;;
    esac
    shift
done
dry=0
for arg in "${pyinfra_args[@]}"; do
    if [ "$arg" = "--dry" ]; then dry=1; fi
done

# --- who, where --------------------------------------------------------------------------------
[ "$(id -u)" -ne 0 ] || die "do not run this as root: it sets up your own account (SSH key, sudo, uv). Run it as the desktop user."

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
for f in inventory.py deploy.py pyproject.toml; do
    [ -f "$f" ] || die "$f not found next to bootstrap.sh"
done
say ok "repo: $(pwd -P)"

current_user=$(id -un)
target_host=${TARGET_HOSTS:-127.0.0.1}
target_user=${TARGET_USER:-$current_user}

case $target_host in
    *,*|*[[:space:]]*|'') die "TARGET_HOSTS must be one address of this machine (got '$target_host'). For other hosts use: TARGET_HOSTS=... TARGET_USER=... uv run pyinfra inventory.py deploy.py" ;;
esac
[ "$target_user" = "$current_user" ] || die "TARGET_USER is '$target_user' but you are '$current_user'. A local deploy logs in as you (the SSH user is also the desktop user); run bootstrap.sh as that user instead."

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

# Is this address (or name) one of this machine's? Guards against deploying somewhere else by typo.
is_this_machine() {
    local host=$1 ip mine
    case $host in localhost|127.*|::1) return 0 ;; esac
    mine=$( { hostname -I 2>/dev/null || true; } | tr ' ' '\n')   # variable, not a pipe into grep -q: pipefail + SIGPIPE
    while read -r ip; do
        case $ip in 127.*|::1) return 0 ;; esac
        if grep -qxF -- "$ip" <<<"$mine"; then return 0; fi
    done < <(getent ahosts "$host" 2>/dev/null | awk '{print $1}' | sort -u)
    return 1
}
is_this_machine "$target_host" || die "$target_host is not an address of this machine. bootstrap.sh is for local deployment; for other hosts use: TARGET_HOSTS=$target_host TARGET_USER=... uv run pyinfra inventory.py deploy.py"
say ok "target: $target_user@$target_host (this machine)"

# --- 1. prerequisites ----------------------------------------------------------------------------
# The sudoers drop-in (also used by step 4). Named 10-hypr-deploy-<user> so that it sorts BEFORE
# zz-hypr-away: sudo reads /etc/sudoers.d in lexical order and the last match wins, and the away
# lock (tasks/away.py, files/sbin/hypr-away, docs/away-lock.md) writes zz-hypr-away with PASSWD: ALL
# after 10 minutes without an RDP session. A NOPASSWD entry that sorts after it would silently switch
# the lock off (the README's old zz-<user>-nopasswd did for user names after "hypr-away").
safe_user=${target_user//[^A-Za-z0-9_-]/_}
dropin_name=10-hypr-deploy-$safe_user
dropin_path=/etc/sudoers.d/$dropin_name

dropin_text() {
    printf '# Managed by bootstrap.sh (hyperland-forky-worker-vm): the deploy runs with sudo -n.\n'
    printf '# Named 10-... so it sorts BEFORE zz-hypr-away: sudoers.d is read in lexical order, the last match\n'
    printf '# wins, and the away lock (tasks/away.py) writes zz-hypr-away (PASSWD: ALL) while no RDP session\n'
    printf '# is connected. Remove this file to go back to a sudo password.\n'
    printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$target_user"
}

as_root() { if [ -t 0 ]; then sudo "$@"; else sudo -n "$@"; fi; }

pkg_installed() {
    local st
    # shellcheck disable=SC2016  # dpkg-query format string, not a shell expansion
    st=$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || true)
    [ "$st" = installed ]
}

# Does this user have a working sudo? Passwordless, or a member of sudo/admin (then sudo asks for
# the password). Debian installs with a root password set leave the first user without it.
have_sudo_rights() {
    local groups
    command -v sudo >/dev/null 2>&1 || return 1
    if sudo -n true >/dev/null 2>&1; then return 0; fi
    groups=$(id -nG)
    case " $groups " in *" sudo "*|*" admin "*) return 0 ;; esac
    return 1
}

# Listed as a member of GROUP in /etc/group (which a session started earlier does not know about).
in_group_database() {
    local members
    members=$(getent group "$1" | cut -d: -f4)
    case ",$members," in *",$target_user,"*) return 0 ;; esac
    return 1
}

missing_pkgs=()
sshd_ready=0
sudo_declined=0

prereq_state() {
    local pkg
    missing_pkgs=()
    for pkg in openssh-server openssh-client curl ca-certificates sudo; do
        pkg_installed "$pkg" || missing_pkgs+=("$pkg")
    done
    sshd_ready=0
    if { systemctl is-active --quiet ssh.service || systemctl is-active --quiet ssh.socket; } &&
       { systemctl is-enabled --quiet ssh.service || systemctl is-enabled --quiet ssh.socket; }; then
        sshd_ready=1
    fi
}

# write_root_script FILE DROPIN: everything that needs root in one POSIX sh script, so `su -c` asks for
# the root password once. DROPIN=1: the passwordless sudoers drop-in (validated with visudo -cf before
# it is renamed into place); 0: only add the user to group sudo.
write_root_script() {
    local file=$1 dropin=$2
    {
        printf 'set -eu\n'
        printf 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin; export PATH\n'
        if ((${#missing_pkgs[@]})); then
            printf 'export DEBIAN_FRONTEND=noninteractive\n'
            printf 'apt-get update -q\n'
            printf 'apt-get install -y -q --no-install-recommends %s\n' "${missing_pkgs[*]}"
        fi
        if ((!sshd_ready || ${#missing_pkgs[@]})); then
            printf 'systemctl enable --now ssh.service\n'
        fi
        if ((dropin)); then
            printf "cat > '%s.tmp' <<'SUDOERS_EOF'\n" "$dropin_path"
            dropin_text
            printf 'SUDOERS_EOF\n'
            printf "chmod 440 '%s.tmp'\n" "$dropin_path"
            printf "if visudo -cqf '%s.tmp'; then mv '%s.tmp' '%s'; else rm -f '%s.tmp'; echo 'sudoers drop-in rejected by visudo' >&2; exit 1; fi\n" \
                "$dropin_path" "$dropin_path" "$dropin_path" "$dropin_path"
        else
            printf "usermod -aG sudo '%s'\n" "$target_user"
        fi
    } >"$file"
}

# No sudo to use: do the root work through su (needs the root password and a terminal).
prereqs_via_su() {
    say note "no sudo rights for $target_user (Debian leaves the first user without sudo when a root password was set during installation, and a default install has no sudo package at all)"
    local want_dropin=1 answer=""
    if ((!assume_yes)) && [ -t 0 ]; then
        printf 'Give %s passwordless sudo via %s ("NOPASSWD: ALL"; the deploy needs it)? [y/N] ' "$target_user" "$dropin_path" >&2
        read -r answer || true
        case $answer in [yY]|[yY][eE][sS]) ;; *) want_dropin=0 ;; esac
    fi
    write_root_script "$scratch/root.sh" "$want_dropin"
    if [ ! -t 0 ]; then
        {
            printf 'bootstrap.sh: no terminal, so su cannot ask for the root password. As root (su -, or a console login) run:\n\n'
            sed 's/^/    /' "$scratch/root.sh"
            printf '\nthen re-run ./bootstrap.sh.\n'
        } >&2
        exit 1
    fi
    local sudo_what="group sudo"
    if ((want_dropin)); then sudo_what="sudoers drop-in"; fi
    say note "root work through su (asks for the root password once): ${missing_pkgs[*]:-no packages}${missing_pkgs[*]:+, }sshd, $sudo_what"
    su root -c "sh '$scratch/root.sh'" || die "the root commands failed (wrong root password, or root has no password: then use a console login as root and run the commands in $scratch/root.sh)"
    if ((want_dropin)); then
        say 'done' "root work done: packages, sshd, $dropin_path"
    else
        sudo_declined=1
        say 'done' "root work done: packages, sshd; $target_user added to group sudo (needs a new login to take effect)"
    fi
}

step_prereqs() {
    command -v apt-get >/dev/null 2>&1 || die "apt-get not found: the deploy targets Debian (forky)."
    prereq_state
    if have_sudo_rights; then
        if ((${#missing_pkgs[@]})); then
            say note "installing with apt: ${missing_pkgs[*]} (sudo may ask for your password)"
            as_root env DEBIAN_FRONTEND=noninteractive apt-get update -q || die "apt-get update failed"
            as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "${missing_pkgs[@]}" || die "apt-get install failed"
            say 'done' "installed: ${missing_pkgs[*]}"
        else
            say ok "packages present: openssh-server openssh-client curl ca-certificates sudo"
        fi
        if ((sshd_ready)); then
            say ok "sshd enabled and running"
        else
            as_root systemctl enable --now ssh.service || die "could not enable/start sshd (systemctl status ssh)"
            say 'done' "sshd enabled and started"
        fi
    elif ((${#missing_pkgs[@]} == 0 && sshd_ready)) && in_group_database sudo; then
        die "you are in group sudo already, but this login session predates it. Log out and in again (or: su - $target_user), then re-run."
    else
        prereqs_via_su
    fi
}

# --- 2. uv -----------------------------------------------------------------------------------------
# Same method as tasks/user_tools.py on the targets: Astral's installer into ~/.local/bin without
# touching shell rc files (UV_NO_MODIFY_PATH=1, UV_INSTALL_DIR). The repo pins no uv version or
# checksum, so neither does this; the installer is downloaded to a file first, then run.
step_uv() {
    local bin_dir=$HOME/.local/bin
    case ":$PATH:" in *":$bin_dir:"*) ;; *) PATH=$bin_dir:$PATH; export PATH ;; esac
    if command -v uv >/dev/null 2>&1; then
        say ok "uv present: $(uv --version) ($(command -v uv))"
        return
    fi
    say note "installing uv into $bin_dir"
    curl -fsSL --retry 3 -o "$scratch/uv-install.sh" https://astral.sh/uv/install.sh || die "could not download https://astral.sh/uv/install.sh"
    env UV_NO_MODIFY_PATH=1 UV_INSTALL_DIR="$bin_dir" sh "$scratch/uv-install.sh" --quiet || die "the uv installer failed"
    command -v uv >/dev/null 2>&1 || die "uv installed but not found in $bin_dir"
    say 'done' "installed $(uv --version) in $bin_dir (not added to your shell rc; this run has it on PATH)"
}

# --- 3. SSH to yourself ------------------------------------------------------------------------------
ssh_dir=$HOME/.ssh
known_hosts=$ssh_dir/known_hosts
authorized_keys=$ssh_dir/authorized_keys

# Same login pyinfra will do: BatchMode (never prompts), host key must already be known.
ssh_self() {
    ssh -n -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes "$target_user@$target_host" "$@"
}

# append_line FILE LINE: add LINE unless an identical line is there (fixes a missing final newline).
# Returns 0 when it appended, 1 when the line was already present.
append_line() {
    local file=$1 line=$2
    [ -e "$file" ] || : >"$file"
    if grep -qxF -- "$line" "$file"; then return 1; fi
    if [ -s "$file" ] && [ -n "$(tail -c1 "$file")" ]; then printf '\n' >>"$file"; fi
    printf '%s\n' "$line" >>"$file"
}

# Finds an existing default-named key that ssh/pyinfra will try by themselves and that works without
# a prompt: no passphrase, or loaded in ssh-agent. Sets key_path / key_pub; key_seen=1 if any key file
# exists (then no new key is generated, an existing one is never touched).
key_path=""
key_pub=""
key_seen=0
find_key() {
    local name path agent fp
    agent=$(ssh-add -l 2>/dev/null || true)
    for name in id_ed25519 id_ecdsa id_rsa; do
        path=$ssh_dir/$name
        [ -f "$path" ] || continue
        key_seen=1
        if ssh-keygen -y -P '' -f "$path" >/dev/null 2>&1; then          # no passphrase
            if [ -f "$path.pub" ]; then key_pub=$(head -n1 "$path.pub"); else key_pub=$(ssh-keygen -y -P '' -f "$path"); fi
        elif [ -f "$path.pub" ]; then                                       # passphrase: only via the agent
            fp=$(ssh-keygen -lf "$path.pub" | awk '{print $2}')
            grep -qF -- "$fp" <<<"$agent" || continue
            key_pub=$(head -n1 "$path.pub")
        else
            continue
        fi
        key_path=$path
        return 0
    done
    return 1
}

ssh_failure() {  # ssh_failure ERROUTPUT: explain a failed self-login and stop
    {
        printf 'bootstrap.sh: SSH login %s@%s failed. ssh said:\n' "$target_user" "$target_host"
        printf '%s\n' "$1" | sed 's/^/    /'
        case $1 in
            *"HOST IDENTIFICATION HAS CHANGED"*|*"Host key verification failed"*)
                printf 'The host key in %s for %s does not match this machine (an old entry, e.g. from another host behind the same address).\n' "$known_hosts" "$target_host"
                printf 'If you are sure, remove it and re-run:  ssh-keygen -R %s\n' "$target_host" ;;
            *)
                printf 'Check: ssh -v %s@%s true\n' "$target_user" "$target_host"
                printf '  - sshd settings that can lock you out: sudo sshd -T | grep -Ei "^(port|allowusers|allowgroups|pubkeyauthentication|authorizedkeysfile) "\n'
                printf '  - modes: your home must not be group/world-writable, ~/.ssh 700, ~/.ssh/authorized_keys 600\n'
                printf '  - a passphrase-protected key must be loaded in ssh-agent (ssh-add) so pyinfra can use it\n' ;;
        esac
    } >&2
    exit 1
}

step_ssh() {
    mkdir -p "$ssh_dir"
    chmod 700 "$ssh_dir"

    # Host key of this machine for the target address, so the first connection never asks.
    [ -e "$known_hosts" ] || : >"$known_hosts"
    if ssh-keygen -F "$target_host" -f "$known_hosts" >/dev/null 2>&1; then
        say ok "known_hosts has $target_host"
    else
        local scanned line added=0
        scanned=$(ssh-keyscan -T 5 -t ed25519,ecdsa,rsa "$target_host" 2>/dev/null || true)
        [ -n "$scanned" ] || die "no SSH host key from $target_host:22. Is sshd listening? (systemctl status ssh; ss -tlnp | grep :22)"
        while IFS= read -r line; do
            if append_line "$known_hosts" "$line"; then added=$((added + 1)); fi
        done <<<"$scanned"
        say 'done' "recorded $added host key(s) for $target_host in known_hosts"
    fi

    local out
    if out=$(ssh_self true 2>&1); then
        say ok "SSH key login to $target_user@$target_host already works"
        return
    fi
    case $out in
        *"HOST IDENTIFICATION HAS CHANGED"*|*"Host key verification failed"*) ssh_failure "$out" ;;
    esac

    if find_key; then
        say ok "using existing key $key_path"
    elif ((key_seen)); then
        die "you have an SSH key in $ssh_dir but it is protected by a passphrase and not loaded in ssh-agent, so nothing can use it unattended. Load it (eval \"\$(ssh-agent -s)\"; ssh-add) and re-run, or log in once by hand."
    else
        key_path=$ssh_dir/id_ed25519
        ssh-keygen -q -t ed25519 -N '' -C "$target_user@$(hostname) (bootstrap.sh)" -f "$key_path"
        key_pub=$(head -n1 "$key_path.pub")
        say 'done' "created $key_path (ed25519, no passphrase: it opens this account, keep ~/.ssh private)"
    fi

    local ktype kb64
    read -r ktype kb64 _ <<<"$key_pub"
    [ -e "$authorized_keys" ] || : >"$authorized_keys"
    chmod 600 "$authorized_keys"
    if grep -qF -- "$ktype $kb64" "$authorized_keys"; then
        say ok "public key already in authorized_keys"
    else
        append_line "$authorized_keys" "$key_pub" || true
        say 'done' "added the public key to authorized_keys"
    fi

    if out=$(ssh_self true 2>&1); then
        say ok "SSH key login to $target_user@$target_host works (ssh -o BatchMode=yes)"
    else
        ssh_failure "$out"
    fi
}

# --- 4. sudo -----------------------------------------------------------------------------------------
# The deploy runs everything with `sudo -n`; the drop-in name and its ordering are explained in step 1.

sudo_manual_instructions() {
    cat >&2 <<EOF
Do this once, as root (su -, or a console login):
    printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' '$target_user' > $dropin_path
    chmod 440 $dropin_path
    visudo -cf $dropin_path
then re-run ./bootstrap.sh. (Name it so it sorts before zz-hypr-away; see docs/away-lock.md.)
EOF
}

install_dropin() {
    local tmp=$scratch/sudoers
    dropin_text >"$tmp"
    # Staged under a name sudo ignores (it skips files with a dot), validated, then renamed into place.
    sudo install -m 440 -o root -g root "$tmp" "$dropin_path.tmp" || return 1
    if sudo visudo -cqf "$dropin_path.tmp"; then
        sudo mv -- "$dropin_path.tmp" "$dropin_path"
    else
        sudo rm -f -- "$dropin_path.tmp"
        return 1
    fi
}

step_sudo() {
    if ssh_self sudo -n true >/dev/null 2>&1; then
        say ok "passwordless sudo works over SSH"
        return
    fi
    if ((sudo_declined)); then
        cat >&2 <<EOF
bootstrap.sh: $target_user is in group sudo now, but the deploy needs PASSWORDLESS sudo (it runs 'sudo -n').
Log out and in again (so the group takes effect), then re-run ./bootstrap.sh: it offers the drop-in then,
with your sudo password. Or create it as root yourself:
EOF
        sudo_manual_instructions
        exit 1
    fi
    if [ -e /run/hypr-away/locked ]; then
        cat >&2 <<EOF
bootstrap.sh: sudo asks for a password because the away lock is engaged (hypr-away: no RDP session for
10 minutes, docs/away-lock.md). A sudoers drop-in cannot help: zz-hypr-away sorts last and wins.
Connect over RDP (it unlocks within seconds), or release the lock by hand and re-run:
    sudo systemctl stop hypr-away && sudo rm -f /etc/sudoers.d/zz-hypr-away /run/hypr-away/locked && sudo sysctl -w kernel.yama.ptrace_scope=0
(the deploy starts hypr-away again; it locks again 10 minutes after the deploy if nobody connects over RDP).
EOF
        exit 1
    fi
    cat >&2 <<EOF
sudo for $target_user needs a password. The deploy runs every system change with 'sudo -n', so it
needs passwordless sudo. (This also gives anything running as $target_user root, which is the
design of this thin client; the away lock takes it away while nobody is connected over RDP.)
EOF
    if [ ! -t 0 ]; then
        sudo_manual_instructions
        exit 1
    fi
    local answer=""
    if ((assume_yes)); then
        answer=y
    else
        printf 'Install %s with "%s ALL=(ALL:ALL) NOPASSWD: ALL"? [y/N] ' "$dropin_path" "$target_user" >&2
        read -r answer || true
    fi
    case $answer in
        [yY]|[yY][eE][sS]) ;;
        *) sudo_manual_instructions; exit 1 ;;
    esac
    install_dropin || { sudo_manual_instructions; die "could not install $dropin_path (is $target_user allowed to use sudo at all?)"; }
    if ssh_self sudo -n true >/dev/null 2>&1; then
        say 'done' "installed $dropin_path; passwordless sudo works over SSH"
    else
        die "$dropin_path is in place but sudo still asks for a password: a later sudoers entry overrides it. See: sudo -l; sudo grep -rn $target_user /etc/sudoers /etc/sudoers.d"
    fi
}

# --- 5. uv sync, warning, deploy ------------------------------------------------------------------------
step_sync() {
    uv sync --quiet || die "uv sync failed"
    say ok "uv sync: pyinfra environment ready (.venv)"
}

# What the deploy will do to this very machine. Facts only; the lists mirror tasks/*.py.
print_warning() {
    local codename="" desktops=() pkg graphical=0
    # shellcheck source=/dev/null
    codename=$(. /etc/os-release 2>/dev/null && printf '%s' "${VERSION_CODENAME:-}") || true
    # tasks/base.py purges these
    for pkg in task-desktop task-gnome-desktop task-kde-desktop task-xfce-desktop task-lxqt-desktop \
               task-cinnamon-desktop task-mate-desktop gnome-core gnome-shell plasma-desktop plasma-workspace \
               gdm3 sddm lightdm; do
        if pkg_installed "$pkg"; then desktops+=("$pkg"); fi
    done
    case ${XDG_SESSION_TYPE:-} in x11|wayland|mir) graphical=1 ;; esac
    [ -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] || graphical=1

    {
        printf '\nThis deploys onto THIS machine (%s, %s@%s). It is built for a dedicated thin-client VM. It will:\n' "$(hostname)" "$target_user" "$target_host"
        if [ "$codename" != forky ]; then
            printf '  - apt: replace the Debian sources with forky and run a full upgrade (this machine reports "%s")\n' "${codename:-unknown}"
        else
            printf '  - apt: rewrite /etc/apt/sources.list.d/debian.sources (forky) and full-upgrade if that changed\n'
        fi
        printf '  - purge GNOME/KDE/XFCE/... desktop tasks and display managers (gdm3, sddm, lightdm) if present\n'
        printf '  - install the snitchd egress firewall (eBPF; monitor mode: logs, blocks nothing; LAN and loopback always allowed)\n'
        printf '  - sshd: write /etc/ssh/sshd_config.d/50-debian-hypr.conf with PermitRootLogin yes and PasswordAuthentication yes\n'
        printf '    (switch ssh_root_password_login in group_data/all.py); key login keeps working\n'
        printf '  - set tty1 autologin for %s and start Hyprland from ~/.profile on tty1\n' "$target_user"
        printf '  - /etc/fstab noatime,commit=60; kernel cmdline mitigations=off audit=0 + serial console (after a reboot); /tmp as RAM tmpfs\n'
        printf '  - disable cups, avahi, bluetooth, ModemManager, power-profiles-daemon; add zram swap, sysctls, module blacklist\n'
        printf '  - away lock: 10 minutes without an RDP session and sudo asks for a password again (re-runs of the deploy\n'
        printf '    on this machine then need an RDP session first, or the password); see docs/away-lock.md\n'
        printf 'It takes about 15 minutes and wants a reboot afterwards.\n'
        if ((${#desktops[@]})); then
            printf '\nWARNING: installed here and about to be purged: %s\n' "${desktops[*]}"
            printf '  Purging a display manager ends the graphical session, and this terminal with it, in the middle of the\n'
            printf '  upgrade. Run the deploy from a text console (Ctrl+Alt+F3) or over SSH from another machine, not from\n'
            printf '  inside the desktop%s.\n' "$( ((graphical)) && printf ' (you are in a graphical session now)')"
        fi
        printf '\n'
    } >&2
}

confirm_deploy() {
    if ((assume_yes)); then return 0; fi
    [ -t 0 ] || die "refusing to deploy without confirmation: stdin is not a terminal. Pass -y/--yes to confirm."
    printf 'Deploy to this machine now? pyinfra will show the planned changes and ask once more. [y/N] ' >&2
    local answer=""
    read -r answer || true
    case $answer in [yY]|[yY][eE][sS]) return 0 ;; esac
    return 1
}

# --- run -------------------------------------------------------------------------------------------------
step_prereqs
step_uv
step_ssh
step_sudo
step_sync

if ((no_deploy)); then
    say 'done' "prepared (--no-deploy); deploy later with: TARGET_HOSTS=$target_host TARGET_USER=$target_user uv run pyinfra inventory.py deploy.py"
    exit 0
fi

if ((!dry)); then
    print_warning
    confirm_deploy || { say note "not deploying; everything is prepared, re-run when ready"; exit 1; }
fi

cmd=(uv run pyinfra inventory.py deploy.py)
if ((assume_yes && !dry)); then cmd+=(--yes); fi
say note "TARGET_HOSTS=$target_host TARGET_USER=$target_user ${cmd[*]} ${pyinfra_args[*]}"
rc=0
env TARGET_HOSTS="$target_host" TARGET_USER="$target_user" "${cmd[@]}" "${pyinfra_args[@]}" || rc=$?
if ((rc)); then die "the deploy failed (exit $rc); it is idempotent, fix the cause and re-run ./bootstrap.sh"; fi
if ((!dry)); then
    say 'done' "deployed. Reboot once (kernel options, limits), then connect with RDP as $target_user."
    say note "RDP password: cat ~/.config/hypr-rdp/password"
fi
