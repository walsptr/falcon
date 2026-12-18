#!/usr/bin/env bash
# =============================================================================
#  Migrasi EDR Linux (VIA PROXY): Install CrowdStrike Falcon -> Uninstall Trend Micro
#  Sensor Falcon dikonfigurasi memakai proxy HTTP ke cloud CrowdStrike
#  (falconctl --apd=FALSE --aph=<proxy> --app=<port>).
#  - Debian/Ubuntu      : falcon-sensor_<ver>_amd64.deb
#  - RHEL-family 7/8/9/10: falcon-sensor-<ver>.el<N>.x86_64.rpm
#  Trend Micro hanya di-uninstall jika Falcon sudah terpasang & berjalan.
#
#  Pemakaian:
#    export CID=<CUSTOMER-ID-FALCON>
#    sudo -E bash falcon-proxy.sh
#  Wajib (env var):
#    CID=<customer id>                 Customer ID Falcon (tidak disimpan di script)
#  Opsi (env var):
#    PROXY_HOST=172.22.70.85           host proxy
#    PROXY_PORT=3128                   port proxy
#    DOWNLOAD_VIA_PROXY=1              download file dari BASE_URL lewat proxy (0 = langsung)
#    BASE_URL=https://103.92.215.117   sumber file
#    INSECURE=1                        abaikan sertifikat TLS (default 1, karena akses via IP)
#    EL_VERSION=8                      paksa versi EL (mis. untuk Photon/Amazon Linux)
#    SKIP_TREND=1                      hanya install CrowdStrike
#    DRY_RUN=1                         tampilkan rencana tanpa eksekusi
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
PROXY_HOST="${PROXY_HOST:-172.22.70.85}"
PROXY_PORT="${PROXY_PORT:-3128}"
DOWNLOAD_VIA_PROXY="${DOWNLOAD_VIA_PROXY:-1}"
PROXY_URL="http://${PROXY_HOST}:${PROXY_PORT}"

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
    if [[ "$DOWNLOAD_VIA_PROXY" == "1" ]]; then opts+=(--proxy "$PROXY_URL"); else opts+=(--noproxy "*"); fi
    curl "${opts[@]}" "$url"
  elif command -v wget >/dev/null 2>&1; then
    local opts=(-q --tries=3 --timeout=15 -O "$dest")
    [[ "$INSECURE" == "1" ]] && opts+=(--no-check-certificate)
    if [[ "$DOWNLOAD_VIA_PROXY" == "1" ]]; then
      https_proxy="$PROXY_URL" http_proxy="$PROXY_URL" wget "${opts[@]}" -e use_proxy=yes "$url"
    else
      wget "${opts[@]}" --no-proxy "$url"
    fi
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

PKG_TYPE=""
if [[ "$OS_ID" =~ ^(debian|ubuntu|linuxmint|pop|kali)$ ]] || [[ " $OS_LIKE " == *" debian "* ]]; then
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
log "OS        : ${PRETTY_NAME:-$OS_ID $OS_VER}"
log "Paket     : $PKG_TYPE -> $PKG_FILE"
log "Sumber    : $BASE_URL (via proxy: $([[ $DOWNLOAD_VIA_PROXY == 1 ]] && echo ya || echo tidak))"
log "Proxy     : $PROXY_URL"
log "CID       : ${CID:0:6}****${CID: -3}"
log "Log file  : $LOGFILE"

# ----------------------------- 0. Cek proxy ---------------------------------
log "Cek koneksi TCP ke proxy $PROXY_HOST:$PROXY_PORT ..."
if timeout 5 bash -c "exec 3<>/dev/tcp/$PROXY_HOST/$PROXY_PORT" 2>/dev/null; then
  log "Proxy dapat dijangkau."
else
  die "Proxy $PROXY_HOST:$PROXY_PORT tidak dapat dijangkau. Cek PROXY_PORT / firewall."
fi

# ----------------------------- 1. Install CrowdStrike ------------------------
falcon_running() { systemctl is-active --quiet falcon-sensor 2>/dev/null; }

falcon_installed() {
  if [[ "$PKG_TYPE" == "deb" ]]; then
    dpkg -s falcon-sensor >/dev/null 2>&1
  else
    rpm -q falcon-sensor >/dev/null 2>&1
  fi
}

# Install RPM lokal tanpa bergantung pada repo yang mungkin mati / tak terjangkau
# (mis. docker-ce, repo RHEL dengan subscription expired, host tanpa internet).
#  1) dnf/yum/tdnf --disablerepo='*'  -> cukup bila dependency sudah terpasang
#  2) pakai repo, tapi lewati repo yang tak terjangkau
#     (untuk falcon-proxy.sh: metadata repo diunduh lewat proxy)
#  3) rpm -ivh                         -> fallback terakhir
install_rpm() {
  local f="$1" pm="" sub="install"
  if   command -v dnf  >/dev/null 2>&1; then pm=dnf
  elif command -v yum  >/dev/null 2>&1; then pm=yum; sub=localinstall
  elif command -v tdnf >/dev/null 2>&1; then pm=tdnf
  fi
  if [[ -n "$pm" ]]; then
    # Plugin subscription-manager/product-id (RHEL) selalu menghubungi Red Hat (RHSM)
    # walau semua repo dimatikan -> bisa hang lama di host tanpa internet.
    local nop=()
    [[ "$pm" != "tdnf" ]] && nop+=(--disableplugin=subscription-manager,product-id)
    log "Install via $pm (semua repo & plugin subscription-manager dinonaktifkan) ..."
    if run timeout 300 "$pm" -y ${nop[@]+"${nop[@]}"} --disablerepo='*' "$sub" "$f"; then return 0; fi
    warn "Install tanpa repo gagal (kemungkinan dependency kurang). Coba lagi memakai repo, repo yang tak terjangkau dilewati ..."
    local opts=()
    [[ "$pm" != "tdnf" ]] && opts+=(--setopt=skip_if_unavailable=True --setopt=proxy="$PROXY_URL")
    if run timeout 600 "$pm" -y ${nop[@]+"${nop[@]}"} ${opts[@]+"${opts[@]}"} "$sub" "$f"; then return 0; fi
    warn "$pm gagal, mencoba rpm -ivh ..."
  fi
  if run rpm -ivh "$f"; then return 0; fi
  die "Install $f gagal. Dependency yang dibutuhkan: $(rpm -qpR "$f" 2>/dev/null | grep -v '^rpmlib' | tr '\n' ' ')"
}

install_falcon() {
  download "SHA256SUMS" "$WORKDIR/SHA256SUMS" || warn "SHA256SUMS gagal diunduh."
  download "$PKG_FILE" "$WORKDIR/$PKG_FILE"
  verify_sha256 "$WORKDIR/$PKG_FILE" "$PKG_FILE"

  log "Install $PKG_FILE ..."
  if [[ "$PKG_TYPE" == "deb" ]]; then
    if ! run dpkg -i "$WORKDIR/$PKG_FILE"; then
      warn "dpkg gagal (kemungkinan dependency), mencoba apt-get -f install ..."
      run apt-get -y -f install
    fi
  else
    install_rpm "$WORKDIR/$PKG_FILE"
  fi
}

if falcon_installed; then
  log "falcon-sensor sudah terinstall, lewati instalasi paket."
else
  install_falcon
fi

[[ "$DRY_RUN" == "1" || -x "$FALCONCTL" ]] || die "$FALCONCTL tidak ditemukan setelah instalasi."

log "Set CID, tags & proxy ($PROXY_HOST:$PROXY_PORT) ..."
run "$FALCONCTL" -s -f --cid="$CID" --tags="$TAGS"
run "$FALCONCTL" -s -f --apd=FALSE --aph="$PROXY_HOST" --app="$PROXY_PORT"

log "Enable & start falcon-sensor ..."
run systemctl enable falcon-sensor >/dev/null 2>&1 || true
run systemctl restart falcon-sensor

# ----------------------------- 2. Verifikasi CrowdStrike ---------------------
if [[ "$DRY_RUN" != "1" ]]; then
  log "Menunggu falcon-sensor aktif ..."
  for _ in $(seq 1 30); do falcon_running && break; sleep 2; done
  falcon_running || die "falcon-sensor TIDAK aktif. Trend Micro TIDAK di-uninstall. Cek: systemctl status falcon-sensor"

  systemctl --no-pager status falcon-sensor | head -n 5 || true
  "$FALCONCTL" -g --cid --tags --apd --aph --app || true

  AID=""
  for _ in $(seq 1 30); do
    AID="$("$FALCONCTL" -g --aid 2>/dev/null | grep -oE '[0-9a-f]{32}' || true)"
    [[ -n "$AID" ]] && break
    sleep 2
  done
  if [[ -n "$AID" ]]; then
    log "Falcon AID: $AID (sensor sudah terdaftar ke cloud)"
  else
    warn "AID belum muncul (sensor belum terhubung ke cloud CrowdStrike). Service aktif, lanjut. Cek apakah proxy $PROXY_URL mengizinkan CONNECT ke cloud CrowdStrike (port 443) tanpa SSL inspection."
  fi
fi
log "CrowdStrike OK."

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
