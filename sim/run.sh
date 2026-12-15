#!/usr/bin/env bash
# Run the QOLink testbenches with GHDL (Linux or WSL).
#   ./sim/run.sh              run every testbench
#   ./sim/run.sh tb_link      run one testbench
#   WAVE=1 ./sim/run.sh tb_link   also write sim/build/tb_link.ghw for GTKWave
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
build=$here/build
mkdir -p "$build"
cd "$build"

flags="--std=08 --workdir=$build"

sources=(
  "$root/rtl/qolink_pkg.vhd"
  "$root/rtl/qolink_phy_tx.vhd"
  "$root/rtl/qolink_phy_rx.vhd"
  "$root/rtl/qolink_frame_tx.vhd"
  "$root/rtl/qolink_frame_rx.vhd"
  "$root/rtl/qolink_endpoint.vhd"
  "$here/tb_crc32.vhd"
  "$here/tb_phy_loopback.vhd"
  "$here/tb_frame_check.vhd"
  "$here/tb_link.vhd"
)

tests=("$@")
[ ${#tests[@]} -eq 0 ] && tests=(tb_crc32 tb_phy_loopback tb_frame_check tb_link)

ghdl -a $flags "${sources[@]}"

failed=()
for tb in "${tests[@]}"; do
  echo "=== $tb ==="
  ghdl -e $flags "$tb"
  wave=()
  [ "${WAVE:-0}" = 1 ] && wave=(--wave="$build/$tb.ghw")
  if ghdl -r $flags "$tb" --ieee-asserts=disable-at-0 "${wave[@]}" > "$tb.log" 2>&1 \
     && grep -q "PASS:" "$tb.log"; then
    grep -E "PASS:" "$tb.log" | sed 's/^/  /'
  else
    grep -E "FAIL:|error" "$tb.log" | sed 's/^/  /' || tail -5 "$tb.log"
    failed+=("$tb")
  fi
done

echo
if [ ${#failed[@]} -eq 0 ]; then
  echo "ALL PASSED (${#tests[@]} testbenches)"
else
  echo "FAILED: ${failed[*]}"
  exit 1
fi
