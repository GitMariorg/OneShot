#!/usr/bin/env bash
# ArozOS installer: Raspberry Pi Zero 2 W / Raspberry Pi OS Trixie / ARM64.
# Run from SSH without cloning the repository:
# sudo python3 -c 'import urllib.request,subprocess,sys; s=urllib.request.urlopen("https://raw.githubusercontent.com/GitMariorg/OneShot/main/install.sh",timeout=60).read(); sys.exit(subprocess.run(["bash","-s"],input=s).returncode)'
set -Eeuo pipefail
umask 077

USB_GADGET_COMMIT="d5a47a79c32dbce60bb168bed6fbfa88b833df8b"
AROZOS_URL="https://github.com/tobychui/arozos/releases/download/v2.025/arozos_linux_arm64"
WEB_URL="https://github.com/tobychui/arozos/releases/download/v2.025/web.tar.gz"
LAUNCHER_URL="https://github.com/aroz-online/launcher/releases/latest/download/launcher_linux_arm64"
AROZOS_SHA256="cf2f5901e5c36500dd1a3a8801eaebf22b46b15907e4c9a804909d65d3b4b6ac"
WEB_SHA256="9d8eabf7f94e9cc0c6b943940135bf18d3e240990ed50bd37f32191aed73ac58"
LAUNCHER_SHA256="293615a75a9d7120ab789219d874bcb37c356ad64c692f78db571bb907b6cefc"

log() { printf '\n[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
backup_file() {
    local file="$1"
    if [[ -e "$file" ]]; then cp -a "$file" "$file.backup-$(date +%Y%m%d-%H%M%S)"; fi
}
trap 'rc=$?; echo "ERROR at line $LINENO; exit=$rc. See output above." >&2; exit "$rc"' ERR

[[ $EUID -eq 0 ]] || die "Запусти через sudo: sudo ./install.sh"
TARGET_USER="$(printenv SUDO_USER || true)"
[[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]] || die "Запусти через sudo из SSH-сессии пользователя arozadmin."
[[ "$TARGET_USER" == "arozadmin" ]] || die "Ожидается пользователь arozadmin; обнаружен: $TARGET_USER"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
[[ -n "$TARGET_HOME" && -d "$TARGET_HOME" ]] || die "Не найден домашний каталог пользователя."
[[ "$(hostname)" == "arozos" ]] || die "Hostname должен быть arozos."
[[ "$(dpkg --print-architecture)" == "arm64" && "$(uname -m)" == "aarch64" ]] || die "Требуется ARM64/aarch64."
. /etc/os-release
[[ "$VERSION_CODENAME" == "trixie" ]] || die "Требуется Debian Trixie."
[[ -e /boot/firmware/config.txt ]] || die "Не найден /boot/firmware/config.txt."
[[ ! -e "$TARGET_HOME/arozos" ]] || die "$TARGET_HOME/arozos уже существует; ничего не перезаписываю."

log "Проверка sudo и обновление ОС"
id -nG "$TARGET_USER" | tr ' ' '\n' | grep -Fxq sudo || usermod -aG sudo "$TARGET_USER"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get full-upgrade -y
apt-get install -y avahi-daemon binutils build-essential ca-certificates curl debhelper debhelper-compat dpkg-dev fakeroot ffmpeg file git iw libglib2.0-dev libnm-dev net-tools pkg-config wget dnsmasq-base

log "Часовой пояс"
timedatectl set-timezone Asia/Novosibirsk

log "SSH hardening"
install -d -m 0755 /etc/ssh/sshd_config.d
backup_file /etc/ssh/sshd_config.d/00-arozos.conf
cat >/etc/ssh/sshd_config.d/00-arozos.conf <<'EOF'
PermitRootLogin no
PasswordAuthentication yes
PubkeyAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
EOF
sshd -t
systemctl reload ssh
passwd -l root || true

log "Avahi / mDNS"
systemctl enable --now avahi-daemon

log "Проверка AP и свободной подсети"
iw list | sed -n '/Supported interface modes:/,/Band/p' | grep -qE '^[[:space:]]+\* AP' || die "Драйвер не объявляет режим AP."
if ip -4 route show | grep -qE '^10\.43\.0\.0/24([[:space:]]|$)'; then
  die "10.43.0.0/24 уже присутствует в маршрутах; остановка во избежание конфликта."
fi

log "Резервная копия существующих NetworkManager profiles"
if [[ -d /etc/NetworkManager/system-connections ]]; then
  NM_BACKUP="/root/arozos-networkmanager-profiles-$(date +%Y%m%d-%H%M%S).tar.gz"
  tar -czf "$NM_BACKUP" -C /etc/NetworkManager system-connections
  chmod 0600 "$NM_BACKUP"
fi

log "NetworkManager: NAT отключён"
install -d -m 0755 /etc/NetworkManager/conf.d
backup_file /etc/NetworkManager/conf.d/90-arozos-recovery.conf
cat >/etc/NetworkManager/conf.d/90-arozos-recovery.conf <<'EOF'
[main]
firewall-backend=none
EOF

log "Recovery AP profile"
if ! nmcli -t -f NAME connection show | grep -Fxq 'ArozOS-Recovery'; then
  nmcli connection add type wifi ifname wlan0 con-name ArozOS-Recovery ssid ArozOS-Recovery
fi
nmcli connection modify ArozOS-Recovery \
  802-11-wireless.mode ap \
  802-11-wireless.band bg \
  ipv4.method shared \
  ipv4.addresses 10.43.0.1/24 \
  ipv6.method ignore \
  802-11-wireless-security.key-mgmt wpa-psk \
  802-11-wireless-security.proto rsn \
  802-11-wireless-security.pairwise ccmp \
  802-11-wireless-security.group ccmp \
  connection.autoconnect no
printf '\nЗадай отдельный WPA2-пароль для ArozOS-Recovery.\n'
while true; do
  read -r -s -p 'Пароль AP (8–63 печатных ASCII-символа): ' AP_PASS </dev/tty
  printf '\n'
  if printf '%s' "$AP_PASS" | LC_ALL=C grep -Eq '^[ -~]{8,63}$'; then break; fi
  echo "Некорректный пароль; повтори ввод."
done
nmcli connection modify ArozOS-Recovery 802-11-wireless-security.psk "$AP_PASS"
unset AP_PASS

log "Recovery AP fallback при загрузке"
backup_file /usr/local/sbin/arozos-ap-fallback
cat >/usr/local/sbin/arozos-ap-fallback <<'EOF'
#!/bin/sh
set -eu
i=0
while [ "$i" -lt 120 ]; do
    if nmcli -t -f DEVICE,STATE device | awk -F: '$1 == "wlan0" && $2 ~ /^connected/ { found=1 } END { exit !found }'; then
        exit 0
    fi
    sleep 1
    i=$((i + 1))
done
exec nmcli --wait 30 connection up ArozOS-Recovery
EOF
chmod 0755 /usr/local/sbin/arozos-ap-fallback
sh -n /usr/local/sbin/arozos-ap-fallback
backup_file /etc/systemd/system/arozos-ap-fallback.service
cat >/etc/systemd/system/arozos-ap-fallback.service <<'EOF'
[Unit]
Description=Start ArozOS recovery Wi-Fi AP when no saved Wi-Fi connects
Wants=NetworkManager.service
After=NetworkManager.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/arozos-ap-fallback
TimeoutStartSec=180s
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
systemd-analyze verify /etc/systemd/system/arozos-ap-fallback.service
systemctl enable arozos-ap-fallback.service

log "Сборка официального rpi-usb-gadget 1.1.0"
BUILD_DIR="$(mktemp -d /tmp/rpi-usb-gadget.XXXXXX)"
chown "$TARGET_USER:$TARGET_USER" "$BUILD_DIR"
sudo -u "$TARGET_USER" git clone https://github.com/raspberrypi/rpi-usb-gadget.git "$BUILD_DIR/source"
git -C "$BUILD_DIR/source" checkout "$USB_GADGET_COMMIT"
(
  cd "$BUILD_DIR/source"
  sudo -u "$TARGET_USER" ./build.sh arm64
)
DEB="$(find "$BUILD_DIR/source/out/arm64" -maxdepth 1 -type f -name 'rpi-usb-gadget_*.deb' -print -quit)"
[[ -n "$DEB" ]] || die "Сборка не создала пакет."
[[ "$(dpkg-deb -f "$DEB" Version)" == "1.1.0" ]] || die "Собранный пакет не версии 1.1.0."
apt-get install -y "$DEB"
rm -rf "$BUILD_DIR"

log "USB boot configuration"
backup_file /boot/firmware/config.txt
if ! grep -qE '^[[:space:]]*dtoverlay=dwc2,dr_mode=peripheral([[:space:]]|$)' /boot/firmware/config.txt; then
  if grep -q '^\[all\][[:space:]]*$' /boot/firmware/config.txt; then
    sed -i '/^\[all\][[:space:]]*$/a dtoverlay=dwc2,dr_mode=peripheral' /boot/firmware/config.txt
  else
    printf '\n[all]\ndtoverlay=dwc2,dr_mode=peripheral\n' >>/boot/firmware/config.txt
  fi
fi
install -d -m 0755 /etc/modules-load.d
backup_file /etc/modules-load.d/usb-gadget.conf
printf 'libcomposite\n' >/etc/modules-load.d/usb-gadget.conf

log "USB Gadget shared/client profiles"
rpi-usb-gadget on
systemctl disable --now rpi-usb-gadget-ics.service 2>/dev/null || true
nmcli connection modify "USB Gadget (shared)" ipv4.method shared ipv4.addresses 10.12.194.1/28 ipv4.never-default yes connection.autoconnect yes
nmcli connection modify "USB Gadget (client)" ipv4.method auto ipv4.route-metric 100 connection.autoconnect no
install -d -m 0755 /etc/NetworkManager/dnsmasq-shared.d
backup_file /etc/NetworkManager/dnsmasq-shared.d/99-arozos-usb-host-only.conf
cat >/etc/NetworkManager/dnsmasq-shared.d/99-arozos-usb-host-only.conf <<'EOF'
# USB host-only: do not advertise a default gateway or DNS server
dhcp-option=3
dhcp-option=6
EOF

log "Загрузка и SHA256-проверка ArozOS 0.2.025"
AROZOS_STAGE="$(mktemp -d "$TARGET_HOME/.arozos-install.XXXXXX")"
chown "$TARGET_USER:$TARGET_USER" "$AROZOS_STAGE"
cd "$AROZOS_STAGE"
wget -O arozos.tmp "$AROZOS_URL"
wget -O web.tar.gz.tmp "$WEB_URL"
wget -O launcher.tmp "$LAUNCHER_URL"
printf '%s  %s\n' "$AROZOS_SHA256" arozos.tmp | sha256sum -c -
printf '%s  %s\n' "$WEB_SHA256" web.tar.gz.tmp | sha256sum -c -
printf '%s  %s\n' "$LAUNCHER_SHA256" launcher.tmp | sha256sum -c -
readelf -h arozos.tmp | grep -q 'Class:.*ELF64'
readelf -h arozos.tmp | grep -q 'Machine:.*AArch64'
readelf -h launcher.tmp | grep -q 'Class:.*ELF64'
readelf -h launcher.tmp | grep -q 'Machine:.*AArch64'
tar -tzf web.tar.gz.tmp >/dev/null
mv arozos.tmp arozos
mv web.tar.gz.tmp web.tar.gz
mv launcher.tmp launcher
chmod 0755 arozos launcher
chown -R root:root "$AROZOS_STAGE"
chmod 0755 "$AROZOS_STAGE"
chmod 0644 "$AROZOS_STAGE/web.tar.gz"

log "ArozOS systemd"
cat >"$AROZOS_STAGE/start.sh" <<'EOF'
#!/bin/bash
exec ./launcher -port=8080 -hostname=arozos
EOF
chmod 0755 "$AROZOS_STAGE/start.sh"
chown root:root "$AROZOS_STAGE/start.sh"
[[ ! -e "$TARGET_HOME/arozos" ]] || die "$TARGET_HOME/arozos появился во время установки; остановка."
mv "$AROZOS_STAGE" "$TARGET_HOME/arozos"
backup_file /etc/systemd/system/arozos.service
cat >/etc/systemd/system/arozos.service <<EOF
[Unit]
Description=ArozOS Cloud Service
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$TARGET_HOME/arozos
ExecStart=$TARGET_HOME/arozos/start.sh
Restart=on-failure
RestartSec=15
TimeoutStartSec=0
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
systemd-analyze verify /etc/systemd/system/arozos.service
systemctl daemon-reload
systemctl enable --now arozos.service

log "Ожидание TCP/8080"
for _ in $(seq 1 120); do
  if ss -ltn | grep -qE 'LISTEN[[:space:]].*:8080([[:space:]]|$)'; then break; fi
  sleep 1
done
ss -ltn | grep -qE 'LISTEN[[:space:]].*:8080([[:space:]]|$)' || {
  journalctl -u arozos.service -n 80 --no-pager
  die "ArozOS не открыл TCP/8080."
}

log "Итог"
timedatectl show -p Timezone --value
sshd -T | grep -E '^(permitrootlogin|passwordauthentication|pubkeyauthentication|kbdinteractiveauthentication|usepam) '
systemctl is-enabled arozos-ap-fallback.service
dpkg-query -W rpi-usb-gadget | awk '{print $2}'
systemctl is-enabled rpi-usb-gadget.service
systemctl is-enabled rpi-usb-gadget-ics.service || true
systemctl is-enabled arozos.service
systemctl is-active arozos.service
ss -ltn | grep ':8080'
ip -4 route
echo "ICS watcher оставлен выключенным. DHCP/VPN Windows и failover требуют отдельного теста через GUI."
echo "SSH: ssh arozadmin@arozos.local"
echo "ArozOS: http://arozos.local:8080/"

read -r -p "Перезагрузить Raspberry Pi сейчас? [y/N] " REBOOT_ANSWER </dev/tty
if [[ "$REBOOT_ANSWER" =~ ^[Yy]$ ]]; then
  systemctl reboot
else
  echo "Перезагрузка отложена; выполни sudo reboot позже."
fi
