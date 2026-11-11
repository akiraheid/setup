#!/usr/bin/env bash
# Install the Nvidia drivers
#
# Following instructions from
# https://docs.nvidia.com/datacenter/tesla/driver-installation-guide/debian.html

set -euo pipefail

thisDir=$(dirname "$(readlink -f "$0")")
commonDir=${thisDir}

sudo=
. "${commonDir}"/check_sudo.sh

enable_extra_repos() {
    local comps="contrib non-free"
    local changed=0

    # --- deb822 format (bookworm and later) ---
    local d822=/etc/apt/sources.list.d/debian.sources
    if [ -f "$d822" ]; then
        for comp in $comps; do
            if grep -q "^Components:.*\b${comp}\b" "$d822"; then
                echo "${comp} already present in $d822."
            else
                $sudo sed -i "s/^Components:.*/& ${comp}/" "$d822"
                echo "Added ${comp} to $d822."
                changed=1
            fi
        done

    # --- legacy one-line format, only if no deb822 file exists ---
    else
        local legacy=/etc/apt/sources.list
        if [ ! -f "$legacy" ]; then
            echo "No apt sources found (checked $d822 and $legacy)." >&2
            return 1
        fi

        local tmp
        tmp=$(mktemp)
        cp "$legacy" "$tmp"

        while IFS= read -r line; do
            if [[ "$line" =~ ^[[:space:]]*(deb|deb-src)[[:space:]] ]]; then
                for comp in $comps; do
                    if ! [[ "$line" =~ (^|[[:space:]])${comp}([[:space:]]|$) ]]; then
                        line="${line} ${comp}"
                        changed=1
                    fi
                done
            fi
            printf '%s\n' "$line"
        done < "$legacy" > "$tmp"

        if [ "$changed" -eq 1 ]; then
            $sudo mv "$tmp" "$legacy"
        else
            rm -f "$tmp"
            echo "Nothing to change in $legacy."
        fi
    fi

    if [ "$changed" -eq 1 ]; then
        $sudo apt-get update
    else
        echo "All requested components already enabled; skipping update."
    fi
}

install_driver() {
	# Open kernel modules
	$sudo apt -V install -y nvidia-open

	# Compute-only (headless)
	$sudo apt -V install -y nvidia-driver-cuda nvidia-kernel-open-dkms

	# Desktop-only (no compute)
	#$sudo apt -V install nvidia-driver nvidia-kernel-open-dkms

	# Installation probably built and signed with local keys. If a key was
	# generated during the build/signing, it must be enrolled for the kernel
	# to load the compiled modules.
	#
	# Confirm SecureBoot is enabled:
	#
	#   mokutil --sb-state
	#
	# Enroll the key
	#
	#   sudo mokutil --import /var/lib/dkms/mok.pub
	#
	# Enter a password used to enroll the key after reboot.
	#
	# Reboot the system, enter the blue MOK manager screen. Select Enroll MOK >
	# Continue > Yes > Enter password.
	#
	# Verify the module was loaded.
	#
	#   sudo modprobe nvidia
	#   nvidia-smi
}

install_linux_headers() {
	$sudo apt install -y linux-headers-"$(uname -r)"
}

install_nvidia_repo() {
	local debfile
	debfile=cuda.deb
	wget -O "${debfile}" \
		https://developer.download.nvidia.com/compute/cuda/repos/debian13/x86_64/cuda-keyring_1.1-1_all.deb

	$sudo dpkg -i "${debfile}"
	$sudo apt update
}

{
	check_sudo
	install_linux_headers
	enable_extra_repos
	install_nvidia_repo
	install_driver
}
