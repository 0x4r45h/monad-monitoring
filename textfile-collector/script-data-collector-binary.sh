#!/bin/bash
# Collects Monad node metrics for node-exporter's textfile collector (dashboards v2/v3).
# Run every minute from the monad user's crontab.
#
# Local fixes vs upstream (staking4all/monad-monitoring):
#  - TrieDB device defaults to /dev/triedb (Monad's standard udev symlink); TARGET_DRIVE in
#    /home/monad/.env is optional. Upstream exited when TARGET_DRIVE was unset, so the .prom
#    file was never written and node-exporter kept serving the repo's sample data.
#  - VALIDATOR_SECP is read with quotes/whitespace stripped (a quoted value never matched logs).
#  - A failed TrieDB read no longer aborts the run; the other metrics are still written.
#  - Output is written atomically (temp file + rename), as node-exporter recommends.
#  - monlog lines (upstream addition) are run with TERM=dumb and label values are escaped
#    for backslashes and quotes.

log() { echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"; }

MONITORING_ENV=/home/monad/monad-monitoring/.env
NODE_ENV=/home/monad/.env

# Validator secp public key (quotes and whitespace stripped)
VALIDATOR_SECP=$(grep -E '^\s*VALIDATOR_SECP=' "$MONITORING_ENV" | tail -n 1 | cut -d '=' -f2- | tr -d "\"' \r\t")
if [[ ! "$VALIDATOR_SECP" =~ ^[0-9a-fA-F]{66}$ ]]; then
    log "VALIDATOR_SECP missing or invalid in $MONITORING_ENV; block proposal metrics disabled"
    VALIDATOR_SECP=""
fi

# TrieDB device: TARGET_DRIVE (e.g. nvme0n1p1) if set, else the standard /dev/triedb symlink
TARGET_DRIVE=$(grep -E '^\s*TARGET_DRIVE=' "$NODE_ENV" 2>/dev/null | tail -n 1 | cut -d '=' -f2- | tr -d "\"' \r\t")
TRIEDB_DEV=${TARGET_DRIVE:+/dev/$TARGET_DRIVE}
TRIEDB_DEV=${TRIEDB_DEV:-/dev/triedb}

# Convert "<number> <unit>" (e.g. "1.75 Tb") to bytes; prints nothing on unknown unit
to_bytes() {
    local num unit mult
    num=$(echo "$1" | awk '{print $1}'); unit=$(echo "$1" | awk '{print tolower($2)}')
    case "$unit" in
        tb) mult="1024 * 1024 * 1024 * 1024" ;;
        gb) mult="1024 * 1024 * 1024" ;;
        mb) mult="1024 * 1024" ;;
        kb) mult="1024" ;;
        bytes|b) mult="1" ;;
        *) return 1 ;;
    esac
    [[ "$num" =~ ^[0-9.]+$ ]] || return 1
    echo "$num * $mult" | bc | awk '{printf "%.0f", $0}'
}

# TrieDB capacity/used from monad-mpt (single read). Row under the "Capacity" header:
#   1.75 Tb        1.16 Tb 66.64%  "/dev/nvme0n1p1"
capacity_bytes=""; used_bytes=""; avail_bytes=""
mpt_row=$(/usr/local/bin/monad-mpt --storage "$TRIEDB_DEV" 2>/dev/null | grep -A 1 'Capacity' | tail -n 1 | tr -d '\r')
capacity_bytes=$(to_bytes "$(echo "$mpt_row" | awk '{print $1, $2}')")
used_bytes=$(to_bytes "$(echo "$mpt_row" | awk '{print $3, $4}')")
if [[ -n "$capacity_bytes" && -n "$used_bytes" ]]; then
    avail_bytes=$(echo "$capacity_bytes - $used_bytes" | bc | awk '{printf "%.0f", $0}')
else
    log "could not parse TrieDB usage from 'monad-mpt --storage $TRIEDB_DEV' (row: '$mpt_row'); skipping TrieDB metrics"
    capacity_bytes=""; used_bytes=""
fi

current_epoch=$(tail -n 5000 /var/log/syslog | grep -o 'epoch: [0-9]*' | tail -n 1 | awk '{print $2}')
current_round=$(tail -n 5000 /var/log/syslog | grep -o 'round: [0-9]*' | tail -n 1 | awk '{print $2}')

forkpoint_dir_count=$(find /home/monad/monad-bft/config/forkpoint -type f | wc -l)
ledger_dir_count=$(find /home/monad/monad-bft/ledger -type f | wc -l)
wal_dir_count=$(find /home/monad/monad-bft/ -type f -name "wal_*" | wc -l)

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
output_file="$script_dir/data/monad-metrics-data.prom"

# Block proposals, finalizations and timeouts authored by this validator (from monad-ledger-tail)
declare -a block_proposals
if [[ -n "$VALIDATOR_SECP" ]]; then
    mapfile -t block_logs < <(tail -n 500000 /var/log/syslog | grep -i "\"author\":\"${VALIDATOR_SECP}\"" | grep -E '"message":"(proposed_block|finalized_block|timeout)"')
    for log_line in "${block_logs[@]}"; do
        timestamp=$(echo "$log_line" | sed -n 's/.*"timestamp":"\(20[0-9][0-9]-[0-9]\{2\}-[0-9]\{2\}T[0-9]\{2\}:[0-9]\{2\}:[0-9]\{2\}\.[0-9]\+Z\)".*/\1/p')
        readable_timestamp=$(date -u -d "$timestamp" "+%Y-%m-%d %H:%M:%S" 2>/dev/null || echo "1970-01-01 00:00:00")
        round=$(echo "$log_line" | grep -o '"round":"[0-9]*"' | head -n 1 | cut -d':' -f2 | tr -d '"')
        seq_num=$(echo "$log_line" | grep -o '"seq_num":"[0-9]*"' | cut -d':' -f2 | tr -d '"')
        num_tx=$(echo "$log_line" | grep -o '"num_tx":"[0-9]*"' | cut -d':' -f2 | tr -d '"')
        block_type=""
        case "$log_line" in
            *'"message":"proposed_block"'*)  block_type="proposed";  value=1 ;;
            *'"message":"finalized_block"'*) block_type="finalized"; value=1 ;;
            *'"message":"timeout"'*)         block_type="timeout";   value=0 ;;
        esac
        if [[ -n "$round" && "$round" != "0" && -n "$block_type" ]]; then
            block_proposals+=("mc_block_proposal{validator=\"${VALIDATOR_SECP}\", round=\"${round}\", type=\"${block_type}\", seq_num=\"${seq_num:-0}\", num_tx=\"${num_tx:-0}\", time_stamp=\"${readable_timestamp}\"} $value")
        fi
    done
fi

# monlog: human-readable node health summary (upstream addition), one metric per line.
# Each line gets a unique nanosecond timestamp label so identical lines (separators)
# don't collide as duplicate series, which would make node-exporter drop the whole file.
declare -a monlog_metrics
monlog_bin="$script_dir/monlog"
if [[ -x "$monlog_bin" ]]; then
    monlog_output=$(TERM=dumb "$monlog_bin" 2>/dev/null)
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        log_ts=$(date +"%Y-%m-%dT%H:%M:%S.%N")
        clean_line=$(printf '%s' "$line" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
        monlog_metrics+=("monlog_status{timestamp=\"$log_ts\", line=\"$clean_line\"} 1")
    done <<< "$monlog_output"
fi

metric() { # name help value
    [[ -n "$3" ]] || return 0
    printf "# HELP %s %s\n# TYPE %s gauge\n%s %s\n" "$1" "$2" "$1" "$1" "$3"
}

tmp_file=$(mktemp "$output_file.XXXXXX") || { log "cannot create temp file next to $output_file"; exit 1; }
{
    metric mc_triedb_total_bytes "Total capacity of $TRIEDB_DEV" "$capacity_bytes"
    metric mc_triedb_used_bytes "Used capacity of $TRIEDB_DEV" "$used_bytes"
    metric mc_triedb_avail_bytes "Available capacity of $TRIEDB_DEV" "$avail_bytes"
    metric mc_current_epoch "provides Monad epoch from logs" "$current_epoch"
    metric mc_current_round "provides Monad round from logs" "$current_round"
    metric mc_forkpoint_dir_count "provides file count of Monad forkpoint directory" "$forkpoint_dir_count"
    metric mc_ledger_dir_count "provides file count of Monad ledger directory" "$ledger_dir_count"
    metric mc_wal_dir_count "provides file count of Monad wal files" "$wal_dir_count"
    if [ ${#block_proposals[@]} -gt 0 ]; then
        printf "# HELP mc_block_proposal Indicates a block was proposed (1) or skipped (0) by this validator, with additional sequence and transaction details\n"
        printf "# TYPE mc_block_proposal gauge\n"
        printf "%s\n" "${block_proposals[@]}"
    fi
    if [ ${#monlog_metrics[@]} -gt 0 ]; then
        printf "# HELP monlog_status Raw monlog output lines with timestamps\n"
        printf "# TYPE monlog_status gauge\n"
        printf "%s\n" "${monlog_metrics[@]}"
    fi
} > "$tmp_file" && chmod 0644 "$tmp_file" && mv -f "$tmp_file" "$output_file" \
    || { rm -f "$tmp_file"; log "cannot write $output_file"; exit 1; }
