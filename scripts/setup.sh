#!/bin/bash
# Static site on its own Yandex Cloud server in Russia (Ubuntu 24.04): nginx + Let's Encrypt.
# Run from the PC with scripts/deploy.sh, which builds the site, uploads it to
# /tmp/$NAME-$SOURCE_SHA.tgz and pipes site.env + this script to the server. Re-runnable.
# Nothing here is secret; the server needs no GitHub, npm or Node access.
set -euo pipefail
: "${NAME:?}" "${HOST:?}" "${SOURCE_SHA:?}"
log() { echo "[$NAME] $*"; }
ROOT=/var/www/$NAME
PKG=/tmp/$NAME-$SOURCE_SHA.tgz

sudo DEBIAN_FRONTEND=noninteractive apt-get -qq update >/dev/null
sudo DEBIAN_FRONTEND=noninteractive apt-get -qq install -y nginx certbot >/dev/null
sudo install -d -m 0755 "$ROOT/releases" /var/www/acme

# Release: one directory per source commit, "current" points at the live one, 3 kept.
REL=$ROOT/releases/$SOURCE_SHA
if ! sudo test -f "$REL/index.html"; then
  sudo test -f "$PKG" || { echo "[$NAME] $PKG is missing: run scripts/deploy.sh from the PC" >&2; exit 1; }
  sudo rm -rf "$REL.tmp" && sudo mkdir -p "$REL.tmp"
  sudo tar -xzf "$PKG" -C "$REL.tmp" --no-same-owner
  sudo test -f "$REL.tmp/index.html" || { echo "[$NAME] package has no index.html" >&2; exit 1; }
  sudo chown -R root:root "$REL.tmp" && sudo chmod -R a+rX,go-w "$REL.tmp"
  sudo mv "$REL.tmp" "$REL"
fi
sudo ln -sfn "$REL" "$ROOT/current"
sudo rm -f "$PKG"
# shellcheck disable=SC2012
ls -1dt "$ROOT"/releases/*/ | tail -n +4 | xargs -r sudo rm -rf
log "release $SOURCE_SHA"

# This server's public IP (Yandex serves GCE-compatible metadata), to check DNS before asking for a cert.
MYIP=${SERVER_IP:-$(curl -fsS -m 5 -H 'Metadata-Flavor: Google' \
  http://169.254.169.254/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip || true)}
CERT=/etc/letsencrypt/live/$HOST/fullchain.pem

site_block() { # $1 = listen/TLS lines, $2 = extra lines (HSTS or the ACME location)
  cat <<EOF
server {
$1
    server_name $HOST;
    server_tokens off;
    root $ROOT/current;
    index index.html;
    charset utf-8;
    gzip on;
    gzip_types text/css application/javascript application/json image/svg+xml text/plain;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;
    add_header X-Frame-Options DENY always;
${2:-}
    location ~ /\. { deny all; }
    location /assets/ { expires 30d; add_header Cache-Control "public, immutable"; }
    location / { try_files \$uri \$uri.html \$uri/ =404; }
    error_page 404 /404.html;
}
EOF
}

write_http() { # before a cert: serve on 80; after: ACME + redirect
  if sudo test -f "$CERT"; then
    sudo tee /etc/nginx/sites-available/default >/dev/null <<EOF
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    server_tokens off;
    location /.well-known/acme-challenge/ { root /var/www/acme; }
    location / { return 301 https://\$host\$request_uri; }
}
EOF
  else
    site_block "    listen 80 default_server;
    listen [::]:80 default_server;" "    location ^~ /.well-known/acme-challenge/ { root /var/www/acme; }" \
      | sudo tee /etc/nginx/sites-available/default >/dev/null
  fi
}
write_http
sudo nginx -t -q && sudo systemctl reload nginx
log "local http: $(curl -s -o /dev/null -w '%{http_code}' -H "Host: $HOST" http://127.0.0.1/)"

resolves() {
  for _ in 1 2 3 4 5; do
    [ -n "$MYIP" ] && [ "$(getent ahostsv4 "$HOST" | awk '{print $1; exit}')" = "$MYIP" ] && return 0
    sleep 3
  done
  return 1
}
if ! resolves; then
  log "DNS for $HOST does not point at ${MYIP:-this server} yet; serving HTTP only"
  exit 0
fi
if ! sudo test -f "$CERT"; then
  sudo certbot certonly --webroot -w /var/www/acme -d "$HOST" --non-interactive --agree-tos \
    --register-unsafely-without-email --quiet
fi
site_block "    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    ssl_certificate     $CERT;
    ssl_certificate_key /etc/letsencrypt/live/$HOST/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;" '    add_header Strict-Transport-Security "max-age=31536000" always;' | sudo tee "/etc/nginx/sites-available/$NAME" >/dev/null
sudo ln -sf "/etc/nginx/sites-available/$NAME" "/etc/nginx/sites-enabled/$NAME"
write_http
sudo nginx -t -q && sudo systemctl reload nginx
printf '#!/bin/sh\nsystemctl reload nginx\n' | sudo tee /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh >/dev/null
sudo chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
log "https: $(curl -s -o /dev/null -w '%{http_code}' --resolve "$HOST:443:127.0.0.1" "https://$HOST/")"
