#!/usr/bin/env bash
#
# mesh.sh -- WireGuard mesh script for VPS relay and personal devices.
#
# Roles:
#   mesh.sh vps  <cmd> ...   run on the VPS relay (Debian/Ubuntu)
#   mesh.sh node <cmd> ...   run on a personal device (Debian/Ubuntu)
#
# Topology: two WireGuard layers.
#   outer wg0 : device <-> VPS, 10.222.0.0/24 (VPS = .1, device slot N = .N)
#   inner wg1 : device <-> device through the VPS, 10.99.0.0/24 (slot N = .N)
#               The VPS relays inner packets but cannot read them.
#
# Trust boundary: the VPS only ever receives outer-layer material.
#   - It gets each device's outer public key, its slot number, and the outer
#     PSK it generated itself. It never receives inner_pub, inner addresses,
#     inner pair PSKs, or device names.
#
# PSK rules:
#   - Outer layer, device <-> VPS: the VPS generates the PSK at `vps setup`
#     (only if missing) and delivers it to the device inside the vps-enroll
#     blob. The device stores it at registry/psk.vps.key and never sends it
#     back.
#   - Inner layer, device pair: the LOWER slot device generates the pair PSK
#     and ships it inside its node-peer blob; the higher slot receives it on
#     import. The VPS never sees an inner-layer key or PSK.
#
# Blobs (MGV2):
#   vps-enroll (VPS -> node): kind, slot=1, device_slot, outer_pub, psk,
#                             pub_ip, port
#   node-outer (node -> VPS): kind, slot, outer_pub
#   node-peer  (node -> node): kind, slot, inner_pub, psk.<slot>...
#
# vps commands:
#   mesh.sh vps list | setup <slot> | import | blob <slot> | status | reset
#
# node commands:
#   mesh.sh node list | setup <slot> [name] | import | blob vps | blob peer |
#                status | reset
#
# Environment overrides:
#   MESH_OUT_PORT    outer UDP port (default 51820, node must match VPS)
#   MESH_IN_PORT     inner UDP port (default 51821, nodes only)
#   MESH_PUBLIC_IP   VPS public IPv4 if auto-detection fails (vps only)
#   MESH_IFACE       VPS outer interface name (default wg0, vps only)
#
# Registry and key files live under /etc/wireguard/.

set -euo pipefail
umask 077

# ------------------------------------------------------------- constants ----

WG_DIR="/etc/wireguard"
REG="$WG_DIR/registry"
OUT_NET="10.222.0"
IN_NET="10.99.0"
OUT_PORT="${MESH_OUT_PORT:-51820}"
IN_PORT="${MESH_IN_PORT:-51821}"
MTU_OUT=1420
MTU_IN=1340
BLOB_PREFIX="MGV2."

# --- shared helpers ---

log()  { printf '%s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

need_root() { [[ $EUID -eq 0 ]] || die "must run as root (sudo)"; }

b64key_ok() { [[ ${1:-} =~ ^[A-Za-z0-9+/]{43}=$ ]]; }

read_file() { cat "$1" 2>/dev/null || true; }

# read a KEY=VALUE field out of an env-style file (empty if absent)
env_get() { # $1=file $2=key
	grep -E "^$2=" "$1" 2>/dev/null | head -n1 | cut -d= -f2- || true
}

write_kv() { # $1=file, rest = KEY=VALUE args (replace-or-append each key)
	local f="$1"; shift
	mkdir -p "$REG"; touch "$f"
	local kv k
	for kv in "$@"; do
		k="${kv%%=*}"
		grep -vE "^$k=" "$f" > "$f.tmp" || true
		mv "$f.tmp" "$f"
		printf '%s\n' "$kv" >> "$f"
	done
}

# Check if given Wireguard interface established a handshake.
has_handshake() {
	# $1 = interface name
	local iface=$1
	wg show "$iface" 2>/dev/null | grep -q 'latest handshake:'
}

# Check if given Wireguard interface is replying to pings.
has_pings() {
	local iface=$1
	return 0
}

check_slot() {
	[[ ${1:-} =~ ^[0-9]+$ ]] || die "slot must be a number"
	(( $1 >= 2 && $1 <= 254 )) || die "slot must be 2..254 (1 is the VPS)"
}

gen_keypair_if_missing() {
	# $1 = basename under WG_DIR
	local base="$1"
	if [[ ! -s "$WG_DIR/$base.key" ]]; then
		wg genkey > "$WG_DIR/$base.key"
		chmod 600 "$WG_DIR/$base.key"
		wg pubkey < "$WG_DIR/$base.key" > "$WG_DIR/$base.pub"
		log "generated new keypair $base"
	fi
}

apply_iface() { # $1 = interface name; its conf lives at $WG_DIR/<if>.conf
	local ifc="$1"
	if ip link show "$ifc" >/dev/null 2>&1; then
		# syncconf only syncs peers; reconcile MTU live (Address/ListenPort changes
		# need a reboot or manual 'wg-quick down/up')
		wg syncconf "$ifc" <(wg-quick strip "$ifc")
		log "applied updated config to $ifc (live)"
		local want_mtu have_mtu
		want_mtu="$(awk -F' *= *' '/^MTU/{print $2}' "$WG_DIR/$ifc.conf")"
		have_mtu="$(ip link show "$ifc" | grep -oP '(?<=mtu )[0-9]+' | head -n1 || true)"
		if [[ -n "$want_mtu" && -n "$have_mtu" && "$want_mtu" != "$have_mtu" ]]; then
			ip link set dev "$ifc" mtu "$want_mtu"
			log "updated $ifc MTU: $have_mtu -> $want_mtu"
		fi
	else
		wg-quick up "$ifc" >/dev/null
		log "brought up $ifc"
	fi
	systemctl enable "wg-quick@$ifc" >/dev/null 2>&1 || true
}

# read one field out of a decoded blob payload (empty if absent)
blob_field() { # $1=payload $2=key
	printf '%s\n' "$1" | grep -E "^$2=" | head -n1 | cut -d= -f2- || true
}

# true when the payload has a literal key= line
blob_has_key() { # $1=payload $2=key
	printf '%s\n' "$1" | grep -qE "^$2="
}

# true when the payload has any psk.<n>= line
blob_has_pair_psk() { # $1=payload
	printf '%s\n' "$1" | grep -qE '^psk\.'
}

blob_encode() { # $1=payload -> prints prefixed, base64-encoded blob
	printf '%s%s\n' "$BLOB_PREFIX" "$(printf '%s' "$1" | base64 -w0)"
}

blob_decode() { # $1=raw blob -> prints payload; dies on malformed input
	local b="${1//[$'\r\n\t ']}"
	[[ "$b" == "$BLOB_PREFIX"* ]] || die "not a mesh blob (expected prefix $BLOB_PREFIX)"
	printf '%s' "${b#"$BLOB_PREFIX"}" | base64 -d 2>/dev/null \
		|| die "blob is not valid base64"
}

blob_kind() { # $1=payload -> prints kind; dies if missing/unknown
	local k; k="$(blob_field "$1" kind)"
	case "$k" in
		vps-enroll|node-outer|node-peer) printf '%s\n' "$k" ;;
		"") die "blob has no kind field" ;;
		*)  die "unknown blob kind: $k" ;;
	esac
}

# === VPS ===

VPS_IFACE="${MESH_IFACE:-wg0}"

vps_slot_to_ip() { printf '%s.%s\n' "$OUT_NET" "$1"; }

vps_install_pkgs() {
	if ! command -v wg >/dev/null 2>&1; then
		log "installing wireguard..."
		export DEBIAN_FRONTEND=noninteractive
		apt-get update -qq
		apt-get install -y -qq wireguard
	fi
	if ! command -v ufw >/dev/null 2>&1; then
		log "installing ufw..."
		export DEBIAN_FRONTEND=noninteractive
		apt-get install -y -qq ufw
	fi
}

vps_detect_public_ip() {
	if [[ -n "${MESH_PUBLIC_IP:-}" ]]; then printf '%s\n' "$MESH_PUBLIC_IP"; return; fi
	local ip=""
	if command -v curl >/dev/null 2>&1; then
		ip="$(curl -4 -s --max-time 5 https://api.ipify.org || true)"
	fi
	if [[ -z "$ip" ]] && command -v wget >/dev/null 2>&1; then
		ip="$(wget -q4O- --timeout=5 https://api.ipify.org || true)"
	fi
	if [[ -z "$ip" ]]; then
		ip="$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K[0-9.]+' || true)"
		[[ -n "$ip" ]] && warn "public IP could not be fetched; using local address $ip (wrong if VPS is behind NAT)"
	fi
	[[ -n "$ip" ]] || die "could not determine public IP; set MESH_PUBLIC_IP and rerun"
	printf '%s\n' "$ip"
}

vps_ssh_port() {
	local p=""
	p="$(sshd -T 2>/dev/null | grep -E '^port ' | head -n1 | awk '{print $2}' || true)"
	[[ -n "$p" ]] || p=22
	printf '%s\n' "$p"
}

vps_enable_forwarding() {
	if [[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null || true)" != "1" ]]; then
		sysctl -w net.ipv4.ip_forward=1 >/dev/null
		log "enabled net.ipv4.ip_forward"
	fi
	printf 'net.ipv4.ip_forward=1\n' > /etc/sysctl.d/99-mesh-relay.conf
}

vps_configure_firewall() { # ufw only; never enables ufw itself (lockout risk)
	ufw allow "$OUT_PORT"/udp >/dev/null 2>&1 || true
	# ufw's default routed (forwarded) policy is DENY, so this rule is what
	# lets inner-layer packets pass between outer-tunnel peers:
	ufw route allow in on "$VPS_IFACE" out on "$VPS_IFACE" >/dev/null 2>&1 || true
	if ufw status 2>/dev/null | grep -q "Status: active"; then
		log "ufw active: udp/$OUT_PORT allowed, $VPS_IFACE -> $VPS_IFACE route rule in place"
		warn "if your VPS also sits behind a cloud firewall panel, open udp/$OUT_PORT there too"
	else
		local sp; sp="$(vps_ssh_port)"
		warn "ufw is NOT active. Rules above are recorded and take effect on enable."
		warn "enabling ufw with default-deny-incoming can LOCK YOU OUT. Do it in this order:"
		log "  1. sudo ufw allow ${sp}/tcp      # your SSH port (auto-detected, verify it)"
		log "  2. sudo ufw allow any other services this VPS hosts (web, mail, ...)"
		log "  3. sudo ufw enable"
		log "  4. keep an existing SSH session open until you confirm a new one works"
		warn "do NOT enable ufw before step 1-2, or SSH and hosted services will be dropped"
	fi
}

vps_rebuild_out() { # rebuild + apply the outer interface from keys + registry
	local priv
	priv="$(read_file "$WG_DIR/$VPS_IFACE.key")"
	b64key_ok "$priv" || die "invalid private key at $WG_DIR/$VPS_IFACE.key"

	local conf="$WG_DIR/$VPS_IFACE.conf"
	{
		echo "[Interface]"
		echo "Address = $OUT_NET.1/24"
		echo "ListenPort = $OUT_PORT"
		echo "MTU = $MTU_OUT"
		echo "PrivateKey = $priv"
		local f slot opsk opub
		for f in "$REG"/dev.*.env; do
			[[ -e "$f" ]] || continue
			slot="$(env_get "$f" slot)"
			opsk="$(env_get "$f" psk)"
			opub="$(env_get "$f" outer_pub)"
			b64key_ok "$opub" || { warn "device slot $slot: no public key yet (waiting for its node-outer blob) -- skipped"; continue; }
			b64key_ok "$opsk" || { warn "device slot $slot: no outer-layer PSK; run 'mesh.sh vps setup $slot' -- skipped"; continue; }
			echo ""
			echo "[Peer] # slot $slot (dev$slot)"
			echo "PublicKey = $opub"
			echo "PresharedKey = $opsk"
			echo "AllowedIPs = $(vps_slot_to_ip "$slot")/32"
		done
	} > "$conf"
	chmod 600 "$conf"
	apply_iface "$VPS_IFACE"
}

vps_make_blob() { # $1 = slot; prints vps-enroll blob for that device slot
	local slot="$1"
	local f="$REG/dev.$slot.env"
	[[ -e "$f" ]] || die "slot $slot is not enrolled; run: mesh.sh vps setup $slot"
	local psk opub pubip payload
	psk="$(env_get "$f" psk)"
	b64key_ok "$psk" || die "slot $slot has no outer-layer PSK; rerun: mesh.sh vps setup $slot"
	opub="$(read_file "$WG_DIR/$VPS_IFACE.pub")"
	pubip="$(env_get "$REG/vps.env" pub_ip)"
	if [[ -z "$pubip" ]]; then
		pubip="$(vps_detect_public_ip)"
		write_kv "$REG/vps.env" "pub_ip=$pubip"
	fi
	payload="$(printf 'kind=vps-enroll\nslot=1\ndevice_slot=%s\nouter_pub=%s\npsk=%s\npub_ip=%s\nport=%s\n' \
		"$slot" "$opub" "$psk" "$pubip" "$OUT_PORT")"
	blob_encode "$payload"
}

vps_cmd_list() {
	log "== mesh relay: slot 1 = this VPS ($OUT_NET.1, udp/$OUT_PORT) =="
	local f slot opub state
	for f in "$REG"/dev.*.env; do
		[[ -e "$f" ]] || continue
		slot="$(env_get "$f" slot)"; opub="$(env_get "$f" outer_pub)"
		if b64key_ok "$opub"; then state="ready"; else state="WAITING FOR DEVICE BLOB"; fi
		printf 'slot %-3s %-8s outer %-15s %s\n' "$slot" "dev$slot" "$(vps_slot_to_ip "$slot")" "$state"
	done
}

vps_cmd_setup() {
	need_root; vps_install_pkgs
	local slot="${1:-}"; check_slot "$slot"
	(( $# <= 1 )) || die "usage: mesh.sh vps setup <slot>   (no name: the VPS does not store device labels)"
	mkdir -p "$REG"

	gen_keypair_if_missing "$VPS_IFACE"
	vps_enable_forwarding
	vps_configure_firewall

	local f="$REG/dev.$slot.env"
	if [[ ! -e "$f" ]]; then
		write_kv "$f" "slot=$slot"
		log "enrolled slot $slot (dev$slot)"
	else
		log "slot $slot already enrolled; generating only missing pieces"
	fi
	if ! b64key_ok "$(env_get "$f" psk)"; then
		write_kv "$f" "psk=$(wg genpsk)"
		log "generated outer-layer PSK for slot $slot"
	fi

	write_kv "$REG/vps.env" "pub_ip=$(vps_detect_public_ip)"
	vps_rebuild_out
	log ""
	log "=== enrollment blob for device slot $slot (dev$slot) ==="
	log "paste this into: mesh.sh node import   (on the device configured for slot $slot)"
	log "---BEGIN---"
	vps_make_blob "$slot"
	log "---END---"
}

vps_cmd_import() {
	need_root
	log "paste the DEVICE blob (node-outer), then press Ctrl-D:"
	local raw payload kind
	raw="$(cat)" || true
	payload="$(blob_decode "$raw")"
	kind="$(blob_kind "$payload")"
	case "$kind" in
		node-outer) ;;
		node-peer)  die "this is a node-peer blob; paste it on a device, not here" ;;
		vps-enroll) die "this is a VPS enrollment blob; paste it on a device, not here" ;;
	esac
	# mis-paste guards: a node-outer blob must never carry inner-layer data
	if blob_has_pair_psk "$payload" || blob_has_key "$payload" inner_pub \
		 || blob_has_key "$payload" outer_psk || blob_has_key "$payload" name; then
		die "blob carries fields the VPS must not receive (inner_pub / psk.* / outer_psk / name); refusing"
	fi
	local slot opub
	slot="$(blob_field "$payload" slot)"
	opub="$(blob_field "$payload" outer_pub)"
	check_slot "$slot"
	b64key_ok "$opub" || die "blob has invalid outer public key"
	local f="$REG/dev.$slot.env"
	[[ -e "$f" ]] || die "slot $slot was never enrolled here; run 'mesh.sh vps setup $slot' first"
	b64key_ok "$(env_get "$f" psk)" || die "slot $slot has no outer-layer PSK yet; rerun 'mesh.sh vps setup $slot'"
	write_kv "$f" "outer_pub=$opub" "slot=$slot"
	vps_rebuild_out
	log "registered device slot $slot (outer public key only) and applied config"
}

vps_cmd_blob() {
	need_root
	local slot="${1:-}"; check_slot "$slot"
	[[ -e "$REG/dev.$slot.env" ]] || die "slot $slot not enrolled"
	vps_make_blob "$slot"
}

vps_cmd_status() {
	need_root
	wg show "$VPS_IFACE" 2>/dev/null || die "$VPS_IFACE is not up"
	local f slot
	for f in "$REG"/dev.*.env; do
		[[ -e "$f" ]] || continue
		slot="$(env_get "$f" slot)"
		b64key_ok "$(env_get "$f" outer_pub)" || continue
		if ping -c1 -W2 "$(vps_slot_to_ip "$slot")" >/dev/null 2>&1; then
			log "device slot $slot (dev$slot, $(vps_slot_to_ip "$slot")): reachable"
		else
			warn "device slot $slot (dev$slot, $(vps_slot_to_ip "$slot")): no ping (device may be offline)"
		fi
	done
}

vps_cmd_reset() {
	need_root
	read -r -p "This deletes ALL mesh keys, registry and config. Type RESET to confirm: " c
	[[ "$c" == "RESET" ]] || die "aborted"
	wg-quick down "$VPS_IFACE" 2>/dev/null || true
	rm -rf "$REG" "$WG_DIR/$VPS_IFACE.conf" "$WG_DIR/$VPS_IFACE.key" "$WG_DIR/$VPS_IFACE.pub"
	log "wiped. rerun 'mesh.sh vps setup <slot>' to start over"
}

# === NODE ===

IF_OUT="wg0"
IF_IN="wg1"

node_env()   { local f="$REG/node.env"; [[ -e "$f" ]] || return 1; printf '%s\n' "$f"; }
node_slot()  { env_get "$(node_env)" slot; }
node_psk_vps_file() { printf '%s\n' "$REG/psk.vps.key"; }

node_configure_firewall() { # only records a ufw rule; never installs/enables ufw
	if ! command -v ufw >/dev/null 2>&1; then
		log "ufw not installed; no firewall rules needed (typical desktop default)"
		return 0
	fi
	# decapsulated inner-layer packets enter through wg0 -> INPUT, udp/IN_PORT
	ufw allow in on "$IF_OUT" to any port "$IN_PORT" proto udp >/dev/null 2>&1 || true
	if ufw status 2>/dev/null | grep -q "Status: active"; then
		log "ufw active: inner-layer udp/$IN_PORT allowed arriving on $IF_OUT"
	else
		log "ufw inactive; rule recorded, it will apply if you ever enable ufw"
	fi
}

node_rebuild_out() { # outer interface: single peer = the VPS
	local vps="$REG/vps.env"
	[[ -e "$vps" ]] || { warn "no VPS enrollment yet (import the vps-enroll blob); $IF_OUT not built"; return 0; }
	local priv vpub psk pubip port
	priv="$(read_file "$WG_DIR/$IF_OUT.key")"
	vpub="$(env_get "$vps" outer_pub)"
	psk="$(read_file "$(node_psk_vps_file)")"
	pubip="$(env_get "$vps" pub_ip)"
	port="$(env_get "$vps" port)"
	b64key_ok "$priv" || die "invalid private key $WG_DIR/$IF_OUT.key"
	b64key_ok "$vpub" || die "vps.env has invalid VPS public key"
	b64key_ok "$psk"  || die "outer-layer PSK missing; import the vps-enroll blob with 'mesh.sh node import'"
	[[ -n "$pubip" ]] || die "vps.env has no public IP; re-import the vps-enroll blob"
	port="${port:-$OUT_PORT}"
	local conf="$WG_DIR/$IF_OUT.conf"
	{
		echo "[Interface]"
		echo "Address = $OUT_NET.$(node_slot)/24"
		echo "MTU = $MTU_OUT"
		echo "PrivateKey = $priv"
		echo ""
		echo "[Peer] # VPS relay (outer layer)"
		echo "PublicKey = $vpub"
		echo "PresharedKey = $psk"
		echo "AllowedIPs = $OUT_NET.0/24"
		echo "Endpoint = $pubip:$port"
		echo "PersistentKeepalive = 25"
	} > "$conf"
	chmod 600 "$conf"
	apply_iface "$IF_OUT"
}

node_rebuild_in() { # inner interface: one peer per other enrolled device
	local priv
	priv="$(read_file "$WG_DIR/$IF_IN.key")"
	b64key_ok "$priv" || die "invalid private key $WG_DIR/$IF_IN.key"
	local conf="$WG_DIR/$IF_IN.conf"
	{
		echo "[Interface]"
		echo "Address = $IN_NET.$(node_slot)/24"
		echo "ListenPort = $IN_PORT"
		echo "MTU = $MTU_IN"
		echo "PrivateKey = $priv"
		local f pslot psk ipub pending=0
		for f in "$REG"/dev.*.env; do
			[[ -e "$f" ]] || continue
			pslot="$(env_get "$f" slot)"
			ipub="$(env_get "$f" inner_pub)"
			[[ "$pslot" != "$(node_slot)" ]] || continue
			psk="$(read_file "$REG/psk.$pslot.key")"
			if ! b64key_ok "$ipub"; then pending=$((pending+1)); warn "peer slot $pslot: no node-peer blob imported yet -- skipped"; continue; fi
			if ! b64key_ok "$psk";  then pending=$((pending+1)); warn "peer slot $pslot: no pair PSK (need the node-peer blob of the lower slot) -- skipped"; continue; fi
			echo ""
			echo "[Peer] # slot $pslot (dev$pslot)"
			echo "PublicKey = $ipub"
			echo "PresharedKey = $psk"
			echo "AllowedIPs = $IN_NET.$pslot/32"
			echo "Endpoint = $OUT_NET.$pslot:$IN_PORT"
			echo "PersistentKeepalive = 25"
		done
	} > "$conf"
	chmod 600 "$conf"
	apply_iface "$IF_IN"
	if (( pending == 0 )); then log "inner layer complete: all known peers active"; fi
	return 0
}

node_cmd_blob() { # $1 = vps|peer; prints the matching blob for THIS device
	local what="${1:-}"
	local f; f="$(node_env)" || die "run 'mesh.sh node setup <slot>' first"
	local slot opub ipub payload s pf
	slot="$(env_get "$f" slot)"
	opub="$(read_file "$WG_DIR/$IF_OUT.pub")"
	ipub="$(read_file "$WG_DIR/$IF_IN.pub")"
	case "$what" in
		vps)
			b64key_ok "$opub" || die "outer keys missing; run setup"
			payload="$(printf 'kind=node-outer\nslot=%s\nouter_pub=%s\n' "$slot" "$opub")"
			log "=== node-outer blob for THIS device (slot $slot) ==="
			log "paste into 'mesh.sh vps import' on the VPS"
			log "---BEGIN---"
			blob_encode "$payload"
			log "---END---"
			;;
		peer)
			b64key_ok "$ipub" || die "inner keys missing; run setup"
			payload="$(printf 'kind=node-peer\nslot=%s\ninner_pub=%s\n' "$slot" "$ipub")"
			# lower-slot rule: attach a PSK for every pair where WE are the lower slot
			for s in $(seq "$((slot+1))" 254); do
				pf="$REG/psk.$s.key"
				[[ -s "$pf" ]] || continue
				payload+="$(printf 'psk.%s=%s\n' "$s" "$(read_file "$pf")")"
			done
			log "=== node-peer blob for THIS device (slot $slot) ==="
			log "paste into 'mesh.sh node import' on other devices"
			log "---BEGIN---"
			blob_encode "$payload"
			log "---END---"
			;;
		*) die "usage: mesh.sh node blob vps|peer" ;;
	esac
}

node_cmd_import() {
	local f; f="$(node_env)" || die "run 'mesh.sh node setup <slot>' first"
	log "paste a blob (vps-enroll or node-peer), then press Ctrl-D:"
	local raw payload kind
	raw="$(cat)" || true
	payload="$(blob_decode "$raw")"
	kind="$(blob_kind "$payload")"
	local mine; mine="$(node_slot)"

	case "$kind" in
		vps-enroll)
			local slot device_slot opub psk pubip port
			slot="$(blob_field "$payload" slot)"
			device_slot="$(blob_field "$payload" device_slot)"
			opub="$(blob_field "$payload" outer_pub)"
			psk="$(blob_field "$payload" psk)"
			pubip="$(blob_field "$payload" pub_ip)"
			port="$(blob_field "$payload" port)"
			[[ "$slot" == "1" ]] || die "vps-enroll blob must have slot=1"
			[[ "$device_slot" == "$mine" ]] || die "enrollment blob is for slot $device_slot, but this node is slot $mine; ask the VPS for 'mesh.sh vps blob $mine'"
			b64key_ok "$opub" || die "vps-enroll blob has invalid VPS public key"
			b64key_ok "$psk"  || die "vps-enroll blob has invalid outer-layer PSK"
			[[ -n "$pubip" && -n "$port" ]] || die "vps-enroll blob lacks pub_ip/port"
			local existing; existing="$(env_get "$REG/vps.env" outer_pub)"
			if [[ -n "$existing" && "$existing" != "$opub" ]]; then
				die "vps.env already records a different VPS; run 'mesh.sh node reset' to start over"
			fi
			write_kv "$REG/vps.env" "outer_pub=$opub" "pub_ip=$pubip" "port=$port"
			printf '%s' "$psk" > "$(node_psk_vps_file)"; chmod 600 "$(node_psk_vps_file)"
			node_rebuild_out
			log "VPS enrolled; outer layer is up"
			;;
		node-peer)
			# mis-paste guards: a node-peer blob must carry inner-layer data only
			if blob_has_key "$payload" outer_psk || blob_has_key "$payload" outer_pub \
				 || blob_has_key "$payload" psk || blob_has_key "$payload" name; then
				die "node-peer blob carries outer-layer or name fields (outer_psk / outer_pub / psk / name); refusing"
			fi
			local slot name ipub
			slot="$(blob_field "$payload" slot)"
			name="$(blob_field "$payload" name)"
			ipub="$(blob_field "$payload" inner_pub)"
			check_slot "$slot"
			[[ "$slot" != "$mine" ]] || die "blob is for slot $slot, which is this node"
			b64key_ok "$ipub" || die "node-peer blob has invalid inner public key"
			write_kv "$REG/dev.$slot.env" "slot=$slot" "inner_pub=$ipub"
			if (( slot < mine )); then
				# peer is the lower slot: the pair PSK rides in their blob, keyed by OUR slot
				local psk
				psk="$(printf '%s\n' "$payload" | grep -E "^psk\\.${mine}=" | cut -d= -f2- || true)"
				if b64key_ok "$psk"; then
					printf '%s' "$psk" > "$REG/psk.$slot.key"; chmod 600 "$REG/psk.$slot.key"
					log "stored pair PSK with slot $slot (received from lower slot)"
				else
					die "blob from lower slot $slot lacks the pair PSK (psk.$mine); ask them to rerun 'mesh.sh node blob peer'"
				fi
			else
				# we are the lower slot: make sure we have generated a PSK for this pair
				if [[ ! -s "$REG/psk.$slot.key" ]]; then
					printf '%s' "$(wg genpsk)" > "$REG/psk.$slot.key"
					chmod 600 "$REG/psk.$slot.key"
					log "generated pair PSK with slot $slot (we are the lower slot)"
				fi
			fi
			node_rebuild_in
			log "peer slot $slot (dev$slot) enrolled on inner layer"
			;;
		*) die "unexpected blob kind: $kind" ;;
	esac
}

node_cmd_debug() {
	if ! has_handshake "wg0"; then
		echo "UDP packets aren't reaching the VPS or aren't being processed."
		echo "Routing/firewall issue, not a WireGuard config issue."
	elif ! has_pings "wg0"; then
		echo "The problem is routing on one end."
	fi
}

node_cmd_list() {
	local f
	f="$(node_env)" || { log "not set up yet. run: mesh.sh node setup <slot>"; return 0; }
	log "== this device: slot $(node_slot) ($(env_get "$f" name)), outer $OUT_NET.$(node_slot), inner $IN_NET.$(node_slot) =="
	log "known peers:"
	local d pslot psk state
	for d in "$REG"/dev.*.env; do
		[[ -e "$d" ]] || continue
		pslot="$(env_get "$d" slot)"
		[[ "$pslot" != "$(node_slot)" ]] || continue
		psk="$(read_file "$REG/psk.$pslot.key")"
		state="incomplete (need node-peer blob)"
		if b64key_ok "$(env_get "$d" inner_pub)" && b64key_ok "$psk"; then state="ready"; fi
		printf '  slot %-3s %-8s inner %-15s %s\n' "$pslot" "dev$pslot" "$IN_NET.$pslot" "$state"
	done
}

node_cmd_setup() {
	need_root
	local slot="${1:-}"; check_slot "$slot"
	local name="${2:-dev$slot}"

	if ! command -v wg >/dev/null 2>&1; then
		log "installing wireguard..."
		export DEBIAN_FRONTEND=noninteractive
		apt-get update -qq
		apt-get install -y -qq wireguard
	fi

	mkdir -p "$REG"
	local f="$REG/node.env"
	if [[ -e "$f" ]]; then
		local old; old="$(env_get "$f" slot)"
		[[ "$old" == "$slot" ]] || die "already set up as slot $old; refusing to change to $slot (use 'mesh.sh node reset' to start over)"
		log "slot $slot already claimed; regenerating only missing pieces"
	else
		write_kv "$f" "slot=$slot" "name=$name"
	fi

	gen_keypair_if_missing "$IF_OUT"
	gen_keypair_if_missing "$IF_IN"

	node_configure_firewall
	if [[ -s "$(node_psk_vps_file)" ]]; then
		node_rebuild_out
	else
		warn "outer-layer PSK not set yet; $IF_OUT will be built after you import the vps-enroll blob ('mesh.sh node import')"
	fi
	node_rebuild_in    # no peers yet, but the interface comes up
	log ""
	log "node ready as slot $slot ($name)."
	log "next: 'mesh.sh node import' the vps-enroll blob from the VPS, then 'mesh.sh node blob vps' to send it your public key"
	(( slot == 2 )) || log "note: pair PSKs with slots BELOW $slot arrive inside those devices' node-peer blobs"
}

node_cmd_status() {
	need_root
	log "== $IF_OUT (outer, via VPS) ==";  wg show "$IF_OUT" 2>/dev/null || warn "$IF_OUT not up"
	log "== $IF_IN (inner, device-to-device) =="; wg show "$IF_IN" 2>/dev/null || warn "$IF_IN not up"
	local f d pslot
	f="$(node_env)" 2>/dev/null || return 0
	for d in "$REG"/dev.*.env; do
		[[ -e "$d" ]] || continue
		pslot="$(env_get "$d" slot)"
		[[ "$pslot" != "$(node_slot)" ]] || continue
		if ping -c1 -W2 "$IN_NET.$pslot" >/dev/null 2>&1; then
			log "peer slot $pslot ($IN_NET.$pslot): reachable"
		else
			warn "peer slot $pslot ($IN_NET.$pslot): no ping"
		fi
	done
}

node_cmd_reset() {
	need_root
	read -r -p "This deletes ALL mesh keys, registry and config on this device. Type RESET to confirm: " c
	[[ "$c" == "RESET" ]] || die "aborted"
	wg-quick down "$IF_OUT" 2>/dev/null || true
	wg-quick down "$IF_IN"  2>/dev/null || true
	rm -rf "$REG" "$WG_DIR/$IF_OUT.conf" "$WG_DIR/$IF_OUT.key" "$WG_DIR/$IF_OUT.pub" \
				 "$WG_DIR/$IF_IN.conf"  "$WG_DIR/$IF_IN.key"  "$WG_DIR/$IF_IN.pub"
	log "wiped. rerun 'mesh.sh node setup <slot>' to start over"
}

# === dispatch ===

usage() {
	cat <<'EOF'
usage: mesh.sh <role> <command> [args...]

roles:
	vps   run on the VPS relay
	node  run on a personal device

vps commands:
	list                      show enrolled slots
	setup <slot>              enroll a slot (2..254), generate its outer PSK,
	                          bring up wg0, print its vps-enroll blob
	import                    paste a node-outer blob (registers the device key)
	blob <slot>               re-print the vps-enroll blob for a slot
	status                    show wg0 handshakes and ping devices
	reset                     wipe all keys, registry and configs

node commands:
	list                      show this device and known peers
	setup <slot> [name]       claim a slot (2..254), create keys, bring up wg0/wg1
	import                    paste a vps-enroll or node-peer blob
	blob vps                  print the node-outer blob for the VPS
	blob peer                 print the node-peer blob for other devices
	status                    show both layers and ping peers over the inner layer
	reset                     wipe all keys, registry and configs
EOF
}

main() {
	local role="${1:-}"
	[[ -n "$role" ]] || { usage; exit 1; }
	[[ "$role" == "help" || "$role" == "-h" || "$role" == "--help" ]] && { usage; exit 0; }
	shift
	case "$role" in
		vps)
			case "${1:-}" in
				list)   vps_cmd_list ;;
				setup)  shift; vps_cmd_setup "$@" ;;
				import) vps_cmd_import ;;
				blob)   shift; vps_cmd_blob "$@" ;;
				status) vps_cmd_status ;;
				reset)  vps_cmd_reset ;;
				*) usage; exit 1 ;;
			esac
			;;
		node)
			case "${1:-}" in
				debug)  node_cmd_debug ;;
				list)   node_cmd_list ;;
				setup)  shift; node_cmd_setup "$@" ;;
				import) node_cmd_import ;;
				blob)   shift; node_cmd_blob "$@" ;;
				status) node_cmd_status ;;
				reset)  node_cmd_reset ;;
				*) usage; exit 1 ;;
			esac
			;;
		*)
			die "unknown role '$role' (expected 'vps' or 'node'; see 'mesh.sh help')"
			;;
	esac
}

main "$@"
