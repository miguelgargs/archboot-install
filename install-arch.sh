#!/bin/bash
# Automatic Arch Linux ARM installation for a UTM virtual machine.
# Run it as root in the Archboot (aarch64) shell:  bash install-arch.sh
#
# WARNING: This script erases the full virtual disk.

# ---------------------------------------------------------------------------
# Settings. Change these values, or set them on the command line, for example:
#   KEYBOARD=de DESKTOP=none bash install-arch.sh
# ---------------------------------------------------------------------------
DISK="${DISK:-/dev/vda}"                    # Virtual disk to erase
NEW_HOSTNAME="${NEW_HOSTNAME:-arch-vm}"
NEW_USER="${NEW_USER:-arch}"
USER_PASSWORD="${USER_PASSWORD:-}"          # Empty: the script asks for it
TIMEZONE="${TIMEZONE:-Europe/Berlin}"
NEW_LOCALE="${NEW_LOCALE:-en_US.UTF-8}"
KEYBOARD="${KEYBOARD:-us}"                  # For example: us, de, es, fr
DESKTOP="${DESKTOP:-xfce}"                  # xfce, kde or none
EXTRA_PACKAGES="${EXTRA_PACKAGES:-git nano vim base-devel}"
ERASE="${ERASE:-}"                          # "yes": do not ask before the erase
MIRROR="${MIRROR:-http://mirror.archlinuxarm.org}"
# ---------------------------------------------------------------------------

set -Eeuo pipefail

TARGET=/mnt/install
PACMAN_CONF=/tmp/install-arch-pacman.conf
LOG=/tmp/install-arch.log

step() { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
trap 'printf "\nERROR: line %s failed: %s\nLog file: %s\n" "$LINENO" "$BASH_COMMAND" "$LOG" >&2' ERR

# --- Checks ----------------------------------------------------------------
[[ $EUID -eq 0 ]]             || die "Run this script as root."
[[ $(uname -m) == aarch64 ]]  || die "This is not an ARM (aarch64) system."
[[ -d /sys/firmware/efi ]]    || die "The VM did not start in UEFI mode."
[[ -b $DISK ]]                || { lsblk -d; die "$DISK does not exist. Set DISK to the correct disk."; }
[[ $NEW_USER =~ ^[a-z_][a-z0-9_-]*$ && $NEW_USER != root ]] || die "The user name is not valid: $NEW_USER"
[[ $DESKTOP =~ ^(xfce|kde|none)$ ]] || die "DESKTOP must be xfce, kde or none."

for tool in pacstrap arch-chroot pacman-key sfdisk wipefs blkid mkfs.vfat mkfs.ext4 curl; do
    command -v "$tool" >/dev/null || die "The tool '$tool' is missing in this live system."
done

curl -fsSLo /dev/null --retry 5 --retry-delay 2 --max-time 60 "$MIRROR/aarch64/core/core.db" \
    || die "Cannot connect to $MIRROR. Check the network of the VM."

# Use the selected keyboard now, so that the password is the same later.
loadkeys "$KEYBOARD" 2>/dev/null || warn "Could not load the keyboard layout '$KEYBOARD' in the live system."

# --- Questions -------------------------------------------------------------
if [[ -z $USER_PASSWORD ]]; then
    while :; do
        read -rsp "New password for user '$NEW_USER': " USER_PASSWORD; echo
        read -rsp "Type the password again: " again; echo
        [[ -n $USER_PASSWORD && $USER_PASSWORD == "$again" ]] && break
        echo "The passwords are empty or different. Try again."
    done
fi

echo
lsblk "$DISK"
echo
echo "This erases ALL data on $DISK."
if [[ $ERASE != yes ]]; then
    read -rp "Type 'yes' to continue: " answer
    [[ $answer == yes ]] || die "Stopped. No data was changed."
fi

exec > >(tee "$LOG") 2>&1

# --- Disk ------------------------------------------------------------------
step "Prepare the disk $DISK"
if mountpoint -q "$TARGET"; then umount -R "$TARGET"; fi
wipefs -af "$DISK"
sfdisk "$DISK" <<'EOF'
label: gpt
size=1GiB, type=U
type=L
EOF
udevadm settle 2>/dev/null || sleep 2

part=$DISK
if [[ $DISK =~ [0-9]$ ]]; then part="${DISK}p"; fi
mkfs.vfat -F32 -n BOOT "${part}1"
mkfs.ext4 -qF -L ROOT "${part}2"

mkdir -p "$TARGET"
mount "${part}2" "$TARGET"
mkdir -p "$TARGET/boot" "$TARGET/etc"
mount -o fmask=0077,dmask=0077 "${part}1" "$TARGET/boot"

ROOT_UUID=$(blkid -s UUID -o value "${part}2")
BOOT_UUID=$(blkid -s UUID -o value "${part}1")
[[ -n $ROOT_UUID && -n $BOOT_UUID ]] || die "Could not read the disk IDs."

# --- Base system -----------------------------------------------------------
step "Prepare pacman"
cat > "$PACMAN_CONF" <<EOF
[options]
Architecture = aarch64
SigLevel = Required DatabaseOptional
ParallelDownloads = 5
EOF
for repo in core extra alarm aur; do
    printf '\n[%s]\nServer = %s/$arch/$repo\n' "$repo" "$MIRROR" >> "$PACMAN_CONF"
done
pacman-key --init
pacman-key --populate archlinuxarm

# mkinitcpio needs this file during the kernel installation.
printf 'KEYMAP=%s\nXKBLAYOUT=%s\n' "$KEYBOARD" "$KEYBOARD" > "$TARGET/etc/vconsole.conf"

step "Install the base system"
pacstrap -K -M -C "$PACMAN_CONF" "$TARGET" \
    base linux-aarch64 archlinuxarm-keyring networkmanager sudo dosfstools e2fsprogs

step "Configure the system"
cat > "$TARGET/etc/fstab" <<EOF
UUID=$ROOT_UUID  /      ext4  rw,relatime                         0 1
UUID=$BOOT_UUID  /boot  vfat  rw,relatime,fmask=0077,dmask=0077   0 2
EOF
echo "$NEW_HOSTNAME" > "$TARGET/etc/hostname"
grep -q "^${NEW_LOCALE} " "$TARGET/etc/locale.gen" || echo "$NEW_LOCALE UTF-8" >> "$TARGET/etc/locale.gen"
echo "LANG=$NEW_LOCALE" > "$TARGET/etc/locale.conf"
ln -sf "/usr/share/zoneinfo/$TIMEZONE" "$TARGET/etc/localtime"
arch-chroot "$TARGET" locale-gen
arch-chroot "$TARGET" pacman-key --populate archlinuxarm
arch-chroot "$TARGET" systemctl enable NetworkManager systemd-timesyncd

arch-chroot "$TARGET" useradd -m -G wheel -s /bin/bash "$NEW_USER"
printf '%s:%s\n' "$NEW_USER" "$USER_PASSWORD" | arch-chroot "$TARGET" chpasswd
arch-chroot "$TARGET" passwd -l root
echo '%wheel ALL=(ALL:ALL) ALL' > "$TARGET/etc/sudoers.d/10-wheel"
chmod 0440 "$TARGET/etc/sudoers.d/10-wheel"

# --- Bootloader ------------------------------------------------------------
step "Install the bootloader (systemd-boot)"
kernel=""
for f in Image vmlinuz-linux vmlinuz-linux-aarch64; do
    if [[ -f $TARGET/boot/$f ]]; then kernel=$f; break; fi
done
initrd=""
for f in initramfs-linux.img initramfs-linux-aarch64.img; do
    if [[ -f $TARGET/boot/$f ]]; then initrd=$f; break; fi
done
[[ -n $kernel ]] || die "No kernel found in $TARGET/boot."
[[ -n $initrd ]] || die "No initramfs found in $TARGET/boot."

arch-chroot "$TARGET" bootctl --esp-path=/boot install
[[ -f $TARGET/boot/EFI/BOOT/BOOTAA64.EFI ]] || die "The bootloader file is missing."
mkdir -p "$TARGET/boot/loader/entries"
printf 'default arch.conf\ntimeout 3\n' > "$TARGET/boot/loader/loader.conf"
cat > "$TARGET/boot/loader/entries/arch.conf" <<EOF
title   Arch Linux ARM
linux   /$kernel
initrd  /$initrd
options root=UUID=$ROOT_UUID rw console=tty0
EOF

# --- Optional software -----------------------------------------------------
# The system can start at this point. A failure below is only a warning.
add_packages() { pacstrap -M -C "$PACMAN_CONF" "$TARGET" --needed "$@"; }

if [[ -n $EXTRA_PACKAGES ]]; then
    step "Install extra packages"
    read -ra extra <<< "$EXTRA_PACKAGES"
    add_packages "${extra[@]}" || warn "Some extra packages were not installed."
fi

if [[ $DESKTOP != none ]]; then
    step "Install the desktop: $DESKTOP"
    if [[ $DESKTOP == xfce ]]; then
        packages=(xorg-server xfce4 xfce4-goodies lightdm lightdm-gtk-greeter network-manager-applet)
        manager=lightdm
    else
        packages=(plasma-desktop plasma-nm konsole dolphin sddm)
        manager=sddm
    fi
    if add_packages "${packages[@]}"; then
        arch-chroot "$TARGET" systemctl enable "$manager"
        mkdir -p "$TARGET/etc/X11/xorg.conf.d"
        cat > "$TARGET/etc/X11/xorg.conf.d/00-keyboard.conf" <<EOF
Section "InputClass"
    Identifier "system-keyboard"
    MatchIsKeyboard "on"
    Option "XkbLayout" "$KEYBOARD"
EndSection
EOF
        # Shared clipboard and automatic screen size in UTM.
        add_packages spice-vdagent || warn "spice-vdagent was not installed."
        add_packages firefox       || warn "firefox was not installed."
    else
        warn "The desktop was not installed. Install it after the first start."
    fi
fi

# --- End -------------------------------------------------------------------
step "Complete the installation"
cp "$LOG" "$TARGET/var/log/install-arch.log" || true
gpgconf --homedir "$TARGET/etc/pacman.d/gnupg" --kill all 2>/dev/null || true
sync
umount -R "$TARGET" || warn "Could not unmount the disk. The poweroff command does this."

cat <<EOF

The installation is complete.
  1. Type: poweroff
  2. Remove the ISO from the VM in UTM.
  3. Start the VM. Log in as '$NEW_USER'.
EOF
