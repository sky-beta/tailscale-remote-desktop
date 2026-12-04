#!/usr/bin/env bash
set -euo pipefail
mode=${1:?}
case "$mode" in
install)
  sudo systemctl mask xrdp.service
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends xfce4 xfce4-terminal xrdp xorgxrdp dbus-x11 python3-cryptography
  sudo systemctl stop xrdp
  curl -fLsS --retry 3 https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb -o /tmp/chrome.deb
  sudo apt-get install -y /tmp/chrome.deb
  sudo useradd -m -s /bin/bash chromeuser
  test -n "$DESKTOP_PASSWORD"
  printf 'chromeuser:%s\n' "$DESKTOP_PASSWORD" | sudo chpasswd
  sudo adduser xrdp ssl-cert
  printf 'exec dbus-run-session -- startxfce4\n' | sudo tee /home/chromeuser/.xsession >/dev/null
  sudo install -d -o chromeuser -g chromeuser /home/chromeuser/.config/autostart
  printf '[Desktop Entry]\nType=Application\nName=Chrome\nExec=google-chrome-stable --password-store=basic --no-first-run\n' | sudo tee /home/chromeuser/.config/autostart/chrome.desktop >/dev/null
  sudo --preserve-env=GH_TOKEN,CACHE_REPO,CACHE_KEY python3 .github/scripts/linux-chrome-cache.py restore
  sudo chown -R chromeuser:chromeuser /home/chromeuser
  touch "$RUNNER_TEMP/linux-chrome-ready"
  ;;
serve)
  ip=$(tailscale ip -4)
  [[ "$ip" == 100.* ]]
  sudo sed -i "0,/^port=3389/s//port=tcp:\/\/$ip:3389/" /etc/xrdp/xrdp.ini
  sudo systemctl unmask xrdp.service
  sudo systemctl restart xrdp
  ready=0
  for attempt in $(seq 1 30); do
    if sudo ss -ltnp | grep -F "$ip:3389"; then ready=1; break; fi
    sleep 2
  done
  if [[ "$ready" != 1 ]]; then sudo journalctl -u xrdp --no-pager -n 40; exit 1; fi
  printf '### Linux Chrome desktop\n- Tailscale IP: `%s`\n- RDP user: `chromeuser`\n- System: Ubuntu 24.04 + XFCE + Chrome\n' "$ip" >> "$GITHUB_STEP_SUMMARY"
  end=$(( $(date +%s) + ${2:-120} * 60 ))
  while (( $(date +%s) < end )); do sleep 30; done
  ;;
save)
  if [[ -f "$RUNNER_TEMP/linux-chrome-ready" ]]; then
    sudo pkill -TERM -u chromeuser -f '/opt/google/chrome/chrome' || true
    sleep 5
    sudo --preserve-env=GH_TOKEN,CACHE_REPO,CACHE_KEY python3 .github/scripts/linux-chrome-cache.py save
  fi
  sudo systemctl stop xrdp || true
  ;;
esac
