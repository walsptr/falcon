#!/usr/bin/env bash
# =============================================================================
#  Migrasi EDR Linux: Install CrowdStrike Falcon -> Uninstall Trend Micro
#  - Debian/Ubuntu      : falcon-sensor_<ver>_amd64.deb
#  - VyOS (1.3/1.4/1.5)  : falcon-sensor_<ver>_amd64.deb (tanpa apt repo)
#  - RHEL-family 7/8/9/10: falcon-sensor-<ver>.el<N>.x86_64.rpm
#  Trend Micro hanya di-uninstall jika Falcon sudah terpasang & berjalan.
#
#  Pemakaian:
#    export CID=<CUSTOMER-ID-FALCON>
#    sudo -E bash falcon.sh
#  Wajib (env var):
#    CID=<customer id>                 Customer ID Falcon (tidak disimpan di script)
#  Opsi (env var):
#    BASE_URL=https://103.92.215.117   sumber file
#    INSECURE=1                        abaikan sertifikat TLS (default 1, karena akses via IP)
#    EL_VERSION=8                      paksa versi EL (mis. untuk Photon/Amazon Linux)
#    SKIP_TREND=1                      hanya install CrowdStrike
#    DRY_RUN=1                         tampilkan rencana tanpa eksekusi
#    FALCON_BACKEND=auto|bpf|kernel    backend sensor (default VyOS: auto, lainnya: default sensor)
#    VYOS_PERSIST=1                    VyOS: simpan .deb + hook di /config agar sensor
#                                      ter-install ulang otomatis setelah upgrade image (default 1)
# =============================================================================
set -Eeuo pipefail

# ----------------------------- Konfigurasi -----------------------------------
BASE_URL="${BASE_URL:-https://103.92.215.117}"
FALCON_VERSION="${FALCON_VERSION:-8.13.0-19705}"
CID="${CID:-}"   # WAJIB di-set via environment: export CID=...
TAGS="${TAGS:-Cloudeka-Sovereign}"
INSECURE="${INSECURE:-1}"
SKIP_TREND="${SKIP_TREND:-0}"
DRY_RUN="${DRY_RUN:-0}"
FALCON_BACKEND="${FALCON_BACKEND:-}"
VYOS_PERSIST="${VYOS_PERSIST:-1}"
VYOS_DIR="/config/crowdstrike"
VYOS_HOOK="/config/scripts/vyos-postconfig-bootup.script"

FALCONCTL="/opt/CrowdStrike/falconctl"
WORKDIR="$(mktemp -d /tmp/edr-migrate.XXXXXX)"
LOGFILE="/var/log/edr-migrate-$(date +%Y%m%d-%H%M%S).log"

# ----------------------------- Utilitas --------------------------------------
[[ $EUID -eq 0 ]] || { echo "[ERROR] Jalankan sebagai root (sudo)."; exit 1; }
[[ -n "$CID" ]] || { echo "[ERROR] CID belum di-set. Jalankan: export CID=<customer-id> lalu sudo -E bash $0"; exit 1; }
[[ "$CID" =~ ^[0-9A-Fa-f]{32}-[0-9A-Fa-f]{2}$ ]] || { echo "[ERROR] Format CID tidak valid (harus 32 hex + '-' + 2 hex checksum)."; exit 1; }
exec > >(tee -a "$LOGFILE") 2>&1
log()  { echo "[$(date '+%F %T')] [INFO]  $*"; }
warn() { echo "[$(date '+%F %T')] [WARN]  $*"; }
die()  { echo "[$(date '+%F %T')] [ERROR] $*"; exit 1; }
run()  { if [[ "$DRY_RUN" == "1" ]]; then echo "  (dry-run) $*"; else "$@"; fi; }

cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT
trap 'die "Gagal di baris $LINENO (exit $?). Log: $LOGFILE"' ERR

[[ "$(uname -m)" == "x86_64" ]] || die "Arsitektur $(uname -m) tidak didukung (installer hanya x86_64)."

download() {  # download <nama-file> <tujuan>
  local name="$1" dest="$2" url="${BASE_URL%/}/$1"
  log "Download $url"
  if command -v curl >/dev/null 2>&1; then
    local opts=(-fSL --retry 3 --connect-timeout 15 -o "$dest")
    [[ "$INSECURE" == "1" ]] && opts+=(-k)
    curl "${opts[@]}" "$url"
  elif command -v wget >/dev/null 2>&1; then
    local opts=(-q --tries=3 --timeout=15 -O "$dest")
    [[ "$INSECURE" == "1" ]] && opts+=(--no-check-certificate)
    wget "${opts[@]}" "$url"
  else
    die "curl/wget tidak ditemukan."
  fi
  [[ -s "$dest" ]] || die "File $name kosong / gagal diunduh."
}

verify_sha256() {  # verify_sha256 <file-lokal> <nama-di-SHA256SUMS>
  local file="$1" name="$2" expected actual
  [[ -s "$WORKDIR/SHA256SUMS" ]] || { warn "SHA256SUMS tidak tersedia, lewati verifikasi."; return 0; }
  expected="$(awk -v n="$name" '{f=$2; sub(/^\*/,"",f); if (f==n) {print $1; exit}}' "$WORKDIR/SHA256SUMS")"
  if [[ -z "$expected" ]]; then
    warn "$name tidak tercantum di SHA256SUMS, lewati verifikasi."
    return 0
  fi
  actual="$(sha256sum "$file" | awk '{print $1}')"
  [[ "${expected,,}" == "${actual,,}" ]] || die "Checksum $name TIDAK cocok! expected=$expected actual=$actual"
  log "Checksum $name OK."
}

# ----------------------------- Deteksi OS ------------------------------------
[[ -r /etc/os-release ]] || die "/etc/os-release tidak ada, OS tidak dikenali."
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-unknown}"
OS_LIKE="${ID_LIKE:-}"
OS_VER="${VERSION_ID:-0}"
OS_MAJOR="${OS_VER%%.*}"

# VyOS: os-release bisa ID=vyos atau masih ID=debian (1.3), jadi cek juga direktori khas VyOS
IS_VYOS=0
if [[ "$OS_ID" == "vyos" || -d /opt/vyatta || -d /usr/libexec/vyos || -f /config/config.boot ]]; then
  IS_VYOS=1
fi

PKG_TYPE=""
if [[ "$IS_VYOS" == "1" ]]; then
  PKG_TYPE="deb"
  PKG_FILE="falcon-sensor_${FALCON_VERSION}_amd64.deb"
  FALCON_BACKEND="${FALCON_BACKEND:-auto}"   # kernel VyOS custom -> biarkan sensor memilih kernel/BPF
elif [[ "$OS_ID" =~ ^(debian|ubuntu|linuxmint|pop|kali)$ ]] || [[ " $OS_LIKE " == *" debian "* ]]; then
  PKG_TYPE="deb"
  PKG_FILE="falcon-sensor_${FALCON_VERSION}_amd64.deb"
elif [[ "$OS_ID" =~ ^(rhel|centos|rocky|almalinux|ol|fedora|amzn|photon)$ ]] \
     || [[ " $OS_LIKE " == *" rhel "* || " $OS_LIKE " == *" fedora "* || " $OS_LIKE " == *" centos "* ]]; then
  PKG_TYPE="rpm"
  if [[ -n "${EL_VERSION:-}" ]]; then
    EL="$EL_VERSION"
  else
    case "$OS_ID" in
      amzn)   [[ "$OS_MAJOR" == "2" ]] && EL=7 || EL=9 ;;   # AL2 ~ el7, AL2023 ~ el9
      fedora) die "Fedora tidak punya mapping EL pasti. Set EL_VERSION=<7|8|9|10> secara manual." ;;
      photon) die "Photon OS: set EL_VERSION=<7|8|9|10> sesuai rekomendasi CrowdStrike untuk versi Photon Anda." ;;
      *)      EL="$OS_MAJOR" ;;
    esac
  fi
  [[ "$EL" =~ ^(7|8|9|10)$ ]] || die "Versi EL '$EL' tidak tersedia (hanya el7/el8/el9/el10)."
  PKG_FILE="falcon-sensor-${FALCON_VERSION}.el${EL}.x86_64.rpm"
else
  die "OS '$OS_ID' (ID_LIKE='$OS_LIKE') tidak dikenali sebagai Debian- atau RHEL-based."
fi

log "Host      : $(hostname)"
log "OS        : ${PRETTY_NAME:-$OS_ID $OS_VER}$([[ "$IS_VYOS" == "1" ]] && echo " [VyOS, kernel $(uname -r)]")"
log "Paket     : $PKG_TYPE -> $PKG_FILE"
log "Sumber    : $BASE_URL"
log "CID       : ${CID:0:6}****${CID: -3}"
log "Log file  : $LOGFILE"

# ----------------------------- 1. Install CrowdStrike ------------------------
falcon_running() { systemctl is-active --quiet falcon-sensor 2>/dev/null; }

falcon_installed() {
  if [[ "$PKG_TYPE" == "deb" ]]; then
    dpkg -s falcon-sensor >/dev/null 2>&1
  else
    rpm -q falcon-sensor >/dev/null 2>&1
  fi
}

check_deb_deps() {  # check_deb_deps <file.deb> : pastikan semua Depends sudah terpasang
  local deb="$1" deps missing=() groups=() alts=() group alt name ok
  deps="$(dpkg-deb -f "$deb" Depends 2>/dev/null || true)"
  [[ -n "$deps" ]] || { log "Paket tidak punya Depends."; return 0; }
  IFS=',' read -ra groups <<< "$deps"
  for group in "${groups[@]}"; do
    ok=0
    IFS='|' read -ra alts <<< "$group"
    for alt in "${alts[@]}"; do
      name="$(awk '{print $1}' <<< "$alt")"; name="${name%%:*}"
      [[ -z "$name" ]] && continue
      if grep -q "install ok installed" <<< "$(dpkg-query -W -f='${Status}' "$name" 2>/dev/null || true)"; then ok=1; break; fi
    done
    [[ "$ok" == "1" ]] || missing+=("$(echo "$group" | xargs)")
  done
  if (( ${#missing[@]} )); then
    die "Dependency belum terpasang di VyOS: $(IFS=';'; echo "${missing[*]}"). Taruh .deb-nya (Debian versi yang sama dengan basis VyOS) di $BASE_URL lalu dpkg -i manual."
  fi
  log "Dependency .deb lengkap."
}

install_falcon() {
  download "SHA256SUMS" "$WORKDIR/SHA256SUMS" || warn "SHA256SUMS gagal diunduh."
  download "$PKG_FILE" "$WORKDIR/$PKG_FILE"
  verify_sha256 "$WORKDIR/$PKG_FILE" "$PKG_FILE"

  log "Install $PKG_FILE ..."
  if [[ "$IS_VYOS" == "1" ]]; then
    # VyOS tidak punya repo Debian: apt-get -f install tidak bisa dipakai (bahkan bisa
    # mengusulkan menghapus paket). Cek dependency dulu, lalu dpkg -i saja.
    check_deb_deps "$WORKDIR/$PKG_FILE"
    run dpkg -i "$WORKDIR/$PKG_FILE" \
      || die "dpkg -i gagal di VyOS. Lihat output di atas; dependency harus dipasang manual via .deb."
  elif [[ "$PKG_TYPE" == "deb" ]]; then
    if ! run dpkg -i "$WORKDIR/$PKG_FILE"; then
      warn "dpkg gagal (kemungkinan dependency), mencoba apt-get -f install ..."
      run apt-get -y -f install
    fi
  else
    if command -v dnf >/dev/null 2>&1; then
      run dnf -y install "$WORKDIR/$PKG_FILE"
    elif command -v yum >/dev/null 2>&1; then
      run yum -y localinstall "$WORKDIR/$PKG_FILE"
    elif command -v tdnf >/dev/null 2>&1; then
      run tdnf -y install "$WORKDIR/$PKG_FILE"
    else
      run rpm -ivh "$WORKDIR/$PKG_FILE"
    fi
  fi
}

if falcon_installed; then
  log "falcon-sensor sudah terinstall, lewati instalasi paket."
else
  install_falcon
fi

[[ "$DRY_RUN" == "1" || -x "$FALCONCTL" ]] || die "$FALCONCTL tidak ditemukan setelah instalasi."

log "Set CID & tags ..."
FALCON_OPTS=(-s -f --cid="$CID" --tags="$TAGS")
[[ -n "$FALCON_BACKEND" ]] && FALCON_OPTS+=(--backend="$FALCON_BACKEND")
run "$FALCONCTL" "${FALCON_OPTS[@]}"

log "Enable & start falcon-sensor ..."
run systemctl enable falcon-sensor >/dev/null 2>&1 || true
run systemctl restart falcon-sensor

# ----------------------------- 2. Verifikasi CrowdStrike ---------------------
if [[ "$DRY_RUN" != "1" ]]; then
  log "Menunggu falcon-sensor aktif ..."
  for _ in $(seq 1 30); do falcon_running && break; sleep 2; done
  falcon_running || die "falcon-sensor TIDAK aktif. Trend Micro TIDAK di-uninstall. Cek: systemctl status falcon-sensor"

  systemctl --no-pager status falcon-sensor | head -n 5 || true
  "$FALCONCTL" -g --cid --tags || true

  AID=""
  for _ in $(seq 1 30); do
    AID="$("$FALCONCTL" -g --aid 2>/dev/null | grep -oE '[0-9a-f]{32}' || true)"
    [[ -n "$AID" ]] && break
    sleep 2
  done
  if [[ -n "$AID" ]]; then
    log "Falcon AID: $AID (sensor sudah terdaftar ke cloud)"
  else
    warn "AID belum muncul (sensor belum terhubung ke cloud CrowdStrike). Service aktif, lanjut. Cek koneksi outbound 443 ke cloud Falcon."
  fi

  if grep -qi 'rfm-state=true' <<< "$("$FALCONCTL" -g --rfm-state 2>/dev/null || true)"; then
    warn "Sensor dalam Reduced Functionality Mode (kernel $(uname -r) belum didukung)."
    [[ "$IS_VYOS" == "1" ]] && warn "VyOS: coba FALCON_BACKEND=bpf, atau cek dukungan kernel VyOS di console Falcon."
  fi
fi
log "CrowdStrike OK."

# ----------------------------- 2b. Persistensi VyOS --------------------------
# Paket yang dipasang via dpkg hanya hidup di image VyOS saat ini. Setelah
# 'add system image' (upgrade), sensor hilang. /config ikut dibawa ke image baru,
# jadi simpan .deb + config di sana dan pasang ulang saat boot.
vyos_persist() {
  local deb_src="$WORKDIR/$PKG_FILE"
  if [[ ! -s "$deb_src" ]]; then
    download "$PKG_FILE" "$deb_src"
    verify_sha256 "$deb_src" "$PKG_FILE"
  fi
  install -d -m 700 "$VYOS_DIR"
  install -m 600 "$deb_src" "$VYOS_DIR/$PKG_FILE"
  local old_umask; old_umask="$(umask)"; umask 077
  cat > "$VYOS_DIR/falcon.conf" <<EOF
CID='$CID'
TAGS='$TAGS'
BACKEND='$FALCON_BACKEND'
PKG='$PKG_FILE'
EOF
  cat > "$VYOS_DIR/reinstall.sh" <<'EOF'
#!/bin/bash
# Auto-generated oleh falcon.sh: pasang ulang CrowdStrike Falcon setelah upgrade image VyOS.
DIR=/config/crowdstrike
exec >>/var/log/falcon-reinstall.log 2>&1
echo "[$(date '+%F %T')] cek falcon-sensor (image: $(uname -r))"
. "$DIR/falcon.conf"
if ! dpkg -s falcon-sensor >/dev/null 2>&1; then
  echo "falcon-sensor tidak ada, install $PKG"
  dpkg -i "$DIR/$PKG" || { echo "dpkg -i gagal"; exit 1; }
  OPTS=(-s -f --cid="$CID" --tags="$TAGS")
  [ -n "$BACKEND" ] && OPTS+=(--backend="$BACKEND")
  /opt/CrowdStrike/falconctl "${OPTS[@]}"
fi
systemctl enable falcon-sensor >/dev/null 2>&1
systemctl start falcon-sensor
systemctl is-active falcon-sensor
EOF
  chmod 700 "$VYOS_DIR/reinstall.sh"
  umask "$old_umask"

  if [[ ! -f "$VYOS_HOOK" ]]; then
    printf '#!/bin/sh\n' > "$VYOS_HOOK"
    chmod 755 "$VYOS_HOOK"
  fi
  if ! grep -q '>>> crowdstrike-falcon >>>' "$VYOS_HOOK"; then
    cat >> "$VYOS_HOOK" <<EOF
# >>> crowdstrike-falcon >>>
[ -x $VYOS_DIR/reinstall.sh ] && $VYOS_DIR/reinstall.sh || true
# <<< crowdstrike-falcon <<<
EOF
  fi
  log "VyOS: .deb + reinstall hook disimpan di $VYOS_DIR (dipanggil dari $VYOS_HOOK)."
}

if [[ "$IS_VYOS" == "1" && "$VYOS_PERSIST" == "1" ]]; then
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "  (dry-run) simpan $PKG_FILE + falcon.conf + reinstall.sh ke $VYOS_DIR, tambah hook di $VYOS_HOOK"
  else
    vyos_persist
  fi
fi

# ----------------------------- 3. Uninstall Trend Micro ----------------------
if [[ "$SKIP_TREND" == "1" ]]; then
  log "SKIP_TREND=1, Trend Micro tidak di-uninstall."
  exit 0
fi

log "Uninstall Trend Micro Deep Security Agent ..."
if [[ "$PKG_TYPE" == "rpm" ]]; then
  if rpm -q ds_agent >/dev/null 2>&1; then
    run rpm -ev ds_agent || warn "rpm -ev ds_agent gagal (cek Agent Self Protection di console Trend Micro)."
  else
    log "Paket ds_agent tidak terpasang."
  fi
else
  if dpkg -s ds-agent >/dev/null 2>&1 || grep -q '^rc' < <(dpkg -l ds-agent 2>/dev/null); then
    run dpkg -r ds-agent     || warn "dpkg -r ds-agent gagal (cek Agent Self Protection di console Trend Micro)."
    run dpkg --purge ds-agent || true
  else
    log "Paket ds-agent tidak terpasang."
  fi
fi

log "Remove sensor Trend Micro (tmxbc) ..."
download "tmxbc" "$WORKDIR/tmxbc"
verify_sha256 "$WORKDIR/tmxbc" "tmxbc"
chmod +x "$WORKDIR/tmxbc"
( cd "$WORKDIR" && run ./tmxbc uninstall ) || warn "tmxbc uninstall mengembalikan error, cek output di atas."

# ----------------------------- 4. Ringkasan ----------------------------------
log "================ RINGKASAN ================"
if [[ "$DRY_RUN" != "1" ]]; then
  falcon_running && log "CrowdStrike : AKTIF" || warn "CrowdStrike : TIDAK AKTIF"
  if [[ "$PKG_TYPE" == "rpm" ]]; then
    rpm -q ds_agent >/dev/null 2>&1 && warn "ds_agent    : MASIH TERPASANG" || log "ds_agent    : terhapus"
  else
    dpkg -s ds-agent >/dev/null 2>&1 && warn "ds-agent    : MASIH TERPASANG" || log "ds-agent    : terhapus"
  fi
  systemctl list-units --type=service --all 2>/dev/null | grep -Ei 'ds_agent|tmxbc|trend' \
    && warn "Masih ada service Trend Micro di atas." || log "Service Trend Micro: tidak ada"
fi
log "Selesai. Log: $LOGFILE"
