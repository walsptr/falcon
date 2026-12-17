#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Migrasi EDR Windows: Install CrowdStrike Falcon -> Uninstall Trend Micro.
.DESCRIPTION
  1. Download FalconSensor_Windows.exe dari server internal, cek SHA256.
  2. Install dengan CID & grouping tag, tunggu service csagent RUNNING.
  3. Hanya jika Falcon jalan: uninstall agent Trend Micro (via registry uninstall entry / msiexec).
.EXAMPLE
  $env:CID = "<CUSTOMER-ID-FALCON>"
  powershell -ExecutionPolicy Bypass -File .\falcon.ps1
  powershell -ExecutionPolicy Bypass -File .\falcon.ps1 -SkipTrend
#>
[CmdletBinding()]
param(
  [string]$BaseUrl   = "https://103.92.215.117",
  [string]$Installer = "FalconSensor_Windows.exe",
  [string]$CID       = $env:CID,   # WAJIB: set via $env:CID (tidak disimpan di script)
  [string]$Tags      = "Cloudeka-Sovereign",
  [switch]$SkipTrend,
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

$WorkDir = Join-Path $env:TEMP ("edr-migrate-" + (Get-Date -Format yyyyMMddHHmmss))
$LogFile = Join-Path $env:ProgramData ("edr-migrate-" + (Get-Date -Format yyyyMMdd-HHmmss) + ".log")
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

function Get-File([string]$Name, [string]$Dest) {
  $url = "$($BaseUrl.TrimEnd('/'))/$Name"
  Log "Download $url"
  $p = @{ Uri = $url; OutFile = $Dest; UseBasicParsing = $true }
  if (-not $SecureTls -and $PSVersionTable.PSVersion.Major -ge 6) { $p.SkipCertificateCheck = $true }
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

if ([string]::IsNullOrWhiteSpace($CID)) { Fail "CID belum di-set. Jalankan: `$env:CID = `"<customer-id>`" lalu ulangi." }
if ($CID -notmatch '^[0-9A-Fa-f]{32}-[0-9A-Fa-f]{2}$') { Fail "Format CID tidak valid (harus 32 hex + '-' + 2 hex checksum)." }

Log "Host    : $env:COMPUTERNAME"
Log "OS      : $((Get-CimInstance Win32_OperatingSystem).Caption)"
Log "Sumber  : $BaseUrl"
Log ("CID     : " + $CID.Substring(0,6) + "****" + $CID.Substring($CID.Length-3))
Log "Log     : $LogFile"

# ------------------------- 1. Install CrowdStrike ----------------------------
if (Test-FalconRunning) {
  Log "CrowdStrike (csagent) sudah RUNNING, lewati instalasi."
} else {
  $sums = Join-Path $WorkDir "SHA256SUMS"
  try { Get-File "SHA256SUMS" $sums } catch { Warn "SHA256SUMS gagal diunduh: $_" }

  $exe = Join-Path $WorkDir $Installer
  Get-File $Installer $exe
  Test-Sha256 $exe $Installer $sums

  Log "Install CrowdStrike Falcon ..."
  $instArgs = @("/install", "/quiet", "/norestart", "CID=$CID", "GROUPING_TAGS=`"$Tags`"")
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

$aid = (Get-ItemProperty "HKLM:\SYSTEM\CrowdStrike\{9b03c1d9-3138-44ed-9fae-d9f4c034b88d}\{16e0423f-7058-48c9-a204-725362b67639}\Default" -Name AG -ErrorAction SilentlyContinue).AG
if ($aid) { Log ("Falcon AID: " + (($aid | ForEach-Object { $_.ToString('x2') }) -join '')) }
else      { Warn "AID belum ada (sensor belum terhubung ke cloud). Service running, lanjut." }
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
$left = Get-ItemProperty $regPaths -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like "Trend Micro*" }
if ($left) { $left | ForEach-Object { Warn "Masih terpasang: $($_.DisplayName)" } } else { Log "Trend Micro : tidak ada yang tersisa" }
Get-Service | Where-Object { $_.Name -match '^(ds_agent|ds_monitor|ds_notifier|Amsp|tmxbc|TMBMServer)' } |
  ForEach-Object { Warn "Service Trend Micro masih ada: $($_.Name) ($($_.Status))" }

Remove-Item $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
Log "Selesai. Log: $LogFile"
Stop-Transcript | Out-Null
