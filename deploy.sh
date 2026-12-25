#!/usr/bin/env sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$SCRIPT_DIR"

REMOTE="${OTERO_DEPLOY_TARGET:-root@64.176.23.126}"
REMOTE_DIR="${OTERO_REMOTE_DIR:-/opt/oteroediciones}"
SERVICE="${OTERO_SERVICE:-oteroediciones}"
SSH_CTRL="/tmp/otero-ssh-$$"
SSH_OPT="-o ControlPath=$SSH_CTRL"

cleanup_ssh() {
  ssh $SSH_OPT -O exit "$REMOTE" >/dev/null 2>&1 || true
  rm -f "$SSH_CTRL"*
}
trap cleanup_ssh EXIT INT TERM

# Open one authenticated SSH connection and reuse it for scp/ssh/tar.
ssh -M -N -f $SSH_OPT -o ControlPersist=10m "$REMOTE"

echo "==> Running tests"
go test ./...
go vet ./...

echo "==> Building Tailwind CSS"
tailwindcss -i styles/input.css -o static/assets/app.css --minify

echo "==> Building Linux release binary"
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
  go build -trimpath -ldflags="-s -w" -o /tmp/otero-ediciones-release .

echo "==> Uploading binary and static assets to $REMOTE"
scp $SSH_OPT /tmp/otero-ediciones-release "$REMOTE:/tmp/otero-ediciones-release"
tar -C static -cf - tapas sinopsis | ssh $SSH_OPT "$REMOTE" "mkdir -p '$REMOTE_DIR/static' && tar -C '$REMOTE_DIR/static' -xf -"

echo "==> Provisioning $REMOTE"
ssh $SSH_OPT "$REMOTE" "REMOTE_DIR='$REMOTE_DIR' SERVICE='$SERVICE' bash -s" <<'REMOTE_SCRIPT'
set -eu

mkdir -p "$REMOTE_DIR/static"
install -o root -g root -m 0755 /tmp/otero-ediciones-release "$REMOTE_DIR/otero-ediciones"
rm -f /tmp/otero-ediciones-release

if ! id oteroediciones >/dev/null 2>&1; then
  useradd --system --home-dir "$REMOTE_DIR" --shell /usr/sbin/nologin oteroediciones
fi
chown -R oteroediciones:oteroediciones "$REMOTE_DIR"

# systemd unit
cat > "/etc/systemd/system/$SERVICE.service" <<UNIT
[Unit]
Description=Otero Ediciones unified web app
After=network.target

[Service]
Type=simple
User=oteroediciones
Group=oteroediciones
WorkingDirectory=$REMOTE_DIR
ExecStart=$REMOTE_DIR/otero-ediciones
Environment=OTERO_ADDR=127.0.0.1:8091
Environment=OTERO_BASE_URL=https://oteroediciones.com
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now "$SERVICE"

# Caddy managed block
CADDY_FILE="${OTERO_CADDY_FILE:-/etc/caddy/Caddyfile}"
mkdir -p "$(dirname "$CADDY_FILE")"
touch "$CADDY_FILE"
python3 - "$CADDY_FILE" "$REMOTE_DIR" <<'PY'
import sys
path, remote_dir = sys.argv[1], sys.argv[2]
start = "# BEGIN OTERO EDICIONES (managed)"
end = "# END OTERO EDICIONES (managed)"
with open(path) as f:
    content = f.read()
lines = content.splitlines(keepends=True)
out = []
in_block = False
for line in lines:
    if line.strip() == start:
        in_block = True
        continue
    if line.strip() == end:
        in_block = False
        continue
    if not in_block:
        out.append(line)
if start not in content and 'oteroediciones.com' in content:
    # Existing unmanaged site definition: leave it alone to avoid duplicates.
    print('Existing oteroediciones.com Caddy site found; leaving it unchanged.')
    sys.exit(0)
while out and out[-1].strip() == "":
    out.pop()
out.append("\n" + start + "\n")
out.append("oteroediciones.com, www.oteroediciones.com {\n")
out.append("    handle /tapas/* {\n")
out.append("        root * " + remote_dir + "/static\n")
out.append("        file_server\n")
out.append("    }\n")
out.append("    reverse_proxy 127.0.0.1:8091\n")
out.append("}\n")
out.append(end + "\n")
with open(path, "w") as f:
    f.writelines(out)
PY

if command -v caddy >/dev/null 2>&1; then
  caddy validate --config "$CADDY_FILE" >/dev/null
fi
if systemctl list-unit-files 2>/dev/null | grep -q '^caddy.service'; then
  systemctl enable --now caddy 2>/dev/null || true
  systemctl reload caddy 2>/dev/null || systemctl restart caddy
fi

for attempt in 1 2 3 4 5 6 7 8 9 10; do
  if curl --fail --silent http://127.0.0.1:8091/healthz >/dev/null; then
    echo "Health check passed on attempt $attempt."
    exit 0
  fi
  sleep 1
done
echo 'Health check failed after 10 seconds.' >&2
systemctl status "$SERVICE" --no-pager || true
journalctl -u "$SERVICE" -n 50 --no-pager || true
exit 1
REMOTE_SCRIPT

echo "==> Deployment completed successfully"
