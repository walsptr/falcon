# Migrasi EDR: Trend Micro → CrowdStrike Falcon

Script untuk memasang **CrowdStrike Falcon Sensor** lalu menghapus **Trend Micro** (Deep Security Agent + sensor) secara otomatis di Linux dan Windows.

Urutannya selalu: **install CrowdStrike → verifikasi → uninstall Trend Micro**. Kalau Falcon tidak berjalan, Trend Micro **tidak** akan di-uninstall, jadi host tidak pernah tanpa EDR.

| File | Platform |
|---|---|
| `falcon.sh` | Linux (Debian/Ubuntu & RHEL-family) |
| `falcon.ps1` | Windows |

---

## 1. Persiapan server file

Semua file disajikan dari `https://103.92.215.117/<nama-file>`:

```
FalconSensor_Windows.exe
falcon-sensor_8.13.0-19705_amd64.deb
falcon-sensor-8.13.0-19705.el7.x86_64.rpm
falcon-sensor-8.13.0-19705.el8.x86_64.rpm
falcon-sensor-8.13.0-19705.el9.x86_64.rpm
falcon-sensor-8.13.0-19705.el10.x86_64.rpm
tmxbc
SHA256SUMS
falcon.sh      # opsional, agar bisa di-curl langsung
falcon.ps1     # opsional
```

Disarankan `tmxbc` juga dicantumkan di `SHA256SUMS`:

```bash
sha256sum FalconSensor_Windows.exe falcon-sensor* tmxbc > SHA256SUMS
```

---

## 2. Linux

### Cara pakai

```bash
export CID=<CUSTOMER-ID-FALCON>
curl -k https://103.92.215.117/falcon.sh -o falcon.sh
sudo -E bash falcon.sh
```

> **CID tidak disimpan di script.** Wajib di-set lewat environment variable `CID`.
> Gunakan `sudo -E` agar variabel ikut terbawa, atau langsung: `sudo CID=<CUSTOMER-ID-FALCON> bash falcon.sh`.
> Script menolak jalan bila `CID` kosong atau formatnya bukan `<32 hex>-<2 hex>`.

Uji dulu tanpa mengubah apa pun:

```bash
sudo -E DRY_RUN=1 bash falcon.sh
```

### Pemilihan paket otomatis

| OS (dari `/etc/os-release`) | Paket |
|---|---|
| Debian, Ubuntu, turunan Debian | `falcon-sensor_8.13.0-19705_amd64.deb` |
| RHEL / CentOS / Rocky / Alma / Oracle Linux 7 | `...el7.x86_64.rpm` |
| ... versi 8 / 9 / 10 | `...el8` / `...el9` / `...el10` |
| Amazon Linux 2 | `...el7` |
| Amazon Linux 2023 | `...el9` |
| Photon OS, Fedora | wajib set `EL_VERSION` manual |

### Alur

1. Deteksi OS & versi, pilih installer.
2. Download installer + `SHA256SUMS`, verifikasi checksum.
3. Install (`dpkg -i` / `dnf`/`yum`/`tdnf`, fallback `rpm -ivh`). Dilewati bila `falcon-sensor` sudah terpasang.
4. `falconctl -s -f --cid=... --tags=...`, lalu `systemctl enable` + `restart falcon-sensor`.
5. Tunggu service aktif (maks. 60 detik) dan cek AID. **Gagal di sini → script berhenti.**
6. Uninstall Deep Security Agent:
   - RPM: `rpm -ev ds_agent`
   - DEB: `dpkg -r ds-agent` lalu `dpkg --purge ds-agent`
7. Download `tmxbc`, `chmod +x`, jalankan `./tmxbc uninstall`.
8. Tampilkan ringkasan status.

### Opsi (environment variable)

| Variabel | Default | Keterangan |
|---|---|---|
| `BASE_URL` | `https://103.92.215.117` | Sumber file |
| `FALCON_VERSION` | `8.13.0-19705` | Versi installer |
| `CID` | **wajib, tanpa default** | Customer ID Falcon |
| `TAGS` | `Cloudeka-Sovereign` | Sensor grouping tag |
| `INSECURE` | `1` | Abaikan validasi sertifikat TLS (`0` untuk mewajibkan) |
| `EL_VERSION` | otomatis | Paksa versi EL: `7`, `8`, `9`, `10` |
| `SKIP_TREND` | `0` | `1` = hanya install CrowdStrike |
| `DRY_RUN` | `0` | `1` = tampilkan rencana tanpa eksekusi |

Contoh:

```bash
sudo -E EL_VERSION=8 bash falcon.sh          # Photon / OS tak dikenal
sudo -E SKIP_TREND=1 bash falcon.sh          # install Falcon saja
```

### Log

`/var/log/edr-migrate-<tanggal-jam>.log`

---

## 3. Windows

### Cara pakai

Jalankan PowerShell **sebagai Administrator**:

```powershell
$env:CID = "<CUSTOMER-ID-FALCON>"
powershell -ExecutionPolicy Bypass -File .\falcon.ps1
```

> **CID tidak disimpan di script.** Diambil dari `$env:CID` (atau parameter `-CID`). Script berhenti bila kosong atau formatnya tidak valid.

### Alur

1. Download `FalconSensor_Windows.exe` + `SHA256SUMS`, verifikasi checksum.
2. Install:
   ```
   FalconSensor_Windows.exe /install /quiet /norestart CID=<CID> GROUPING_TAGS="Cloudeka-Sovereign"
   ```
   Dilewati bila service `csagent` sudah RUNNING.
3. Tunggu `csagent` RUNNING (maks. 60 detik), tampilkan `sc query csagent` dan AID. **Gagal di sini → script berhenti.**
4. Cari produk Trend Micro di daftar Installed Programs (registry) dan uninstall via `msiexec /x {GUID} /qn /norestart`.
5. Tampilkan ringkasan: status Falcon, produk & service Trend Micro yang tersisa.

> `tmxbc` adalah biner Linux, jadi tidak dipakai di Windows.

### Parameter

| Parameter | Default | Keterangan |
|---|---|---|
| `-BaseUrl` | `https://103.92.215.117` | Sumber file |
| `-Installer` | `FalconSensor_Windows.exe` | Nama file installer |
| `-CID` | `$env:CID` (**wajib**) | Customer ID Falcon |
| `-Tags` | `Cloudeka-Sovereign` | Sensor grouping tag |
| `-SkipTrend` | — | Hanya install CrowdStrike |
| `-SecureTls` | — | Wajibkan validasi sertifikat TLS |
| `-TrendPatterns` | Deep Security Agent, Workload Security, Vision One Endpoint, Endpoint Basecamp | Pola `DisplayName` produk Trend Micro yang di-uninstall |

### Log

`C:\ProgramData\edr-migrate-<tanggal-jam>.log`

---

## 4. Verifikasi manual

**Linux**
```bash
sudo systemctl status falcon-sensor
sudo /opt/CrowdStrike/falconctl -g --cid --tags --aid
rpm -q ds_agent        # RHEL: harus "not installed"
dpkg -s ds-agent       # Debian: harus tidak ditemukan
```

**Windows**
```powershell
sc.exe query csagent
Get-ItemProperty HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\* | ? DisplayName -like "Trend Micro*"
```

Pastikan host juga muncul di console Falcon (Host Management) dengan tag yang benar.

---

## 5. Troubleshooting

| Gejala | Penyebab umum | Solusi |
|---|---|---|
| Uninstall `ds_agent` gagal / Windows exit `1603` | **Agent Self Protection** Trend Micro aktif | Nonaktifkan dari console Trend Micro, jalankan ulang script |
| AID tidak muncul | Sensor belum terhubung ke cloud Falcon | Cek outbound TCP 443 ke cloud CrowdStrike, proxy, firewall |
| `falcon-sensor` tidak aktif | Kernel tidak didukung / dependency kurang | `journalctl -u falcon-sensor`, cek Sensor Support di console Falcon |
| `CID belum di-set` | Lupa `export CID` atau `sudo` tanpa `-E` | `export CID=...` lalu `sudo -E bash falcon.sh` |
| Download gagal (TLS) | Sertifikat self-signed di server IP | Biarkan `INSECURE=1` (default) |
| `Checksum ... TIDAK cocok` | File korup / versi berbeda | Upload ulang file, regenerasi `SHA256SUMS` |
| `OS tidak dikenali` / Photon / Fedora | Tidak ada mapping EL otomatis | Jalankan dengan `EL_VERSION=<N>` |
| Installer Windows exit `3010` | Butuh reboot | Reboot di jadwal maintenance |

---

## 6. Catatan

- Script aman dijalankan ulang: instalasi Falcon dilewati bila sudah terpasang, dan uninstall Trend Micro dilewati bila paketnya sudah tidak ada.
- Tidak ada reboot otomatis.
- Hanya arsitektur **x86_64** yang didukung.
