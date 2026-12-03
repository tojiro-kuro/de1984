#!/data/data/com.termux/files/usr/bin/bash
# De1984 perf harness. One command, one number, repeatable.
#
#   scripts/bench.sh build            # push branch, build on GitHub Actions, download
#   scripts/bench.sh measure <label>  # sign, install, measure, write .artifacts/<label>.tsv
#   scripts/bench.sh all <label>      # build then measure
#
# Requires: gh (authenticated), apksigner, root shell.
set -uo pipefail
export PATH="$PATH:/data/data/com.termux/files/usr/bin"

REPO_FORK="${REPO_FORK:-tojiro-kuro/de1984}"
PKG="${PKG:-io.github.dorumrr.de1984}"
ACTIVITY="${ACTIVITY:-$PKG/.ui.MainActivity}"
RUNS="${RUNS:-7}"
KS="${KS:-$HOME/.de1984-perf.jks}"
KS_PASS="${KS_PASS:-de1984perf}"
OUT="${OUT:-$(pwd)/.artifacts}"
mkdir -p "$OUT"

die() { echo "ERROR: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing $1"; }

branch() { git rev-parse --abbrev-ref HEAD; }

wait_run() {
  local id="$1" status conclusion
  for _ in $(seq 1 120); do
    local json
    json=$(gh run view "$id" -R "$REPO_FORK" --json status,conclusion 2>/dev/null) || true
    status=$(printf '%s' "$json" | grep -o '"status":"[^"]*"' | cut -d'"' -f4)
    conclusion=$(printf '%s' "$json" | grep -o '"conclusion":"[^"]*"' | cut -d'"' -f4)
    [ "$status" = "completed" ] && { echo "$conclusion"; return; }
    sleep 10
  done
  echo "timeout"
}

cmd_build() {
  need gh
  local ref; ref=$(branch)
  echo "== push $ref to $REPO_FORK"
  git push -q fork "$ref" || die "git push failed"
  echo "== trigger Build APK on $ref"
  gh workflow run build.yml -R "$REPO_FORK" --ref "$ref" || die "workflow dispatch failed"
  sleep 8
  local id
  id=$(gh run list -R "$REPO_FORK" --workflow=build.yml --branch "$ref" -L 1 --json databaseId --jq '.[0].databaseId')
  [ -n "$id" ] || die "no run found"
  echo "== run $id waiting"
  local result; result=$(wait_run "$id")
  [ "$result" = "success" ] || die "build ended: $result (gh run view $id -R $REPO_FORK --log-failed)"
  rm -rf "$OUT/apk"; mkdir -p "$OUT/apk"
  gh run download "$id" -R "$REPO_FORK" -n de1984-apks -D "$OUT/apk" || die "artifact download failed"
  find "$OUT/apk" -name "*.apk" -exec ls -l {} +
}

cmd_measure() {
  local label="${1:-run}"
  need apksigner
  local rel
  rel=$(find "$OUT/apk" -name "*.apk" ! -name "*debug*" | head -1)
  [ -n "$rel" ] || die "no release apk under $OUT/apk (run: scripts/bench.sh build)"
  local signed="$OUT/de1984-release-$label.apk"
  apksigner sign --ks "$KS" --ks-pass "pass:$KS_PASS" --key-pass "pass:$KS_PASS" --out "$signed" "$rel" \
    || die "apksigner failed"
  local bytes; bytes=$(stat -c %s "$signed")
  echo "== apk $signed ($((bytes/1024)) KiB)"

  su -c "cp '$signed' /data/local/tmp/de1984-perf.apk && pm install -r -d /data/local/tmp/de1984-perf.apk" </dev/null 2>&1 | tail -2

  su -c "dumpsys package $PKG | grep -E 'versionName|versionCode' | head -2" </dev/null 2>&1

  local tsv="$OUT/$label.tsv"
  : > "$tsv"
  printf 'run\ttotal_ms\twait_ms\tpss_kb\n' >> "$tsv"

  local totals=() waits=() pss=()
  for i in $(seq 1 "$RUNS"); do
    su -c "am force-stop $PKG" </dev/null 2>&1
    sleep 2
    local raw total wait
    raw=$(su -c "am start -W -n '$ACTIVITY'" </dev/null 2>&1)
    total=$(printf '%s' "$raw" | grep -o 'TotalTime: [0-9]*' | grep -o '[0-9]*')
    wait=$(printf '%s' "$raw" | grep -o 'WaitTime: [0-9]*' | grep -o '[0-9]*')
    sleep 4
    local mem
    mem=$(su -c "dumpsys meminfo $PKG" </dev/null 2>&1 | grep -E '^\s+TOTAL' | awk '{print $2}' | head -1)
    totals+=("${total:-0}"); waits+=("${wait:-0}"); pss+=("${mem:-0}")
    printf '%s\t%s\t%s\t%s\n' "$i" "${total:-0}" "${wait:-0}" "${mem:-0}" >> "$tsv"
  done

  echo "== cold start, $RUNS runs"
  echo "  TotalTime median: $(median "${totals[@]}") ms   range $(min "${totals[@]}")-$(max "${totals[@]}")"
  echo "  WaitTime  median: $(median "${waits[@]}") ms"
  echo "  PSS       median: $(median "${pss[@]}") KiB"
  echo "  apk: $bytes bytes"
  echo "== frames"
  su -c "am force-stop $PKG; am start -W -n '$ACTIVITY' >/dev/null 2>&1; sleep 3; dumpsys gfxinfo $PKG framestats" </dev/null 2>&1 \
    | grep -m1 -E 'Janky frames|Total frames rendered' || true
  echo "== package list"
  for i in 1 2 3; do
    su -c "am force-stop $PKG" </dev/null 2>&1
    sleep 2
    su -c "logcat -c; am start -n '$ACTIVITY' >/dev/null 2>&1; sleep 10; logcat -d -s De1984Perf" </dev/null 2>&1 \
      | grep -o 'packages-ready [0-9]*ms count=[0-9]*' || echo "run $i: no marker"
  done
  echo "== wrote $tsv"
}

median() { printf '%s\n' "$@" | sort -n | awk '{a[NR]=$1} END{ if(NR%2) print a[(NR+1)/2]; else print int((a[NR/2]+a[NR/2+1])/2) }'; }
min() { printf '%s\n' "$@" | sort -n | head -1; }
max() { printf '%s\n' "$@" | sort -n | tail -1; }

case "${1:-all}" in
  build)   cmd_build ;;
  measure) shift; cmd_measure "${1:-run}" ;;
  all)     shift; cmd_build && cmd_measure "${1:-run}" ;;
  *)       echo "usage: $0 {build|measure <label>|all <label>}"; exit 1 ;;
esac
