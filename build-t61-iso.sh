#!/usr/bin/env bash
# Bouwt t61-linux ISO. Draaien als root op x86_64 Arch, bij voorkeur in een wegwerpcontainer.
# LET OP: dit zet de pakketten van de bouwomgeving terug naar de snapshotdatum.
set -euo pipefail

SNAP="${SNAP:-2025/09/01}"
OUT="${OUT:-$PWD/out}"
B=/var/tmp/t61build
[[ $EUID -eq 0 ]] || { echo "Draai als root"; exit 1; }
[[ -f /.dockerenv || -f /run/.containerenv || ${FORCE_HOST:-0} == 1 ]] || {
  echo "Geen container. Gebruik docker/podman, of zet FORCE_HOST=1 (downgradet je systeem!)."; exit 1; }

MIRROR="Server=https://archive.archlinux.org/repos/$SNAP/\$repo/os/\$arch"
echo "$MIRROR" > /etc/pacman.d/mirrorlist
# Sleutelbos van dezelfde datum als de pakketten (anders: "key is disabled")
pacman -Syy --noconfirm
pacman -S --noconfirm archlinux-keyring
rm -rf /etc/pacman.d/gnupg
pacman-key --init
pacman-key --populate archlinux
pacman -Syyuu --noconfirm
pacman -S --needed --noconfirm archiso base-devel git sudo

rm -rf "$B"; mkdir -p "$B/repo" "$B/aur" "$OUT"

# --- AUR: Nvidia 340 ---
id builder &>/dev/null || useradd -m builder
echo 'builder ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/builder
chown -R builder "$B/repo" "$B/aur"
build_aur() {
  sudo -u builder git clone "https://aur.archlinux.org/$1.git" "$B/aur/$1"
  (cd "$B/aur/$1" && sudo -u builder env PKGDEST="$B/repo" makepkg -s --noconfirm --skippgpcheck)
}
build_aur nvidia-340xx-utils
pacman -U --noconfirm "$B"/repo/nvidia-340xx-utils-[0-9]*.pkg.tar.zst
build_aur nvidia-340xx
repo-add "$B/repo/t61.db.tar.gz" "$B"/repo/*.pkg.tar.zst

# --- Profiel (gebaseerd op releng) ---
P="$B/profile"; A="$P/airootfs"
cp -r /usr/share/archiso/configs/releng "$P"
sed -i -E '/^(linux|broadcom-wl|reflector)$/d' "$P/packages.x86_64"
cat >> "$P/packages.x86_64" <<'EOF'
linux-lts
linux-lts-headers
dkms
nvidia-340xx-dkms
nvidia-340xx-utils
linux-firmware
iwd
xorg-server
xorg-xinit
xorg-xrandr
xorg-xset
alacritty
dmenu
sxhkd
firefox
flatpak
ttf-dejavu
msr-tools
lm_sensors
thinkfan
grub
rsync
EOF
sort -u -o "$P/packages.x86_64" "$P/packages.x86_64"
printf '\n[t61]\nSigLevel = Optional TrustAll\nServer = file://%s\n' "$B/repo" >> "$P/pacman.conf"
sed -i 's/^iso_name=.*/iso_name="t61-linux"/' "$P/profiledef.sh"

# Kernel: linux -> linux-lts in alle bootloaders
grep -rlE 'vmlinuz-linux|initramfs-linux' "$P/syslinux" "$P/grub" "$P/efiboot" |
  xargs sed -i -E 's/vmlinuz-linux\b/vmlinuz-linux-lts/g; s/initramfs-linux\.img/initramfs-linux-lts.img/g'
# Kernelparameters
grep -rl 'archisobasedir=' "$P/syslinux" "$P/grub" "$P/efiboot" |
  xargs sed -i -E '/archisobasedir=/ s/$/ modprobe.blacklist=nouveau nouveau.modeset=0 msr.allow_writes=on/'
mv "$A/etc/mkinitcpio.d/linux.preset" "$A/etc/mkinitcpio.d/linux-lts.preset"
sed -i 's/vmlinuz-linux\b/vmlinuz-linux-lts/g; s/initramfs-linux\.img/initramfs-linux-lts.img/g' "$A/etc/mkinitcpio.d/linux-lts.preset"
sed -i 's/\bkms\b//' "$A/etc/mkinitcpio.conf.d/archiso.conf"
find "$A/etc/systemd" -name 'reflector*' -exec rm -rf {} +

mkdir -p "$A"/etc/{X11/xorg.conf.d,X11/xinit,modprobe.d,modules-load.d,sxhkd,pacman.d,systemd/system/multi-user.target.wants} "$A/usr/local/bin" "$A/root"
echo "$MIRROR" > "$A/etc/pacman.d/mirrorlist"

# --- Xorg / Nvidia ---
cat > "$A/etc/X11/xorg.conf.d/20-nvidia.conf" <<'EOF'
Section "Device"
    Identifier "NVS140M"
    Driver "nvidia"
    Option "NoLogo" "true"
EndSection
EOF
cat > "$A/etc/X11/xorg.conf.d/00-keyboard.conf" <<'EOF'
Section "InputClass"
    Identifier "keyboard"
    MatchIsKeyboard "on"
    Option "XkbLayout" "us"
    Option "XkbVariant" "intl"
EndSection
EOF
echo 'blacklist nouveau' > "$A/etc/modprobe.d/t61-nouveau.conf"

# --- Minimale sessie ---
cat > "$A/etc/X11/xinit/xinitrc" <<'EOF'
#!/bin/sh
for f in /etc/X11/xinit/xinitrc.d/*.sh; do [ -r "$f" ] && . "$f"; done
alacritty &
exec sxhkd -c /etc/sxhkd/sxhkdrc
EOF
chmod 755 "$A/etc/X11/xinit/xinitrc"
cat > "$A/etc/sxhkd/sxhkdrc" <<'EOF'
super + Return
    alacritty
super + d
    dmenu_run
super + b
    firefox
super + shift + q
    pkill -x sxhkd
EOF
cat >> "$A/root/.zlogin" <<'EOF'

[[ -z $DISPLAY && $(tty) == /dev/tty1 ]] && startx
EOF

# --- Koeling ---
echo 'options thinkpad_acpi fan_control=1' > "$A/etc/modprobe.d/thinkpad.conf"
printf 'msr\ncoretemp\nthinkpad_acpi\n' > "$A/etc/modules-load.d/t61.conf"
cat > "$A/etc/thinkfan.yaml" <<'EOF'
sensors:
  - tpacpi: /proc/acpi/ibm/thermal
fans:
  - tpacpi: /proc/acpi/ibm/fan
levels:
  - [1, 0, 45]
  - [3, 42, 52]
  - [5, 49, 60]
  - [7, 57, 70]
  - ["level full-speed", 66, 32767]
EOF

# --- Overklokken ---
cat > "$A/usr/local/bin/oc-x9000" <<'EOF'
#!/usr/bin/env bash
# oc-x9000 status | set MULT VID | save MULT VID | off | boot
set -euo pipefail
CONF=/etc/oc-x9000.conf
PENDING=/var/lib/oc-x9000.pending
die() { echo "oc-x9000: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "root nodig"
grep -q 'X9000' /proc/cpuinfo || die "geen X9000 gevonden, ik schrijf niets"
modprobe msr
stock_vid() { echo $(( (0x$(rdmsr -p0 0x198) >> 32) & 0x3f )); }
check() {
  [[ ${1:-} =~ ^[0-9]+$ && ${2:-} =~ ^[0-9]+$ ]] || die "gebruik: set MULT VID (decimaal)"
  local max; max=$(stock_vid)
  (( max > 0 )) || die "kan fabrieks-VID niet lezen"
  (( 10#$1 >= 6 && 10#$1 <= 17 )) || die "multiplier moet 6..17 zijn"
  (( 10#$2 >= max - 16 && 10#$2 <= max + 4 )) || die "VID moet $((max-16))..$((max+4)) zijn"
}
apply() {
  check "$@"
  modprobe -r acpi_cpufreq 2>/dev/null || true   # anders overschrijft de governor de waarde
  wrmsr -a 0x199 "$(printf '0x%x' $(( (10#$1 << 8) | 10#$2 )))"
  echo "Ingesteld: multiplier $1, VID $2. Controleer temperaturen met: sensors"
}
case ${1:-status} in
  status) echo "PERF_STATUS: 0x$(rdmsr -p0 0x198)"; echo "PERF_CTL:    0x$(rdmsr -p0 0x199)"
          echo "Fabrieks-max VID: $(stock_vid)"; sensors ;;
  set)    apply "${2:-}" "${3:-}" ;;
  save)   check "${2:-}" "${3:-}"; echo "$2 $3" > "$CONF"; rm -f "$PENDING"
          echo "Wordt bij elke start toegepast." ;;
  off)    rm -f "$CONF" "$PENDING"; echo "Uit. Herstart voor fabrieksinstellingen." ;;
  boot)   [[ -f $CONF ]] || exit 0
          grep -qw 'oc=off' /proc/cmdline && exit 0
          [[ ! -f $PENDING ]] || die "vorige start was niet stabiel; overklok overgeslagen"
          touch "$PENDING"; sync
          read -r m v < "$CONF"; apply "$m" "$v"
          systemd-run --on-active=5min /usr/bin/rm -f "$PENDING" ;;
  *)      die "status | set MULT VID | save MULT VID | off" ;;
esac
EOF
cat > "$A/etc/systemd/system/oc-x9000.service" <<'EOF'
[Unit]
Description=X9000 overklok (alleen na 'oc-x9000 save')
After=systemd-modules-load.service
[Service]
Type=oneshot
ExecStart=/usr/local/bin/oc-x9000 boot
[Install]
WantedBy=multi-user.target
EOF
for s in oc-x9000 thinkfan; do
  src=/usr/lib/systemd/system/$s.service
  [[ $s == oc-x9000 ]] && src=/etc/systemd/system/$s.service
  ln -sf "$src" "$A/etc/systemd/system/multi-user.target.wants/$s.service"
done

# --- Installer (BIOS/MBR, wist de hele schijf) ---
cat > "$A/usr/local/bin/t61-install" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ -d /run/archiso ]] || { echo "Alleen vanaf de live-USB"; exit 1; }
lsblk -dpo NAME,SIZE,MODEL,TRAN
read -rp "Doelschijf (bv. /dev/sda): " D
[[ -b $D && $(lsblk -dno TYPE "$D") == disk ]] || { echo "Ongeldige schijf"; exit 1; }
read -rp "ALLES op $D wordt gewist. Typ WIS: " ok; [[ $ok == WIS ]] || exit 1
read -rp "Gebruikersnaam: " U
[[ $U =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "Ongeldige naam"; exit 1; }
wipefs -a "$D"
echo 'label: dos
,,L,*' | sfdisk "$D"
udevadm settle
PART=$(lsblk -lnpo NAME,TYPE "$D" | awk '$2=="part"{print $1; exit}')
mkfs.ext4 -F "$PART"
mount "$PART" /mnt
rsync -aAXH --one-file-system --exclude='/mnt/*' --exclude='/tmp/*' / /mnt/
for k in /usr/lib/modules/*lts*/vmlinuz; do install -Dm644 "$k" /mnt/boot/vmlinuz-linux-lts; done
rm -rf /mnt/etc/mkinitcpio.conf.d/archiso.conf /mnt/etc/systemd/system/getty@tty1.service.d \
       /mnt/etc/systemd/journald.conf.d/volatile-storage.conf /mnt/etc/systemd/logind.conf.d/do-not-suspend.conf \
       /mnt/root/.automated_script.sh /mnt/root/.zlogin /mnt/etc/ssh/sshd_config.d/10-archiso.conf
rm -f /mnt/etc/systemd/system/multi-user.target.wants/{sshd,cloud-init*,hv_*,vboxservice,vmtoolsd,vmware*,choose-mirror,livecd*}.service
cat > /mnt/etc/mkinitcpio.d/linux-lts.preset <<'P'
ALL_kver="/boot/vmlinuz-linux-lts"
PRESETS=('default')
default_image="/boot/initramfs-linux-lts.img"
P
sed -i 's/\bkms\b//' /mnt/etc/mkinitcpio.conf
: > /mnt/etc/machine-id
echo t61 > /mnt/etc/hostname
genfstab -U /mnt > /mnt/etc/fstab
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="quiet modprobe.blacklist=nouveau nouveau.modeset=0 msr.allow_writes=on"/' /mnt/etc/default/grub 2>/dev/null ||
  echo 'GRUB_CMDLINE_LINUX_DEFAULT="modprobe.blacklist=nouveau msr.allow_writes=on"' >> /mnt/etc/default/grub
arch-chroot /mnt useradd -m -G wheel -s /bin/bash "$U"
echo "Wachtwoord voor $U:"; arch-chroot /mnt passwd "$U"
echo "Wachtwoord voor root:"; arch-chroot /mnt passwd root
arch-chroot /mnt pacman -Q sudo >/dev/null && echo '%wheel ALL=(ALL:ALL) ALL' > /mnt/etc/sudoers.d/wheel
echo '[[ -z $DISPLAY && $(tty) == /dev/tty1 ]] && exec startx' > "/mnt/home/$U/.bash_profile"
arch-chroot /mnt chown "$U:$U" "/home/$U/.bash_profile"
rm -f /mnt/etc/systemd/system/etc-pacman.d-gnupg.mount /mnt/etc/systemd/system/pacman-init.service \
      /mnt/etc/systemd/system/*.wants/pacman-init.service
arch-chroot /mnt pacman-key --init
arch-chroot /mnt pacman-key --populate archlinux
arch-chroot /mnt mkinitcpio -P
arch-chroot /mnt grub-install --target=i386-pc "$D"
arch-chroot /mnt grub-mkconfig -o /boot/grub/grub.cfg
umount -R /mnt
echo "Klaar. Verwijder de USB-stick en herstart."
EOF
echo sudo >> "$P/packages.x86_64"
sed -i '/^file_permissions=(/a\  ["/usr/local/bin/oc-x9000"]="0:0:755"\n  ["/usr/local/bin/t61-install"]="0:0:755"' "$P/profiledef.sh"

# --- Bouwen en controleren ---
mkarchiso -v -w "$B/work" -o "$OUT" "$P"
if ! find "$B/work/x86_64/airootfs/usr/lib/modules" -name 'nvidia.ko*' | grep -q .; then
  rm -f "$OUT"/t61-linux-*.iso
  echo "FOUT: nvidia-module niet gebouwd. Zie $B/work/x86_64/airootfs/var/lib/dkms/nvidia/*/build/make.log"
  exit 1
fi
(cd "$OUT" && sha256sum t61-linux-*.iso | tee SHA256SUMS)
echo "ISO staat in $OUT"
