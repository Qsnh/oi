# Builds oi.exe on Windows (the Makefile covers Linux and macOS).
# Needs Odin on PATH and an MSVC developer shell (cl, link) with clang-cl,
# which Visual Studio's "C++ Clang tools" component installs.
#
#   pwsh scripts/build-windows.ps1 [-Version 1.2.3]
param([string]$Version = "")
$ErrorActionPreference = "Stop"
Set-Location (Join-Path $PSScriptRoot "..")
New-Item -ItemType Directory -Force build/qjs | Out-Null

# /MT: Odin's bundled libcurl links the static CRT, so everything else does too.
$cflags = @("/nologo", "/c", "/O2", "/MT", "/std:c11", "-w", "-D_CRT_SECURE_NO_WARNINGS")

$qjs = @("quickjs", "libregexp", "libunicode", "dtoa")
foreach ($f in $qjs) {
  clang-cl @cflags "third_party/quickjs-ng/$f.c" "/Fobuild/qjs/$f.obj"
  if ($LASTEXITCODE) { exit $LASTEXITCODE }
}
lib /nologo /OUT:build/qjs.lib ($qjs | ForEach-Object { "build/qjs/$_.obj" })
if ($LASTEXITCODE) { exit $LASTEXITCODE }

clang-cl @cflags -DSQLITE_THREADSAFE=2 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1 -DSQLITE_DQS=0 third_party/sqlite/sqlite3.c /Fobuild/sqlite3.obj
if ($LASTEXITCODE) { exit $LASTEXITCODE }
lib /nologo /OUT:build/sqlite3.lib build/sqlite3.obj
if ($LASTEXITCODE) { exit $LASTEXITCODE }

$odinFlags = @("-o:speed")
if ($Version) { $odinFlags += "-define:OI_VERSION=$Version" }
odin build src/cmd/oi -out:oi.exe @odinFlags
exit $LASTEXITCODE
