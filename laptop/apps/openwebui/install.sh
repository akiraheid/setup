#!/usr/bin/env bash
#
# Generate a TLS certificate, start the containers, and open a reverse tunnel to
# the VPS.

set -euo pipefail

umask 077

CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/openwebui"
CA_KEY_FILE="$CONFIG_DIR"/ca.key
CA_CRT_FILE="$CONFIG_DIR"/ca.crt
PHONE_KEY_FILE="$CONFIG_DIR"/phone.key
PHONE_CRT_FILE="$CONFIG_DIR"/phone.crt
PHONE_CSR_FILE="$CONFIG_DIR"/phone.csr

mkdir -p "$CONFIG_DIR"

# Reverse-tunnel settings.
# REMOTE_PORT is the public port opened on the VPS.
# LOCAL_TLS_PORT is the local port the NGINX TLS listener is bound to.
VPS_USER="${VPS_USER:-$USER}"
VPS_HOST="${VPS_HOST:-}"
REMOTE_PORT="${REMOTE_PORT:-8080}"
LOCAL_TLS_PORT="${LOCAL_TLS_PORT:-8443}"

thisDir=$(dirname "$(readlink -f "$0")")

# Generate the server certificate
generate_server_cert() {
	# No arguments

	openssl genrsa -out "$CONFIG_DIR/server.key" 2048
	openssl req -new -key "$CONFIG_DIR/server.key" -subj "/CN=laptop-site" -out "$CONFIG_DIR/server.csr"

	local ext
	ext="$(mktemp)"
	printf 'subjectAltName=DNS:laptop-site\n' > "$ext"
	printf 'extendedKeyUsage=clientAuth\n' >> "$ext"

	openssl x509 -req -in "$CONFIG_DIR/server.csr" \
		-CA "$CONFIG_DIR/ca.crt" \
		-CAkey "$CONFIG_DIR/ca.key" \
		-CAcreateserial \
		-days 3650 \
		-sha256 \
		-extfile "$ext" \
		-out "$CONFIG_DIR/server.crt"

	rm -f "$ext"
}

# Generate the CA certificate
generate_ca_cert() {
	# No arguments

	if [ ! -f "$CA_KEY_FILE" ]; then
		echo "Generating CA key: $CA_KEY_FILE"
		openssl genrsa -out "$CA_KEY_FILE" 4096
	fi
	if [ ! -f "$CA_CRT_FILE" ]; then
		echo "Generating CA certificate: $CA_CRT_FILE"
		openssl req -x509 -new -key "$CA_KEY_FILE" -sha256 -days 3650 -subj "/CN=laptop-site-ca" -out "$CA_CRT_FILE"
	fi
}

generate_phone_cert() {
	# No arguments

	if [ ! -f "$PHONE_KEY_FILE" ]; then
		echo "Generating phone key: $PHONE_KEY_FILE"
		openssl genrsa -out "$PHONE_KEY_FILE" 2048
	fi
	if [ ! -f "$PHONE_CSR_FILE" ]; then
		echo "Generating phone CSR: $PHONE_CSR_FILE"
		openssl req -new -key "$PHONE_KEY_FILE" -subj "/CN=phone" -out "$PHONE_CSR_FILE"
	fi
	if [ ! -f "$PHONE_CRT_FILE" ]; then
		echo "Signing phone certificate: $PHONE_CRT_FILE"
		local ext
		ext="$(mktemp)"
		printf 'extendedKeyUsage=clientAuth\n' > "$ext"
		openssl x509 -req -in "$PHONE_CSR_FILE" -CA "$CA_CRT_FILE" -CAkey "$CA_KEY_FILE" \
			-CAcreateserial -days 3650 -sha256 \
			-extfile "$ext" -out "$PHONE_CRT_FILE"
		rm -f "$ext"
	fi
	local phone_p12
	phone_p12=$APP_DIR/phone.p12
	if [ ! -f "$phone_p12" ]; then
		echo "Generating phone P12"
		openssl pkcs12 -export -in "$PHONE_CRT_FILE" -inkey "$PHONE_KEY_FILE" \
           -certfile "$CA_CRT_FILE" -out "$phone_p12"
	fi
}

start_containers() {
	# No arguments

	install -m 600 "${thisDir}/openwebui-tls.conf" "${CONFIG_DIR}/openwebui-tls.conf"
	bash "${thisDir}"/start_containers.sh
}

install_reverse_tunnel() {
	# No arguments

	# Keys are generated on the laptop and never leave it. The VPS only sees
	# the SSH transport and encrypted bytes.
	#
	# The phone reaches the laptop with:
	#   https://<vps-host>:<REMOTE_PORT>
	# and the phone's client certificate is verified by the laptop.

	if [ -z "$VPS_HOST" ]; then
		echo "ERROR: VPS_HOST is not set. Run as: VPS_HOST=example.org $0" >&2
		exit 1
	fi

	# Refuse to open a tunnel to a port nothing is listening on. Otherwise the
	# failure surfaces later as a confusing handshake error on the phone.
	if ! ss -ltnH "sport = :$LOCAL_TLS_PORT" | grep -q .; then
		echo "ERROR: nothing is listening on 127.0.0.1:$LOCAL_TLS_PORT." >&2
		echo "Start the laptop's TLS server first, or set LOCAL_TLS_PORT." >&2
		exit 1
	fi

	echo "Opening reverse tunnel: VPS 0.0.0.0:$REMOTE_PORT -> laptop 127.0.0.1:$LOCAL_TLS_PORT"
	echo "The VPS will reject nothing; the laptop's TLS server does the client-cert check."
	echo "Running in the foreground. Keep this shell open, or run this script under a"
	echo "systemd --user unit."

	local ssh_bin
	ssh_bin="$(command -v ssh)"

	# The service has no terminal, so ssh cannot ask for a passphrase or a
	# host-key confirmation. BatchMode=yes makes it fail fast and loudly
	# instead of hanging.
	local tunnel_svc
	tunnel_svc="openwebui-tunnel.service"
	local unit_dir
	unit_dir=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
	echo "Writing $unit_dir/$tunnel_svc"
	mkdir -p "$unit_dir"
	cat > "$unit_dir/$tunnel_svc" <<EOF
[Unit]
Description=Reverse SSH tunnel for openwebui site (VPS ${REMOTE_PORT} -> laptop ${LOCAL_TLS_PORT})
Wants=network-online.target
After=network-online.target
# Never stop retrying after a failure burst.
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart=${ssh_bin} -N -T \\
    -o ExitOnForwardFailure=yes \\
    -o ServerAliveInterval=30 \\
    -o ServerAliveCountMax=3 \\
    -o BatchMode=yes \\
    -R 0.0.0.0:${REMOTE_PORT}:127.0.0.1:${LOCAL_TLS_PORT} \\
    ${VPS_HOST}
Restart=always
RestartSec=10

[Install]
WantedBy=default.target
EOF

	systemctl --user daemon-reload
	systemctl --user enable "$tunnel_svc"
	systemctl --user restart "$tunnel_svc"

	# Give ssh a moment, then report whether the forward actually bound.
	sleep 3
	if systemctl --user is-active --quiet "$tunnel_svc"; then
		echo "Tunnel service is active: VPS 0.0.0.0:${REMOTE_PORT} -> laptop 127.0.0.1:${LOCAL_TLS_PORT}"
		echo "The VPS decrypts nothing; the laptop's TLS server does the client-cert check."
	else
		echo "ERROR: $tunnel_svc failed to start. Recent log:" >&2
		journalctl --user -u "$tunnel_svc" -n 20 --no-pager >&2 || true
		exit 1
	fi
}

# Script entry point
main() {
	# No arguments

	#generate_ca_cert
	#generate_server_cert
	#generate_phone_cert
	#start_containers
	install_reverse_tunnel
}

main "$@"
