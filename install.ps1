# Installs oi from GitHub Releases on Windows.
#
#   irm https://github.com/egoist/oi/releases/latest/download/install.ps1 | iex
#
# Environment:
#   OI_VERSION      version to install, e.g. 0.2.0 (default: the latest release)
#   OI_INSTALL_DIR  directory for oi.exe (default: %LOCALAPPDATA%\Programs\oi)
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$repo = "egoist/oi"
$dir = if ($env:OI_INSTALL_DIR) { $env:OI_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA "Programs\oi" }
# PROCESSOR_ARCHITEW6432 is the native CPU when this PowerShell runs emulated.
$arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$asset = switch ($arch) {
  "AMD64" { "oi-windows-x64.exe" }
  "ARM64" { "oi-windows-arm64.exe" }
  default { throw "oi install: unsupported CPU: $arch" }
}

$base = if ($env:OI_VERSION) { "https://github.com/$repo/releases/download/v$($env:OI_VERSION.TrimStart('v'))" } else { "https://github.com/$repo/releases/latest/download" }

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("oi-install-" + [guid]::NewGuid())
New-Item -ItemType Directory -Force $tmp | Out-Null
try {
  Write-Host "Downloading $base/$asset"
  Invoke-WebRequest -UseBasicParsing "$base/$asset" -OutFile "$tmp\$asset"
  Invoke-WebRequest -UseBasicParsing "$base/checksums.txt" -OutFile "$tmp\checksums.txt"

  $want = $null
  foreach ($line in Get-Content "$tmp\checksums.txt") {
    $f = -split $line
    if ($f.Count -eq 2 -and $f[1].TrimStart('*') -eq $asset) { $want = $f[0].ToLower() }
  }
  if (-not $want) { throw "oi install: checksums.txt has no entry for $asset" }
  $got = (Get-FileHash -Algorithm SHA256 "$tmp\$asset").Hash.ToLower()
  if ($got -ne $want) { throw "oi install: checksum mismatch for $asset" }

  New-Item -ItemType Directory -Force $dir | Out-Null
  $exe = Join-Path $dir "oi.exe"
  # A running oi.exe cannot be overwritten, but it can be renamed.
  if (Test-Path $exe) { Move-Item -Force $exe "$exe.old" }
  Move-Item -Force "$tmp\$asset" $exe
  Write-Host "Installed $(& $exe --version) to $exe"
} finally {
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if (-not (($userPath -split ";") -contains $dir)) {
  [Environment]::SetEnvironmentVariable("Path", ($(if ($userPath) { "$userPath;" } else { "" }) + $dir), "User")
  $env:Path = "$env:Path;$dir"
  Write-Host "Added $dir to your PATH; open a new terminal to use oi."
}
Write-Host "oi keeps itself up to date (oi update; set `"auto_update`": false in config to stop)."
Write-Host "Tip: install Git for Windows so the agent's shell tool runs bash; otherwise it uses PowerShell."
