#!/usr/bin/env bash
# Collect FaceTimeHD diagnostics in two local text files.

kernel_reader=()
with_sudo=no
case "$#:${1:-}" in
    0:) ;;
    1:--with-sudo)
        # Authorize only after system.txt is written, so a failed sudo
        # does not lose the data collected without it.
        kernel_reader=(sudo)
        with_sudo=yes
        ;;
    *)
        echo 'Usage: bash collect-camera-report.sh [--with-sudo]' >&2
        exit 2
        ;;
esac

umask 077
report_dir=$(mktemp -d "$HOME/facetimehd-report.XXXXXX") || exit 1
kernel_release=$(uname -r)

optional_command() {
    local tool=$1
    shift
    if command -v "$tool" >/dev/null; then
        "$tool" "$@"
    elif [[ -x /usr/sbin/$tool ]]; then
        "/usr/sbin/$tool" "$@"
    elif [[ -x /sbin/$tool ]]; then
        "/sbin/$tool" "$@"
    else
        # stderr, so the note is not filtered out when the output is piped
        printf '%s: not installed\n' "$tool" >&2
    fi
}

print_system() {
    local field path

    echo '=== Mac model and Linux version ==='
    for field in product_name board_name bios_version; do
        path="/sys/class/dmi/id/$field"
        if [[ -r $path ]]; then
            printf '%s: %s\n' "$field" "$(cat "$path")"
        fi
    done
    if [[ -r /etc/os-release ]]; then
        grep '^PRETTY_NAME=' /etc/os-release
    fi
    printf 'Kernel: %s\nArchitecture: %s\n' "$kernel_release" "$(uname -m)"
    printf 'Session type: %s\n' "${XDG_SESSION_TYPE:-unknown}"
    optional_command mokutil --sb-state
    if [[ -r /sys/power/mem_sleep ]]; then
        printf 'System suspend modes: %s\n' "$(cat /sys/power/mem_sleep)"
    fi
}

print_camera() {
    local pci parent node field video found=no

    echo '=== Camera PCI device ==='
    for pci in /sys/bus/pci/devices/*; do
        [[ -r $pci/vendor && -r $pci/device ]] || continue
        [[ $(cat "$pci/vendor") == 0x14e4 &&
           $(cat "$pci/device") == 0x1570 ]] || continue
        found=yes
        printf 'PCI address: %s\n' "${pci##*/}"
        if [[ -L $pci/driver ]]; then
            printf 'Bound driver: %s\n' "$(basename "$(readlink "$pci/driver")")"
        else
            echo 'No driver bound'
        fi
        for field in subsystem_vendor subsystem_device power_state power/control \
                     power/runtime_status power/runtime_usage power/runtime_active_time \
                     power/runtime_suspended_time; do
            if [[ -r $pci/$field ]]; then
                printf '%s: %s\n' "$field" "$(cat "$pci/$field")"
            fi
        done
        parent=$(dirname "$(readlink -f "$pci")")
        for node in "$pci" "$parent"; do
            if [[ -r $node/firmware_node/path ]]; then
                printf 'ACPI path for %s: %s\n' "${node##*/}" "$(cat "$node/firmware_node/path")"
            fi
        done
    done
    if [[ $found == no ]]; then
        echo 'No PCI device with ID 14e4:1570 was found in sysfs'
    fi
    optional_command lspci -Dnnk -d 14e4:1570

    echo '=== Video devices ==='
    for node in /sys/class/video4linux/video*; do
        [[ -r $node/name ]] || continue
        video="/dev/${node##*/}"
        printf '%s: %s (%s)\n' "$video" "$(cat "$node/name")" "$(readlink -f "$node/device")"
        if [[ -c $video ]]; then
            stat -c '  Permissions: %A (uid %u, gid %g)' "$video"
            if [[ ! -r $video || ! -w $video ]]; then
                echo '  The current user does not have both read and write access'
            fi
        fi
    done
}

print_driver() {
    echo '=== Loaded module and installed module ==='
    if [[ -d /sys/module/facetimehd ]]; then
        echo 'facetimehd is loaded'
        if [[ -r /sys/module/facetimehd/srcversion ]]; then
            printf 'Loaded srcversion: '
            cat /sys/module/facetimehd/srcversion
        fi
    else
        echo 'facetimehd is not loaded'
    fi

    optional_command modinfo facetimehd |
        grep -E '^(filename|version|srcversion|vermagic|depends|sig_id):'
    if [[ -r /proc/modules ]]; then
        grep -E '^(facetimehd|bdc_pci|videodev|videobuf2_[^ ]*) ' /proc/modules
    fi

    echo '=== Build environment ==='
    printf 'Kernel build directory: /lib/modules/%s/build\n' "$kernel_release"
    if [[ ! -r /lib/modules/$kernel_release/build/Makefile ]]; then
        echo 'The Makefile for the running kernel headers is not readable'
    fi
    if [[ -f dkms.conf && -f fthd_drv.c && -e .git ]]; then
        printf 'Driver source commit in the current folder: '
        optional_command git rev-parse HEAD
    fi
    optional_command cc --version | head -n 1
    optional_command make --version | head -n 1
    optional_command dkms status facetimehd
    if [[ -d /var/lib/dkms/facetimehd ]]; then
        find /var/lib/dkms/facetimehd -type f -name make.log -print
    fi
}

print_firmware() {
    local firmware_override firmware_dir blob
    local -a firmware_dirs

    echo '=== FaceTimeHD firmware and calibration hashes ==='
    firmware_override=$(cat /sys/module/firmware_class/parameters/path 2>/dev/null)
    firmware_dirs=("$firmware_override" "/lib/firmware/updates/$kernel_release"
                   /lib/firmware/updates "/lib/firmware/$kernel_release" /lib/firmware)
    if [[ -d /usr/lib/firmware && ! /usr/lib/firmware -ef /lib/firmware ]]; then
        firmware_dirs+=("/usr/lib/firmware/updates/$kernel_release"
                        /usr/lib/firmware/updates "/usr/lib/firmware/$kernel_release"
                        /usr/lib/firmware)
    fi

    for firmware_dir in "${firmware_dirs[@]}"; do
        [[ -n $firmware_dir ]] || continue
        for blob in "$firmware_dir"/facetimehd/{firmware.bin,*_01XX.dat}{,.xz,.zst}; do
            if [[ -r $blob && -f $blob ]]; then
                sha256sum "$blob"
            fi
        done
    done | sort -u
}

print_video_tools() {
    echo '=== Video software versions ==='
    optional_command v4l2-ctl --version
    optional_command pipewire --version
    optional_command wireplumber --version
    optional_command gst-launch-1.0 --version
}

# Print the camera lines from the first kernel log that has any, and set
# kernel_log_state to found, empty (a log was read without camera lines)
# or unreadable.
print_kernel_log() {
    local pattern='facetimehd|fthd_|bcwc_pcie|14e4:1570|CMPE|FWMSG|No wake signal|sifIrq'
    pattern+='|v4l2_device_register|failed to setup control handlers'
    pattern+='|module verification|Lockdown:.*module|Required key not available|Key was rejected'
    pattern+='|PM: suspend (entry|exit)'
    local reader log lines

    kernel_log_state=unreadable
    for reader in journalctl dmesg; do
        if [[ $reader == journalctl ]]; then
            log=$("${kernel_reader[@]}" journalctl -q -k -b --no-pager -o short-monotonic \
                  --no-hostname 2>/dev/null) || continue
        else
            log=$("${kernel_reader[@]}" dmesg 2>/dev/null) || continue
        fi
        # The kernel always logs during boot, so empty output means no access.
        [[ -n $log ]] || continue
        kernel_log_state=empty
        lines=$(grep -Ei "$pattern" <<<"$log") || continue
        printf '%s\n' "$lines"
        kernel_log_state=found
        return 0
    done
    return 0
}

system_file="$report_dir/system.txt"
kernel_file="$report_dir/kernel-camera.txt"
{
    print_system
    print_camera
    print_driver
    print_firmware
    print_video_tools || :
} >"$system_file" 2>&1 || exit 1

: >"$kernel_file" || exit 1
kernel_log_state=unreadable
if [[ $with_sudo == yes ]]; then
    echo 'Reading the kernel log with sudo; it may ask for your password.'
    if ! sudo -v; then
        kernel_log_state=no-sudo
    fi
fi
if [[ $kernel_log_state != no-sudo ]]; then
    print_kernel_log >"$kernel_file" || exit 1
fi
case $kernel_log_state in
    found)
        kernel_note=''
        ;;
    empty)
        kernel_note='The kernel log was read, but it has no camera messages for this boot.'
        ;;
    no-sudo)
        kernel_note='sudo authorization failed, so the kernel log was not read.'
        ;;
    *)
        if [[ $with_sudo == yes ]]; then
            kernel_note='The kernel log could not be read, even with sudo.'
        else
            kernel_note='The kernel log could not be read. Run the script again with --with-sudo to include it.'
        fi
        ;;
esac
if [[ -n $kernel_note ]]; then
    printf '%s\n' "$kernel_note" >"$kernel_file" || exit 1
    printf '%s\n' "$kernel_note"
fi

printf 'Review these files before sharing:\n%s\n%s\n' "$system_file" "$kernel_file"
