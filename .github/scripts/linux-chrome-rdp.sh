#!/usr/bin/env bash
set -euo pipefail
mode=${1:?}
case "$mode" in
install)
  sudo systemctl mask xrdp.service
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends xfce4 xfce4-session xfconf xfce4-terminal xrdp xorgxrdp dbus-x11 xvfb xauth python3-cryptography fontconfig fonts-noto-cjk fonts-noto-color-emoji pipewire pipewire-pulse wireplumber pulseaudio-utils libpipewire-0.3-dev libspa-0.2-dev autoconf automake autoconf-archive libtool pkg-config make gcc ffmpeg python3-websocket
  sudo systemctl stop xrdp
  sudo fc-cache -f
  fc-match ":lang=zh-cn" | tee "$RUNNER_TEMP/chinese-font-check.txt"
  grep -qi "Noto.*CJK" "$RUNNER_TEMP/chinese-font-check.txt"
  curl -fLsS --retry 3 https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb -o /tmp/chrome.deb
  sudo apt-get install -y /tmp/chrome.deb
  curl -fLsS --retry 3 https://codeload.github.com/neutrinolabs/pipewire-module-xrdp/tar.gz/a6e268b17093f8aab4e0fed9dcb23eaf87f7101c -o /tmp/pipewire-xrdp.tar.gz
  mkdir -p /tmp/pipewire-xrdp
  tar -xzf /tmp/pipewire-xrdp.tar.gz --strip-components=1 -C /tmp/pipewire-xrdp
  (cd /tmp/pipewire-xrdp; ./bootstrap; ./configure --prefix=/usr; make -j2; sudo make install)
  test -f "$(pkg-config --variable=moduledir libpipewire-0.3)/libpipewire-module-xrdp.so"
  sudo useradd -m -s /bin/bash chromeuser
  test -n "$DESKTOP_PASSWORD"
  printf 'chromeuser:%s\n' "$DESKTOP_PASSWORD" | sudo chpasswd
  sudo adduser xrdp ssl-cert
  sudo tee /home/chromeuser/.xsession >/dev/null <<'SESSION'
#!/bin/sh
unset DBUS_SESSION_BUS_ADDRESS SESSION_MANAGER
export HOME="$(getent passwd "$(id -u)" | cut -d: -f6)"
export USER="$(id -un)"
export LOGNAME="$USER"
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_CACHE_HOME="$HOME/.cache"
export XDG_DATA_HOME="$HOME/.local/share"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME"
export XDG_CONFIG_DIRS=/etc/xdg
export XDG_DATA_DIRS=/usr/local/share:/usr/share
export XDG_CURRENT_DESKTOP=XFCE
export XDG_SESSION_DESKTOP=xfce
export DESKTOP_SESSION=xfce
exec dbus-run-session -- /usr/local/bin/linux-desktop-session
SESSION
  sudo tee /usr/local/bin/linux-desktop-session >/dev/null <<'AUDIO'
#!/bin/sh
if ! pw-cli quit >/dev/null 2>&1; then
  pipewire >> "$HOME/.cache/pipewire.log" 2>&1 &
  sleep 1
fi
if ! pactl info >/dev/null 2>&1; then
  pipewire-pulse >> "$HOME/.cache/pipewire-pulse.log" 2>&1 &
fi
wireplumber >> "$HOME/.cache/wireplumber.log" 2>&1 &
exec /usr/bin/startxfce4
AUDIO
  sudo chmod 755 /usr/local/bin/linux-desktop-session
  sudo chmod 755 /home/chromeuser/.xsession
  sudo install -d -m 700 -o chromeuser -g chromeuser "/run/user/$(id -u chromeuser)"
  printf '#!/bin/sh\nexec /home/chromeuser/.xsession\n' | sudo tee /etc/xrdp/startwm.sh >/dev/null
  sudo chmod 755 /etc/xrdp/startwm.sh
  test -f /etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-session.xml
  sudo install -d -o chromeuser -g chromeuser /home/chromeuser/.config/autostart /home/chromeuser/.config/xfce4 /home/chromeuser/.local/share/applications /home/chromeuser/Desktop
  sudo tee /usr/local/bin/linux-chrome >/dev/null <<'BROWSER'
#!/bin/sh
export HOME="$(getent passwd "$(id -u)" | cut -d: -f6)"
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_CACHE_HOME="$HOME/.cache"
mkdir -p "$XDG_CACHE_HOME"
exec /usr/bin/google-chrome-stable --user-data-dir="$HOME/.config/linux-chrome-profile" --password-store=basic --no-first-run --disable-dev-shm-usage --disable-gpu --ozone-platform=x11 --remote-debugging-address=127.0.0.1 --remote-debugging-port=9222 "$@" >> "$XDG_CACHE_HOME/chrome-launch.log" 2>&1
BROWSER
  sudo chmod 755 /usr/local/bin/linux-chrome
  sudo tee /usr/share/xfce4/helpers/linux-chrome.desktop >/dev/null <<'HELPER'
[Desktop Entry]
Version=1.0
Type=X-XFCE-Helper
Name=Google Chrome
Icon=google-chrome
X-XFCE-Category=WebBrowser
X-XFCE-Commands=/usr/local/bin/linux-chrome;
X-XFCE-CommandsWithParameter=/usr/local/bin/linux-chrome "%s";
HELPER
  printf 'WebBrowser=linux-chrome\n' | sudo tee /home/chromeuser/.config/xfce4/helpers.rc >/dev/null
  sudo tee /home/chromeuser/.local/share/applications/linux-chrome.desktop >/dev/null <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=Google Chrome
Exec=/usr/local/bin/linux-chrome %U
Icon=google-chrome
Terminal=false
Categories=Network;WebBrowser;
MimeType=text/html;x-scheme-handler/http;x-scheme-handler/https;
DESKTOP
  sudo cp /home/chromeuser/.local/share/applications/linux-chrome.desktop /home/chromeuser/.config/autostart/chrome.desktop
  sudo cp /home/chromeuser/.local/share/applications/linux-chrome.desktop /home/chromeuser/Desktop/Chrome.desktop
  sudo chmod 755 /home/chromeuser/Desktop/Chrome.desktop
  sudo tee /home/chromeuser/.config/mimeapps.list >/dev/null <<'MIME'
[Default Applications]
x-scheme-handler/http=linux-chrome.desktop
x-scheme-handler/https=linux-chrome.desktop
text/html=linux-chrome.desktop
MIME
  sudo --preserve-env=GH_TOKEN,CACHE_REPO,CACHE_KEY python3 .github/scripts/linux-chrome-cache.py restore
  sudo chown -R chromeuser:chromeuser /home/chromeuser
  sudo install -m 644 .github/scripts/linux-video-benchmark.py /usr/local/lib/linux-video-benchmark.py
  ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=1920x1080:rate=30 -f lavfi -i sine=frequency=440:sample_rate=44100 -t 20 -c:v libx264 -threads 2 -preset ultrafast -crf 24 -pix_fmt yuv420p -c:a aac /tmp/test1080p.mp4
  chmod 644 /tmp/test1080p.mp4
  touch "$RUNNER_TEMP/linux-chrome-ready"
  ;;
verify)
  # Exercise the same startup file with intentionally invalid inherited XDG settings.
  sudo -u chromeuser timeout 110 xvfb-run -a sh -c '
    set -e
    export XDG_CONFIG_DIRS=/invalid-inherited-config
    "$HOME/.xsession" > "$HOME/desktop-test.log" 2>&1 &
    sleep 15
    pgrep -u "$(id -u)" -x xfce4-session >/dev/null
    pgrep -u "$(id -u)" -x xfwm4 >/dev/null
    pgrep -u "$(id -u)" -x xfdesktop >/dev/null
    export XDG_CONFIG_HOME="$HOME/.config" XDG_DATA_HOME="$HOME/.local/share" XDG_CONFIG_DIRS=/etc/xdg XDG_RUNTIME_DIR="/run/user/$(id -u)"
    dbus-run-session -- exo-open --launch WebBrowser about:blank
    sleep 5
    curl --fail --silent http://127.0.0.1:9222/json/version | grep -q "Chrome/"
    export XDG_RUNTIME_DIR="/run/user/$(id -u)"
    pactl info | grep "Server Name"
    python3 /usr/local/lib/linux-video-benchmark.py


  ' || { sudo cat /home/chromeuser/desktop-test.log; sudo tail -n 40 /home/chromeuser/.cache/chrome-launch.log || true; exit 1; }
  # Close Chrome cleanly before ending the graphical test session.
  sudo -u chromeuser python3 - <<'CLOSE'
import json, urllib.request, socket, base64, os, struct
try:
    info=json.load(urllib.request.urlopen('http://127.0.0.1:9222/json/version',timeout=3))
    from urllib.parse import urlsplit
    u=urlsplit(info['webSocketDebuggerUrl'])
    sock=socket.create_connection((u.hostname,u.port),timeout=3)
    key=base64.b64encode(os.urandom(16)).decode()
    sock.sendall((f'GET {u.path} HTTP/1.1\r\nHost: {u.netloc}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n').encode())
    response=sock.recv(4096)
    if b' 101 ' not in response: raise RuntimeError('Browser close handshake failed')
    payload=b'{"id":1,"method":"Browser.close"}'
    mask=os.urandom(4)
    sock.sendall(bytes([0x81,0x80|len(payload)])+mask+bytes(v^mask[i%4] for i,v in enumerate(payload)))
    sock.close()
except Exception as e:
    print('Graceful browser close unavailable:',type(e).__name__)
CLOSE
  sleep 3
  sudo pkill -TERM -u chromeuser || true
  sleep 3
  free -h
  echo 'XFCE desktop and default Chrome launch verified through browser endpoint'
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
