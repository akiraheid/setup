#!/bin/bash
set -euo pipefail

CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}"
OWUI_CONFIG_DIR=${CONFIG_DIR}/openwebui
SECRETS_FILE="${OWUI_CONFIG_DIR}/secrets.env"
UNIT_DIR="${CONFIG_DIR}/systemd/user"

# The nginx cert/config mounts below must already exist (install.sh creates
# them). podman refuses to bind-mount a missing source, so fail early with a
# clear message instead of a cryptic error from `podman create`.
for f in openwebui-tls.conf ca.crt server.crt server.key; do
	if [ ! -f "$OWUI_CONFIG_DIR/$f" ]; then
		echo "ERROR: $OWUI_CONFIG_DIR/$f is missing. Run install.sh first." >&2
		exit 1
	fi
done

if [ ! -f "$SECRETS_FILE" ]; then
	echo "ERROR: $SECRETS_FILE is missing." >&2
	echo "Create it with the two secrets below (chmod 600):" >&2
	echo "  WEBUI_SECRET_KEY=$(openssl rand -hex 32)" >&2
	echo "  OPEN_TERMINAL_API_KEY=$(openssl rand -hex 32)" >&2
	exit 1
fi

# Warn if the file is readable by anyone but the owner.
perm=$(stat -c '%a' "$SECRETS_FILE")
case "$perm" in
600|400) ;;
*)
	echo "WARNING: $SECRETS_FILE has mode $perm; run: chmod 600 $SECRETS_FILE" >&2
	;;
esac

# Source the secrets with tracing off
set -a
# shellcheck disable=SC1090
. "$SECRETS_FILE"
set +a

: "${WEBUI_SECRET_KEY:?WEBUI_SECRET_KEY not set in $SECRETS_FILE}"
: "${OPEN_TERMINAL_API_KEY:?OPEN_TERMINAL_API_KEY not set in $SECRETS_FILE}"

# One network per backend, each shared only with the container that needs it.
# Nothing is reachable from another container unless openwebui is the peer.
for net in owui-ollama owui-kokoro owui-terminal owui-nginx; do
	podman network inspect "$net" >/dev/null 2>&1 || podman network create "$net"
done

echo "Generate Ollama systemd unit file..."
# --memory is 1g because the machine uses shared memory (RAM + GPU VRAM) and the
# GPU is already set to use 90% of the memory.
#
# OLLAMA_KV_CACHE_TYPE=q8_0 per Ollama recommendation takes half the memory with
# only slight loss in precision.
# https://docs.ollama.com/faq#how-can-i-set-the-quantization-type-for-the-k/v-cache
#
# No published port: only openwebui reaches it, over owui-ollama.
podman create --name ollama \
	--cpus=15 \
	--device /dev/kfd \
	--device /dev/dri \
	-e "OLLAMA_IGPU_ENABLE=1" \
	-e "OLLAMA_KV_CACHE_TYPE=q8_0" \
	--group-add keep-groups \
	--memory=1g \
	--memory-reservation=500m \
	--network "owui-ollama" \
	--replace \
	-v "ollama-data:/root/.ollama:rw" \
	docker.io/ollama/ollama:0.40.26-rocm

podman generate systemd --new --name ollama > "ollama.service"
podman rm ollama

# Settings recommended by OpenWebUI
# https://docs.openwebui.com/getting-started/essentials
# ENABLE_MEMORY_SYSTEM_CONTEXT=false to turn off automatic injection every chat
# AIOHTTP_CLIENT_STREAM_IDLE_TIMEOUT to cause messages to timeout if Ollama
# hasn't responded
echo "Generate Open WebUI Computer systemd unit file..."
name=openwebui
podman create --name "${name}" \
	--cpus=2 \
	-e "AIOHTTP_CLIENT_STREAM_IDLE_TIMEOUT=120" \
	-e "AUDIO_TTS_OPENAI_API_BASE_URL=http://kokoro:8880/v1" \
	-e "AUDIO_TTS_OPENAI_API_KEY=not-necessary" \
	-e "ENABLE_AUTOCOMPLETE_GENERATION=False" \
	-e "ENABLE_FOLLOW_UP_GENERATION=False" \
	-e "ENABLE_KB_EXEC=True" \
	-e "ENABLE_MEMORY_SYSTEM_CONTEXT=false" \
	-e "ENABLE_TAGS_GENERATION=False" \
	-e "ENABLE_TEXT_COMPACTION=True" \
	-e "ENABLE_TITLE_GENERATION=False" \
	-e "OLLAMA_BASE_URL=http://ollama:11434" \
	-e "WEB_SEARCH_ENGINE=duckduckgo" \
	-e "WEBUI_SECRET_KEY=${WEBUI_SECRET_KEY}" \
	--memory=1g \
	--memory-reservation=500m \
	--network "owui-ollama" \
	--network "owui-kokoro" \
	--network "owui-terminal" \
	--network "owui-nginx" \
	-p "127.0.0.1:8080:8080" \
	--replace \
	-v "openwebui-data:/app/backend/data:rw" \
	ghcr.io/open-webui/open-webui:v0.14.3

podman generate systemd --new --name "${name}" > "${name}.service"
podman rm "${name}"

echo "Generate Open WebUI Terminal systemd unit file..."
name=openwebui-terminal
podman create --name "${name}" \
	--cpus=2 \
	-e "OPEN_TERMINAL_API_KEY=${OPEN_TERMINAL_API_KEY}" \
	--memory=2g \
	--memory-reservation=500m \
	--network "owui-terminal" \
	--replace \
	-v "openwebui-terminal-user:/home/user:rw" \
	ghcr.io/open-webui/open-terminal:0.19.4

podman generate systemd --new --name "${name}" > "${name}.service"
podman rm "${name}"

echo "Generate Kokoro systemd unit file..."
name=kokoro
podman create --name "${name}" \
	--cpus=15 \
	--memory=10g \
	--memory-reservation=500m \
	--network "owui-kokoro" \
	--replace \
	ghcr.io/remsky/kokoro-fastapi-cpu:v0.12.0

podman generate systemd --new --name "${name}" > "${name}.service"
podman rm "${name}"

echo "Generate Open WebUI nginx systemd unit file..."
# The only listener reachable from outside this machine, and only via the
# reverse tunnel. It terminates TLS itself, so the VPS sees ciphertext.
name=openwebui-nginx
podman create --name "${name}" \
	--cpus=1 \
	--memory=256m \
	--memory-reservation=64m \
	--network "owui-nginx" \
	-p "127.0.0.1:8443:8443" \
	-v "${OWUI_CONFIG_DIR}/openwebui-tls.conf:/etc/nginx/conf.d/default.conf:ro,Z" \
	-v "${OWUI_CONFIG_DIR}/ca.crt:/etc/nginx/certs/ca.crt:ro,Z" \
	-v "${OWUI_CONFIG_DIR}/server.crt:/etc/nginx/certs/server.crt:ro,Z" \
	-v "${OWUI_CONFIG_DIR}/server.key:/etc/nginx/certs/server.key:ro,Z" \
	--replace \
	docker.io/library/nginx:1-alpine

podman generate systemd --new --name "${name}" > "${name}.service"
podman rm "${name}"

mkdir -p "$UNIT_DIR"
units="ollama openwebui openwebui-terminal kokoro openwebui-nginx"
for u in $units; do
	echo "Installing ${u}.service user unit into ${UNIT_DIR}..."

	# The generated units embed the secrets as -e arguments, so keep them
	# owner-readable only.
	install -m 600 "${u}.service" "${UNIT_DIR}/${u}.service"
	rm "${u}.service"
done

systemctl --user daemon-reload
for u in $units; do
	systemctl --user enable "${u}.service"
done

# Start nginx last: its upstream name only resolves once openwebui is up.
systemctl --user start ollama.service openwebui.service openwebui-terminal.service kokoro.service
systemctl --user start openwebui-nginx.service

echo "Done. Status:"
systemctl --user --no-pager --lines=0 status $units || true

