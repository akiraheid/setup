#!/bin/bash
set -ex

this_dir=$(dirname "$(readlink -f "$0")")
cd "$this_dir"

echo "Generate Ollama systemd unit file..."
# --memory is 1g because the machine uses shared memory (RAM + GPU VRAM) and the
# GPU is already set to use 90% of the memory.
#
# OLLAMA_KV_CACHE_TYPE=q8_0 per Ollama recommendation takes half the memory with
# only slight loss in precision.
# https://docs.ollama.com/faq#how-can-i-set-the-quantization-type-for-the-k/v-cache
podman create --name ollama \
	--cpus=15 \
	--device /dev/kfd \
	--device /dev/dri \
	-e "OLLAMA_IGPU_ENABLE=1" \
	-e "OLLAMA_KV_CACHE_TYPE=q8_0" \
	--group-add keep-groups \
	--memory=1g \
	--memory-reservation=500m \
	-p "11434:11434" \
	--replace \
	-v "ollama-data:/root/.ollama:rw" \
	docker.io/ollama/ollama:0.40.15-rocm

podman generate systemd --new --name ollama > "ollama.service"
podman rm ollama

# Settings recommended by OpenWebUI
# https://docs.openwebui.com/getting-started/essentials
# ENABLE_MEMORY_SYSTEM_CONTEXT=false to turn off automatic injection every chat
echo "Generate Open WebUI Computer systemd unit file..."
name=openwebui
podman create --name "${name}" \
	--cpus=2 \
	-e "ENABLE_AUTOCOMPLETE_GENERATION=False" \
	-e "ENABLE_FOLLOW_UP_GENERATION=False" \
	-e "ENABLE_KB_EXEC=True" \
	-e "ENABLE_MEMORY_SYSTEM_CONTEXT=false" \
	-e "ENABLE_TAGS_GENERATION=False" \
	-e "ENABLE_TEXT_COMPACTION=True" \
	-e "ENABLE_TITLE_GENERATION=False" \
	-e "OLLAMA_BASE_URL=http://host.containers.internal:11434" \
	-e "WEB_SEARCH_ENGINE=duckduckgo" \
	-e "WEBUI_SECRET_KEY=your-secret-key" \
	--memory=1g \
	--memory-reservation=500m \
	-p "8080:8080" \
	--replace \
	-v "openwebui-data:/app/backend/data:rw" \
	ghcr.io/open-webui/open-webui:v0.13.4

podman generate systemd --new --name "${name}" > "${name}.service"
podman rm "${name}"

echo "Generate Open WebUI Terminal systemd unit file..."
name=openwebui-terminal
podman create --name "${name}" \
	--cpus=2 \
	-e "OPEN_TERMINAL_API_KEY=your-secret-key" \
	--memory=2g \
	--memory-reservation=500m \
	-p "8081:8000" \
	--replace \
	-v "openwebui-terminal-user:/home/user:rw" \
	ghcr.io/open-webui/open-terminal:0.18.7

podman generate systemd --new --name "${name}" > "${name}.service"
podman rm "${name}"

echo "Generate Kokoro systemd unit file..."
name=kokoro
podman create --name "${name}" \
	--cpus=15 \
	--memory=10g \
	--memory-reservation=500m \
	-p "8880:8880" \
	--replace \
	ghcr.io/remsky/kokoro-fastapi-cpu:v0.5.0

podman generate systemd --new --name "${name}" > "${name}.service"
podman rm "${name}"
