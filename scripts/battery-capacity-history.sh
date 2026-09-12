#!/bin/bash
# battery-capacity-history.sh
#
# Mac のバッテリー「最大容量 %」の推移を調べる / 記録する。
#
#   now      現在値（Maximum Capacity / Cycle Count / 生の mAh）を表示
#   dig      macOS 内部に残っている過去ログを掘って推移を復元する（要 sudo）
#   record   現在値を CSV に1行追記し、% が下がった瞬間だけ別ログにも記録
#   install  record を1日1回 + 起動時に自動実行する LaunchAgent を入れる
#   uninstall  LaunchAgent を外す
#   report   これまでに record した CSV から「変化した日」だけを抽出して表示
#
# macOS 標準の bash 3.2 で動くように書いてある。

set -u

CSV="${BATTERY_CSV:-$HOME/battery_health_history.csv}"
DROPLOG="${BATTERY_DROPLOG:-$HOME/battery_health_drops.log}"
LABEL="com.local.batteryhealth"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

die() { echo "error: $*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# ---------------------------------------------------------------- now

ioreg_num() {
  # AppleSmartBattery の数値プロパティを1つ取り出す
  ioreg -r -c AppleSmartBattery 2>/dev/null \
    | awk -v k="\"$1\"" '$1==k { for (i=1;i<=NF;i++) if ($i ~ /^-?[0-9]+$/) { print $i; exit } }'
}

cmd_now() {
  echo "=== 現在値 (system_profiler) ==="
  system_profiler SPPowerDataType 2>/dev/null \
    | grep -E "Cycle Count|Condition|Maximum Capacity|Serial Number|Manufacture" \
    | sed 's/^ *//'

  echo
  echo "=== 生データ (ioreg AppleSmartBattery) ==="
  local design nominal raw cycles
  design=$(ioreg_num DesignCapacity)
  nominal=$(ioreg_num NominalChargeCapacity)
  raw=$(ioreg_num AppleRawMaxCapacity)
  cycles=$(ioreg_num CycleCount)

  [ -n "${design:-}" ]  && echo "DesignCapacity        : ${design} mAh"
  [ -n "${nominal:-}" ] && echo "NominalChargeCapacity : ${nominal} mAh"
  [ -n "${raw:-}" ]     && echo "AppleRawMaxCapacity   : ${raw} mAh"
  [ -n "${cycles:-}" ]  && echo "CycleCount            : ${cycles}"

  if [ -n "${design:-}" ] && [ -n "${nominal:-}" ] && [ "$design" -gt 0 ] 2>/dev/null; then
    # Apple が「最大容量%」として見せている値はおおよそ Nominal / Design
    awk -v n="$nominal" -v d="$design" 'BEGIN{
      printf "→ Nominal/Design       : %.3f %% (表示上は %d%%)\n", n/d*100, int(n/d*100+0.5) }'
    echo "   ※ 小数点以下が見えるので「あと何日で1%落ちそうか」の目安になる"
  fi
}

# ---------------------------------------------------------------- dig

# powerlog SQLite の中から、容量系カラムを持つテーブルを総当たりで探して時系列を吐く。
# スキーマは macOS のバージョンで変わるので、テーブル名を決め打ちせず PRAGMA で発見する。
dig_powerlog() {
  local workdir="$1"
  local plsrc="/private/var/db/powerlog/Library/BatteryLife"

  if [ ! -d "$plsrc" ]; then
    echo "  (powerlog ディレクトリが無い: $plsrc)"
    return
  fi

  echo "  powerlog を $workdir にコピー中（sudo が要る）..."
  sudo cp -R "$plsrc/CurrentPowerlog.PLSQL" "$workdir/" 2>/dev/null
  sudo cp -R "$plsrc/Archives/." "$workdir/archives/" 2>/dev/null
  sudo chown -R "$(id -u):$(id -g)" "$workdir" 2>/dev/null

  # .gz アーカイブを展開
  local f
  for f in "$workdir"/archives/*.gz; do
    [ -e "$f" ] || continue
    gunzip -f "$f" 2>/dev/null
  done

  local found=0
  for f in "$workdir"/*.PLSQL "$workdir"/archives/*.PLSQL "$workdir"/archives/*; do
    [ -f "$f" ] || continue
    case "$f" in *.gz) continue;; esac
    sqlite3 "$f" "SELECT 1;" >/dev/null 2>&1 || continue

    local tables t cols capcols tscol
    tables=$(sqlite3 "$f" "SELECT name FROM sqlite_master WHERE type='table';" 2>/dev/null)
    for t in $tables; do
      cols=$(sqlite3 "$f" "PRAGMA table_info('$t');" 2>/dev/null | cut -d'|' -f2)
      capcols=$(echo "$cols" | grep -iE '^(NominalChargeCapacity|MaximumFCC|AppleRawMaxCapacity|MaxCapacity|DesignCapacity|CycleCount)$' | tr '\n' ',' | sed 's/,$//')
      [ -n "$capcols" ] || continue
      tscol=$(echo "$cols" | grep -iE '^timestamp$' | head -1)
      [ -n "$tscol" ] || tscol=$(echo "$cols" | grep -iE 'timestamp|time' | head -1)
      [ -n "$tscol" ] || continue

      found=1
      echo
      echo "  --- $(basename "$f") :: $t ---"
      sqlite3 -separator '  ' "$f" \
        "SELECT datetime($tscol,'unixepoch','localtime'), $capcols
           FROM '$t'
          WHERE $tscol > 0
          GROUP BY date($tscol,'unixepoch','localtime')
          ORDER BY $tscol;" 2>/dev/null | sed 's/^/    /'
    done
  done

  [ "$found" -eq 1 ] || echo "  (容量カラムを持つテーブルは見つからなかった)"
}

dig_analytics() {
  echo
  echo "=== 2. analytics / DiagnosticReports のバッテリーイベント ==="
  local hits
  hits=$(sudo grep -lri "NominalChargeCapacity\|batteryHealth\|MaximumFCC" \
           /private/var/db/analyticsd/ \
           /Library/Logs/DiagnosticReports/ 2>/dev/null | head -20)
  if [ -z "$hits" ]; then
    echo "  (該当なし)"
    return
  fi
  local f
  for f in $hits; do
    echo "  --- $f ---"
    sudo cat "$f" 2>/dev/null \
      | tr ',' '\n' \
      | grep -iE "NominalChargeCapacity|DesignCapacity|CycleCount|batteryHealth|timestamp" \
      | head -40 | sed 's/^/    /'
  done
}

dig_pmset() {
  echo
  echo "=== 3. pmset -g log ==="
  local out
  out=$(pmset -g log 2>/dev/null | grep -iE "FCC=|Design=|MaxCapacity|Maximum Capacity" | head -50)
  if [ -n "$out" ]; then echo "$out" | sed 's/^/  /'; else echo "  (該当なし — 想定内。pmset log は主に電源イベント)"; fi
}

dig_unified() {
  echo
  echo "=== 4. Unified Log (直近の保持分のみ) ==="
  local out
  out=$(sudo log show --last 30d --style compact \
          --predicate 'process == "powerd" OR process == "kernel"' 2>/dev/null \
        | grep -Ei "AppleRawMaxCapacity|NominalChargeCapacity|MaxCapacity|FCC=" | head -50)
  if [ -n "$out" ]; then echo "$out" | sed 's/^/  /'; else echo "  (該当なし — ローテーションで消えている可能性が高い)"; fi
}

cmd_dig() {
  have sqlite3 || die "sqlite3 が無い"
  local workdir
  workdir=$(mktemp -d "${TMPDIR:-/tmp}/batterydig.XXXXXX") || die "mktemp 失敗"
  mkdir -p "$workdir/archives"
  trap 'rm -rf "$workdir"' EXIT

  echo "=== 1. powerlog SQLite (本命。ここに時系列が残っている) ==="
  dig_powerlog "$workdir"
  dig_analytics
  dig_pmset
  dig_unified

  echo
  echo "※ NominalChargeCapacity ÷ DesignCapacity × 100 が Apple の言う「最大容量 %」。"
  echo "  上の時系列で値が切り替わった日付が、%が落ちた日。"
  echo "  保持期間を超えた分（=購入時まで）は OS 側に残っていないので復元不能。"
}

# ---------------------------------------------------------------- record

cmd_record() {
  local ts pct cycles design nominal exact
  ts=$(date '+%Y-%m-%d %H:%M:%S')
  pct=$(system_profiler SPPowerDataType 2>/dev/null \
        | awk -F': ' '/Maximum Capacity/{gsub(/[ %]/,"",$2); print $2; exit}')
  cycles=$(system_profiler SPPowerDataType 2>/dev/null \
        | awk -F': ' '/Cycle Count/{gsub(/ /,"",$2); print $2; exit}')
  design=$(ioreg_num DesignCapacity)
  nominal=$(ioreg_num NominalChargeCapacity)

  # system_profiler が % を出さない機種があるので Nominal/Design で補う
  if [ -z "${pct:-}" ] && [ -n "${design:-}" ] && [ -n "${nominal:-}" ] && [ "$design" -gt 0 ] 2>/dev/null; then
    pct=$(awk -v n="$nominal" -v d="$design" 'BEGIN{printf "%d", n/d*100+0.5}')
  fi
  [ -n "${pct:-}" ] || die "最大容量が取得できなかった"

  exact=""
  if [ -n "${design:-}" ] && [ -n "${nominal:-}" ] && [ "$design" -gt 0 ] 2>/dev/null; then
    exact=$(awk -v n="$nominal" -v d="$design" 'BEGIN{printf "%.3f", n/d*100}')
  fi

  if [ ! -f "$CSV" ]; then
    echo "timestamp,cycle_count,max_capacity_pct,design_mah,nominal_mah,exact_pct" > "$CSV"
  fi

  # 直前の記録より % が下がっていたら、その瞬間を別ログに残す
  local prev
  prev=$(grep -v '^timestamp,' "$CSV" 2>/dev/null | tail -1 | cut -d',' -f3)
  if [ -n "${prev:-}" ] && [ "$pct" -lt "$prev" ] 2>/dev/null; then
    echo "$ts  ${prev}% -> ${pct}%  (cycles=${cycles:-?}, nominal=${nominal:-?}mAh)" >> "$DROPLOG"
    echo "DROP: ${prev}% -> ${pct}%"
  fi

  echo "$ts,${cycles:-},${pct},${design:-},${nominal:-},${exact}" >> "$CSV"
  echo "recorded: $ts  ${pct}%  cycles=${cycles:-?}"
}

# ---------------------------------------------------------------- report

cmd_report() {
  [ -f "$CSV" ] || die "$CSV がまだ無い。まず '$0 record' か '$0 install' を実行"
  echo "=== 最大容量が変化したタイミング ($CSV) ==="
  awk -F',' 'NR>1 && $3!="" {
      if (prev == "") { printf "%s  開始  %s%%  (cycles=%s)\n", $1, $3, $2 }
      else if ($3 != prev) { printf "%s  %s%% -> %s%%  (cycles=%s)\n", $1, prev, $3, $2 }
      prev = $3; last = $1; lastc = $2
    }
    END { if (prev != "") printf "%s  現在  %s%%  (cycles=%s)\n", last, prev, lastc }' "$CSV"

  if [ -s "$DROPLOG" ]; then
    echo
    echo "=== 低下ログ ($DROPLOG) ==="
    cat "$DROPLOG"
  fi
}

# ---------------------------------------------------------------- install

cmd_install() {
  local self
  self=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
  mkdir -p "$HOME/Library/LaunchAgents"
  cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$self</string>
    <string>record</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>StartCalendarInterval</key>
  <dict><key>Hour</key><integer>9</integer><key>Minute</key><integer>0</integer></dict>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/$LABEL.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/$LABEL.err</string>
</dict>
</plist>
PLIST_EOF
  launchctl unload "$PLIST" 2>/dev/null
  launchctl load "$PLIST" || die "launchctl load に失敗"
  echo "installed: $PLIST"
  echo "  毎日 9:00 と起動時に記録される。CSV: $CSV"
}

cmd_uninstall() {
  launchctl unload "$PLIST" 2>/dev/null
  rm -f "$PLIST"
  echo "uninstalled: $PLIST"
}

# ----------------------------------------------------------------

case "${1:-}" in
  now)       cmd_now ;;
  dig)       cmd_dig ;;
  record)    cmd_record ;;
  report)    cmd_report ;;
  install)   cmd_install ;;
  uninstall) cmd_uninstall ;;
  *)
    echo "usage: $0 {now|dig|record|report|install|uninstall}"
    exit 1 ;;
esac
