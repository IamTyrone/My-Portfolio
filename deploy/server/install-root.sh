#!/usr/bin/env bash
# One-time root setup on the dryback server for the portfolio.
# Run:  sudo bash ~/portfolio/install-root.sh
#
# 1. Adds the site's port 3300 to the edge firewall's drop list, so only nginx
#    reaches it, like the other app ports.
# 2. Makes a self-signed origin certificate for voldermort.co.zw, so the zone
#    works whether Cloudflare's SSL mode is Flexible or Full.
# 3. Installs the voldermort vhost (bare domain, www).
# 4. Tests nginx and reloads it, putting the old configuration back if the
#    test fails.
#
# Safe to run again.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Run with sudo: sudo bash $0" >&2; exit 1; }

HERE="$(cd "$(dirname "$0")" && pwd)"
ORIGIN=/etc/nginx/voldermort-origin
VHOST=/etc/nginx/sites-available/voldermort

# 1. Edge firewall: keep 3300 off the internet.
FW=/usr/local/sbin/docker-edge-firewall
if [ -f "$FW" ] && ! grep -qE '^TCP_PORTS=.*\b3300\b' "$FW"; then
  cp -a "$FW" "$FW.bak-portfolio"
  sed -i -E 's/^(TCP_PORTS=)/\13300,/' "$FW"
  systemctl restart docker-edge-firewall.service
  echo "✓ edge firewall now drops 3300 too"
fi

# 2. Origin certificate (15 years; Cloudflare Full mode does not check it).
install -d -m 755 "$ORIGIN"
if [ ! -s "$ORIGIN/cert.pem" ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 5475 -subj "/CN=voldermort.co.zw" \
    -addext "subjectAltName=DNS:voldermort.co.zw,DNS:*.voldermort.co.zw" \
    -keyout "$ORIGIN/key.pem" -out "$ORIGIN/cert.pem" 2>/dev/null
  chmod 600 "$ORIGIN/key.pem"
  echo "✓ origin certificate made"
fi

# 3. vhost.
had_old=0
[ -f "$VHOST" ] && { cp -a "$VHOST" "$VHOST.bak"; had_old=1; }
install -m 644 "$HERE/nginx-voldermort.conf" "$VHOST"
ln -sfn "$VHOST" /etc/nginx/sites-enabled/voldermort

# 4. Test, then reload or put everything back.
if ! nginx -t; then
  echo "nginx -t failed; restoring the previous configuration" >&2
  if [ "$had_old" = 1 ]; then
    mv "$VHOST.bak" "$VHOST"
  else
    rm -f /etc/nginx/sites-enabled/voldermort "$VHOST"
  fi
  nginx -t && systemctl reload nginx
  exit 1
fi
rm -f "$VHOST.bak"

systemctl reload nginx
echo "✓ nginx reloaded with voldermort (bare domain, www)"
