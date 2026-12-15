# Run the QOLink testbenches with Questa (Intel/Altera Starter edition) on Windows.
#
#   .\sim\run.ps1                 run every testbench
#   .\sim\run.ps1 tb_link         run one testbench
#   .\sim\run.ps1 tb_link -Gui    open it in the Questa GUI with waves
#
# Each testbench prints "PASS: ..." and exits 0, or stops at the first
# "FAIL: ..." assertion. Logs go to sim\build\<tb>.log.
param(
  [string[]]$Tests = @("tb_crc32", "tb_phy_loopback", "tb_frame_check", "tb_link"),
  [switch]$Gui
)
$ErrorActionPreference = "Stop"

$here  = Split-Path -Parent $MyInvocation.MyCommand.Path
$root  = Split-Path -Parent $here
$build = Join-Path $here "build"

# Find Questa: on PATH, or in the usual Intel/Altera install folders.
$vsim = (Get-Command vsim.exe -ErrorAction SilentlyContinue).Source
if (-not $vsim) {
  $vsim = Get-ChildItem "C:\altera*\*\questa_fse\win64\vsim.exe", "C:\intelFPGA*\*\questa_fse\win64\vsim.exe" `
            -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
}
if (-not $vsim) { throw "Questa (vsim.exe) not found. Install Questa Starter or add it to PATH." }
$bin  = Split-Path -Parent $vsim
$vlib = Join-Path $bin "vlib.exe"
$vcom = Join-Path $bin "vcom.exe"

# Compile order matters: package first, then blocks, then the endpoint, then testbenches.
$sources = @(
  "rtl\qolink_pkg.vhd",
  "rtl\qolink_phy_tx.vhd",
  "rtl\qolink_phy_rx.vhd",
  "rtl\qolink_frame_tx.vhd",
  "rtl\qolink_frame_rx.vhd",
  "rtl\qolink_endpoint.vhd",
  "sim\tb_crc32.vhd",
  "sim\tb_phy_loopback.vhd",
  "sim\tb_frame_check.vhd",
  "sim\tb_link.vhd"
) | ForEach-Object { Join-Path $root $_ }

New-Item -ItemType Directory -Force $build | Out-Null
Push-Location $build
try {
  if (-not (Test-Path "work")) { & $vlib work | Out-Null }
  & $vcom -2008 -quiet @sources
  if ($LASTEXITCODE -ne 0) { throw "Compile failed" }

  $failed = @()
  foreach ($tb in $Tests) {
    Write-Host "=== $tb ===" -ForegroundColor Cyan
    if ($Gui) {
      & $vsim -voptargs=+acc $tb -do "add wave -r /*; run -all"
      continue
    }
    $log = Join-Path $build "$tb.log"
    & $vsim -c -onfinish exit $tb -do "run -all; quit -code 1" *> $log
    $pass = Select-String -Path $log -Pattern "PASS:" -Quiet
    Select-String -Path $log -Pattern "PASS:|FAIL:|Error|Fatal|Note: (CRC|tb_)" |
      ForEach-Object { Write-Host ("  " + $_.Line.Trim()) }
    if (-not $pass) { $failed += $tb }
  }

  if (-not $Gui) {
    Write-Host ""
    if ($failed.Count -eq 0) {
      Write-Host "ALL PASSED ($($Tests.Count) testbenches)" -ForegroundColor Green
    } else {
      Write-Host "FAILED: $($failed -join ', ')" -ForegroundColor Red
      exit 1
    }
  }
} finally {
  Pop-Location
}
