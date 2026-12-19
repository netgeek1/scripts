#!/bin/bash
# Secure user creation script with SSH key setup and sshusers group integration
# Author: netgeek1 (Enhanced by ChatGPT)
# SCRIPT_NAME="add_sudo_user.sh"
# SCRIPT_VERSION="2025.10.28-002"
# 
# 2025.10.28-002 - Add user to share group
# 2025.10.28-001 - Original

set -euo pipefail

# Ensure script runs as root
if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root. Re-running with sudo..."
    exec sudo "$0" "$@"
fi

# Ensure the sshusers group exists
if ! getent group sshusers >/dev/null; then
    echo "Creating sshusers group..."
    groupadd sshusers
fi

# Prompt for username
read -rp "Enter new username: " username

# Validate username format
if [[ ! "$username" =~ ^[a-z_][a-z0-9_-]*[$]?$ ]]; then
    echo "Invalid username format."
    exit 1
fi

# Check if user already exists
if id "$username" &>/dev/null; then
    echo "User '$username' already exists."
else
    # Create user with bash shell and home directory
    adduser --gecos "" --shell /bin/bash "$username"
fi

# Ensure the shared group exists
shared_group="shared"
if ! getent group "$shared_group" >/dev/null; then
    echo "Creating shared group '$shared_group'..."
    groupadd "$shared_group"
fi

# Add user to sudo group (optional)
read -rp "Grant sudo access to $username? (y/n): " grant_sudo
if [[ $grant_sudo =~ ^[Yy]$ ]]; then
    usermod -aG sudo "$username"
    echo "Added $username to sudo group."
fi

# Add user to sshusers and shared groups
usermod -aG sshusers,"$shared_group" "$username"
echo "Added $username to sshusers and shared groups."

# Always add to sshusers group for SSH access
usermod -aG sshusers "$username"
echo "Added $username to sshusers group (SSH access enabled)."

# Setup SSH directory and key
ssh_dir=$(eval echo "~$username/.ssh")
authorized_keys="$ssh_dir/authorized_keys"

mkdir -p "$ssh_dir"
chmod 700 "$ssh_dir"

echo "Paste or enter SSH public key(s) for $username."
echo "(Press Ctrl+D when done):"
cat > "$authorized_keys"

chown -R "$username:$username" "$(eval echo "~$username")"
chmod 600 "$authorized_keys"

echo "SSH key(s) installed for $username."

# Ensure AllowGroups is in SSHD config
ssh_conf="/etc/ssh/sshd_config.d/99-hardening.conf"

if [[ -f "$ssh_conf" ]]; then
    if grep -q "^AllowGroups" "$ssh_conf"; then
        if ! grep -Eq "AllowGroups.*\bsshusers\b" "$ssh_conf"; then
            sed -i "s/^\(AllowGroups.*\)$/\1 sshusers/" "$ssh_conf"
            echo "Added 'sshusers' to AllowGroups."
        fi
    else
        echo "AllowGroups sshusers" >> "$ssh_conf"
        echo "Created AllowGroups directive."
    fi
else
    echo "Warning: $ssh_conf not found; please ensure SSH config includes:"
    echo "AllowGroups sshusers"
fi

# Validate SSH config
if sshd -t 2>/dev/null; then
    systemctl reload ssh
    echo "✅ SSH configuration validated and reloaded."
else
    echo "⚠️ SSH configuration test failed — please check manually."
fi

echo "✅ User '$username' created, SSH key installed, and SSH access granted via sshusers group."
