#!/bin/bash

# --- Configuration items (change to match your environment) ---
RPI_STATIC_IP="192.168.0.XXX"
RPI_GATEWAY_IP="192.168.0.XXX"
RPI_NETMASK="24"
RPI_HOSTNAME="pve-node-X"
# ---------------------------------------------

# Exit immediately if a command exits with a non-zero status
set -e

# Simple confirmation helper
confirm() {
    # $1 = prompt
    read -r -p "$1 [y/N]: " ans
    case "$ans" in
        [Yy]*) return 0 ;;
        *) return 1 ;;
    esac
}

# 1. Password setup (comment out if you only want to run when no password is set)
echo '----- update password -----'
# WARNING: This runs the interactive `passwd` command. It will prompt for input
# and block non-interactive runs. Remove or comment out for unattended installs.
passwd

# 2. Set the hostname
hostnamectl set-hostname $RPI_HOSTNAME
# Update /etc/hosts (Proxmox requires strict hostname resolution)
# This is a simple method: remove any existing line matching the static IP
# and append a new mapping.
# WARNING: Editing /etc/hosts may affect name resolution immediately.
sed -i "/$RPI_STATIC_IP/d" /etc/hosts
echo "${RPI_STATIC_IP} ${RPI_HOSTNAME}.proxmox.com ${RPI_HOSTNAME}" >> /etc/hosts

# 3. Update the system packages
apt update && apt upgrade -y


# 4. Network configuration (migrate to ifupdown2)
# Detect NetworkManager and prompt before disabling it
if systemctl is-active --quiet NetworkManager; then
    echo "NetworkManager is active."
    if confirm "Disable NetworkManager? This may drop active connections and lock out remote access."; then
        echo "Disabling NetworkManager..."
        systemctl stop NetworkManager
        systemctl disable NetworkManager
    else
        echo "Skipping NetworkManager disable; proceed with caution."
    fi
fi

# Install ifupdown2 if missing
if ! dpkg -l ifupdown2 2>/dev/null | grep -q ^ii; then
    echo "Installing ifupdown2..."
    apt install -y ifupdown2
fi

# Determine primary network interface (best-effort)
PRIMARY_IF="$(ip route get 8.8.8.8 2>/dev/null | awk '/dev/ {for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}' || true)"
if [ -z "$PRIMARY_IF" ]; then
    PRIMARY_IF=eth0
fi

# Preserve /etc/network/interfaces.d and avoid overwriting if already configured
if grep -q "auto vmbr0" /etc/network/interfaces 2>/dev/null; then
    echo "/etc/network/interfaces already configures vmbr0 — skipping overwrite."
else
    echo "/etc/network/interfaces does not configure vmbr0."
    if confirm "Write new /etc/network/interfaces to configure vmbr0 using interface $PRIMARY_IF?"; then
        cp /etc/network/interfaces /etc/network/interfaces.bak
        mkdir -p /etc/network/interfaces.d.bak
        cp -a /etc/network/interfaces.d /etc/network/interfaces.d.bak 2>/dev/null || true

        cat <<EOF > /etc/network/interfaces
auto lo
iface lo inet loopback

iface ${PRIMARY_IF} inet manual

auto vmbr0
iface vmbr0 inet static
    address $RPI_STATIC_IP/$RPI_NETMASK
    gateway $RPI_GATEWAY_IP
    bridge-ports ${PRIMARY_IF}
    bridge-stp off
    bridge-fd 0
EOF

        echo "Wrote /etc/network/interfaces (backup at /etc/network/interfaces.bak)."
    else
        echo "Skipping writing /etc/network/interfaces."
    fi
fi
echo "# WARNING: Replacing /etc/network/interfaces may change network config"
echo "# immediately when interfaces are reloaded or on next reboot. Ensure values"
echo "# are correct to avoid losing network access."

# 5. Add Proxmox (Pxvirt) repository
# Using the lierfang.com mirror as in the referenced docs
echo "deb https://mirrors.lierfang.com/pxcloud/pxvirt bookworm main" > /etc/apt/sources.list.d/pxvirt-sources.list

# Add the repository GPG key
# WARNING: Adding an external APT repository and its GPG key requires trust
# in that third party. Verify the source and key before running on production
# systems.
curl -L https://mirrors.lierfang.com/pxcloud/lierfang.gpg -o /etc/apt/trusted.gpg.d/lierfang.gpg

# Update package lists and perform full upgrade
apt update && apt full-upgrade -y

# 6. Install Proxmox VE packages
# Install recommended packages and required tools
apt install -y proxmox-ve pve-manager qemu-server pve-cluster postfix open-iscsi
# WARNING: Installing these packages will make major changes to the system,
# enable services and may interfere with existing setups. Review package list
# before running.

# 7. Raspberry Pi specific kernel/boot settings
# Enabling cgroups (required for containers on RPi)
CMDLINE_FILE="/boot/cmdline.txt"
# On some systems (Bookworm+), the cmdline may be under /boot/firmware
if [ -f "/boot/firmware/cmdline.txt" ]; then
    CMDLINE_FILE="/boot/firmware/cmdline.txt"
fi

if ! grep -q "cgroup_memory=1" "$CMDLINE_FILE"; then
    echo "Adding cgroup settings to $CMDLINE_FILE..."
    # Append cgroup flags to the kernel command line
    # WARNING: This sed appends the flags to the end of the file/line. The
    # kernel cmdline is usually a single line; ensure this is correct and
    # that the resulting line length remains valid for boot loaders.
    if confirm "Append cgroup flags to $CMDLINE_FILE?"; then
        sed -i 's/$/ cgroup_enable=cpuset cgroup_enable=memory cgroup_memory=1/' "$CMDLINE_FILE"
    else
        echo "Skipping cgroup flags append."
    fi
else
    echo "Cgroup flags already present in $CMDLINE_FILE; skipping."
fi

# Kernel selection (kernel8.img)
# Many systems already load a 64-bit kernel by default, but ensure config.txt
CONFIG_FILE="/boot/config.txt"
if [ -f "/boot/firmware/config.txt" ]; then
    CONFIG_FILE="/boot/firmware/config.txt"
fi

# Only append kernel=kernel8.img if it's not already present
if ! grep -q "kernel=kernel8.img" "$CONFIG_FILE"; then
    # Check whether a kernel8.img file exists on the boot partition
    if [ -f "/boot/kernel8.img" ] || [ -f "/boot/firmware/kernel8.img" ]; then
        if confirm "Add 'kernel=kernel8.img' to $CONFIG_FILE?"; then
            echo "kernel=kernel8.img" >> "$CONFIG_FILE"
            echo "Added kernel=kernel8.img to $CONFIG_FILE"
        else
            echo "Skipped adding kernel=kernel8.img to $CONFIG_FILE"
        fi
    else
        echo "Warning: kernel8.img not found under /boot or /boot/firmware."
        if confirm "Proceed to add 'kernel=kernel8.img' anyway? This may cause boot failure."; then
            echo "kernel=kernel8.img" >> "$CONFIG_FILE"
        else
            echo "Skipped adding kernel=kernel8.img because file not present."
        fi
    fi
else
    echo "kernel=kernel8.img already present in $CONFIG_FILE; skipping."
fi

echo "-----------------------------------------------------"
echo "Installation Complete!"
echo "Please REBOOT your Raspberry Pi to apply changes."
echo "Web Interface: https://${RPI_STATIC_IP}:8006"
echo "-----------------------------------------------------"