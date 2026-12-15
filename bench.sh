#!/bin/bash
# rFinder against Finder: copying 10,000 small files, and opening a folder of 100,000.
# Needs build/rFinder.app (./build.sh) and permission to control Finder. Usage: ./bench.sh [runs]
set -euo pipefail
cd "$(dirname "$0")"
runs=${1:-3}
bench=engine/target/release/rf-bench
app="$PWD/build/rFinder.app"
# Under the home folder, so both apps treat it like any other folder.
dir="$HOME/rfinder-bench-$$"
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir"

now() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
median() { sort -n | awk '{a[NR] = $1} END {print a[int((NR + 1) / 2)]}'; }
cpu_ms() { ps -o time= -p "$1" | awk -F'[:.]' '{print ($1 * 60 + $2) * 1000 + $3 * 10}'; }

echo "Load average: $(sysctl -n vm.loadavg). Numbers are only comparable on a quiet Mac."
echo
echo "Copy 10,000 files of 4 KB (median of $runs, ms)"
"$bench" make "$dir/small" 10000 4096
: >"$dir/r"; : >"$dir/v"; : >"$dir/f"; : >"$dir/c"
for ((i = 0; i < runs; i++)); do
  "$bench" copy "$dir/small" "$dir/out-r" 2>/dev/null >>"$dir/r"
  "$bench" copy "$dir/small" "$dir/out-v" --verify 2>/dev/null >>"$dir/v"
  t=$(now); cp -R "$dir/small" "$dir/out-c"; echo $(($(now) - t)) >>"$dir/c"
  mkdir "$dir/out-f"
  t=$(now)
  osascript -e "with timeout of 600 seconds" -e "tell application \"Finder\" to duplicate (POSIX file \"$dir/small\" as alias) to (POSIX file \"$dir/out-f\" as alias)" -e "end timeout" >/dev/null
  echo $(($(now) - t)) >>"$dir/f"
  rm -rf "$dir"/out-*
done
printf '  %-28s %6s\n' "rFinder" "$(median <"$dir/r")" "rFinder, checksum verified" "$(median <"$dir/v")" "cp -R" "$(median <"$dir/c")" "Finder" "$(median <"$dir/f")"

echo
echo "Open a folder of 100,000 files (median of $runs, ms)"
"$bench" make "$dir/rfinder-bench-big" 100000 0
printf '  %-28s %6s\n' "engine: list and sort" "$("$bench" list "$dir/rfinder-bench-big" 2>/dev/null)"

# Same outside view of both apps: from `open` until the app stops using the CPU.
settle() {
  local name=$1 target=$2 pid start last last_change now_ms c first
  pid=$(pgrep -x "$name" | head -1)
  first=$(cpu_ms "$pid"); last=$first
  start=$(now); last_change=0
  open -g -a "$target" "$dir/rfinder-bench-big"
  while :; do
    sleep 0.02
    now_ms=$(now); c=$(cpu_ms "$pid")
    if ((c > last + 10)); then last=$c; last_change=$now_ms; fi
    if ((last_change > 0 && now_ms - last_change > 1500)); then break; fi
    if ((now_ms - start > 120000)); then break; fi
  done
  echo "$((last_change - start)) $((last - first))"
}
quiet() {
  local pid a b
  pid=$(pgrep -x "$1" | head -1)
  for _ in {1..200}; do a=$(cpu_ms "$pid"); sleep 2; b=$(cpu_ms "$pid"); ((b - a < 100)) && break; done
}
close_finder() { osascript -e 'tell application "Finder" to close window "rfinder-bench-big"' >/dev/null; }
if ! pgrep -x rFinder >/dev/null; then
  # RF_SCRIPT keeps the first launch from asking for Full Disk Access in the middle of the run.
  open -g --env RF_SCRIPT=/dev/null "$app"
  started=1
  sleep 2
fi
: >"$dir/ro"; : >"$dir/fo"
for ((i = 0; i < runs; i++)); do
  quiet rFinder; settle rFinder "$app" >>"$dir/ro"
  # Finder must let go of the folder before it is deleted, or it spends minutes on the missing files.
  quiet Finder; settle Finder Finder >>"$dir/fo"; close_finder
done
for who in ro:rFinder fo:Finder; do
  printf '  %-28s %6s   (CPU time %s)\n' "${who#*:}, until idle" "$(cut -d' ' -f1 "$dir/${who%%:*}" | median)" "$(cut -d' ' -f2 "$dir/${who%%:*}" | median)"
done
quiet Finder
[ -z "${started:-}" ] || pkill -x rFinder
