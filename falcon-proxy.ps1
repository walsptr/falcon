#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Migrasi EDR Windows (VIA PROXY): Install CrowdStrike Falcon -> Uninstall Trend Micro.
.DESCRIPTION
  0. Cek koneksi TCP ke proxy.
  1. Download FalconSensor_Windows.exe dari server internal (lewat proxy), cek SHA256.
  2. Install dengan CID, grouping tag dan proxy (APP_PROXYNAME / APP_PROXYPORT),
     tunggu service csagent RUNNING lalu tunggu AID (sensor terdaftar ke cloud).
  3. Hanya jika Falcon jalan DAN AID sudah ada: uninstall agent Trend Micro.
.EXAMPLE
  $env:CID = "<CUSTOMER-ID-FALCON>"
  powershell -ExecutionPolicy Bypass -File .\falcon-proxy.ps1
  powershell -ExecutionPolicy Bypass -File .\falcon-proxy.ps1 -ProxyHost 10.10.10.5 -ProxyPort 8080
  powershell -ExecutionPolicy Bypass -File .\falcon-proxy.ps1 -SkipTrend
#>
[CmdletBinding()]
param(
  [string]$BaseUrl   = "https://103.92.215.117",
  [string]$Installer = "FalconSensor_Windows.exe",
  [string]$CID       = $env:CID,   # WAJIB: set via $env:CID (tidak disimpan di script)
  [string]$Tags      = "Cloudeka-Sovereign",
  [string]$ProxyHost = "172.22.70.85",
  [int]   $ProxyPort = 3128,
  [switch]$NoDownloadProxy,    # download dari BaseUrl LANGSUNG (tanpa proxy); trafik sensor tetap lewat proxy
  [switch]$SkipTrend,
  [switch]$AllowNoAid,         # tetap uninstall Trend Micro walau AID belum muncul (TIDAK disarankan)
  [int]   $AidTimeoutSec = 120,
  [switch]$SecureTls,          # pakai untuk MEWAJIBKAN validasi sertifikat (default: diabaikan karena akses via IP)
  # Pola DisplayName produk Trend Micro yang akan di-uninstall
  [string[]]$TrendPatterns = @(
    "Trend Micro Deep Security Agent*",
    "Trend Micro Cloud One*Workload Security*",
    "Trend Micro Vision One*Endpoint*",
    "Trend Micro Endpoint Basecamp*"
  )
)

$ErrorActionPreference = "Stop"
$ProgressPreference    = "SilentlyContinue"   # download jauh lebih cepat di PS 5.1

$ProxyUrl = "http://${ProxyHost}:${ProxyPort}"
$WorkDir  = Join-Path $env:TEMP ("edr-migrate-" + (Get-Date -Format yyyyMMddHHmmss))
$LogFile  = Join-Path $env:ProgramData ("edr-migrate-" + (Get-Date -Format yyyyMMdd-HHmmss) + ".log")
$CsRegKey = "HKLM:\SYSTEM\CrowdStrike\{9b03c1d9-3138-44ed-9fae-d9f4c034b88d}\{16e0423f-7058-48c9-a204-725362b67639}\Default"
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
Start-Transcript -Path $LogFile -Append | Out-Null

function Log  ($m) { Write-Host "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [INFO]  $m" }
function Warn ($m) { Write-Host "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [WARN]  $m" -ForegroundColor Yellow }
function Fail ($m) { Write-Host "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [ERROR] $m" -ForegroundColor Red; Stop-Transcript | Out-Null; exit 1 }

# ------------------------- TLS / sertifikat ----------------------------------
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
if (-not $SecureTls) {
  if ($PSVersionTable.PSVersion.Major -lt 6) {
    if (-not ("TrustAllCerts" -as [type])) {
      Add-Type @"
using System.Net; using System.Security.Cryptography.X509Certificates;
public class TrustAllCerts : ICertificatePolicy {
  public bool CheckValidationResult(ServicePoint sp, X509Certificate c, WebRequest r, int p) { return true; }
}
"@
    }
    [Net.ServicePointManager]::CertificatePolicy = New-Object TrustAllCerts
  }
}

function Test-TcpPort([string]$TargetHost, [int]$Port, [int]$TimeoutMs = 5000) {
  $client = New-Object System.Net.Sockets.TcpClient
  try {
    $ar = $client.BeginConnect($TargetHost, $Port, $null, $null)
    if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
    $client.EndConnect($ar)
    return $true
  } catch { return $false } finally { $client.Close() }
}

function Get-File([string]$Name, [string]$Dest) {
  $url = "$($BaseUrl.TrimEnd('/'))/$Name"
  $p = @{ Uri = $url; OutFile = $Dest; UseBasicParsing = $true }
  if (-not $SecureTls -and $PSVersionTable.PSVersion.Major -ge 6) { $p.SkipCertificateCheck = $true }
  if ($NoDownloadProxy) {
    Log "Download $url (langsung)"
    if ($PSVersionTable.PSVersion.Major -ge 6) { $p.NoProxy = $true }
  } else {
    Log "Download $url (via proxy $ProxyUrl)"
    $p.Proxy = $ProxyUrl
  }
  Invoke-WebRequest @p
  if (-not (Test-Path $Dest) -or (Get-Item $Dest).Length -eq 0) { Fail "Download $Name gagal / file kosong." }
}

function Test-Sha256([string]$File, [string]$Name, [string]$SumsFile) {
  if (-not (Test-Path $SumsFile)) { Warn "SHA256SUMS tidak tersedia, lewati verifikasi."; return }
  $line = Get-Content $SumsFile | Where-Object { ($_ -split '\s+')[1] -replace '^\*','' -eq $Name } | Select-Object -First 1
  if (-not $line) { Warn "$Name tidak tercantum di SHA256SUMS, lewati verifikasi."; return }
  $expected = ($line -split '\s+')[0].ToLower()
  $actual   = (Get-FileHash -Algorithm SHA256 $File).Hash.ToLower()
  if ($expected -ne $actual) { Fail "Checksum $Name TIDAK cocok! expected=$expected actual=$actual" }
  Log "Checksum $Name OK."
}

function Test-FalconRunning {
  $s = Get-Service -Name csagent -ErrorAction SilentlyContinue
  return ($s -and $s.Status -eq 'Running')
}

function Get-FalconAid {
  $ag = (Get-ItemProperty $CsRegKey -Name AG -ErrorAction SilentlyContinue).AG
  if ($ag) { return (($ag | ForEach-Object { $_.ToString('x2') }) -join '') }
  return $null
}

function Show-ProxyConnections {
  $svc = Get-CimInstance Win32_Service -Filter "Name='csagent'" -ErrorAction SilentlyContinue
  $conns = $null
  if ($svc -and $svc.ProcessId) {
    $conns = Get-NetTCPConnection -OwningProcess $svc.ProcessId -State Established -ErrorAction SilentlyContinue
  }
  if (-not $conns) {
    $conns = Get-NetTCPConnection -RemoteAddress $ProxyHost -RemotePort $ProxyPort -State Established -ErrorAction SilentlyContinue
  }
  if ($conns) {
    $conns | ForEach-Object { Log ("  koneksi: {0}:{1} -> {2}:{3}" -f $_.LocalAddress, $_.LocalPort, $_.RemoteAddress, $_.RemotePort) }
  } else {
    Warn "  Belum terlihat koneksi ESTABLISHED dari sensor (bisa normal sesaat setelah start)."
  }
}

if ([string]::IsNullOrWhiteSpace($CID)) { Fail "CID belum di-set. Jalankan: `$env:CID = `"<customer-id>`" lalu ulangi." }
if ($CID -notmatch '^[0-9A-Fa-f]{32}-[0-9A-Fa-f]{2}$') { Fail "Format CID tidak valid (harus 32 hex + '-' + 2 hex checksum)." }

Log "Host    : $env:COMPUTERNAME"
Log "OS      : $((Get-CimInstance Win32_OperatingSystem).Caption)"
Log "Sumber  : $BaseUrl (via proxy: $(if ($NoDownloadProxy) { 'tidak' } else { 'ya' }))"
Log "Proxy   : $ProxyUrl"
Log ("CID     : " + $CID.Substring(0,6) + "****" + $CID.Substring($CID.Length-3))
Log "Log     : $LogFile"

# ------------------------- 0. Cek proxy --------------------------------------
Log "Cek koneksi TCP ke proxy ${ProxyHost}:${ProxyPort} ..."
if (Test-TcpPort $ProxyHost $ProxyPort) { Log "Proxy dapat dijangkau." }
else { Fail "Proxy ${ProxyHost}:${ProxyPort} tidak dapat dijangkau. Cek -ProxyHost / -ProxyPort / firewall." }

# ------------------------- 1. Install CrowdStrike ----------------------------
if (Test-FalconRunning) {
  Log "CrowdStrike (csagent) sudah RUNNING, lewati instalasi."
  Warn "Setting proxy hanya diterapkan saat instalasi. Jika sensor ini dulu dipasang TANPA proxy dan AID tidak muncul, uninstall Falcon lalu jalankan ulang script ini."
} else {
  $sums = Join-Path $WorkDir "SHA256SUMS"
  try { Get-File "SHA256SUMS" $sums } catch { Warn "SHA256SUMS gagal diunduh: $_" }

  $exe = Join-Path $WorkDir $Installer
  Get-File $Installer $exe
  Test-Sha256 $exe $Installer $sums

  Log "Install CrowdStrike Falcon (proxy $ProxyHost`:$ProxyPort) ..."
  $instArgs = @(
    "/install", "/quiet", "/norestart",
    "CID=$CID",
    "GROUPING_TAGS=`"$Tags`"",
    "APP_PROXYNAME=$ProxyHost",
    "APP_PROXYPORT=$ProxyPort",
    "PROXYDISABLE=0"
  )
  $proc = Start-Process -FilePath $exe -ArgumentList $instArgs -Wait -PassThru
  # 0 = sukses, 3010 = sukses butuh reboot
  if ($proc.ExitCode -notin 0, 3010) { Fail "Installer Falcon gagal, exit code $($proc.ExitCode)." }
  if ($proc.ExitCode -eq 3010) { Warn "Instalasi sukses, butuh reboot (tidak dilakukan otomatis)." }
}

# ------------------------- 2. Verifikasi -------------------------------------
Log "Menunggu service csagent RUNNING ..."
$ok = $false
for ($i = 0; $i -lt 30; $i++) { if (Test-FalconRunning) { $ok = $true; break }; Start-Sleep 2 }
& sc.exe query csagent
if (-not $ok) { Fail "csagent TIDAK running. Trend Micro TIDAK di-uninstall." }

Log "Menunggu AID (sensor terdaftar ke cloud lewat proxy), maks. $AidTimeoutSec detik ..."
$aid = $null
for ($i = 0; $i -lt [math]::Ceiling($AidTimeoutSec / 3); $i++) { $aid = Get-FalconAid; if ($aid) { break }; Start-Sleep 3 }
Show-ProxyConnections

if ($aid) {
  Log "Falcon AID: $aid (sensor sudah terdaftar ke cloud)"
} elseif ($AllowNoAid) {
  Warn "AID belum muncul, tapi -AllowNoAid aktif: lanjut uninstall Trend Micro."
} else {
  Warn "AID belum muncul: sensor belum terhubung ke cloud CrowdStrike lewat proxy $ProxyUrl."
  Warn "Cek: proxy mengizinkan CONNECT 443 ke domain CrowdStrike, tanpa SSL inspection, tanpa autentikasi."
  Fail "Trend Micro TIDAK di-uninstall supaya host tidak tanpa EDR. Perbaiki koneksi lalu jalankan ulang (instalasi akan dilewati)."
}
Log "CrowdStrike OK."

# ------------------------- 3. Uninstall Trend Micro --------------------------
if ($SkipTrend) { Log "-SkipTrend aktif, Trend Micro tidak di-uninstall."; Stop-Transcript | Out-Null; exit 0 }

$regPaths = @(
  "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
  "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
)
$apps = Get-ItemProperty $regPaths -ErrorAction SilentlyContinue | Where-Object {
  $dn = $_.DisplayName
  $dn -and ($TrendPatterns | Where-Object { $dn -like $_ })
}

if (-not $apps) {
  Log "Tidak ada produk Trend Micro yang cocok di daftar Installed Programs."
} else {
  foreach ($app in $apps) {
    Log "Uninstall: $($app.DisplayName) $($app.DisplayVersion)"
    $code = $null
    if ($app.PSChildName -match '^\{[0-9A-Fa-f-]{36}\}$') {
      $p = Start-Process msiexec.exe -ArgumentList "/x $($app.PSChildName) /qn /norestart" -Wait -PassThru
      $code = $p.ExitCode
    } elseif ($app.QuietUninstallString) {
      $p = Start-Process cmd.exe -ArgumentList "/c $($app.QuietUninstallString)" -Wait -PassThru
      $code = $p.ExitCode
    } else {
      Warn "Tidak ada uninstall string silent untuk $($app.DisplayName). Uninstall manual / pakai tool Trend Micro."
      continue
    }
    switch ($code) {
      0       { Log  "  -> sukses." }
      3010    { Warn "  -> sukses, butuh reboot." }
      1603    { Warn "  -> gagal (1603). Biasanya Agent Self Protection masih aktif: matikan dari console Trend Micro lalu ulangi." }
      default { Warn "  -> exit code $code." }
    }
  }
}

# ------------------------- 4. Ringkasan --------------------------------------
Log "================ RINGKASAN ================"
if (Test-FalconRunning) { Log "CrowdStrike : RUNNING" } else { Warn "CrowdStrike : TIDAK RUNNING" }
$aidNow = Get-FalconAid
if ($aidNow) { Log "Falcon AID  : $aidNow" } else { Warn "Falcon AID  : belum ada" }
Log "Proxy       : $ProxyUrl"
$left = Get-ItemProperty $regPaths -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like "Trend Micro*" }
if ($left) { $left | ForEach-Object { Warn "Masih terpasang: $($_.DisplayName)" } } else { Log "Trend Micro : tidak ada yang tersisa" }
Get-Service | Where-Object { $_.Name -match '^(ds_agent|ds_monitor|ds_notifier|Amsp|tmxbc|TMBMServer)' } |
  ForEach-Object { Warn "Service Trend Micro masih ada: $($_.Name) ($($_.Status))" }

Remove-Item $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
Log "Selesai. Log: $LogFile"
Stop-Transcript | Out-Null
