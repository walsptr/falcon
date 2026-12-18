# Migrasi EDR: Trend Micro → CrowdStrike Falcon

Script untuk memasang **CrowdStrike Falcon Sensor**, lalu menghapus **Trend Micro** (Deep Security Agent + sensor) secara otomatis di Linux dan Windows.

Urutannya selalu **install CrowdStrike → verifikasi → uninstall Trend Micro**. Kalau Falcon tidak berjalan, Trend Micro **tidak** di-uninstall, sehingga host tidak pernah dibiarkan tanpa EDR.

| File | Platform | Kapan dipakai |
|---|---|---|
| `falcon.sh` | Linux: Debian/Ubuntu, RHEL-family, VyOS | Host punya akses keluar **langsung** ke cloud CrowdStrike |
| `falcon-proxy.sh` | Linux: Debian/Ubuntu, RHEL-family | Host hanya bisa keluar **lewat HTTP proxy** |
| `falcon.ps1` | Windows | Host Windows, akses **langsung** |
| `falcon-proxy.ps1` | Windows | Host Windows, **lewat HTTP proxy** |

**Pilih script yang mana?**

```
Host bisa curl https://ts01-b.cloudsink.net langsung?
  ├─ Ya    → falcon.sh       (Windows: falcon.ps1)
  └─ Tidak → harus lewat proxy → falcon-proxy.sh (Windows: falcon-proxy.ps1)
```

---

## Daftar isi

1. [Persiapan server file](#1-persiapan-server-file)
2. [Linux – koneksi langsung (`falcon.sh`)](#2-linux--koneksi-langsung-falconsh)
3. [Linux – lewat proxy (`falcon-proxy.sh`)](#3-linux--lewat-proxy-falcon-proxysh)
4. [Windows (`falcon.ps1`)](#4-windows-falconps1)
5. [Verifikasi manual](#5-verifikasi-manual)
6. [Troubleshooting](#6-troubleshooting)
7. [Catatan](#7-catatan)

---

## 1. Persiapan server file

Ada dua sumber file:

| Sumber | Isi |
|---|---|
| Repo GitHub `walsptr/falcon` (`https://raw.githubusercontent.com/walsptr/falcon/main/<file>`) | Script: `falcon.sh`, `falcon-proxy.sh`, `falcon.ps1`, `falcon-proxy.ps1` |
| Server file internal `https://103.92.215.117/<nama-file>` (`BASE_URL`) | Installer, `tmxbc`, `SHA256SUMS` |

Isi server file:

```
FalconSensor_Windows.exe
falcon-sensor_8.13.0-19705_amd64.deb
falcon-sensor-8.13.0-19705.el7.x86_64.rpm
falcon-sensor-8.13.0-19705.el8.x86_64.rpm
falcon-sensor-8.13.0-19705.el9.x86_64.rpm
falcon-sensor-8.13.0-19705.el10.x86_64.rpm
tmxbc
SHA256SUMS
```

> Script (`falcon.sh`, `falcon-proxy.sh`, `falcon.ps1`, `falcon-proxy.ps1`) diambil dari repo GitHub ini, bukan dari server file. Server file hanya menyimpan installer, `tmxbc`, dan `SHA256SUMS`.

Buat `SHA256SUMS` dan sertakan juga `tmxbc` di dalamnya:

```bash
sha256sum FalconSensor_Windows.exe falcon-sensor* tmxbc > SHA256SUMS
```

---

## 2. Linux – koneksi langsung (`falcon.sh`)

### Cara pakai

```bash
export CID=<CUSTOMER-ID-FALCON>
curl -fsSL https://raw.githubusercontent.com/walsptr/falcon/main/falcon.sh -o falcon.sh
sudo -E bash falcon.sh
```

> **CID tidak disimpan di script.** Nilainya wajib di-set lewat environment variable `CID`.
> Gunakan `sudo -E` supaya variabelnya ikut terbawa, atau langsung: `sudo CID=<CUSTOMER-ID-FALCON> bash falcon.sh`.
> Script menolak jalan kalau `CID` kosong atau formatnya bukan `<32 hex>-<2 hex>`.

Untuk uji coba tanpa mengubah apa pun:

```bash
sudo -E DRY_RUN=1 bash falcon.sh
```

### Pemilihan paket otomatis

| OS (dari `/etc/os-release`) | Paket |
|---|---|
| Debian, Ubuntu, turunan Debian | `falcon-sensor_8.13.0-19705_amd64.deb` |
| VyOS 1.3 / 1.4 / 1.5 | `falcon-sensor_8.13.0-19705_amd64.deb` (lihat [Catatan VyOS](#catatan-vyos)) |
| RHEL / CentOS / Rocky / Alma / Oracle Linux 7 | `...el7.x86_64.rpm` |
| ... versi 8 / 9 / 10 | `...el8` / `...el9` / `...el10` |
| Amazon Linux 2 | `...el7` |
| Amazon Linux 2023 | `...el9` |
| Photon OS, Fedora | `EL_VERSION` wajib di-set manual |

### Alur

1. Deteksi OS dan versi, lalu pilih installer.
2. Download installer + `SHA256SUMS`, lalu verifikasi checksum.
3. Install dengan `dpkg -i` atau `dnf`/`yum`/`tdnf` (fallback `rpm -ivh`). Langkah ini dilewati kalau `falcon-sensor` sudah terpasang.
4. Jalankan `falconctl -s -f --cid=... --tags=...`, lalu `systemctl enable` + `restart falcon-sensor`.
5. Tunggu service aktif (maksimal 60 detik) dan cek AID. **Kalau gagal di sini, script berhenti.**
6. Uninstall Deep Security Agent:
   - RPM: `rpm -ev ds_agent`
   - DEB: `dpkg -r ds-agent`, lalu `dpkg --purge ds-agent`
7. Download `tmxbc`, `chmod +x`, lalu jalankan `./tmxbc uninstall`.
8. Tampilkan ringkasan status.

### Opsi (environment variable)

| Variabel | Default | Keterangan |
|---|---|---|
| `CID` | **wajib, tanpa default** | Customer ID Falcon |
| `BASE_URL` | `https://103.92.215.117` | Sumber installer, `tmxbc`, dan `SHA256SUMS` |
| `FALCON_VERSION` | `8.13.0-19705` | Versi installer |
| `TAGS` | `Cloudeka-Sovereign` | Sensor grouping tag |
| `INSECURE` | `1` | Abaikan validasi sertifikat TLS (`0` untuk mewajibkannya) |
| `EL_VERSION` | otomatis | Paksa versi EL: `7`, `8`, `9`, `10` |
| `SKIP_TREND` | `0` | `1` = hanya install CrowdStrike |
| `DRY_RUN` | `0` | `1` = tampilkan rencana tanpa eksekusi |
| `FALCON_BACKEND` | VyOS: `auto`; lainnya: bawaan sensor | Backend sensor: `auto`, `bpf`, `kernel` |
| `VYOS_PERSIST` | `1` | VyOS: simpan `.deb` + hook di `/config` supaya sensor terpasang ulang setelah upgrade image |

Contoh:

```bash
sudo -E EL_VERSION=8 bash falcon.sh          # Photon / OS yang tidak dikenali
sudo -E SKIP_TREND=1 bash falcon.sh          # install Falcon saja
sudo -E FALCON_BACKEND=bpf bash falcon.sh    # paksa backend BPF
```

### Catatan VyOS

- VyOS dikenali dari `ID=vyos` di os-release, atau dari keberadaan `/opt/vyatta`, `/usr/libexec/vyos`, atau `/config/config.boot`. Pengecekan direktori dipakai karena VyOS 1.3 masih memakai `ID=debian`.
- VyOS tidak punya repo Debian, jadi `apt-get -f install` **tidak dipakai**. Kalau ada dependency yang kurang, script berhenti dan menyebut paket yang hilang. Taruh `.deb` dependency-nya (dari versi Debian yang sama dengan basis VyOS) di server file, lalu pasang manual dengan `dpkg -i`.
- Kernel VyOS adalah kernel custom, jadi backend default-nya `auto`. Kalau sensor tidak mau aktif, coba `FALCON_BACKEND=bpf`.
- Paket yang dipasang lewat `dpkg` hanya bertahan di image VyOS yang sedang aktif. Dengan `VYOS_PERSIST=1`, script menyimpan `.deb`, `falcon.conf`, dan `reinstall.sh` di `/config/crowdstrike`, lalu menambahkan hook di `/config/scripts/vyos-postconfig-bootup.script`. Dengan begitu sensor otomatis terpasang ulang setelah upgrade image.
- `falcon-proxy.sh` **tidak** punya penanganan khusus VyOS. Untuk VyOS di belakang proxy, jalankan `falcon.sh`, lalu set proxy manual (lihat [bagian 3](#set-proxy-manual-pada-sensor-yang-sudah-terpasang)).

### Log

`/var/log/edr-migrate-<tanggal-jam>.log`

---

## 3. Linux – lewat proxy (`falcon-proxy.sh`)

Gunakan script ini untuk host yang **tidak punya akses internet langsung** dan hanya bisa keluar lewat HTTP proxy (misalnya Squid). Alurnya sama dengan `falcon.sh`, dengan tiga tambahan:

- cek koneksi TCP ke proxy sebelum mulai,
- download file dari server internal (opsional) lewat proxy,
- sensor Falcon dikonfigurasi untuk menghubungi cloud CrowdStrike lewat proxy.

### Prasyarat proxy

Sebelum menjalankan script, pastikan dulu hal-hal berikut di sisi proxy/firewall:

| Kebutuhan | Keterangan |
|---|---|
| Host → proxy | TCP ke `PROXY_HOST:PROXY_PORT` (default `172.22.70.85:3128`) diizinkan |
| Method `CONNECT` ke port 443 | Sensor membuka tunnel TLS ke cloud CrowdStrike lewat `CONNECT` |
| **Tanpa SSL inspection** | Sensor memakai certificate pinning. Kalau proxy melakukan TLS interception (bump), sensor tidak akan pernah terhubung (AID tidak muncul). Kecualikan domain CrowdStrike dari SSL inspection. |
| Tanpa autentikasi proxy | `falconctl` hanya menerima host dan port, tanpa username/password |
| Allowlist domain | Domain cloud CrowdStrike sesuai region CID Anda (`*.cloudsink.net`, `*.crowdstrike.com`, dsb.). Lihat dokumentasi CrowdStrike untuk cloud Anda. |
| Akses ke GitHub | `raw.githubusercontent.com:443` diizinkan, untuk download script |
| Akses ke server file | Kalau `DOWNLOAD_VIA_PROXY=1`, proxy juga harus bisa menjangkau `BASE_URL` (`103.92.215.117:443`) |

Cek cepat dari host target sebelum menjalankan script:

```bash
# proxy bisa dijangkau?
timeout 5 bash -c 'exec 3<>/dev/tcp/172.22.70.85/3128' && echo "proxy OK"

# proxy mengizinkan CONNECT ke cloud CrowdStrike? (harus muncul "HTTP/1.1 200 Connection established")
curl -sv -x http://172.22.70.85:3128 https://ts01-b.cloudsink.net -o /dev/null 2>&1 | grep -E "HTTP/1.1 200|Connection established|403|407"

# GitHub (sumber script) bisa diakses lewat proxy?
curl -sI -x http://172.22.70.85:3128 https://raw.githubusercontent.com/walsptr/falcon/main/falcon-proxy.sh | head -1

# server file bisa diakses lewat proxy?
curl -kI -x http://172.22.70.85:3128 https://103.92.215.117/SHA256SUMS
```

### Cara pakai

Host di belakang proxy biasanya tidak bisa menjangkau GitHub secara langsung, jadi script-nya juga di-download **lewat proxy**:

```bash
export PROXY=http://172.22.70.85:3128
export CID=<CUSTOMER-ID-FALCON>

curl -fsSL -x "$PROXY" https://raw.githubusercontent.com/walsptr/falcon/main/falcon-proxy.sh -o falcon-proxy.sh
sudo -E bash falcon-proxy.sh
```

> `-x` hanya berlaku untuk perintah `curl` itu sendiri. Di dalam script, proxy sudah diatur lewat `PROXY_HOST`/`PROXY_PORT` (default `172.22.70.85:3128`), jadi tidak perlu `export http_proxy`/`https_proxy`.
>
> Kalau proxy tidak mengizinkan `raw.githubusercontent.com` (`curl` gagal dengan `403`), salin `falcon-proxy.sh` ke host lewat `scp`.

Kalau proxy-nya bukan default, sesuaikan URL di `curl` dan variabel di script:

```bash
export PROXY_HOST=10.10.10.5 PROXY_PORT=8080
curl -fsSL -x "http://$PROXY_HOST:$PROXY_PORT" https://raw.githubusercontent.com/walsptr/falcon/main/falcon-proxy.sh -o falcon-proxy.sh
sudo -E bash falcon-proxy.sh
```

Uji coba tanpa mengubah apa pun:

```bash
sudo -E DRY_RUN=1 bash falcon-proxy.sh
```

### Alur

0. **Cek proxy:** buka koneksi TCP ke `PROXY_HOST:PROXY_PORT` (timeout 5 detik). **Kalau gagal, script berhenti.**
1. Deteksi OS dan versi, lalu pilih installer (mapping sama dengan `falcon.sh`, tanpa VyOS).
2. Download installer + `SHA256SUMS` (lewat proxy kalau `DOWNLOAD_VIA_PROXY=1`), lalu verifikasi checksum.
3. Install paket. Langkah ini dilewati kalau sudah terpasang.
4. Konfigurasi sensor:
   ```bash
   falconctl -s -f --cid=<CID> --tags=<TAGS>
   falconctl -s -f --apd=FALSE --aph=<PROXY_HOST> --app=<PROXY_PORT>
   ```
   `--apd=FALSE` berarti proxy **tidak** dinonaktifkan, `--aph` adalah host proxy, dan `--app` adalah port proxy.
5. `systemctl enable` + `restart falcon-sensor`, lalu tunggu service aktif (maksimal 60 detik). **Kalau gagal, script berhenti.**
6. Tampilkan `falconctl -g --cid --tags --apd --aph --app`, lalu tunggu AID (maksimal 60 detik).
   Kalau AID belum muncul, script **hanya memberi peringatan dan tetap lanjut** karena service sudah aktif. Lihat [Troubleshooting](#6-troubleshooting).
7. Uninstall Deep Security Agent dan jalankan `tmxbc uninstall` (sama dengan `falcon.sh`).
8. Tampilkan ringkasan status.

> ⚠️ Karena script tetap lanjut meski AID belum muncul, Trend Micro bisa sudah terhapus sementara Falcon belum terhubung ke cloud. Kalau koneksi proxy belum pasti, jalankan dulu dengan `SKIP_TREND=1`, pastikan AID muncul dan host terlihat di console Falcon, baru jalankan ulang tanpa `SKIP_TREND`.

### Opsi (environment variable)

Semua opsi `falcon.sh` (kecuali `FALCON_BACKEND` dan `VYOS_PERSIST`) berlaku di sini, ditambah:

| Variabel | Default | Keterangan |
|---|---|---|
| `PROXY_HOST` | `172.22.70.85` | Host/IP proxy |
| `PROXY_PORT` | `3128` | Port proxy |
| `DOWNLOAD_VIA_PROXY` | `1` | `1` = download dari `BASE_URL` lewat proxy; `0` = langsung (`--noproxy "*"`), kalau server file ada di jaringan internal yang terjangkau langsung |

Contoh:

```bash
# server file internal bisa dijangkau langsung, hanya trafik sensor yang lewat proxy
sudo -E DOWNLOAD_VIA_PROXY=0 bash falcon-proxy.sh

# tahap 1: install Falcon saja, pastikan terhubung dulu
sudo -E SKIP_TREND=1 bash falcon-proxy.sh
# tahap 2: setelah AID muncul & host terlihat di console
sudo -E bash falcon-proxy.sh
```

### Set proxy manual pada sensor yang sudah terpasang

Berlaku untuk VyOS, atau host yang sudah di-install dengan `falcon.sh` lalu ternyata harus lewat proxy:

```bash
sudo /opt/CrowdStrike/falconctl -s -f --apd=FALSE --aph=172.22.70.85 --app=3128
sudo systemctl restart falcon-sensor
sudo /opt/CrowdStrike/falconctl -g --apd --aph --app --aid
```

Untuk menghapus konfigurasi proxy (kembali ke koneksi langsung):

```bash
sudo /opt/CrowdStrike/falconctl -s -f --apd=TRUE
sudo systemctl restart falcon-sensor
```

### Log

`/var/log/edr-migrate-<tanggal-jam>.log` (lokasinya sama dengan `falcon.sh`)

---

## 4. Windows (`falcon.ps1`)

### Cara pakai

Jalankan PowerShell **sebagai Administrator**:

```powershell
Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/walsptr/falcon/main/falcon.ps1 -OutFile .\falcon.ps1
$env:CID = "<CUSTOMER-ID-FALCON>"
powershell -ExecutionPolicy Bypass -File .\falcon.ps1
```

> **CID tidak disimpan di script.** Nilainya diambil dari `$env:CID` (atau parameter `-CID`). Script berhenti kalau kosong atau formatnya tidak valid.

### Alur

1. Download `FalconSensor_Windows.exe` + `SHA256SUMS`, lalu verifikasi checksum.
2. Install:
   ```
   FalconSensor_Windows.exe /install /quiet /norestart CID=<CID> GROUPING_TAGS="Cloudeka-Sovereign"
   ```
   Langkah ini dilewati kalau service `csagent` sudah RUNNING.
3. Tunggu `csagent` RUNNING (maksimal 60 detik), lalu tampilkan `sc query csagent` dan AID. **Kalau gagal di sini, script berhenti.**
4. Cari produk Trend Micro di daftar Installed Programs (registry), lalu uninstall dengan `msiexec /x {GUID} /qn /norestart`.
5. Tampilkan ringkasan: status Falcon, serta produk dan service Trend Micro yang tersisa.

> `tmxbc` adalah biner Linux, jadi tidak dipakai di Windows.

### Parameter

| Parameter | Default | Keterangan |
|---|---|---|
| `-BaseUrl` | `https://103.92.215.117` | Sumber installer dan `SHA256SUMS` |
| `-Installer` | `FalconSensor_Windows.exe` | Nama file installer |
| `-CID` | `$env:CID` (**wajib**) | Customer ID Falcon |
| `-Tags` | `Cloudeka-Sovereign` | Sensor grouping tag |
| `-SkipTrend` | — | Hanya install CrowdStrike |
| `-SecureTls` | — | Wajibkan validasi sertifikat TLS |
| `-TrendPatterns` | Deep Security Agent, Workload Security, Vision One Endpoint, Endpoint Basecamp | Pola `DisplayName` produk Trend Micro yang di-uninstall |

### Windows di belakang proxy (`falcon-proxy.ps1`)

Alurnya sama dengan `falcon.ps1`, dengan beberapa tambahan:

- cek koneksi TCP ke proxy sebelum mulai,
- download installer dan `SHA256SUMS` lewat proxy (`Invoke-WebRequest -Proxy`),
- install sensor dengan parameter proxy:
  ```
  FalconSensor_Windows.exe /install /quiet /norestart CID=<CID> GROUPING_TAGS="Cloudeka-Sovereign" APP_PROXYNAME=172.22.70.85 APP_PROXYPORT=3128 PROXYDISABLE=0
  ```
- menunggu **AID** muncul (default maksimal 120 detik). **Kalau AID tidak muncul, script berhenti dan Trend Micro tidak di-uninstall**, supaya host tidak dibiarkan tanpa EDR yang terhubung ke cloud.

Prasyarat di sisi proxy sama dengan [varian Linux](#prasyarat-proxy).

**Cara pakai.** Jalankan PowerShell **sebagai Administrator**. Script-nya juga di-download lewat proxy:

```powershell
$Proxy = "http://172.22.70.85:3128"
Invoke-WebRequest -UseBasicParsing -Proxy $Proxy https://raw.githubusercontent.com/walsptr/falcon/main/falcon-proxy.ps1 -OutFile .\falcon-proxy.ps1

$env:CID = "<CUSTOMER-ID-FALCON>"
powershell -ExecutionPolicy Bypass -File .\falcon-proxy.ps1
```

Contoh lain:

```powershell
# proxy bukan default
powershell -ExecutionPolicy Bypass -File .\falcon-proxy.ps1 -ProxyHost 10.10.10.5 -ProxyPort 8080

# tahap 1: install Falcon saja, pastikan host online di console
powershell -ExecutionPolicy Bypass -File .\falcon-proxy.ps1 -SkipTrend

# server file internal bisa dijangkau langsung, hanya trafik sensor yang lewat proxy
powershell -ExecutionPolicy Bypass -File .\falcon-proxy.ps1 -NoDownloadProxy
```

**Parameter tambahan** (selain parameter `falcon.ps1`):

| Parameter | Default | Keterangan |
|---|---|---|
| `-ProxyHost` | `172.22.70.85` | Host/IP proxy |
| `-ProxyPort` | `3128` | Port proxy |
| `-NoDownloadProxy` | — | Download dari `-BaseUrl` langsung, tanpa proxy |
| `-AidTimeoutSec` | `120` | Lama menunggu AID muncul |
| `-AllowNoAid` | — | Tetap uninstall Trend Micro walau AID belum muncul (**tidak disarankan**) |

> ⚠️ Di Windows, setting proxy hanya diterapkan **saat instalasi**. Kalau `csagent` sudah RUNNING (misalnya dulu dipasang dengan `falcon.ps1` tanpa proxy), script melewati instalasi dan proxy tidak diubah. Kalau AID tidak muncul, uninstall Falcon dulu, lalu jalankan ulang `falcon-proxy.ps1`.

### Log

`C:\ProgramData\edr-migrate-<tanggal-jam>.log`

---

## 5. Verifikasi manual

**Linux**
```bash
sudo systemctl status falcon-sensor
sudo /opt/CrowdStrike/falconctl -g --cid --tags --aid
sudo /opt/CrowdStrike/falconctl -g --apd --aph --app   # khusus varian proxy
rpm -q ds_agent        # RHEL: harus "not installed"
dpkg -s ds-agent       # Debian: harus tidak ditemukan
```

Cek koneksi sensor ke cloud (harus ada koneksi `ESTAB`; pada varian proxy, tujuannya adalah IP:port proxy):
```bash
sudo ss -tnp | grep falcon-sensor
```

**Windows**
```powershell
sc.exe query csagent
Get-NetTCPConnection -RemoteAddress 172.22.70.85 -RemotePort 3128 -State Established   # khusus varian proxy
Get-ItemProperty HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\* | ? DisplayName -like "Trend Micro*"
```

Pastikan host juga muncul di console Falcon (**Host setup and management → Host management**) dengan tag yang benar dan status online.

---

## 6. Troubleshooting

### Umum

| Gejala | Penyebab umum | Solusi |
|---|---|---|
| Uninstall `ds_agent` gagal / Windows exit `1603` | **Agent Self Protection** Trend Micro aktif | Nonaktifkan dari console Trend Micro, lalu jalankan ulang script |
| AID tidak muncul | Sensor belum terhubung ke cloud Falcon | Cek outbound TCP 443 ke cloud CrowdStrike, proxy, dan firewall |
| `falcon-sensor` tidak aktif | Kernel tidak didukung / dependency kurang | `journalctl -u falcon-sensor`, lalu cek Sensor Support di console Falcon |
| `CID belum di-set` | Lupa `export CID`, atau `sudo` tanpa `-E` | `export CID=...`, lalu `sudo -E bash falcon.sh` |
| Download gagal (TLS) | Sertifikat self-signed di server IP | Biarkan `INSECURE=1` (default) |
| `Checksum ... TIDAK cocok` | File korup / versi berbeda | Upload ulang file, lalu buat ulang `SHA256SUMS` |
| `OS tidak dikenali` / Photon / Fedora | Tidak ada mapping EL otomatis | Jalankan dengan `EL_VERSION=<N>` |
| Installer Windows exit `3010` | Butuh reboot | Reboot di jadwal maintenance |
| VyOS: `Dependency belum terpasang` | VyOS tidak punya repo apt | Taruh `.deb` dependency di server file, lalu `dpkg -i` manual |
| VyOS: sensor tidak aktif | Kernel custom VyOS | Coba `FALCON_BACKEND=bpf` |

### Khusus proxy (`falcon-proxy.sh`)

| Gejala | Penyebab umum | Solusi |
|---|---|---|
| `Proxy ... tidak dapat dijangkau` | Port salah / firewall host → proxy | Cek `PROXY_HOST`/`PROXY_PORT`, lalu tes `timeout 5 bash -c 'exec 3<>/dev/tcp/<host>/<port>'` |
| Download gagal dengan `403` dari proxy | Proxy tidak mengizinkan akses ke `BASE_URL` | Izinkan `103.92.215.117:443` di ACL proxy, atau pakai `DOWNLOAD_VIA_PROXY=0` kalau server file terjangkau langsung |
| Download gagal dengan `407` | Proxy butuh autentikasi | Script tidak mendukung proxy auth. Buat pengecualian (ACL by source IP) untuk host ini |
| Service aktif tapi **AID tidak muncul** | Proxy memblokir `CONNECT` ke domain CrowdStrike | Izinkan `CONNECT` 443 ke domain cloud CrowdStrike, lalu tes dengan `curl -v -x http://<proxy>:<port> https://ts01-b.cloudsink.net` |
| AID tidak muncul, `CONNECT` sukses | Proxy melakukan **SSL inspection** | Kecualikan domain CrowdStrike dari SSL bump/inspection |
| `falconctl -g --aph` kosong | `falconctl -s` proxy gagal / dry-run | Set manual (lihat [bagian 3](#set-proxy-manual-pada-sensor-yang-sudah-terpasang)), lalu restart sensor |
| Trend Micro terhapus tapi Falcon belum online | Script tetap lanjut meski AID kosong | Selalu pakai dua tahap: `SKIP_TREND=1` dulu, verifikasi, baru uninstall |

Log sensor untuk diagnosis koneksi:
```bash
sudo journalctl -u falcon-sensor --since "15 min ago" | grep -iE "proxy|connect|cloud"
```

---

## 7. Catatan

- Semua script aman dijalankan ulang: instalasi Falcon dilewati kalau sudah terpasang, dan uninstall Trend Micro dilewati kalau paketnya sudah tidak ada.
- Tidak ada reboot otomatis.
- Hanya arsitektur **x86_64** yang didukung.
- Script hanya menghapus Trend Micro. Agent lain di host (misalnya agent SIEM) tidak disentuh.
