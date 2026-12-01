#!/usr/bin/env bash
set -euo pipefail

# Minimalist popup monitor & controller for AI coding agents (agy, claude, codex, opencode).
# Features live 180ms state icon animations (Braille spinner for working, pulse for blocked/done)
# via fzf's Unix socket + reload-sync (zero flicker, preserves selection & search query).
# j/k: move | l/Enter: jump | /: search | s: roster | u: quota | q: quit | ^y: approve | ^s: mark seen | Tab: agents/all | ?: keymap

CACHE_BASE="${XDG_CACHE_HOME:-$HOME/.cache}/tmux-agents"
STATE_DIR="${CACHE_BASE}/panes"
QUOTA_CACHE="${CACHE_BASE}/agy-quota.json"
CREDITS_CACHE="${CACHE_BASE}/agy-credits.json"
AGY_ACCOUNTS_CACHE="${CACHE_BASE}/agy-accounts.json"
AGY_SCOPE_SIG="${CACHE_BASE}/agy-scope.sig"
CODEX_QUOTA_CACHE="${CACHE_BASE}/codex-quota.json"
CODEX_ACCOUNTS_CACHE="${CACHE_BASE}/codex-accounts.json"
CODEX_AUTH_SIG="${CACHE_BASE}/codex-auth.sig"
CLAUDE_QUOTA_CACHE="${CACHE_BASE}/claude-quota.json"
QUOTA_ERR="${CACHE_BASE}/agy-quota.err"
QUOTA_LOCK="${CACHE_BASE}/agy-quota.lock"
QUOTA_TTL=60

shell_quote() {
	printf "'%s'" "${1//\'/\'\\\'\'}"
}

pane_key() {
	printf '%s' "${1#%}"
}

short_path() {
	local p="$1"
	local home="${HOME%/}"
	if [ "$p" = "$home" ]; then
		printf '~'
	elif [ "${p#"$home/"}" != "$p" ]; then
		printf '~/%s' "${p#"$home/"}"
	else
		printf '%s' "$p"
	fi
}

format_age() {
	local ts="${1:-0}"
	local now="${2:-$(date +%s)}"
	if ! [[ "$ts" =~ ^[0-9]+$ ]] || [ "$ts" -le 0 ]; then
		printf ''
		return 0
	fi
	local diff=$((now - ts))
	[ "$diff" -lt 0 ] && diff=0
	if [ "$diff" -lt 15 ]; then
		printf 'now'
	elif [ "$diff" -lt 60 ]; then
		printf '%ds' "$diff"
	elif [ "$diff" -lt 3600 ]; then
		printf '%dm' $((diff / 60))
	elif [ "$diff" -lt 86400 ]; then
		printf '%dh' $((diff / 3600))
	else
		printf '%dd' $((diff / 86400))
	fi
}

truncate_str() {
	local s="$1"
	local max="$2"
	if [ "${#s}" -gt "$max" ]; then
		printf '%s..' "${s:0:$((max - 2))}"
	else
		printf '%s' "$s"
	fi
}

write_state_atomic() {
	local pane_id="$1"
	local state="$2"
	local agent="$3"
	local ts="$4"
	local model="$5"
	mkdir -p "$STATE_DIR"
	local key file tmp
	key="$(pane_key "$pane_id")"
	file="${STATE_DIR}/${key}.state"
	tmp="${file}.tmp.$$"
	printf '%s\t%s\t%s\t%s\n' "$state" "$agent" "$ts" "$model" >"$tmp"
	mv -f "$tmp" "$file"
}

mark_seen_pane() {
	local pane_id="${1:-}"
	[ -n "$pane_id" ] || return 0
	local hook_script
	hook_script="$(dirname "$(realpath "${BASH_SOURCE[0]}")")/tmux-agent-hook.sh"
	if [ -x "$hook_script" ]; then
		"$hook_script" --mark-seen "$pane_id" 2>/dev/null || true
	fi
}

approve_pane() {
	local pane_id="${1:-}"
	[ -n "$pane_id" ] || return 0
	tmux send-keys -t "$pane_id" Enter 2>/dev/null || true
	mark_seen_pane "$pane_id"
	sleep 0.12
}

interrupt_pane() {
	local pane_id="${1:-}"
	[ -n "$pane_id" ] || return 0
	tmux send-keys -t "$pane_id" Escape 2>/dev/null || true
	sleep 0.12
}

kill_agent_session() {
	local pane_id="${1:-}"
	[ -n "$pane_id" ] || return 0
	local sess cur_sess other_sess
	sess="$(tmux display-message -p -t "$pane_id" '#{session_name}' 2>/dev/null || true)"
	[ -n "$sess" ] || return 0
	cur_sess="$(tmux display-message -p '#{session_name}' 2>/dev/null || true)"
	if [ "$sess" = "$cur_sess" ]; then
		other_sess="$(tmux list-sessions -F '#{session_name}' 2>/dev/null | grep -Fxv "$sess" | head -n 1 || true)"
		if [ -z "$other_sess" ]; then
			tmux display-message "tmux-agents: cannot kill the only active session '$sess' (use Ctrl-x to kill pane)" 2>/dev/null || true
			return 0
		fi
		tmux switch-client -t "=$other_sess" 2>/dev/null || true
	fi
	tmux kill-session -t "=$sess" 2>/dev/null || true
}

# Detect running agents per tty in a single `ps` invocation.
# Outputs: "<short_tty>\t<agent>"
scan_tty_agents() {
	ps -eo tty=,stat=,comm=,args= 2>/dev/null | awk '
		function basename(p,    n, a) {
			n = split(p, a, "/")
			return a[n]
		}
		function is_known(name) {
			return (name == "agy" || name == "claude" || name == "codex" || name == "opencode")
		}
		function match_row(comm,    i, tok, b) {
			if (is_known(comm)) return comm
			b = basename($4)
			sub(/\.js$/, "", b)
			if (is_known(b)) return b
			if (comm == "node" || comm == "bun" || comm == "MainThread" || comm ~ /^[0-9]+\.[0-9]+\.[0-9]+/) {
				for (i = 4; i <= NF; i++) {
					tok = $i
					if (tok ~ /^-/) continue
					b = basename(tok)
					sub(/\.js$/, "", b)
					if (is_known(b)) return b
				}
			}
			return ""
		}
		function prio(ag) {
			if (ag == "agy") return 1
			if (ag == "claude") return 2
			if (ag == "codex") return 3
			if (ag == "opencode") return 4
			return 9
		}
		{
			tty = $1
			stat = $2
			comm = $3
			if (tty == "?" || tty == "") next
			ag = match_row(comm)
			if (ag == "") next
			is_fg = (index(stat, "+") > 0) ? 1 : 0
			p = prio(ag)
			if (!(tty in best) || (is_fg > best_fg[tty]) || (is_fg == best_fg[tty] && p < best_prio[tty])) {
				best[tty] = ag
				best_fg[tty] = is_fg
				best_prio[tty] = p
			}
		}
		END {
			for (tty in best) {
				printf "%s\t%s\n", tty, best[tty]
			}
		}
	'
}

# Inspect visible screen of an agent pane in a single capture-pane + awk pass.
# Prints "<live_state>\t<model>" where live_state is blocked|working|waiting|unknown.
inspect_agent_pane() {
	local pane_id="$1"
	local agent="$2"

	tmux capture-pane -p -t "$pane_id" -S -28 2>/dev/null | awk -v agent="$agent" '
		NF { lines[++n] = $0 }
		END {
			if (n == 0) {
				printf "unknown\t\n"
				exit
			}
			s12 = (n > 12 ? n - 11 : 1)
			s6  = (n > 6  ? n - 5  : s12)
			s3  = (n > 3  ? n - 2  : s12)

			bottom6 = ""
			for (i = s6; i <= n; i++) bottom6 = bottom6 lines[i] "\n"
			footer = ""
			for (i = s3; i <= n; i++) footer = footer lines[i] "\n"

			spin = "(⠋|⠙|⠹|⠸|⠼|⠴|⠦|⠧|⠇|⠏)"
			live = "waiting"
			model = ""

			if (agent == "agy") {
				for (i = s3; i <= n; i++) {
					line = lines[i]
					if (line ~ /esc to cancel|\? for shortcuts|·[[:space:]]+\/tasks|subagent\(s\)/) {
						sub(/^[[:space:]]*(esc to cancel|\? for shortcuts)[[:space:]]+/, "", line)
						sub(/^[[:space:]]+/, "", line)
						sub(/[[:space:]]+·[[:space:]]+\/tasks[[:space:]]*$/, "", line)
						sub(/[[:space:]]+$/, "", line)
						if (line != "" && length(line) <= 48 && line !~ /^[─━]+$/) model = line
					}
				}
				if (bottom6 ~ (spin "|timer running|[1-9][0-9]* subagent\\(s\\)|[1-9][0-9]* task\\(s\\)")) {
					live = "working"
				} else if (bottom6 ~ /Allow once|Always allow|Yes, allow|Select an option|Enter to submit|↑\/↓ to navigate|Proceed\?|❯[[:space:]]+[0-9]+\./) {
					live = "blocked"
				} else if (footer ~ /esc to cancel/) {
					live = "working"
				}
			} else if (agent == "claude") {
				if (bottom6 ~ ("…[[:space:]]*\\([0-9]|" spin)) {
					live = "working"
				} else if (bottom6 ~ /❯[[:space:]]+[0-9]+\.|Do you want to proceed|Allow once|Allow for this session|Yes, allow/) {
					live = "blocked"
				} else if (bottom6 ~ /esc to interrupt/) {
					live = "working"
				}
			} else if (agent == "codex") {
				if (bottom6 ~ ("Working[[:space:]]*\\(|" spin)) {
					live = "working"
				} else if (bottom6 ~ /›[[:space:]]+1\.|❯[[:space:]]+1\.|Yes, proceed|Would you like to run|Press enter to confirm|Approve/) {
					live = "blocked"
				} else if (bottom6 ~ /esc to interrupt/) {
					live = "working"
				}
			} else if (agent == "opencode") {
				if (bottom6 ~ /Allow once|Always allow|Permission required/) {
					live = "blocked"
				} else if (bottom6 ~ ("esc to interrupt|" spin)) {
					live = "working"
				}
			} else {
				live = "unknown"
			}

			printf "%s\t%s\n", live, model
		}
	'
}

# Animated 9-char state badge for a given frame tick (0..N).
# - working: 10-frame Braille orbit spinner (⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
# - blocked: pulsing alert icon & color (crimson ▲ ↔ amber ◈)
# - done:    gentle completion beacon (blue ● ↔ cyan ◉)
# - idle:    calm static dim ring (◌)
badge_for_state() {
	local state="$1"
	local tick="${2:-0}"
	case "$state" in
		blocked)
			if [ $(( (tick / 2) % 2 )) -eq 0 ]; then
				printf '\033[1;31m▲ blocked\033[0m'
			else
				printf '\033[1;33m◈ blocked\033[0m'
			fi
			;;
		done)
			if [ $(( (tick / 3) % 2 )) -eq 0 ]; then
				printf '\033[1;34m● done   \033[0m'
			else
				printf '\033[1;36m◉ done   \033[0m'
			fi
			;;
		working)
			local frames=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
			local g="${frames[$((tick % 10))]}"
			printf '\033[1;33m%s working\033[0m' "$g"
			;;
		idle)
			printf '\033[2m◌ idle   \033[0m'
			;;
		*)
			printf '\033[2m· pane   \033[0m'
			;;
	esac
}

state_priority() {
	case "$1" in
		blocked) printf '0' ;;
		done)    printf '1' ;;
		working) printf '2' ;;
		idle)    printf '3' ;;
		*)       printf '4' ;;
	esac
}

prune_stale_state_files() {
	local live_keys="$1"
	[ -d "$STATE_DIR" ] || return 0
	local f base key
	for f in "$STATE_DIR"/*.state; do
		[ -e "$f" ] || break
		base="${f##*/}"
		key="${base%.state}"
		case " $live_keys " in
			*" $key "*) ;;
			*) rm -f "$f" ;;
		esac
	done
}

# Render sorted raw cache rows with animated badges for frame `tick`.
# Input format per line:
#   1:prio  2:rev_ts  3:pane_id  4:loc_col  5:agent_pad  6:age_pad  7:label_name  8:state  9:target  10:spath  11:model
render_cached_rows() {
	local cache_file="$1"
	local tick="${2:-0}"
	[ -s "$cache_file" ] || return 0

	local b_blocked b_done b_working b_idle b_pane
	local frames=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
	if [ $(( (tick / 2) % 2 )) -eq 0 ]; then
		b_blocked=$'\033[1;31m▲ blocked\033[0m'
	else
		b_blocked=$'\033[1;33m◈ blocked\033[0m'
	fi
	if [ $(( (tick / 3) % 2 )) -eq 0 ]; then
		b_done=$'\033[1;34m● done   \033[0m'
	else
		b_done=$'\033[1;36m◉ done   \033[0m'
	fi
	printf -v b_working '\033[1;33m%s working\033[0m' "${frames[$((tick % 10))]}"
	b_idle=$'\033[2m◌ idle   \033[0m'
	b_pane=$'\033[2m· pane   \033[0m'

	awk -F '\t' \
		-v bb="$b_blocked" \
		-v bd="$b_done" \
		-v bw="$b_working" \
		-v bi="$b_idle" \
		-v bp="$b_pane" '
		{
			pane_id = $3
			loc_col = $4
			ag_pad  = $5
			age_pad = $6
			label   = $7
			state   = $8
			target  = $9
			spath   = $10
			model   = $11

			badge = bp
			if (state == "blocked") badge = bb
			else if (state == "done") badge = bd
			else if (state == "working") badge = bw
			else if (state == "idle") badge = bi

			display = sprintf("%s  %s  \033[2m%s  %s\033[0m", badge, loc_col, ag_pad, age_pad)
			printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", pane_id, display, label, state, target, spath, model
		}
	' "$cache_file"
}

# List entries for fzf.
# Args: <mode: agents|all> <src_pane> <left_text_w> <tick> <use_cache> <rows_cache_file>
list_entries() {
	local mode="${1:-agents}"
	local src_pane="${2:-}"
	local left_text_w="${3:-42}"
	local tick="${4:-0}"
	local use_cache="${5:-0}"
	local rows_cache="${6:-}"

	if [ "$use_cache" = "1" ] && [ -n "$rows_cache" ] && [ -s "$rows_cache" ]; then
		render_cached_rows "$rows_cache" "$tick"
		return 0
	fi

	local now home="${HOME%/}"
	printf -v now '%(%s)T' -1

	# Fixed columns: badge(9) + gap(2) + loc(loc_w) + gap(2) + agent(7) + gap(2) + age(3) = loc_w + 25
	local loc_w=$(( left_text_w - 25 ))
	[ "$loc_w" -lt 14 ] && loc_w=14
	[ "$loc_w" -gt 26 ] && loc_w=26
	local sess_max=$(( loc_w - 3 ))

	declare -A tty_agent=()
	local stty sag
	while IFS=$'\t' read -r stty sag; do
		[ -n "$stty" ] && tty_agent["$stty"]="$sag"
	done < <(scan_tty_agents)

	local live_keys=""
	local rows=""
	local pane_id sess win_idx win_name pane_idx pane_tty pane_cmd pane_path win_act pane_act sess_att pane_act_ts

	while IFS=$'\t' read -r pane_id sess win_idx win_name pane_idx pane_tty pane_cmd pane_path win_act pane_act sess_att pane_act_ts; do
		[ -n "$pane_id" ] || continue
		local pkey="${pane_id#%}"
		live_keys+=" $pkey"

		local short_tty="${pane_tty#/dev/}"
		local agent="${tty_agent[$short_tty]:-}"
		if [ -z "$agent" ]; then
			case "$pane_cmd" in
				agy | claude | codex | opencode) agent="$pane_cmd" ;;
			esac
		fi

		if [ "$mode" = "agents" ] && [ -z "$agent" ]; then
			continue
		fi

		local state="pane"
		local model=""
		local ts="${pane_act_ts:-0}"
		local label_name="$pane_cmd"
		local is_current=0
		if [ "$pane_id" = "$src_pane" ] || { [ "${sess_att:-0}" = "1" ] && [ "${win_act:-0}" = "1" ] && [ "${pane_act:-0}" = "1" ]; }; then
			is_current=1
		fi

		if [ -n "$agent" ]; then
			label_name="$agent"
			local cache_file="${STATE_DIR}/${pkey}.state"
			local c_state="" c_agent="" c_ts="" c_model=""
			if [ -f "$cache_file" ]; then
				IFS=$'\t' read -r c_state c_agent c_ts c_model <"$cache_file" 2>/dev/null || true
				if [ "$c_agent" != "$agent" ]; then
					c_state=""; c_ts=""; c_model=""
				fi
			fi

			local live_state="" live_model=""
			IFS=$'\t' read -r live_state live_model < <(inspect_agent_pane "$pane_id" "$agent")
			model="${live_model:-$c_model}"
			[ -n "$c_ts" ] && ts="$c_ts"

			case "$live_state" in
				blocked)
					state="blocked"
					if [ "$c_state" != "blocked" ]; then
						ts="$now"
						write_state_atomic "$pane_id" "blocked" "$agent" "$ts" "$model"
					fi
					;;
				working)
					state="working"
					if [ "$c_state" != "working" ]; then
						ts="$now"
						write_state_atomic "$pane_id" "working" "$agent" "$ts" "$model"
					fi
					;;
				waiting)
					if [ "$c_state" = "done" ] || [ "$c_state" = "working" ]; then
						if [ "$is_current" -eq 1 ]; then
							state="idle"
							write_state_atomic "$pane_id" "idle" "$agent" "${ts:-$now}" "$model"
						else
							state="done"
							if [ "$c_state" = "working" ]; then
								ts="$now"
								write_state_atomic "$pane_id" "done" "$agent" "$ts" "$model"
							fi
						fi
					else
						state="idle"
					fi
					;;
				*)
					state="${c_state:-idle}"
					;;
			esac
		fi

		local prio age_str diff sess_t loc_raw loc_disp loc_pad loc_col ag_t ag_pad age_pad spath target row_line
		case "$state" in
			blocked) prio=0 ;;
			done)    prio=1 ;;
			working) prio=2 ;;
			idle)    prio=3 ;;
			*)       prio=4 ;;
		esac
		if [[ "$ts" =~ ^[0-9]+$ ]] && [ "$ts" -gt 0 ]; then
			diff=$((now - ts))
			[ "$diff" -lt 0 ] && diff=0
			if [ "$diff" -lt 15 ]; then
				age_str='now'
			elif [ "$diff" -lt 60 ]; then
				age_str="${diff}s"
			elif [ "$diff" -lt 3600 ]; then
				age_str="$((diff / 60))m"
			elif [ "$diff" -lt 86400 ]; then
				age_str="$((diff / 3600))h"
			else
				age_str="$((diff / 86400))d"
			fi
		else
			age_str=''
		fi

		if [ "${#sess}" -gt "$sess_max" ]; then
			sess_t="${sess:0:$((sess_max - 2))}.."
		else
			sess_t="$sess"
		fi
		loc_raw="${sess_t}:${win_idx}"
		if [ "${#loc_raw}" -gt "$loc_w" ]; then
			loc_disp="${loc_raw:0:$((loc_w - 2))}.."
		else
			loc_disp="$loc_raw"
		fi
		printf -v loc_pad "%-${loc_w}s" "$loc_disp"
		if [ "$pane_id" = "$src_pane" ]; then
			loc_col=$'\033[1;36m'"${loc_pad}"$'\033[0m'
		else
			loc_col="$loc_pad"
		fi

		if [ "${#label_name}" -gt 7 ]; then
			ag_t="${label_name:0:5}.."
		else
			ag_t="$label_name"
		fi
		printf -v ag_pad '%-7s' "$ag_t"
		printf -v age_pad '%3s' "$age_str"

		if [ "$pane_path" = "$home" ]; then
			spath='~'
		elif [ "${pane_path#"$home/"}" != "$pane_path" ]; then
			spath="~/${pane_path#"$home/"}"
		else
			spath="$pane_path"
		fi
		target="${sess}:${win_idx}.${pane_idx}"

		printf -v row_line '%s\t%012d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
			"$prio" "$((999999999999 - ${ts:-0}))" "$pane_id" "$loc_col" "$ag_pad" "$age_pad" "$label_name" "$state" "$target" "$spath" "$model"
		rows+="${row_line}"$'\n'
	done < <(
		tmux list-panes -a -F $'#{pane_id}\t#{session_name}\t#{window_index}\t#{window_name}\t#{pane_index}\t#{pane_tty}\t#{pane_current_command}\t#{pane_current_path}\t#{window_active}\t#{pane_active}\t#{session_attached}\t#{window_activity}' 2>/dev/null || true
	)

	prune_stale_state_files "$live_keys"

	if [ -z "$rows" ]; then
		[ -n "$rows_cache" ] && rm -f "$rows_cache"
		return 0
	fi

	local sorted_raw
	sorted_raw="$(printf '%s' "$rows" | LC_ALL=C sort -t $'\t' -k1,1n -k2,2n -k9,9)"

	if [ -n "$rows_cache" ]; then
		local tmp_c="${rows_cache}.tmp.$$"
		printf '%s\n' "$sorted_raw" >"$tmp_c"
		mv -f "$tmp_c" "$rows_cache"
		render_cached_rows "$rows_cache" "$tick"
	else
		local tmp_c
		tmp_c="$(mktemp "${TMPDIR:-/tmp}/tmux-agents-rows.XXXXXX")"
		printf '%s\n' "$sorted_raw" >"$tmp_c"
		render_cached_rows "$tmp_c" "$tick"
		rm -f "$tmp_c"
	fi
}

# Fast local-only badge for agy panes in sticky line 2 (~15ms, never calls agy).
# Prints compact info like "🐝 2/3 · Q:20%" if available.
agy_line2_badge() {
	local spath="${1:-}"
	command -v python3 >/dev/null 2>&1 || return 0
	python3 - "$spath" "$QUOTA_CACHE" 2>/dev/null <<'PY' || true
import json, os, sys

spath = sys.argv[1] if len(sys.argv) > 1 else ""
quota_path = sys.argv[2] if len(sys.argv) > 2 else ""
parts = []

# 1. Active swarm working/alive count for this pane's path
try:
    if spath:
        expanded = os.path.expanduser(spath)
        real_target = os.path.realpath(expanded)
        lc_path = os.path.expanduser("~/.gemini/antigravity-cli/cache/last_conversations.json")
        conv_id = None
        if os.path.isfile(lc_path):
            with open(lc_path, "r", encoding="utf-8") as f:
                lc = json.load(f)
            if expanded in lc:
                conv_id = lc[expanded]
            else:
                for k, v in lc.items():
                    if os.path.realpath(os.path.expanduser(k)) == real_target:
                        conv_id = v
                        break
        if conv_id:
            mpath = os.path.expanduser(f"~/.gemini/antigravity-cli/brain/{conv_id}/.system_generated/swarm/members.json")
            if os.path.isfile(mpath):
                with open(mpath, "r", encoding="utf-8") as f:
                    mdata = json.load(f)
                members = mdata.get("members") or {}
                alive = 0
                working = 0
                for m in members.values():
                    if m.get("killed") or m.get("phase") == "KILLED":
                        continue
                    alive += 1
                    cid = m.get("conversation_id", "")
                    tpath = os.path.expanduser(f"~/.gemini/antigravity-cli/brain/{cid}/.system_generated/logs/transcript.jsonl")
                    is_wait = False
                    if cid and os.path.isfile(tpath):
                        try:
                            with open(tpath, "rb") as tf:
                                tf.seek(0, os.SEEK_END)
                                sz = tf.tell()
                                tf.seek(max(0, sz - 16384))
                                tail = tf.read().decode("utf-8", errors="ignore").splitlines()
                            objs = []
                            for ln in tail[-6:]:
                                ln = ln.strip()
                                if ln.startswith("{"):
                                    try:
                                        objs.append(json.loads(ln))
                                    except Exception:
                                        pass
                            if objs:
                                last = objs[-1]
                                if last.get("type") == "PLANNER_RESPONSE" and last.get("status") == "DONE" and not last.get("tool_calls"):
                                    is_wait = True
                                elif last.get("type") == "GENERIC" and last.get("status") == "DONE":
                                    if "Waiting for a message" in (last.get("content") or ""):
                                        is_wait = True
                                    elif len(objs) >= 2 and objs[-2].get("type") == "PLANNER_RESPONSE":
                                        tcs = objs[-2].get("tool_calls") or []
                                        if any(tc.get("name") == "swarm_wait" for tc in tcs):
                                            is_wait = True
                        except Exception:
                            is_wait = (m.get("wake_mode") != "working")
                    else:
                        is_wait = (m.get("wake_mode") != "working")
                    if not is_wait:
                        working += 1
                if alive > 0:
                    parts.append(f"swarm {working}/{alive}")
except Exception:
    pass

# 2. Lowest cached 5h quota % (excluding disabled buckets)
try:
    if quota_path and os.path.isfile(quota_path):
        with open(quota_path, "r", encoding="utf-8") as f:
            qdata = json.load(f)
        groups = ((qdata.get("command") or {}).get("data") or {}).get("groups") or []
        pcts = []
        for g in groups:
            for b in g.get("buckets") or []:
                if b.get("disabled"):
                    continue
                if b.get("window") == "5h" and isinstance(b.get("remaining_fraction"), (int, float)):
                    pcts.append(int(round(b["remaining_fraction"] * 100)))
        if pcts:
            parts.append(f"Q:{min(pcts)}%")
except Exception:
    pass

if parts:
    print(" · ".join(parts))
PY
}

# Renders 2 sticky metadata lines (pinned via fzf `--preview-window=~2,follow`)
# followed by the full 120-line ANSI scrollback of the target pane.
preview_pane() {
	local pane_id="${1:-}"
	local label="${2:-}"
	local state="${3:-}"
	local target="${4:-}"
	local spath="${5:-}"
	local model="${6:-}"

	[ -n "$pane_id" ] || exit 0

	local prev_cols="${FZF_PREVIEW_COLUMNS:-76}"
	local rule_max=$(( prev_cols > 2 ? prev_cols - 1 : 40 ))
	tmux capture-pane -e -p -t "$pane_id" -S -120 2>/dev/null | awk -v rmax="$rule_max" '
		BEGIN {
			rule = ""
			for (i = 0; i < rmax; i++) rule = rule "─"
		}
		{
			plain = $0
			gsub(/\033\[[0-9;?]*[ -\/]*[@-~]/, "", plain)
			if (plain ~ /^[[:space:]]*[─━═-]{15,}[[:space:]]*$/) {
				lines[++n] = "\033[2m" rule "\033[0m"
			} else {
				lines[++n] = $0
			}
			if (plain ~ /[^[:space:]]/) last = n
		}
		END {
			for (i = 1; i <= last; i++) print lines[i]
		}
	'

	# agy panes: append compact swarm roster at the bottom (visible with follow).
	if [ "$label" = "agy" ]; then
		ROSTER_COMPACT=1 preview_roster "$spath"
	fi
}

# Render agy Swarm Roster + recent board messages (exact 2-line sticky header + body).
# Reads local JSON only (~20ms, zero network).
preview_roster() {
	local spath="${1:-}"
	local cols="${FZF_PREVIEW_COLUMNS:-76}"
	if ! command -v python3 >/dev/null 2>&1; then
		printf '\033[1;36mSwarm Roster\033[0m\n\033[2mThiếu python3 để đọc dữ liệu swarm\033[0m\n'
		return 0
	fi

	python3 - "$spath" "$cols" <<'PY'
import glob, json, os, sys, time
from datetime import datetime

SPIN = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"
spin_ch = SPIN[int(time.time() / 0.18) % len(SPIN)]

spath = sys.argv[1] if len(sys.argv) > 1 else ""
try:
    cols = max(40, int(sys.argv[2]))
except Exception:
    cols = 76
max_w = max(36, cols - 2)

def trunc(s, n):
    s = (s or "").replace("\r", " ").replace("\n", " ").strip()
    if len(s) <= n:
        return s
    return (s[: max(1, n - 2)] + "..") if n > 2 else s[:n]

def short_model(m):
    if not m:
        return "—"
    m = m.replace("gemini-", "g-").replace("-medium", "-med").replace("-high", "-hi").replace("-low", "-lo")
    return m

def detect_state(member):
    if member.get("killed") or member.get("phase") == "KILLED":
        return "killed"
    cid = member.get("conversation_id", "")
    tpath = os.path.expanduser(f"~/.gemini/antigravity-cli/brain/{cid}/.system_generated/logs/transcript.jsonl")
    if cid and os.path.isfile(tpath):
        try:
            with open(tpath, "rb") as f:
                f.seek(0, os.SEEK_END)
                sz = f.tell()
                f.seek(max(0, sz - 16384))
                tail = f.read().decode("utf-8", errors="ignore").splitlines()
            objs = []
            for ln in tail[-8:]:
                ln = ln.strip()
                if ln.startswith("{"):
                    try:
                        objs.append(json.loads(ln))
                    except Exception:
                        pass
            if objs:
                last = objs[-1]
                if last.get("type") == "PLANNER_RESPONSE" and last.get("status") == "DONE" and not last.get("tool_calls"):
                    return "waiting"
                if last.get("type") == "GENERIC" and last.get("status") == "DONE":
                    if "Waiting for a message" in (last.get("content") or ""):
                        return "waiting"
                    if len(objs) >= 2 and objs[-2].get("type") == "PLANNER_RESPONSE":
                        tcs = objs[-2].get("tool_calls") or []
                        if any(tc.get("name") == "swarm_wait" for tc in tcs):
                            return "waiting"
                return "working"
        except Exception:
            pass
    return "working" if member.get("wake_mode") == "working" else "waiting"

def load_swarm(conv_id):
    sdir = os.path.expanduser(f"~/.gemini/antigravity-cli/brain/{conv_id}/.system_generated/swarm")
    mpath = os.path.join(sdir, "members.json")
    if not os.path.isfile(mpath):
        return None
    try:
        with open(mpath, "r", encoding="utf-8") as f:
            mdata = json.load(f)
    except Exception:
        return None
    plan = {}
    ppath = os.path.join(sdir, "plan.json")
    if os.path.isfile(ppath):
        try:
            with open(ppath, "r", encoding="utf-8") as f:
                plan = json.load(f)
        except Exception:
            plan = {}
    board = []
    head_seq = 0
    bpath = os.path.join(sdir, "board.jsonl")
    if os.path.isfile(bpath):
        try:
            with open(bpath, "r", encoding="utf-8", errors="ignore") as f:
                for ln in f:
                    ln = ln.strip()
                    if not ln:
                        continue
                    try:
                        obj = json.loads(ln)
                        board.append(obj)
                        seq = obj.get("seq", 0)
                        if isinstance(seq, int) and seq > head_seq:
                            head_seq = seq
                    except Exception:
                        pass
        except Exception:
            pass
    mtime = os.path.getmtime(mpath)
    members_raw = mdata.get("members") or {}
    members = []
    for name, m in members_raw.items():
        st = detect_state(m)
        last_read = m.get("last_read_seq", 0) or 0
        unread = max(0, head_seq - last_read) if st != "killed" else 0
        members.append({
            "name": name,
            "role": m.get("role", "worker"),
            "model": m.get("applied_model") or m.get("model") or m.get("desired_model") or "",
            "state": st,
            "unread": unread,
        })
    state_ord = {"working": 0, "waiting": 1, "killed": 2}
    role_ord = {"coordinator": 0, "worker": 1}
    members.sort(key=lambda x: (state_ord.get(x["state"], 9), role_ord.get(x["role"], 9), x["name"]))
    return {
        "conv_id": conv_id,
        "title": mdata.get("title") or conv_id[:8],
        "plan": plan,
        "members": members,
        "board": board,
        "head_seq": head_seq,
        "mtime": mtime,
    }

# Match pane path -> conversation_id
matched_conv = None
if spath:
    expanded = os.path.expanduser(spath)
    real_target = os.path.realpath(expanded)
    lc_path = os.path.expanduser("~/.gemini/antigravity-cli/cache/last_conversations.json")
    if os.path.isfile(lc_path):
        try:
            with open(lc_path, "r", encoding="utf-8") as f:
                lc = json.load(f)
            if expanded in lc:
                matched_conv = lc[expanded]
            else:
                for k, v in lc.items():
                    if os.path.realpath(os.path.expanduser(k)) == real_target:
                        matched_conv = v
                        break
        except Exception:
            pass

# Discover all swarms sorted by mtime desc
swarm_files = sorted(
    glob.glob(os.path.expanduser("~/.gemini/antigravity-cli/brain/*/.system_generated/swarm/members.json")),
    key=lambda p: os.path.getmtime(p) if os.path.exists(p) else 0,
    reverse=True,
)
all_conv_ids = []
for sf in swarm_files:
    parts = sf.split(os.sep)
    if "brain" in parts:
        idx = parts.index("brain")
        if idx + 1 < len(parts):
            all_conv_ids.append(parts[idx + 1])

primary = load_swarm(matched_conv) if matched_conv else None
is_fallback = False

if os.environ.get("ROSTER_COMPACT") == "1":
    rule_c = "\033[2m" + ("─" * max_w) + "\033[0m"
    print()
    print(rule_c)
    if primary is None:
        print("\033[1;36mSwarm\033[0m \033[2m· no swarm for this pane · [s] view all\033[0m")
        sys.exit(0)
    alive_c = [m for m in primary["members"] if m["state"] != "killed"]
    work_c = [m for m in alive_c if m["state"] == "working"]
    stats_c = f"{len(work_c)}/{len(alive_c)} working · #{primary['head_seq']}"
    print(f"\033[1;36mSwarm\033[0m \033[1m{trunc(primary['title'], max(10, max_w - len(stats_c) - 9))}\033[0m \033[2m· {stats_c}\033[0m")
    name_w = min(15, max(8, max((len(m["name"]) for m in alive_c), default=8)))
    model_w = max(8, max_w - (9 + 2 + name_w + 2 + 6 + 2))
    for m in alive_c:
        st = m["state"]
        st_fmt = f"\033[1;33m{spin_ch} working\033[0m" if st == "working" else "\033[36m◌ waiting\033[0m"
        ur = f"+{m['unread']}" if m["unread"] > 0 else ""
        print(f"{st_fmt}  \033[1m{trunc(m['name'], name_w):<{name_w}}\033[0m  \033[2m{trunc(short_model(m['model']), model_w):<{model_w}}\033[0m  \033[33m{ur:>6}\033[0m")
    for msg in primary["board"][-3:]:
        txt = (msg.get("text") or "").strip()
        first = " ".join(txt.splitlines()[0].split()) if txt else ""
        pre = f"#{msg.get('seq', '?')} {msg.get('agent', '?')}: "
        print(f"\033[2m{pre}{trunc(first, max(10, max_w - len(pre)))}\033[0m")
    sys.exit(0)

if primary is None and all_conv_ids:
    primary = load_swarm(all_conv_ids[0])
    is_fallback = True

if primary is None:
    print(f"\033[1;36mSwarm Roster\033[0m  \033[2m· [s] back\033[0m")
    print(f"\033[2m{trunc(spath or '—', max_w)}\033[0m")
    print()
    print("\033[2mKhông có swarm nào đang hoạt động.\033[0m")
    sys.exit(0)

alive = [m for m in primary["members"] if m["state"] != "killed"]
working = [m for m in alive if m["state"] == "working"]
rule = "\033[2m" + ("─" * max_w) + "\033[0m"

# Exact 2-line sticky header (~2)
tag = "latest" if is_fallback else "this pane"
title_budget = max(10, max_w - (6 + len(tag) + 15))
hdr_title = trunc(primary["title"], title_budget)
print(f"\033[1;36mSwarm\033[0m \033[1m{hdr_title}\033[0m \033[2m({tag}) · [s] back\033[0m")

goal = (primary["plan"].get("goal") or {})
goal_line = goal.get("line") or goal.get("title") or spath or primary["conv_id"][:8]
stats = f"{len(working)}/{len(alive)} working · #{primary['head_seq']}"
line2 = trunc(f"{stats}  ·  {goal_line}", max_w)
print(f"\033[2m{line2}\033[0m")

if is_fallback and spath:
    notice_path = trunc(spath, max(8, max_w - 53))
    notice = trunc(f"Pane ({notice_path}) không có swarm — hiển thị swarm mới nhất.", max_w - 2)
    print(f"\033[33m!\033[0m \033[2m{notice}\033[0m")

print(rule)
if goal.get("title"):
    print(f"\033[1mGoal:\033[0m {trunc(goal.get('title'), max_w - 6)}")
    if goal.get("line") and goal.get("line") != goal.get("title"):
        print(f"      \033[2m{trunc(goal.get('line'), max_w - 6)}\033[0m")
    print()

# Member table
# Columns: STATE(9) NAME(14) ROLE(5) MODEL(flex) UNREAD(5)
name_w = min(15, max(10, max(len(m["name"]) for m in primary["members"]) if primary["members"] else 10))
model_w = max(10, max_w - (9 + 2 + name_w + 2 + 5 + 2 + 6 + 2))
print(f"\033[2m{'STATE':<9}  {'NAME':<{name_w}}  {'ROLE':<5}  {'MODEL':<{model_w}}  {'UNREAD':>6}\033[0m")

for m in primary["members"]:
    st = m["state"]
    if st == "working":
        st_fmt = f"\033[1;33m{spin_ch} working\033[0m"
    elif st == "waiting":
        st_fmt = "\033[36m◌ waiting\033[0m"
    else:
        st_fmt = "\033[2;31m✕ killed \033[0m"
    nm = trunc(m["name"], name_w)
    rl = "coord" if m["role"] == "coordinator" else "work "
    md = trunc(short_model(m["model"]), model_w)
    ur = f"+{m['unread']}" if m["unread"] > 0 else "0"
    if st == "killed":
        print(f"{st_fmt}  \033[2m{nm:<{name_w}}  {rl:<5}  {md:<{model_w}}  {'—':>6}\033[0m")
    else:
        ur_fmt = f"\033[1;33m{ur:>6}\033[0m" if m["unread"] > 0 else f"\033[2m{ur:>6}\033[0m"
        print(f"{st_fmt}  \033[1m{nm:<{name_w}}\033[0m  \033[2m{rl:<5}  {md:<{model_w}}\033[0m  {ur_fmt}")

# Recent board messages
board = primary["board"]
print()
print(f"\033[1mBoard\033[0m \033[2m({len(board)} tin nhắn, mới nhất bên dưới)\033[0m")
print(rule)
if not board:
    print("\033[2mChưa có tin nhắn nào trên board.\033[0m")
else:
    for msg in board[-10:]:
        seq = msg.get("seq", "?")
        ag = msg.get("agent", "?")
        tm = (msg.get("time") or "")
        hhmm = tm[11:16] if len(tm) >= 16 else ""
        txt = (msg.get("text") or "").replace("\r", " ").strip()
        first_line = " ".join(txt.splitlines()[0].split()) if txt else ""
        prefix = f"#{seq} {ag}" + (f" ({hhmm})" if hhmm else "") + ": "
        body_budget = max(12, max_w - len(prefix))
        print(f"\033[36m#{seq}\033[0m \033[1m{ag}\033[0m\033[2m{(' ' + hhmm) if hhmm else ''}\033[0m: {trunc(first_line, body_budget)}")

# Other active swarms summary
others = [cid for cid in all_conv_ids if cid != primary["conv_id"]][:4]
if others:
    print()
    print(f"\033[1mSwarm khác\033[0m")
    print(rule)
    for cid in others:
        sw = load_swarm(cid)
        if not sw:
            continue
        o_alive = [m for m in sw["members"] if m["state"] != "killed"]
        o_work = [m for m in o_alive if m["state"] == "working"]
        ts_str = datetime.fromtimestamp(sw["mtime"]).strftime("%m-%d %H:%M")
        suffix = f"({len(o_work)}/{len(o_alive)} working · #{sw['head_seq']})"
        otitle = trunc(sw["title"], max(8, max_w - len(ts_str) - len(suffix) - 4))
        print(f"\033[2m{ts_str}\033[0m  {otitle}  \033[2m{suffix}\033[0m")
PY
}

# Detached background worker invoked via setsid (--refresh-quota-worker) so closing the popup
# never sends SIGHUP/SIGTERM into the refresh process group.
quota_refresh_worker() {
	local want_agy="${1:-0}"
	local want_codex="${2:-0}"
	local want_claude="${3:-0}"
	local codex_bin="${4:-}"
	local sock_file="${5:-}"
	local scope_changed="${6:-0}"
	local cur_scope_val="${7:-}"
	local cur_scope_mt="${8:-0}"
	local latest_auth_mt="${9:-0}"
	local cur_scope_sig="${10:-}"
	local cur_codex_sig="${11:-}"
	local codex_changed="${12:-0}"

	umask 077
	trap '' HUP
	mkdir -p -m 700 "$CACHE_BASE"
	chmod 700 "$CACHE_BASE" 2>/dev/null || true
	if ! mkdir "$QUOTA_LOCK" 2>/dev/null; then
		exit 0
	fi

	local sub_pid="${BASHPID:-$$}"
	local q_tmp="${QUOTA_CACHE}.tmp.${sub_pid}"
	local c_tmp="${CREDITS_CACHE}.tmp.${sub_pid}"
	local q_log="${CACHE_BASE}/agy-q.log.tmp.${sub_pid}"
	local c_log="${CACHE_BASE}/agy-c.log.tmp.${sub_pid}"
	local cx_tmp="${CODEX_QUOTA_CACHE}.tmp.${sub_pid}"
	local cx_acct_raw="${CODEX_ACCOUNTS_CACHE}.raw.tmp.${sub_pid}"
	local cl_tmp="${CLAUDE_QUOTA_CACHE}.tmp.${sub_pid}"
	local e_tmp="${QUOTA_ERR}.tmp.${sub_pid}"
	local sig_tmp="${AGY_SCOPE_SIG}.tmp.${sub_pid}"
	local cxsig_tmp="${CODEX_AUTH_SIG}.tmp.${sub_pid}"

	_QW_TMP_FILES=( "$q_tmp" "$c_tmp" "$q_log" "$c_log" "$cx_tmp" "$cx_acct_raw" "$cl_tmp" "$e_tmp" "$sig_tmp" "$cxsig_tmp" )
	_cleanup_quota_worker() {
		rm -f "${_QW_TMP_FILES[@]}" 2>/dev/null || true
		rm -rf "$QUOTA_LOCK" 2>/dev/null || true
	}
	trap _cleanup_quota_worker EXIT INT TERM

	# Prune orphaned stale temp files (> 5 min old) and tighten legacy cache file permissions.
	find "$CACHE_BASE" -maxdepth 1 -type f -name '*.tmp.*' -mmin +5 -delete 2>/dev/null || true
	chmod 600 "$QUOTA_CACHE" "$CREDITS_CACHE" "$AGY_ACCOUNTS_CACHE" "$CODEX_QUOTA_CACHE" "$CODEX_ACCOUNTS_CACHE" "$CLAUDE_QUOTA_CACHE" "$QUOTA_ERR" "$AGY_SCOPE_SIG" "$CODEX_AUTH_SIG" 2>/dev/null || true

	notify_quota_ui() {
		[ -n "$sock_file" ] || return 0
		if [ -d "$sock_file" ]; then
			[ -p "$sock_file/quota.fifo" ] && printf 'refresh\n' 1<>"$sock_file/quota.fifo" 2>/dev/null || true
			[ -p "$sock_file/prev.fifo" ] && printf 'refresh\n' 1<>"$sock_file/prev.fifo" 2>/dev/null || true
		elif [ -S "$sock_file" ] && command -v curl >/dev/null 2>&1; then
			curl -fsS --max-time 1 --unix-socket "$sock_file" http://localhost -d 'refresh-preview' >/dev/null 2>&1 || true
		fi
	}

	# Step 1: Seed historical agy accounts from recent logs (~15ms, throttled to every 10m or on switch/cold start).
	if [ "$want_agy" -eq 1 ] && command -v python3 >/dev/null 2>&1; then
		local seed_changed=""
		seed_changed="$(python3 - "$AGY_ACCOUNTS_CACHE" "$scope_changed" "$sub_pid" <<'PY' 2>/dev/null || true
import glob, json, os, re, sys, time

acc_path, scope_changed_s, sub_pid = sys.argv[1], sys.argv[2], sys.argv[3]
scope_changed = (scope_changed_s == "1")
now = int(time.time())

ledger = {"version": 1, "active_email": "", "scope_id": "", "scope_mtime": 0, "scope_sig": "", "updated_at": 0, "seed_scanned_at": 0, "accounts": {}}
existed = os.path.isfile(acc_path)
if existed:
    try:
        loaded = json.load(open(acc_path, encoding="utf-8"))
        if isinstance(loaded, dict):
            ledger.update(loaded)
            if not isinstance(ledger.get("accounts"), dict):
                ledger["accounts"] = {}
    except Exception:
        existed = False

last_scan = ledger.get("seed_scanned_at") or 0
if existed and not scope_changed and (now - last_scan) < 600:
    sys.exit(0)

logs = sorted(
    glob.glob(os.path.expanduser("~/.gemini/antigravity-cli/log/cli-*.log")),
    key=lambda p: os.path.getmtime(p) if os.path.exists(p) else 0,
    reverse=True,
)[:200]
pat = re.compile(r'applyAuthResult:\s*email=([^\s,]+)(?:,\s*authMethod=([^\s,]+))?')
accounts = ledger["accounts"]
changed = (not existed)

for p in logs:
    try:
        st = os.stat(p)
        sz = st.st_size
        mt = int(st.st_mtime)
        with open(p, "rb") as f:
            head = f.read(32768)
            tail = b""
            if sz > 32768:
                f.seek(max(32768, sz - 32768))
                tail = f.read(32768)
        txt = (head + b"\n" + tail).decode("utf-8", errors="ignore")
        for m in pat.finditer(txt):
            em = m.group(1).strip()
            am = (m.group(2) or "").strip()
            if "@" not in em or len(em) > 128:
                continue
            cur = accounts.get(em)
            if cur is None:
                accounts[em] = {
                    "email": em,
                    "auth_method": am,
                    "last_seen_at": mt,
                    "updated_at": None,
                    "credits": None,
                    "upgrade_uri": None,
                    "groups": None,
                }
                changed = True
            else:
                if mt > (cur.get("last_seen_at") or 0):
                    cur["last_seen_at"] = mt
                    changed = True
                if am and not cur.get("auth_method"):
                    cur["auth_method"] = am
                    changed = True
    except Exception:
        pass

ledger["seed_scanned_at"] = now
tmp_p = f"{acc_path}.tmp.{sub_pid}"
try:
    fd = os.open(tmp_p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(ledger, fh)
    os.chmod(tmp_p, 0o600)
    os.replace(tmp_p, acc_path)
    if changed:
        print("1")
except Exception:
    try:
        os.unlink(tmp_p)
    except Exception:
        pass
PY
)"
		[ "$seed_changed" = "1" ] && notify_quota_ui
	fi

	local q_rc=0 c_rc=0 cx_rc=0 cl_rc=0 p_q="" p_c="" p_cx="" p_cl=""

	# Step 2: Parallel read-only live queries (zero auth mutation, zero log pollution).
	if [ "$want_agy" -eq 1 ]; then
		timeout 10 agy -p "/quota" --output-format json --log-file "$q_log" >"$q_tmp" 2>/dev/null &
		p_q=$!
		timeout 10 agy -p "/credits" --output-format json --log-file "$c_log" >"$c_tmp" 2>/dev/null &
		p_c=$!
	fi

	if [ "$want_codex" -eq 1 ] && [ -n "$codex_bin" ] && command -v python3 >/dev/null 2>&1; then
		python3 - "$codex_bin" "$cx_tmp" "$cx_acct_raw" <<'PY' 2>/dev/null &
import json, os, select, subprocess, sys, time
cbin, out_rl_path, out_acct_path = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    p = subprocess.Popen(
        [cbin, "app-server"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        bufsize=0,
    )
    for r in (
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"clientInfo": {"name": "tmux-agents", "version": "1.0"}}},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "account/read", "params": {}},
        {"jsonrpc": "2.0", "id": 3, "method": "account/rateLimits/read", "params": {}},
    ):
        p.stdin.write((json.dumps(r) + "\n").encode("utf-8"))
    p.stdin.flush()

    t0 = time.time()
    timeout_s = 8.0
    got = {}
    buf = b""
    fd_out = p.stdout.fileno()
    eof = False

    def _consume_lines(data_buf):
        while b"\n" in data_buf:
            raw_ln, data_buf = data_buf.split(b"\n", 1)
            ln = raw_ln.decode("utf-8", errors="ignore").strip()
            if not ln:
                continue
            try:
                obj = json.loads(ln)
                if isinstance(obj, dict) and obj.get("id") in (2, 3):
                    got[obj["id"]] = obj
            except Exception:
                pass
        return data_buf

    while time.time() - t0 < timeout_s and len(got) < 2 and not eof:
        buf = _consume_lines(buf)
        if len(got) >= 2:
            break
        rem = max(0.05, min(0.25, timeout_s - (time.time() - t0)))
        rd, _, _ = select.select([fd_out], [], [], rem)
        if rd:
            chunk = os.read(fd_out, 4096)
            if not chunk:
                eof = True
            else:
                buf += chunk
                buf = _consume_lines(buf)
    if buf.strip():
        _consume_lines(buf + b"\n")

    p.terminate()
    try:
        p.wait(timeout=1)
    except Exception:
        p.kill()

    rl_res = (got.get(3) or {}).get("result") or {}
    acct_res = (got.get(2) or {}).get("result") or {}
    rl = rl_res.get("rateLimits")
    if isinstance(rl, dict):
        clean_rl = {
            "ordinaryUsageAllowed": rl_res.get("ordinaryUsageAllowed"),
            "rateLimits": {
                "planType": rl.get("planType"),
                "primary": rl.get("primary"),
                "secondary": rl.get("secondary"),
                "rateLimitReachedType": rl.get("rateLimitReachedType"),
            },
        }
        fd = os.open(out_rl_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(clean_rl, f)

        acct = acct_res.get("account") if isinstance(acct_res.get("account"), dict) else {}
        payload = {
            "email": acct.get("email") or "",
            "type": acct.get("type") or "",
            "planType": acct.get("planType") or rl.get("planType") or "",
            "workspaceName": acct.get("workspaceName"),
            "ordinaryUsageAllowed": rl_res.get("ordinaryUsageAllowed"),
            "rateLimits": clean_rl["rateLimits"],
        }
        fd2 = os.open(out_acct_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd2, "w", encoding="utf-8") as f:
            json.dump(payload, f)
except Exception:
    pass
PY
		p_cx=$!
	fi

	if [ "$want_claude" -eq 1 ] && command -v python3 >/dev/null 2>&1; then
		python3 - "$cl_tmp" <<'PY' 2>/dev/null &
import json, os, sys, urllib.error, urllib.request
out_path = sys.argv[1]
home = os.path.expanduser("~")
settings_path = os.path.join(home, ".claude", "settings.json")
creds_path = os.path.join(home, ".claude", ".credentials.json")
stats_path = os.path.join(home, ".claude", "stats-cache.json")
res = {"source": "none", "status": "unavailable"}

env = {}
try:
    env = json.load(open(settings_path, encoding="utf-8")).get("env") or {}
except Exception:
    pass
base = (env.get("ANTHROPIC_BASE_URL") or "").rstrip("/")
tok = env.get("ANTHROPIC_AUTH_TOKEN") or env.get("ANTHROPIC_API_KEY") or ""

if tok and "openrouter.ai" in base:
    res["source"] = "openrouter"
    try:
        req = urllib.request.Request("https://openrouter.ai/api/v1/auth/key", headers={"Authorization": f"Bearer {tok}"})
        with urllib.request.urlopen(req, timeout=4) as resp:
            raw_d = (json.load(resp) or {}).get("data") or {}
            res["status"] = "ok"
            res["data"] = {
                "limit": raw_d.get("limit"),
                "limit_remaining": raw_d.get("limit_remaining"),
                "usage": raw_d.get("usage"),
            }
    except urllib.error.HTTPError as e:
        res["status"] = f"http_{e.code}"
    except Exception:
        res["status"] = "error"
elif os.path.isfile(creds_path):
    try:
        creds = json.load(open(creds_path, encoding="utf-8"))
        if "claudeAiOauth" in creds:
            res["source"] = "oauth"
            res["status"] = "oauth_present"
        else:
            res["source"] = "local"
            res["status"] = "no_oauth"
    except Exception:
        pass

if os.path.isfile(stats_path):
    try:
        st = json.load(open(stats_path, encoding="utf-8"))
        mu = st.get("modelUsage") or {}
        tot_in = sum((v or {}).get("inputTokens", 0) for v in mu.values())
        tot_out = sum((v or {}).get("outputTokens", 0) for v in mu.values())
        res["local_tokens"] = tot_in + tot_out
        res["last_date"] = st.get("lastComputedDate") or ""
    except Exception:
        pass

fd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(res, f)
PY
		p_cl=$!
	fi

	[ -n "$p_q" ] && { wait "$p_q" || q_rc=$?; }
	[ -n "$p_c" ] && { wait "$p_c" || c_rc=$?; }
	[ -n "$p_cx" ] && { wait "$p_cx" || cx_rc=$?; }
	[ -n "$p_cl" ] && { wait "$p_cl" || cl_rc=$?; }

	# Step 3: Atomically upsert agy ledger + legacy caches (strict 0600, non-secret metadata only).
	local c_ok=0
	if [ -n "$p_c" ] && [ "$c_rc" -eq 0 ] && [ -s "$c_tmp" ]; then
		local _ch_c=""
		IFS= read -r -n 1 _ch_c <"$c_tmp" 2>/dev/null || true
		if [ "$_ch_c" = "{" ]; then
			chmod 600 "$c_tmp" 2>/dev/null || true
			mv -f "$c_tmp" "$CREDITS_CACHE"
			c_ok=1
		else
			rm -f "$c_tmp"
		fi
	else
		rm -f "$c_tmp"
	fi

	if [ -n "$p_q" ]; then
		local _ch_q=""
		[ -s "$q_tmp" ] && IFS= read -r -n 1 _ch_q <"$q_tmp" 2>/dev/null || true
		if [ "$q_rc" -eq 0 ] && [ "$_ch_q" = "{" ]; then
			chmod 600 "$q_tmp" 2>/dev/null || true
			mv -f "$q_tmp" "$QUOTA_CACHE"
			rm -f "$QUOTA_ERR" "$e_tmp"

			if command -v python3 >/dev/null 2>&1; then
				python3 - "$AGY_ACCOUNTS_CACHE" "$QUOTA_CACHE" "$CREDITS_CACHE" "$c_ok" "$q_log" "$cur_scope_val" "$cur_scope_mt" "$latest_auth_mt" "$cur_scope_sig" "$sub_pid" <<'PY' 2>/dev/null || true
import json, os, re, sys, time

acc_path, q_path, c_path, c_ok_s, q_log_path, scope_id, scope_mt_s, latest_auth_mt_s, scope_sig, sub_pid = sys.argv[1:11]
c_ok = (c_ok_s == "1")
try:
    scope_mt = int(scope_mt_s)
except Exception:
    scope_mt = 0
try:
    latest_auth_mt = int(latest_auth_mt_s)
except Exception:
    latest_auth_mt = scope_mt
now = int(time.time())

try:
    qdata = json.load(open(q_path, encoding="utf-8"))
except Exception:
    sys.exit(0)

raw_groups = ((qdata.get("command") or {}).get("data") or {}).get("groups")
if not isinstance(raw_groups, list):
    sys.exit(0)

clean_groups = []
for g in raw_groups:
    if not isinstance(g, dict):
        continue
    buckets = []
    for b in (g.get("buckets") or []):
        if not isinstance(b, dict):
            continue
        buckets.append({
            "id": b.get("id") or "",
            "name": b.get("name") or "",
            "window": b.get("window") or "",
            "remaining_fraction": b.get("remaining_fraction"),
            "reset_time": b.get("reset_time") or "",
            "disabled": bool(b.get("disabled")),
        })
    clean_groups.append({
        "name": g.get("name") or "",
        "description": g.get("description") or "",
        "buckets": buckets,
    })

credits_val = None
upgrade_uri = None
if c_ok and os.path.isfile(c_path):
    try:
        cdata = json.load(open(c_path, encoding="utf-8"))
        cd = (cdata.get("command") or {}).get("data") or {}
        if "remaining_credits" in cd:
            credits_val = cd.get("remaining_credits")
        upgrade_uri = cd.get("upgrade_uri")
    except Exception:
        pass

pat = re.compile(r'applyAuthResult:\s*email=([^\s,]+)(?:,\s*authMethod=([^\s,]+))?')

def _extract_auth_tail(lp):
    if not lp or not os.path.isfile(lp):
        return "", ""
    try:
        sz = os.path.getsize(lp)
        with open(lp, "rb") as lf:
            if sz > 262144:
                lf.seek(sz - 262144)
            txt = lf.read(262144).decode("utf-8", errors="ignore")
        matches = pat.findall(txt)
        if matches:
            em, am = matches[-1]
            if "@" in em:
                return em.strip(), (am or "").strip()
    except Exception:
        pass
    return "", ""

email, auth_method = _extract_auth_tail(q_log_path)
if not email:
    cli_log = os.path.expanduser("~/.gemini/antigravity-cli/cli.log")
    try:
        if os.path.isfile(cli_log) and int(os.path.getmtime(cli_log)) >= latest_auth_mt:
            email, auth_method = _extract_auth_tail(cli_log)
    except Exception:
        pass

ledger = {"version": 1, "active_email": "", "scope_id": "", "scope_mtime": 0, "scope_sig": "", "updated_at": 0, "seed_scanned_at": 0, "accounts": {}}
if os.path.isfile(acc_path):
    try:
        loaded = json.load(open(acc_path, encoding="utf-8"))
        if isinstance(loaded, dict):
            ledger.update(loaded)
            if not isinstance(ledger.get("accounts"), dict):
                ledger["accounts"] = {}
    except Exception:
        pass

if not email and ledger.get("active_email") and ledger.get("scope_sig") and ledger.get("scope_sig") == scope_sig:
    email = ledger["active_email"]

if email:
    accounts = ledger["accounts"]
    entry = accounts.get(email) if isinstance(accounts.get(email), dict) else {"email": email}
    entry["email"] = email
    if auth_method:
        entry["auth_method"] = auth_method
    elif not entry.get("auth_method"):
        entry["auth_method"] = "consumer"
    entry["last_seen_at"] = now
    entry["updated_at"] = now
    entry["groups"] = clean_groups
    if c_ok:
        entry["credits"] = credits_val
        entry["upgrade_uri"] = upgrade_uri
    accounts[email] = entry
    ledger["active_email"] = email

ledger["scope_id"] = scope_id
ledger["scope_mtime"] = scope_mt
ledger["scope_sig"] = scope_sig
ledger["updated_at"] = now

tmp_p = f"{acc_path}.tmp.{sub_pid}"
try:
    fd = os.open(tmp_p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(ledger, fh)
    os.chmod(tmp_p, 0o600)
    os.replace(tmp_p, acc_path)
except Exception:
    try:
        os.unlink(tmp_p)
    except Exception:
        pass
PY
			fi

			printf '%s\n' "$cur_scope_sig" >"$sig_tmp"
			chmod 600 "$sig_tmp" 2>/dev/null || true
			mv -f "$sig_tmp" "$AGY_SCOPE_SIG"
		else
			rm -f "$q_tmp"
			if [ "$q_rc" -eq 129 ] || [ "$q_rc" -eq 143 ]; then
				rm -f "$e_tmp"
			else
				if [ "$q_rc" -eq 2 ]; then
					printf 'api_key\tGEMINI_API_KEY mode has no account quota (exit 2)\n' >"$e_tmp"
				elif [ "$q_rc" -eq 124 ]; then
					printf 'timeout\tTimed out waiting for agy /quota (10s)\n' >"$e_tmp"
				else
					printf 'error\tFailed to fetch quota from agy (exit %d)\n' "$q_rc" >"$e_tmp"
				fi
				chmod 600 "$e_tmp" 2>/dev/null || true
				mv -f "$e_tmp" "$QUOTA_ERR"
			fi
		fi
	fi

	if [ -n "$p_cx" ]; then
		local _ch_cx=""
		[ -s "$cx_tmp" ] && IFS= read -r -n 1 _ch_cx <"$cx_tmp" 2>/dev/null || true
		if [ "$_ch_cx" = "{" ]; then
			chmod 600 "$cx_tmp" 2>/dev/null || true
			mv -f "$cx_tmp" "$CODEX_QUOTA_CACHE"
		else
			rm -f "$cx_tmp"
		fi

		if [ -s "$cx_acct_raw" ] && command -v python3 >/dev/null 2>&1; then
			python3 - "$CODEX_ACCOUNTS_CACHE" "$cx_acct_raw" "$sub_pid" "$codex_changed" <<'PY' 2>/dev/null || true
import json, os, sys, time
acc_path, raw_path, sub_pid, codex_changed_s = sys.argv[1:5]
now = int(time.time())
try:
    payload = json.load(open(raw_path, encoding="utf-8"))
except Exception:
    sys.exit(0)
if not isinstance(payload, dict):
    sys.exit(0)

ledger = {"version": 1, "active_email": "", "updated_at": 0, "accounts": {}}
if os.path.isfile(acc_path):
    try:
        loaded = json.load(open(acc_path, encoding="utf-8"))
        if isinstance(loaded, dict):
            ledger.update(loaded)
            if not isinstance(ledger.get("accounts"), dict):
                ledger["accounts"] = {}
    except Exception:
        pass

accounts = ledger["accounts"]
email = (payload.get("email") or "").strip()
if email:
    accounts.pop("default", None)
    accounts[email] = {
        "email": email,
        "type": payload.get("type") or "",
        "planType": payload.get("planType") or "",
        "workspaceName": payload.get("workspaceName"),
        "ordinaryUsageAllowed": payload.get("ordinaryUsageAllowed"),
        "updated_at": now,
        "rateLimits": payload.get("rateLimits") or {},
    }
    ledger["active_email"] = email
else:
    existing_act = (ledger.get("active_email") or "").strip()
    if codex_changed_s != "1" and existing_act and existing_act != "default" and isinstance(accounts.get(existing_act), dict):
        entry = accounts[existing_act]
        if payload.get("planType"):
            entry["planType"] = payload["planType"]
        entry["ordinaryUsageAllowed"] = payload.get("ordinaryUsageAllowed")
        entry["updated_at"] = now
        entry["rateLimits"] = payload.get("rateLimits") or {}
        accounts[existing_act] = entry
    else:
        accounts["default"] = {
            "email": "",
            "type": payload.get("type") or "",
            "planType": payload.get("planType") or "",
            "workspaceName": payload.get("workspaceName"),
            "ordinaryUsageAllowed": payload.get("ordinaryUsageAllowed"),
            "updated_at": now,
            "rateLimits": payload.get("rateLimits") or {},
        }
        ledger["active_email"] = "default"
ledger["updated_at"] = now

tmp_p = f"{acc_path}.tmp.{sub_pid}"
try:
    fd = os.open(tmp_p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(ledger, fh)
    os.chmod(tmp_p, 0o600)
    os.replace(tmp_p, acc_path)
except Exception:
    try:
        os.unlink(tmp_p)
    except Exception:
        pass
PY
		fi
		rm -f "$cx_acct_raw"
		printf '%s\n' "$cur_codex_sig" >"$cxsig_tmp"
		chmod 600 "$cxsig_tmp" 2>/dev/null || true
		mv -f "$cxsig_tmp" "$CODEX_AUTH_SIG"
	fi

	if [ -n "$p_cl" ]; then
		local _ch_cl=""
		[ -s "$cl_tmp" ] && IFS= read -r -n 1 _ch_cl <"$cl_tmp" 2>/dev/null || true
		if [ "$_ch_cl" = "{" ]; then
			chmod 600 "$cl_tmp" 2>/dev/null || true
			mv -f "$cl_tmp" "$CLAUDE_QUOTA_CACHE"
		else
			rm -f "$cl_tmp"
		fi
	fi

	notify_quota_ui
}

# Spawn detached background refresh for per-account agy/codex/claude quota (never blocks UI).
# Args: <force: 0|1> [sock_file_or_run_dir] [ttl_sec] [rows_cache]
spawn_quota_refresh() {
	local force="${1:-0}"
	local sock_file="${2:-}"
	local ttl="${3:-$QUOTA_TTL}"
	local rows_cache="${4:-}"
	mkdir -p -m 700 "$CACHE_BASE"
	chmod 700 "$CACHE_BASE" 2>/dev/null || true

	local active_list=""
	if [ -n "$rows_cache" ] && [ -s "$rows_cache" ]; then
		active_list="$(awk -F'\t' '$8 != "pane" { a[$7]=1 } END { for (k in a) printf " %s ", k }' "$rows_cache" 2>/dev/null || true)"
	fi

	local want_agy=0 want_codex=0 want_claude=0
	command -v agy >/dev/null 2>&1 && want_agy=1

	local codex_bin=""
	codex_bin="$(command -v codex 2>/dev/null || ls -d "$HOME"/.local/share/fnm/node-versions/*/installation/bin/codex 2>/dev/null | tail -n1 || true)"
	if [ -n "$codex_bin" ]; then
		if [ -r "$HOME/.codex/auth.json" ] || [ -z "$rows_cache" ] || [ "$force" = "1" ] || [[ "$active_list" == *" codex "* ]]; then
			want_codex=1
		fi
	fi

	if [ -z "$rows_cache" ] || [ "$force" = "1" ] || [[ "$active_list" == *" claude "* ]]; then
		want_claude=1
	fi

	if [ "$want_agy" -eq 0 ] && [ "$want_codex" -eq 0 ] && [ "$want_claude" -eq 0 ]; then
		return 0
	fi

	local now
	printf -v now '%(%s)T' -1

	# Fast 0ms read-only account-switch detection (metadata stat only; never reads secrets/tokens).
	local agy_scope_file="$HOME/.config/antigravity/credential-user-scope"
	local agy_keyring_file="$HOME/.local/share/keyrings/login.keyring"
	local cur_scope_val="" cur_scope_mt=0 kr_mt=0 kr_sz=0 latest_auth_mt=0 cur_scope_sig=""
	if [ -r "$agy_scope_file" ]; then
		IFS= read -r cur_scope_val <"$agy_scope_file" 2>/dev/null || true
		cur_scope_mt="$(stat -c %Y "$agy_scope_file" 2>/dev/null || echo 0)"
		latest_auth_mt="$cur_scope_mt"
	fi
	if [ -e "$agy_keyring_file" ]; then
		read -r kr_mt kr_sz <<<"$(stat -c '%Y %s' "$agy_keyring_file" 2>/dev/null || echo '0 0')"
		[ "${kr_mt:-0}" -gt "$latest_auth_mt" ] && latest_auth_mt="$kr_mt"
	fi
	cur_scope_sig="${cur_scope_val}:${cur_scope_mt}:${kr_mt}:${kr_sz}"
	local prev_scope_sig=""
	[ -r "$AGY_SCOPE_SIG" ] && IFS= read -r prev_scope_sig <"$AGY_SCOPE_SIG" 2>/dev/null || true
	local scope_changed=0
	if [ "$want_agy" -eq 1 ] && [ "$cur_scope_sig" != "$prev_scope_sig" ]; then
		scope_changed=1
	fi

	local codex_auth_file="$HOME/.codex/auth.json"
	local cur_codex_sig="" prev_codex_sig="" codex_changed=0
	if [ -r "$codex_auth_file" ]; then
		cur_codex_sig="$(stat -c '%Y:%s' "$codex_auth_file" 2>/dev/null || echo "")"
	fi
	[ -r "$CODEX_AUTH_SIG" ] && IFS= read -r prev_codex_sig <"$CODEX_AUTH_SIG" 2>/dev/null || true
	if [ "$want_codex" -eq 1 ] && [ "$cur_codex_sig" != "$prev_codex_sig" ]; then
		codex_changed=1
	fi

	if [ "$force" != "1" ]; then
		local err_mt=0
		[ -s "$QUOTA_ERR" ] && err_mt="$(stat -c %Y "$QUOTA_ERR" 2>/dev/null || echo 0)"

		# If auth changed, refresh immediately UNLESS we already failed after this change within TTL.
		local trigger_now=0
		if [ "$scope_changed" -eq 1 ]; then
			if ! { [ "$err_mt" -ge "$latest_auth_mt" ] && [ $((now - err_mt)) -lt "$ttl" ]; }; then
				trigger_now=1
			fi
		elif [ "$codex_changed" -eq 1 ]; then
			trigger_now=1
		elif [ "$want_agy" -eq 1 ] && [ ! -s "$AGY_ACCOUNTS_CACHE" ] && [ ! -s "$QUOTA_ERR" ]; then
			trigger_now=1
		fi

		if [ "$trigger_now" -eq 0 ]; then
			local ref_mt=0 mt=0
			if [ "$want_agy" -eq 1 ]; then
				[ -s "$AGY_ACCOUNTS_CACHE" ] && mt="$(stat -c %Y "$AGY_ACCOUNTS_CACHE" 2>/dev/null || echo 0)" && [ "$mt" -gt "$ref_mt" ] && ref_mt="$mt"
				[ "$err_mt" -gt "$ref_mt" ] && ref_mt="$err_mt"
			elif [ "$want_codex" -eq 1 ]; then
				[ -s "$CODEX_ACCOUNTS_CACHE" ] && mt="$(stat -c %Y "$CODEX_ACCOUNTS_CACHE" 2>/dev/null || echo 0)" && [ "$mt" -gt "$ref_mt" ] && ref_mt="$mt"
				[ -s "$CODEX_QUOTA_CACHE" ] && mt="$(stat -c %Y "$CODEX_QUOTA_CACHE" 2>/dev/null || echo 0)" && [ "$mt" -gt "$ref_mt" ] && ref_mt="$mt"
			else
				[ -s "$CLAUDE_QUOTA_CACHE" ] && ref_mt="$(stat -c %Y "$CLAUDE_QUOTA_CACHE" 2>/dev/null || echo 0)"
			fi
			if [ "$ref_mt" -gt 0 ] && [ $((now - ref_mt)) -lt "$ttl" ]; then
				return 0
			fi
		fi
	fi

	# Clean up stale lock (> 30s)
	if [ -d "$QUOTA_LOCK" ]; then
		local lock_m
		lock_m="$(stat -c %Y "$QUOTA_LOCK" 2>/dev/null || echo 0)"
		if [ $((now - lock_m)) -gt 30 ]; then
			rm -rf "$QUOTA_LOCK" 2>/dev/null || true
		fi
	fi

	# Detach worker into its own session via setsid so abrupt popup close never kills mid-refresh.
	local self_path
	self_path="$(realpath "${BASH_SOURCE[0]}")"
	if command -v setsid >/dev/null 2>&1; then
		setsid "$self_path" --refresh-quota-worker \
			"$want_agy" "$want_codex" "$want_claude" "$codex_bin" "$sock_file" \
			"$scope_changed" "$cur_scope_val" "$cur_scope_mt" "$latest_auth_mt" \
			"$cur_scope_sig" "$cur_codex_sig" "$codex_changed" \
			</dev/null >/dev/null 2>&1 &
	else
		(
			quota_refresh_worker \
				"$want_agy" "$want_codex" "$want_claude" "$codex_bin" "$sock_file" \
				"$scope_changed" "$cur_scope_val" "$cur_scope_mt" "$latest_auth_mt" \
				"$cur_scope_sig" "$cur_codex_sig" "$codex_changed"
		) </dev/null >/dev/null 2>&1 &
	fi
}

# Trigger async quota refresh from Ctrl-r: always force refresh when requested.
refresh_quota_smart() {
	local pmode_file="${1:-}"
	local sock_file="${2:-}"
	spawn_quota_refresh 1 "$sock_file"
}

# Render full per-account Quota & Credits view from local cache (exact 2-line sticky header + body).
preview_quota() {
	local cols="${FZF_PREVIEW_COLUMNS:-76}"
	if ! command -v python3 >/dev/null 2>&1; then
		printf '\033[1;35mAccount Quota & Credits\033[0m\n\033[2mpython3 is required to display quota\033[0m\n'
		return 0
	fi

	python3 - "$AGY_ACCOUNTS_CACHE" "$QUOTA_CACHE" "$CREDITS_CACHE" "$CODEX_ACCOUNTS_CACHE" "$CODEX_QUOTA_CACHE" "$CLAUDE_QUOTA_CACHE" "$QUOTA_ERR" "$QUOTA_LOCK" "$cols" <<'PY'
import json, os, sys, time
from datetime import datetime, timezone

acc_path, qpath, cpath, cx_acc_path, cx_path, cl_path, epath, lpath = sys.argv[1:9]
try:
    cols = max(40, int(sys.argv[9]))
except Exception:
    cols = 76
max_w = max(36, cols - 2)
rule = "\033[2m" + ("─" * max_w) + "\033[0m"
now_ts = time.time()

def trunc(s, n):
    s = (s or "").replace("\r", " ").replace("\n", " ").strip()
    if n <= 0:
        return ""
    if len(s) <= n:
        return s
    return (s[: max(1, n - 2)] + "..") if n > 2 else s[:n]

def fmt_age(sec):
    if sec is None:
        return ""
    sec = max(0, int(sec))
    if sec < 15:
        return "just now"
    if sec < 60:
        return f"{sec}s ago"
    if sec < 3600:
        return f"{sec // 60}m ago"
    if sec < 86400:
        return f"{sec // 3600}h ago"
    return f"{sec // 86400}d ago"

def parse_reset_ts(iso_str):
    if not iso_str or iso_str.startswith("1970-01-01"):
        return None
    try:
        return datetime.fromisoformat(iso_str.replace("Z", "+00:00")).timestamp()
    except Exception:
        return None

def fmt_cd(ts):
    if ts is None:
        return ""
    diff = int(ts - now_ts)
    if diff <= 0:
        return "now"
    if diff < 3600:
        return f"{max(1, diff // 60)}m"
    if diff < 86400:
        h, rem = divmod(diff, 3600)
        return f"{h}h{rem // 60:02d}m"
    d, rem = divmod(diff, 86400)
    return f"{d}d{rem // 3600}h"

def fmt_reset_ts(ts):
    if ts is None:
        return "full · —"
    try:
        local_dt = datetime.fromtimestamp(ts, tz=timezone.utc).astimezone()
        diff = int(ts - now_ts)
        if diff <= 0:
            return "↻ reset passed"
        if diff < 3600:
            cd = f"{max(1, diff // 60)}m"
        elif diff < 86400:
            h, rem = divmod(diff, 3600)
            cd = f"{h}h {rem // 60}m"
        else:
            d, rem = divmod(diff, 86400)
            cd = f"{d}d {rem // 3600}h"
        ts_s = local_dt.strftime("%H:%M") if diff < 86400 else local_dt.strftime("%d/%m %H:%M")
        return f"reset {ts_s} ({cd})"
    except Exception:
        return "—"

def win_label_mins(mins):
    if not mins:
        return "win"
    if mins <= 360:
        return f"{mins // 60}h"
    if mins <= 1440:
        return "1d"
    if mins == 10080:
        return "weekly"
    return f"{mins // 1440}d"

def render_bar(pct, width=16):
    pct = max(0, min(100, int(pct)))
    filled = int(round(pct * width / 100.0))
    empty = width - filled
    if pct >= 50:
        col = "\033[32m"
    elif pct >= 20:
        col = "\033[33m"
    else:
        col = "\033[31m"
    return f"{col}{'█' * filled}\033[2m{'░' * empty}\033[0m"

def eval_bucket(b):
    if b.get("disabled"):
        return ("disabled", 0, None)
    fr = b.get("remaining_fraction")
    pct = max(0, min(100, int(round(fr * 100)))) if isinstance(fr, (int, float)) else 0
    rts = parse_reset_ts(b.get("reset_time") or "")
    if rts is not None and now_ts >= rts:
        return ("reset", pct, rts)
    if pct > 0:
        return ("avail", pct, rts)
    return ("exhausted", 0, rts)

def eval_agy_account(acc):
    groups = acc.get("groups")
    if not isinstance(groups, list):
        return ("unsynced", None, None)
    any_avail = False
    any_reset = False
    exhausted_resets = []
    min_avail_pct = None
    for g in groups:
        b_states = [eval_bucket(b) for b in (g.get("buckets") or []) if not b.get("disabled")]
        if not b_states:
            continue
        ex = [s for s in b_states if s[0] == "exhausted"]
        if ex:
            r_times = [s[2] for s in ex if s[2] is not None]
            if r_times:
                exhausted_resets.append(max(r_times))
        elif any(s[0] == "reset" for s in b_states):
            any_reset = True
        else:
            any_avail = True
            gp = min(s[1] for s in b_states)
            min_avail_pct = gp if min_avail_pct is None else max(min_avail_pct, gp)
    if any_avail:
        return ("ready", min_avail_pct, None)
    if any_reset:
        return ("reset", None, None)
    soonest = min(exhausted_resets) if exhausted_resets else None
    return ("exhausted", 0, soonest)

def load_json_age(p):
    if not p or not os.path.isfile(p):
        return None, None
    try:
        with open(p, "r", encoding="utf-8") as f:
            data = json.load(f)
        age = max(0.0, now_ts - os.path.getmtime(p))
        return data, age
    except Exception:
        return None, None

is_fetching = os.path.isdir(lpath)
ledger, ledger_age = load_json_age(acc_path)
qdata, q_age = load_json_age(qpath)
cdata, _ = load_json_age(cpath)
cx_ledger, cx_age = load_json_age(cx_acc_path)
cx_legacy, cx_leg_age = load_json_age(cx_path)
cl_data, _ = load_json_age(cl_path)

err_msg = None
if epath and os.path.isfile(epath):
    try:
        raw = open(epath, "r", encoding="utf-8").read().strip()
        err_msg = raw.split("\t", 1)[1] if "\t" in raw else raw
    except Exception:
        err_msg = None

# Build normalized agy account list
agy_accounts = {}
active_email = ""
if isinstance(ledger, dict) and isinstance(ledger.get("accounts"), dict):
    active_email = (ledger.get("active_email") or "").strip()
    for em, info in ledger["accounts"].items():
        if isinstance(info, dict):
            agy_accounts[em] = info

legacy_groups = (((qdata or {}).get("command") or {}).get("data") or {}).get("groups") if isinstance(qdata, dict) else None
legacy_credits = None
legacy_upgrade = None
if isinstance(cdata, dict):
    cd = (cdata.get("command") or {}).get("data") or {}
    if "remaining_credits" in cd:
        legacy_credits = cd.get("remaining_credits")
    legacy_upgrade = cd.get("upgrade_uri")

# If ledger has no active account yet but legacy agy-quota.json exists, show it cleanly
if not active_email and isinstance(legacy_groups, list):
    active_email = "active"
    agy_accounts[active_email] = {
        "email": "active session",
        "auth_method": "",
        "updated_at": int(os.path.getmtime(qpath)) if os.path.isfile(qpath) else int(now_ts),
        "credits": legacy_credits,
        "upgrade_uri": legacy_upgrade,
        "groups": legacy_groups,
    }

ready_cnt = 0
unk_cnt = 0
total_agy = len(agy_accounts)
agy_eval = {}
for em, info in agy_accounts.items():
    st = eval_agy_account(info)
    agy_eval[em] = st
    if st[0] in ("ready", "reset"):
        ready_cnt += 1
    elif st[0] == "unsynced":
        unk_cnt += 1

active_info = agy_accounts.get(active_email) if active_email else None
active_credits = active_info.get("credits") if isinstance(active_info, dict) else legacy_credits
fresh_age = None
if isinstance(active_info, dict) and isinstance(active_info.get("updated_at"), (int, float)):
    fresh_age = max(0.0, now_ts - active_info["updated_at"])
elif q_age is not None:
    fresh_age = q_age
elif ledger_age is not None:
    fresh_age = ledger_age

# Exact 2-line sticky header (~2)
if max_w >= 54:
    print(f"\033[1;35mAccount Quota & Credits\033[0m  \033[2m· [u] back · [Ctrl-r] sync\033[0m")
elif max_w >= 42:
    print(f"\033[1;35mAccount Quota\033[0m  \033[2m· [u] back · ^r sync\033[0m")
else:
    print(f"\033[1;35mAccount Quota\033[0m \033[2m· [u] · ^r\033[0m")

status_parts = []
if total_agy > 0:
    r_str = f"{ready_cnt}/{total_agy} agy ready" if max_w >= 66 else f"{ready_cnt}/{total_agy} ready"
    if unk_cnt > 0:
        r_str += f" ({unk_cnt}?)"
    status_parts.append(r_str)
if fresh_age is not None:
    status_parts.append(f"updated {fmt_age(fresh_age)}" if max_w >= 66 else fmt_age(fresh_age))
elif is_fetching:
    status_parts.append("syncing...")
else:
    status_parts.append("no cache yet")
if is_fetching and fresh_age is not None:
    status_parts.append("syncing..." if max_w >= 66 else "⟳ sync")
if active_credits is not None:
    status_parts.append(f"credits {active_credits}" if max_w >= 66 else f"cr {active_credits}")
print(f"\033[2m{trunc(' · '.join(status_parts), max_w)}\033[0m")

print(rule)

if err_msg:
    print(f"\033[1;33m!\033[0m \033[33m{trunc(err_msg, max_w - 2)}\033[0m")
    if agy_accounts:
        print("\033[2mShowing last cached account data:\033[0m")
    print()

if not agy_accounts and not cx_ledger and not cx_legacy:
    if is_fetching:
        print("\033[33m⠋ Fetching quota from agy & codex...\033[0m")
        print("\033[2mThis view refreshes automatically in ~3-4s.\033[0m")
    elif not err_msg:
        print("\033[2mNo quota data yet. Press Ctrl-r to sync.\033[0m")
    sys.exit(0)

bar_w = 16 if max_w >= 64 else 11

# ── agy Accounts ─────────────────────────────────────────────────────────────
if agy_accounts:
    hdr_r = f"{ready_cnt}/{total_agy} ready" + (f" · {unk_cnt} unsynced" if unk_cnt else "")
    print(f"\033[1;36m󱓞 agy Accounts\033[0m  \033[2m({trunc(hdr_r, max(8, max_w - 18))})\033[0m")
    print()

    def sort_key(em):
        is_act = 0 if em == active_email else 1
        st, pct, soonest = agy_eval[em]
        ord_map = {"ready": 0, "reset": 1, "exhausted": 2, "unsynced": 3}
        last_seen = -(agy_accounts[em].get("last_seen_at") or 0)
        return (is_act, ord_map.get(st, 9), -(pct or 0), soonest or 1e18, last_seen, em)

    for em in sorted(agy_accounts.keys(), key=sort_key):
        info = agy_accounts[em]
        is_act = (em == active_email)
        st, _, soonest = agy_eval[em]
        disp_email = info.get("email") or em
        upd_at = info.get("updated_at")
        seen_at = info.get("last_seen_at")
        creds = info.get("credits")
        upg = info.get("upgrade_uri")
        groups = info.get("groups")

        if is_act:
            dot = "\033[32m●\033[0m" if st in ("ready", "reset") else ("\033[31m●\033[0m" if st == "exhausted" else "\033[33m●\033[0m")
            badge_plain = "active"
            badge_fmt = "\033[36mactive\033[0m"
            meta_bits = []
            if isinstance(upd_at, (int, float)):
                meta_bits.append(fmt_age(now_ts - upd_at))
            if creds is not None:
                meta_bits.append(f"cr {creds}")
            meta_plain = ("· " + " · ".join(meta_bits)) if meta_bits else ""
            em_budget = max(12, max_w - 5 - len(badge_plain) - len(meta_plain))
            em_disp = trunc(disp_email, em_budget)
            meta_budget = max(0, max_w - 5 - len(badge_plain) - len(em_disp))
            meta_disp = f" \033[2m{trunc(meta_plain, meta_budget)}\033[0m" if (meta_plain and meta_budget >= 4) else ""
            print(f"{dot} \033[1m{em_disp}\033[0m  {badge_fmt}{meta_disp}")

            if not isinstance(groups, list):
                print("  \033[2m" + ("syncing..." if is_fetching else "no quota data yet") + "\033[0m")
                print()
                continue

            for g in groups:
                gname = g.get("name") or "Models"
                gdesc = g.get("description") or ""
                if gdesc.startswith("Models within this group: "):
                    gdesc = gdesc[len("Models within this group: "):]
                print(f"  \033[1m{trunc(gname, max_w - 2)}\033[0m")
                if gdesc:
                    print(f"  \033[2m{trunc(gdesc, max_w - 2)}\033[0m")
                buckets = sorted(g.get("buckets") or [], key=lambda b: 0 if b.get("window") == "weekly" else (1 if b.get("window") == "5h" else 2))
                for b in buckets:
                    win = b.get("window") or b.get("name") or ""
                    wlabel = "5h    " if win == "5h" else ("weekly" if win == "weekly" else f"{win:<6}")
                    bst, pct, rts = eval_bucket(b)
                    rem_w = max(10, max_w - bar_w - 20)
                    if bst == "disabled":
                        print(f"    \033[2m{wlabel}  {'─' * bar_w}   off  {trunc('(weekly limit reached)', rem_w)}\033[0m")
                    elif bst == "reset":
                        print(f"    \033[2m{wlabel}\033[0m  \033[36m{'▒' * bar_w}   ↻ \033[0m  \033[36m{trunc('reset passed', rem_w)}\033[0m")
                    else:
                        bar = render_bar(pct, bar_w)
                        rtxt = fmt_reset_ts(rts)
                        pct_col = "\033[1;32m" if pct >= 50 else ("\033[1;33m" if pct >= 20 else "\033[1;31m")
                        print(f"    \033[2m{wlabel}\033[0m  {bar}  {pct_col}{pct:>3}%\033[0m  \033[2m{trunc(rtxt, rem_w)}\033[0m")
            if creds is not None and creds == 0 and upg:
                print(f"  \033[2mAI Credits: 0 · {trunc(upg, max(10, max_w - 18))}\033[0m")
            print()
        else:
            if st == "unsynced":
                badge_plain = "? unsynced"
                badge_fmt = "\033[33m? unsynced\033[0m"
                dot = "\033[2m○\033[0m"
                meta_plain = f"· seen {fmt_age(now_ts - seen_at)}" if isinstance(seen_at, (int, float)) else ""
            elif st == "ready":
                badge_plain = "ready"
                badge_fmt = "\033[32mready\033[0m"
                dot = "\033[32m○\033[0m"
                meta_plain = f"· cached {fmt_age(now_ts - upd_at)}" if isinstance(upd_at, (int, float)) else ""
            elif st == "reset":
                badge_plain = "↻ reset"
                badge_fmt = "\033[36m↻ reset\033[0m"
                dot = "\033[32m○\033[0m"
                meta_plain = f"· cached {fmt_age(now_ts - upd_at)}" if isinstance(upd_at, (int, float)) else ""
            else:
                badge_plain = "exhausted"
                badge_fmt = "\033[31mexhausted\033[0m"
                dot = "\033[31m○\033[0m"
                meta_plain = f"· cached {fmt_age(now_ts - upd_at)}" if isinstance(upd_at, (int, float)) else ""
            if creds is not None and st != "unsynced":
                meta_plain = (meta_plain + f" · cr {creds}") if meta_plain else f"· cr {creds}"

            em_budget = max(12, max_w - 5 - len(badge_plain) - len(meta_plain))
            em_disp = trunc(disp_email, em_budget)
            meta_budget = max(0, max_w - 5 - len(badge_plain) - len(em_disp))
            meta_disp = f" \033[2m{trunc(meta_plain, meta_budget)}\033[0m" if (meta_plain and meta_budget >= 4) else ""
            print(f"{dot} \033[1m{em_disp}\033[0m  {badge_fmt}{meta_disp}")

            if st == "unsynced" or not isinstance(groups, list):
                print(f"  \033[2m{trunc('Switch in agy (/logout -> /login) to sync quota', max_w - 2)}\033[0m")
            else:
                cb_w = max(8, bar_w - 2)
                for g in groups:
                    gshort = ((g.get("name") or "?").split() or ["?"])[0][:6]
                    buckets = sorted(g.get("buckets") or [], key=lambda b: 0 if b.get("window") == "weekly" else 1)
                    for i, b in enumerate(buckets):
                        win = b.get("window") or "?"
                        wlab = "wk" if win == "weekly" else win
                        bst, pct, rts = eval_bucket(b)
                        nm = f"\033[1m{gshort:<6}\033[0m" if i == 0 else " " * 6
                        rem_w = max(10, max_w - cb_w - 22)
                        if bst == "disabled":
                            print(f"  {nm} \033[2m{wlab:<3} {'─' * cb_w}   off\033[0m")
                        elif bst == "reset":
                            print(f"  {nm} \033[2m{wlab:<3}\033[0m \033[36m{'▒' * cb_w}   ↻ \033[0m \033[36m{trunc('reset passed', rem_w)}\033[0m")
                        else:
                            bar = render_bar(pct, cb_w)
                            rtxt = fmt_reset_ts(rts)
                            pct_col = "\033[32m" if pct >= 50 else ("\033[33m" if pct >= 20 else "\033[31m")
                            print(f"  {nm} \033[2m{wlab:<3}\033[0m {bar} {pct_col}{pct:>3}%\033[0m \033[2m{trunc(rtxt, rem_w)}\033[0m")
            print()

# ── codex Accounts ───────────────────────────────────────────────────────────
cx_accounts = {}
cx_active = ""
if isinstance(cx_ledger, dict) and isinstance(cx_ledger.get("accounts"), dict):
    cx_active = (cx_ledger.get("active_email") or "").strip()
    for k, v in cx_ledger["accounts"].items():
        if isinstance(v, dict):
            cx_accounts[k] = v
    if any(k != "default" for k in cx_accounts):
        cx_accounts.pop("default", None)
    if cx_active not in cx_accounts and cx_accounts:
        cx_active = next(iter(cx_accounts.keys()))
elif isinstance(cx_legacy, dict) and isinstance(cx_legacy.get("rateLimits"), dict):
    cx_active = "default"
    cx_accounts["default"] = {
        "email": "codex",
        "planType": (cx_legacy.get("rateLimits") or {}).get("planType") or "",
        "updated_at": int(os.path.getmtime(cx_path)) if os.path.isfile(cx_path) else int(now_ts),
        "rateLimits": cx_legacy.get("rateLimits") or {},
    }

if cx_accounts:
    print(rule)
    print(f"\033[1;32m󰚩 codex Accounts\033[0m  \033[2m({len(cx_accounts)} tracked)\033[0m")
    for k in sorted(cx_accounts.keys(), key=lambda x: (0 if x == cx_active else 1, x)):
        info = cx_accounts[k]
        is_act = (k == cx_active)
        em = info.get("email") or k
        rl = info.get("rateLimits") or {}
        plan = info.get("planType") or rl.get("planType") or ""
        upd_at = info.get("updated_at")
        wins = [x for x in (rl.get("secondary"), rl.get("primary")) if isinstance(x, dict)]
        exhausted = False
        reset_pass = False
        for x in wins:
            used = x.get("usedPercent") or 0
            rem = max(0, min(100, int(round(100 - used))))
            rts = x.get("resetsAt")
            if isinstance(rts, (int, float)) and now_ts >= rts:
                reset_pass = True
            elif rem <= 0:
                exhausted = True
        dot = ("\033[31m●\033[0m" if exhausted else "\033[32m●\033[0m") if is_act else ("\033[31m○\033[0m" if exhausted else "\033[32m○\033[0m")
        meta_bits = []
        if plan:
            meta_bits.append(plan)
        if is_act:
            meta_bits.append("active")
        if isinstance(upd_at, (int, float)):
            meta_bits.append(fmt_age(now_ts - upd_at))
        meta_s = ("· " + " · ".join(meta_bits)) if meta_bits else ""
        em_b = max(12, max_w - 4 - len(meta_s))
        em_d = trunc(em, em_b)
        m_b = max(0, max_w - 3 - len(em_d))
        m_fmt = f" \033[2m{trunc(meta_s, m_b)}\033[0m" if (meta_s and m_b >= 4) else ""
        print(f"{dot} \033[1m{em_d}\033[0m{m_fmt}")
        if not wins:
            print("  \033[2munlimited / no rate limit\033[0m")
        for x in wins:
            used = x.get("usedPercent") or 0
            rem = max(0, min(100, int(round(100 - used))))
            wlab = win_label_mins(x.get("windowDurationMins"))
            rts = x.get("resetsAt")
            rem_w = max(10, max_w - bar_w - 20)
            if isinstance(rts, (int, float)) and now_ts >= rts:
                print(f"    \033[2m{wlab:<6}\033[0m  \033[36m{'▒' * bar_w}   ↻ \033[0m  \033[36m{trunc('reset passed', rem_w)}\033[0m")
            else:
                pc = "\033[1;32m" if rem >= 50 else ("\033[1;33m" if rem >= 20 else "\033[1;31m")
                rtxt = fmt_reset_ts(rts) if isinstance(rts, (int, float)) else "—"
                print(f"    \033[2m{wlab:<6}\033[0m  {render_bar(rem, bar_w)}  {pc}{rem:>3}%\033[0m  \033[2m{trunc(rtxt, rem_w)}\033[0m")
    print()

# ── claude (only if OpenRouter quota active) ─────────────────────────────────
if isinstance(cl_data, dict) and cl_data.get("status") == "ok" and isinstance(cl_data.get("data"), dict):
    d = cl_data["data"]
    lim = d.get("limit")
    rem_usd = d.get("limit_remaining")
    usg = d.get("usage")
    print(rule)
    print("\033[1;33m󰜡 claude\033[0m  \033[2m(OpenRouter)\033[0m")
    if isinstance(lim, (int, float)) and lim > 0 and isinstance(rem_usd, (int, float)):
        pct = max(0, min(100, int(round(rem_usd * 100 / lim))))
        pc = "\033[1;32m" if pct >= 50 else ("\033[1;33m" if pct >= 20 else "\033[1;31m")
        print(f"    \033[2mkey   \033[0m  {render_bar(pct, bar_w)}  {pc}{pct:>3}%\033[0m  \033[2m${rem_usd:.2f} / ${lim:.2f}\033[0m")
    elif isinstance(usg, (int, float)):
        print(f"    \033[2mOpenRouter used ${usg:.2f}\033[0m")
    print()

print(rule)
print(f"\033[2m{trunc('Note: agy holds 1 active keyring login; inactive accounts', max_w)}\033[0m")
print(f"\033[2m{trunc('show cached quota with live reset projection (Ctrl-r).', max_w)}\033[0m")
PY
}

# Compact quota block for fzf footer (single-pane fallback). Local cache only.
# Args: <width> [rows_cache]
footer_quota() {
	local w="${1:-40}"
	local rows_cache="${2:-}"
	local active_agents=""
	if [ -n "$rows_cache" ] && [ -f "$rows_cache" ]; then
		active_agents="$(awk -F'\t' '$8 != "pane" { a[$7]=1 } END { for (k in a) printf "%s ", k }' "$rows_cache" 2>/dev/null || true)"
	else
		active_agents="$(scan_tty_agents | awk -F'\t' '{ a[$2]=1 } END { for (k in a) printf "%s ", k }' 2>/dev/null || true)"
	fi
	command -v python3 >/dev/null 2>&1 || return 0
	python3 - "$AGY_ACCOUNTS_CACHE" "$QUOTA_CACHE" "$CREDITS_CACHE" "$CODEX_ACCOUNTS_CACHE" "$CODEX_QUOTA_CACHE" "$CLAUDE_QUOTA_CACHE" "$QUOTA_LOCK" "$w" "$active_agents" <<'PY'
import json, os, sys, time
from datetime import datetime

acc_p, qp, cp, cx_acc_p, cxp, clp, lp, w = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7], max(24, int(sys.argv[8]))
active = set(sys.argv[9].split())
now_ts = time.time()

def trunc(s, n):
    s = (s or "").replace("\r", " ").replace("\n", " ").strip()
    if n <= 0:
        return ""
    if len(s) <= n:
        return s
    return (s[: max(1, n - 2)] + "..") if n > 2 else s[:n]

def short_email(em, all_emails):
    local, sep, dom = (em or "").partition("@")
    if not sep:
        return em or ""
    same = sum(1 for x in all_emails if (x or "").partition("@")[0].lower() == local.lower())
    return local if same <= 1 else em

def parse_reset_ts(iso):
    if not iso or iso.startswith("1970-01-01"):
        return None
    try:
        return datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp()
    except Exception:
        return None

def cd_ts(ts):
    if ts is None:
        return ""
    d = int(ts - now_ts)
    if d <= 0: return "now"
    if d < 3600: return f"{max(1, d // 60)}m"
    if d < 86400: return f"{d // 3600}h{(d % 3600) // 60:02d}m"
    return f"{d // 86400}d{(d % 86400) // 3600}h"

def win_label(mins):
    if not mins: return "win"
    if mins <= 360: return f"{mins // 60}h"
    if mins <= 1440: return "1d"
    if mins == 10080: return "wk"
    return f"{mins // 1440}d"

def bar(p, n):
    p = max(0, min(100, int(p)))
    f = int(round(p * n / 100.0))
    c = "\033[32m" if p >= 50 else ("\033[33m" if p >= 20 else "\033[31m")
    return f"{c}{'█' * f}\033[2m{'░' * (n - f)}\033[0m"

def load_json(p):
    try:
        return json.load(open(p, encoding="utf-8")), int(now_ts - os.path.getmtime(p))
    except Exception:
        return None, None

def eval_bucket(b):
    if b.get("disabled"):
        return ("disabled", 0, None)
    fr = b.get("remaining_fraction")
    p = max(0, min(100, int(round(fr * 100)))) if isinstance(fr, (int, float)) else 0
    rts = parse_reset_ts(b.get("reset_time") or "")
    if rts is not None and now_ts >= rts:
        return ("reset", p, rts)
    if p > 0:
        return ("avail", p, rts)
    return ("exhausted", 0, rts)

def eval_group(g):
    bs = [eval_bucket(b) for b in (g.get("buckets") or []) if not b.get("disabled")]
    if not bs:
        return ("disabled", 0, None)
    ex = [s for s in bs if s[0] == "exhausted"]
    if ex:
        rts = [s[2] for s in ex if s[2] is not None]
        return ("exhausted", 0, max(rts) if rts else None)
    if any(s[0] == "reset" for s in bs):
        return ("reset", None, None)
    return ("avail", min(s[1] for s in bs), None)

def eval_account(acc):
    groups = acc.get("groups")
    if not isinstance(groups, list):
        return ("unsynced", [], None)
    gstats = []
    ready = False
    soonest = None
    for g in groups:
        gn = (g.get("name") or "?").lower()
        tag = "G" if "gemini" in gn else ("C" if ("claude" in gn or "gpt" in gn or "3p" in gn) else ((g.get("name") or "?")[0].upper()))
        st = eval_group(g)
        gstats.append((tag, st))
        if st[0] in ("avail", "reset"):
            ready = True
        elif st[0] == "exhausted" and st[2] is not None:
            soonest = st[2] if soonest is None else min(soonest, st[2])
    return ("ready" if ready else "exhausted", gstats, soonest)

ledger, l_age = load_json(acc_p)
q, q_age = load_json(qp)
c, _ = load_json(cp)
cx_ledger, cxl_age = load_json(cx_acc_p)
cx, cx_age = load_json(cxp)
cl, _ = load_json(clp)

agy_accts = (ledger.get("accounts") if isinstance(ledger, dict) and isinstance(ledger.get("accounts"), dict) else {})
active_em = (ledger.get("active_email") or "").strip() if isinstance(ledger, dict) else ""
all_ems = list(agy_accts.keys())
ready_cnt = sum(1 for a in agy_accts.values() if isinstance(a, dict) and eval_account(a)[0] == "ready")
unk_cnt = sum(1 for a in agy_accts.values() if isinstance(a, dict) and eval_account(a)[0] == "unsynced")

fetching = os.path.isdir(lp)
age = l_age if l_age is not None else (q_age if q_age is not None else cx_age)
info = []
if agy_accts:
    info.append(f"{ready_cnt}/{len(agy_accts)} ready" + (f" · {unk_cnt}?" if unk_cnt else ""))
if age is not None:
    info.append(f"{age}s" if age < 60 else f"{age // 60}m")
if fetching:
    info.append("⟳")
print("\033[1;35mQuota:\033[0m" + ("\033[2m · " + trunc(" · ".join(info), max(8, w - 9)) + "\033[0m" if info else ""))

bw = max(6, min(10, w - 25))

if not agy_accts and not cx_ledger and not cx and not (active & {"agy", "codex", "claude"}):
    print("  \033[2mNo active agents\033[0m")
    sys.exit(0)

# 1. agy
if agy_accts or "agy" in active:
    act_acc = agy_accts.get(active_em) if active_em else None
    act_groups = (act_acc or {}).get("groups") if isinstance(act_acc, dict) else None
    if not isinstance(act_groups, list) and isinstance(q, dict):
        act_groups = ((q.get("command") or {}).get("data") or {}).get("groups")
    act_lbl = short_email(active_em, all_ems) if active_em else ""
    if act_lbl:
        ast = eval_account(act_acc)[0] if isinstance(act_acc, dict) else "ready"
        dot = "\033[32m●\033[0m" if ast == "ready" else "\033[31m●\033[0m"
        print(f"\033[1;36m󱓞 agy\033[0m {dot} \033[1m{trunc(act_lbl, max(8, w - 8))}\033[0m")
    else:
        print("\033[1;36m󱓞 agy\033[0m")
    if not isinstance(act_groups, list):
        print("  \033[2m" + ("loading..." if fetching else "no data yet") + "\033[0m")
    else:
        for g in act_groups:
            name = ((g.get("name") or "?").split() or ["?"])[0][:6]
            bs = sorted(g.get("buckets") or [], key=lambda b: 0 if b.get("window") == "weekly" else 1)
            for i, b in enumerate(bs):
                win = b.get("window") or "?"
                lab = "wk" if win == "weekly" else win
                bst, p, rts = eval_bucket(b)
                nm = f"\033[1m{name:<6}\033[0m" if i == 0 else " " * 6
                if bst == "disabled":
                    print(f"  {nm} \033[2m{lab:<3} {'─' * bw}  off\033[0m")
                elif bst == "reset":
                    print(f"  {nm} \033[2m{lab:<3}\033[0m \033[36m{'▒' * bw} ↻ rst\033[0m")
                else:
                    pc = "\033[32m" if p >= 50 else ("\033[33m" if p >= 20 else "\033[31m")
                    cds = "full" if rts is None else cd_ts(rts)
                    print(f"  {nm} \033[2m{lab:<3}\033[0m {bar(p, bw)} {pc}{p:>3}%\033[0m \033[2m{cds}\033[0m")
    for em in sorted(k for k in agy_accts.keys() if k != active_em):
        acc = agy_accts[em]
        st, gstats, soonest = eval_account(acc)
        if st == "unsynced":
            dot, s_fmt, s_plain = "\033[2m○\033[0m", "\033[2m? sync\033[0m", "? sync"
        elif st == "exhausted":
            dot = "\033[31m○\033[0m"
            cds = cd_ts(soonest) if soonest else "—"
            s_plain = f"0% · {cds}"
            s_fmt = f"\033[31m0%\033[0m \033[2m· {cds}\033[0m"
        else:
            dot = "\033[32m○\033[0m"
            if gstats and all(gs[1][0] == "reset" for gs in gstats):
                s_plain, s_fmt = "↻ reset", "\033[36m↻ reset\033[0m"
            else:
                pf, pp = [], []
                for tag, (gst, gp, _) in gstats:
                    if gst == "avail":
                        pc = "\033[32m" if gp >= 50 else ("\033[33m" if gp >= 20 else "\033[31m")
                        pf.append(f"\033[2m{tag}:\033[0m{pc}{gp}%\033[0m")
                        pp.append(f"{tag}:{gp}%")
                    elif gst == "reset":
                        pf.append(f"\033[2m{tag}:\033[36m↻\033[0m")
                        pp.append(f"{tag}:↻")
                    elif gst == "exhausted":
                        pf.append(f"\033[2m{tag}:\033[31m0%\033[0m")
                        pp.append(f"{tag}:0%")
                s_fmt, s_plain = " ".join(pf), " ".join(pp)
        nm_b = max(8, w - 5 - len(s_plain))
        nm = trunc(short_email(em, all_ems), nm_b)
        gap = max(1, w - 4 - len(nm) - len(s_plain))
        print(f"  {dot} \033[2m{nm}\033[0m{' ' * gap}{s_fmt}")

# 2. codex
_raw_cx = (cx_ledger.get("accounts") if isinstance(cx_ledger, dict) and isinstance(cx_ledger.get("accounts"), dict) else {})
cx_accts = {k: v for k, v in _raw_cx.items() if isinstance(v, dict)}
if any(k != "default" for k in cx_accts):
    cx_accts.pop("default", None)
cx_act = (cx_ledger.get("active_email") or "").strip() if isinstance(cx_ledger, dict) else ""
if cx_act not in cx_accts and cx_accts:
    cx_act = next(iter(cx_accts.keys()))
if cx_accts or cx or "codex" in active:
    cx_entry = cx_accts.get(cx_act) if cx_act else None
    cx_rl = (cx_entry or {}).get("rateLimits") if isinstance(cx_entry, dict) else ((cx or {}).get("rateLimits") or {})
    cx_plan = (cx_entry or {}).get("planType") or cx_rl.get("planType") or ""
    cx_em = short_email((cx_entry or {}).get("email") or "", list(cx_accts.keys())) if isinstance(cx_entry, dict) else ""
    meta = " · ".join(x for x in (cx_em, cx_plan) if x)
    print("\033[1;32m󰚩 codex\033[0m" + (f" \033[2m· {trunc(meta, max(8, w - 10))}\033[0m" if meta else ""))
    if not cx_rl:
        print("  \033[2m" + ("loading..." if fetching else "no data yet") + "\033[0m")
    else:
        wins = [x for x in (cx_rl.get("secondary"), cx_rl.get("primary")) if isinstance(x, dict)]
        if not wins:
            print("  \033[2munlimited / no rate limit\033[0m")
        for x in wins:
            used = x.get("usedPercent") or 0
            rem = max(0, min(100, int(round(100 - used))))
            lab = win_label(x.get("windowDurationMins"))
            rts = x.get("resetsAt")
            if isinstance(rts, (int, float)) and now_ts >= rts:
                print(f"         \033[2m{lab:<3}\033[0m \033[36m{'▒' * bw} ↻ rst\033[0m")
            else:
                pc = "\033[32m" if rem >= 50 else ("\033[33m" if rem >= 20 else "\033[31m")
                print(f"         \033[2m{lab:<3}\033[0m {bar(rem, bw)} {pc}{rem:>3}%\033[0m \033[2m{cd_ts(rts)}\033[0m")

# 3. claude
if "claude" in active:
    print("\033[1;33m󰜡 claude\033[0m")
    if cl is None:
        print("  \033[2m" + ("loading..." if fetching else "no data yet") + "\033[0m")
    elif cl.get("status") == "ok" and isinstance(cl.get("data"), dict):
        d = cl["data"]
        lim, rem_usd, usg = d.get("limit"), d.get("limit_remaining"), d.get("usage")
        if isinstance(lim, (int, float)) and lim > 0 and isinstance(rem_usd, (int, float)):
            pct = max(0, min(100, int(round(rem_usd * 100 / lim))))
            pc = "\033[32m" if pct >= 50 else ("\033[33m" if pct >= 20 else "\033[31m")
            print(f"      \033[2mkey\033[0m {bar(pct, bw)} {pc}{pct:>3}%\033[0m \033[2m${rem_usd:.2f}\033[0m")
        elif isinstance(usg, (int, float)):
            print(f"  \033[2mOpenRouter used ${usg:.2f}\033[0m")
        else:
            print("  \033[2mOpenRouter unlimited\033[0m")
    elif cl.get("source") == "openrouter":
        st = cl.get("status", "err")
        msg = "key expired/401" if st == "http_401" else st
        print(f"  \033[2mOpenRouter · {msg}\033[0m")
    else:
        print("  \033[2mOAuth not signed in\033[0m")
PY
}

notify_fifo() {
	local fifo="${1:-}"
	local msg="${2:-refresh}"
	[ -p "$fifo" ] || return 0
	printf '%s\n' "$msg" 1<>"$fifo" 2>/dev/null || true
}

# Toggle preview mode between target (roster|quota) and pane; outputs fzf actions for transform().
toggle_pmode() {
	local target="${1:-roster}"
	local pmode_file="${2:-}"
	local sock_file="${3:-}"
	local pm="pane"
	[ -n "$pmode_file" ] && [ -f "$pmode_file" ] && pm="$(cat "$pmode_file" 2>/dev/null || echo pane)"
	if [ "$pm" = "$target" ]; then
		[ -n "$pmode_file" ] && printf 'pane\n' >"$pmode_file"
		printf 'change-preview-window(right,62%%,border-left,wrap,follow)+refresh-preview'
	else
		[ -n "$pmode_file" ] && printf '%s\n' "$target" >"$pmode_file"
		if [ "$target" = "quota" ]; then
			spawn_quota_refresh 0 "$sock_file" "$QUOTA_TTL"
		fi
		printf 'change-preview-window(right,62%%,border-left,wrap,~2,nofollow)+refresh-preview'
	fi
}

# Multi-pane variant: toggle preview mode and wake the Preview pane immediately.
toggle_pmode_pane() {
	local target="${1:-roster}"
	local run_dir="${2:-}"
	[ -n "$run_dir" ] || return 0
	local pmode_file="${run_dir}/pmode"
	local pm="pane"
	[ -f "$pmode_file" ] && pm="$(cat "$pmode_file" 2>/dev/null || echo pane)"
	if [ "$pm" = "$target" ]; then
		printf 'pane\n' >"$pmode_file"
	else
		printf '%s\n' "$target" >"$pmode_file"
		if [ "$target" = "quota" ]; then
			spawn_quota_refresh 0 "$run_dir" "$QUOTA_TTL"
		fi
	fi
	notify_fifo "${run_dir}/prev.fifo" "mode"
}

# Multi-pane variant of Ctrl-r smart quota refresh.
refresh_quota_smart_pane() {
	local run_dir="${1:-}"
	[ -n "$run_dir" ] || return 0
	local rows_cache="${run_dir}/rows"
	spawn_quota_refresh 1 "$run_dir" "$QUOTA_TTL" "$rows_cache"
	notify_fifo "${run_dir}/quota.fifo" "refresh"
	notify_fifo "${run_dir}/prev.fifo" "refresh"
	notify_fifo "${run_dir}/skills.fifo" "refresh"
}

# Toggle between agents-only and all-panes mode; outputs fzf transform actions cleanly (no nested parens).
toggle_mode_action() {
	local mode_file="${1:-}"
	local src_pane="${2:-}"
	local left_text_w="${3:-48}"
	local rows_cache="${4:-}"
	local self_path q_self q_src q_rows_cache
	self_path="$(realpath "${BASH_SOURCE[0]}")"
	q_self="$(shell_quote "$self_path")"
	q_src="$(shell_quote "$src_pane")"
	q_rows_cache="$(shell_quote "$rows_cache")"

	local m="agents"
	[ -n "$mode_file" ] && [ -f "$mode_file" ] && m="$(cat "$mode_file" 2>/dev/null || echo agents)"
	if [ "$m" = "agents" ]; then
		[ -n "$mode_file" ] && printf 'all\n' >"$mode_file"
		printf 'change-prompt(All > )+reload-sync(%s --list all %s %s 0 0 %s)+pos(1)' "$q_self" "$q_src" "$left_text_w" "$q_rows_cache"
	else
		[ -n "$mode_file" ] && printf 'agents\n' >"$mode_file"
		printf 'change-prompt(Agents > )+reload-sync(%s --list agents %s %s 0 0 %s)+pos(1)' "$q_self" "$q_src" "$left_text_w" "$q_rows_cache"
	fi
}

# Keep fzf selection glued to the same pane_id after reload-sync even if rows re-sort.
restore_pos_action() {
	local rows_cache="${1:-}"
	local pinned_id="${2:-}"
	# Do not override cursor position while user is actively filtering with a query.
	[ -z "${FZF_QUERY:-}" ] || return 0
	[ -n "$pinned_id" ] && [ -s "$rows_cache" ] || return 0
	local target_pos
	target_pos="$(awk -F '\t' -v id="$pinned_id" '$3 == id { print NR; exit }' "$rows_cache" 2>/dev/null || true)"
	if [ -n "$target_pos" ] && [ "$target_pos" != "${FZF_POS:-}" ]; then
		printf 'pos(%s)' "$target_pos"
	fi
}

# Multi-pane Ctrl-/ handler: hide or restore the right full-height preview pane.
toggle_preview_pane() {
	local sock="${1:-}"
	[ -n "$sock" ] || return 0
	local p_fzf p_prev right_w cur_win prev_win
	p_fzf="$(env -u TMUX tmux -L "$sock" show-options -gqv @fzf_pane 2>/dev/null || true)"
	p_prev="$(env -u TMUX tmux -L "$sock" show-options -gqv @prev_pane 2>/dev/null || true)"
	right_w="$(env -u TMUX tmux -L "$sock" show-options -gqv @prev_width 2>/dev/null || true)"
	[ -n "$p_fzf" ] && [ -n "$p_prev" ] || return 0
	cur_win="$(env -u TMUX tmux -L "$sock" display-message -p -t "$p_fzf" '#{window_id}' 2>/dev/null || true)"
	prev_win="$(env -u TMUX tmux -L "$sock" display-message -p -t "$p_prev" '#{window_id}' 2>/dev/null || true)"
	if [ -n "$cur_win" ] && [ "$prev_win" = "$cur_win" ]; then
		env -u TMUX tmux -L "$sock" break-pane -d -s "$p_prev" -n "_hold_prev" 2>/dev/null || true
	else
		local p_quota
		p_quota="$(env -u TMUX tmux -L "$sock" show-options -gqv @quota_pane 2>/dev/null || true)"
		if [ -n "$p_quota" ]; then
			env -u TMUX tmux -L "$sock" join-pane -d -b -h -l "${right_w:-55%}" -t "$p_quota" -s "$p_prev" 2>/dev/null || true
		else
			env -u TMUX tmux -L "$sock" join-pane -d -f -h -l "${right_w:-62%}" -t "$p_fzf" -s "$p_prev" 2>/dev/null || true
		fi
	fi
	env -u TMUX tmux -L "$sock" select-pane -t "$p_fzf" 2>/dev/null || true
}

# Multi-pane ? / F1 handler: open keybindings finder centered over the whole popup.
open_keymaps_popup() {
	local sock="${1:-}"
	local self_path="${2:-}"
	[ -n "$sock" ] && [ -n "$self_path" ] || return 0
	local q_outer q_self
	q_outer="$(shell_quote "${TMUX:-}")"
	q_self="$(shell_quote "$self_path")"
	env -u TMUX tmux -L "$sock" display-popup -E -b rounded -T " Keybindings" -w 78% -h 78% \
		"TMUX=${q_outer} ${q_self} --keymaps" 2>/dev/null || true
}

# Dispatch preview according to per-popup preview_mode file (pane|roster|quota).
preview_dispatch() {
	local first="${1:-}"
	local pmode="pane"
	if [ -n "$first" ] && [[ "$first" != %* ]]; then
		if [ -f "$first" ]; then
			pmode="$(cat "$first" 2>/dev/null || echo pane)"
		elif [ "$first" = "pane" ] || [ "$first" = "roster" ] || [ "$first" = "quota" ]; then
			pmode="$first"
		fi
		shift
	fi

	case "$pmode" in
		roster)
			preview_roster "${5:-}"
			;;
		quota)
			preview_quota
			;;
		*)
			preview_pane "${1:-}" "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}"
			;;
	esac
}

list_keymaps() {
	cat <<'EOF' | awk -F '\t' '{
		scope = $1
		key = $2
		desc = $3
		color = "\033[36m"
		if (scope == "[State]") color = "\033[33m"
		printf "%s%-8s\033[0m  \033[1m%-18s\033[0m  %s\n", color, scope, key, desc
	}'
[Popup]	j / k	Move cursor down / up
[Popup]	l / Enter	Jump to selected pane (auto marks as seen)
[Popup]	/	Open search input (Esc returns to j/k)
[Popup]	s	Toggle agy Swarm Roster & Board view
[Popup]	u	Toggle Account Quota & Credits view
[Popup]	q / Esc	Close popup
[Popup]	Ctrl-y	Quick approve (send Enter to selected pane)
[Popup]	Alt-e	Interrupt / cancel task (send Esc to selected pane)
[Popup]	Ctrl-s / Alt-d	Mark as seen (done → idle) in place
[Popup]	Tab / Ctrl-a	Toggle Agents only / All tmux panes
[Popup]	Ctrl-u / Ctrl-d	Scroll preview half-page up / down
[Popup]	PgUp / PgDn	Scroll preview half-page up / down
[Popup]	Alt-k / Alt-j	Scroll preview one line up / down
[Popup]	Ctrl-r	Refresh status, preview, and quota cache
[Popup]	x	Kill selected agent's tmux session
[Popup]	Alt-x / Ctrl-x	Kill selected pane
[Popup]	Ctrl-/	Toggle right preview panel
[Popup]	? / F1	Open keybindings & state legend
[State]	▲/◈ blocked	Pulsing red/amber — waiting for approval or input (#1)
[State]	●/◉ done	Breathing blue/cyan — finished in another pane, unread (#2)
[State]	⠋..⠏ working	Braille spinner — thinking or running tools/subagents (#3)
[State]	◌ idle	Static dim ring — waiting at prompt (#4)
EOF
}

fzf_theme_args() {
	local vals bg surf fg muted acc
	vals="$(tmux display-message -p '#{E:@theme-bg} #{E:@theme-surface} #{E:@theme-fg} #{E:@theme-muted} #{E:@theme-accent}' 2>/dev/null || true)"
	read -r bg surf fg muted acc <<<"$vals"
	if [[ "$surf" =~ ^#[0-9a-fA-F]{6}$ ]] && [[ "$fg" =~ ^#[0-9a-fA-F]{6}$ ]] && [[ "$muted" =~ ^#[0-9a-fA-F]{6}$ ]] && [[ "$acc" =~ ^#[0-9a-fA-F]{6}$ ]]; then
		printf -- '--color=bg+:%s,fg+:%s,hl:%s,hl+:%s,info:%s,prompt:%s,pointer:%s,marker:%s,spinner:%s,header:%s,border:%s,gutter:-1' \
			"$surf" "$fg" "$acc" "$acc" "$muted" "$acc" "$acc" "$acc" "$acc" "$muted" "$surf"
	fi
}

run_keymaps_finder() {
	local color_arg
	color_arg="$(fzf_theme_args || true)"
	list_keymaps | fzf \
		--ansi \
		${color_arg:+"$color_arg"} \
		--height=100% \
		--border=none \
		--margin=0 \
		--padding=0,1 \
		--layout=reverse \
		--no-scrollbar \
		--no-separator \
		--info=inline-right \
		--pointer='▌' \
		--prompt='/ ' \
		--header='j/k: move · /: find · q/l/Enter/Esc: back' \
		--bind='start:hide-input' \
		--bind='j:down,k:up,l:abort,q:abort,enter:abort,?:abort,f1:abort' \
		--bind='/:show-input+unbind(j,k,l,q,/,?)' \
		--bind='esc:transform:if [ "$FZF_INPUT_STATE" = hidden ]; then echo abort; else echo "hide-input+rebind(j,k,l,q,/,?)"; fi' || true
}

jump_to_pane() {
	local pane_id="$1"
	local target
	target="$(tmux display-message -p -t "$pane_id" '#{session_name}:#{window_id}' 2>/dev/null || true)"
	[ -n "$target" ] || return 0
	local sess="${target%%:*}"
	local win="${target#*:}"

	mark_seen_pane "$pane_id"
	tmux switch-client -t "=$sess" 2>/dev/null || true
	tmux select-window -t "$win" 2>/dev/null || true
	tmux select-pane -t "$pane_id" 2>/dev/null || true
}

pane_preview_daemon() {
	local run_dir="${1:-}"
	local self_path="${2:-}"
	[ -n "$run_dir" ] && [ -n "$self_path" ] || exit 1
	python3 - "$run_dir" "$self_path" <<'PY'
import os, re, select, shutil, signal, subprocess, sys, time, unicodedata

run_dir, self_path = sys.argv[1], sys.argv[2]
focus_file = os.path.join(run_dir, "focus")
pmode_file = os.path.join(run_dir, "pmode")
fifo_path = os.path.join(run_dir, "prev.fifo")

ANSI_RE = re.compile(r"(\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\))")

running = True
resized = True

def _stop(signum, frame):
    global running
    running = False

def _winch(signum, frame):
    global resized
    resized = True

signal.signal(signal.SIGTERM, _stop)
signal.signal(signal.SIGHUP, _stop)
signal.signal(signal.SIGINT, _stop)
signal.signal(signal.SIGWINCH, _winch)

def char_width(ch):
    o = ord(ch)
    if o < 32 or o == 127:
        return 0
    if unicodedata.combining(ch) or unicodedata.category(ch) in ("Mn", "Me", "Cf"):
        return 0
    return 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1

def wrap_ansi_line(line, max_w):
    line = line.replace("\r", "")
    if not line:
        return [""]
    out = []
    cur = []
    cur_sgr = ""
    col = 0
    for tok in ANSI_RE.split(line):
        if not tok:
            continue
        if tok.startswith("\x1b"):
            if tok.endswith("m"):
                if tok in ("\x1b[0m", "\x1b[m"):
                    cur_sgr = ""
                elif tok.startswith("\x1b[0;"):
                    cur_sgr = tok
                else:
                    cur_sgr = (cur_sgr + tok) if len(cur_sgr) < 96 else tok
                cur.append(tok)
            continue
        for ch in tok:
            if ch == "\t":
                sp = 4 - (col % 4)
                if col + sp > max_w and col > 0:
                    out.append("".join(cur) + "\x1b[0m")
                    cur = [cur_sgr] if cur_sgr else []
                    col = 0
                else:
                    cur.append(" " * sp)
                    col += sp
                continue
            cw = char_width(ch)
            if cw == 0:
                if ord(ch) >= 32:
                    cur.append(ch)
                continue
            if col + cw > max_w and col > 0:
                out.append("".join(cur) + "\x1b[0m")
                cur = [cur_sgr] if cur_sgr else []
                col = 0
            cur.append(ch)
            col += cw
    out.append("".join(cur) + "\x1b[0m")
    return out

def wrap_lines(lines, max_w):
    res = []
    for ln in lines:
        res.extend(wrap_ansi_line(ln, max_w))
    return res

def read_focus():
    try:
        raw = open(focus_file, "r", encoding="utf-8", errors="ignore").read().rstrip("\r\n")
        parts = raw.split("\t")
        while len(parts) < 6:
            parts.append("")
        return tuple(parts[:6])
    except Exception:
        return ("", "", "", "", "", "")

def read_pmode():
    try:
        pm = open(pmode_file, "r", encoding="utf-8").read().strip()
        return pm if pm in ("pane", "roster", "quota") else "pane"
    except Exception:
        return "pane"

def fetch_raw(pmode, focus, text_w):
    pane_id, label, state, target, spath, model = focus
    if pmode == "pane" and not pane_id:
        return ["\033[2mNo pane selected\033[0m"]
    env = os.environ.copy()
    env["FZF_PREVIEW_COLUMNS"] = str(text_w)
    try:
        p = subprocess.run(
            [self_path, "--preview", pmode, pane_id, label, state, target, spath, model],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            errors="ignore",
            env=env,
            timeout=1.5,
        )
        return p.stdout.splitlines()
    except Exception:
        return []

fifo_fd = os.open(fifo_path, os.O_RDWR | os.O_NONBLOCK)

pmode = read_pmode()
focus = read_focus()
follow = (pmode == "pane")
scroll_top = 0
raw_lines = []
sticky_lines = []
body_lines = []
last_frame = None
last_fetch = 0.0
last_dims = (0, 0)
need_fetch = True
need_wrap = True

def refresh_interval(pm):
    if pm == "roster":
        return 0.18
    if pm == "quota":
        return 2.0
    return 0.36

def paint(force=False):
    global last_frame, scroll_top, sticky_lines, body_lines, need_wrap, last_dims, resized
    cols, rows = shutil.get_terminal_size((90, 36))
    cols = max(20, cols)
    rows = max(4, rows)
    text_w = max(16, cols - 2)
    if (cols, rows) != last_dims:
        need_wrap = True
        last_dims = (cols, rows)
    if need_wrap:
        sticky_n = 2 if pmode in ("roster", "quota") else 0
        raw_sticky = raw_lines[:sticky_n]
        raw_body = raw_lines[sticky_n:]
        sticky_lines = []
        for sl in raw_sticky:
            wrapped_s = wrap_ansi_line(sl, text_w)
            sticky_lines.append(wrapped_s[0] if wrapped_s else "")
        body_lines = wrap_lines(raw_body, text_w)
        need_wrap = False

    body_rows = max(1, rows - len(sticky_lines))
    max_top = max(0, len(body_lines) - body_rows)
    if follow:
        scroll_top = max_top
    else:
        scroll_top = max(0, min(scroll_top, max_top))

    visible = sticky_lines + body_lines[scroll_top : scroll_top + body_rows]
    buf = ["\x1b[?25l\x1b[?2026h"]
    for r in range(rows):
        ln = visible[r] if r < len(visible) else ""
        buf.append(f"\x1b[{r + 1};1H {ln}\x1b[0m\x1b[K")
    if len(body_lines) > body_rows:
        end_idx = min(len(body_lines), scroll_top + body_rows)
        badge = f" {end_idx}/{len(body_lines)} "
        bcol = max(1, cols - len(badge) + 1)
        buf.append(f"\x1b[1;{bcol}H\x1b[2;7m{badge}\x1b[0m")
    buf.append("\x1b[?2026l")
    frame = "".join(buf)
    if force or resized or frame != last_frame:
        try:
            sys.stdout.write(frame)
            sys.stdout.flush()
        except BrokenPipeError:
            return False
        last_frame = frame
        resized = False
    return True

try:
    sys.stdout.write("\x1b[?25l\x1b[2J")
    sys.stdout.flush()
    while running and os.path.isdir(run_dir):
        now = time.monotonic()
        interval = refresh_interval(pmode)
        if resized:
            cols, rows = shutil.get_terminal_size((90, 36))
            if (cols, rows) != last_dims:
                need_fetch = True
                need_wrap = True
        if need_fetch or (now - last_fetch >= interval):
            cols, _ = shutil.get_terminal_size((90, 36))
            text_w = max(16, cols - 2)
            new_raw = fetch_raw(pmode, focus, text_w)
            if new_raw != raw_lines or need_wrap:
                raw_lines = new_raw
                need_wrap = True
            last_fetch = time.monotonic()
            need_fetch = False
            if not paint(force=resized):
                break
        elif resized:
            if not paint(force=True):
                break

        rem = max(0.02, refresh_interval(pmode) - (time.monotonic() - last_fetch))
        try:
            rlist, _, _ = select.select([fifo_fd], [], [], min(rem, 0.25))
        except InterruptedError:
            continue
        if not rlist:
            continue

        chunks = []
        while True:
            try:
                data = os.read(fifo_fd, 4096)
                if not data:
                    break
                chunks.append(data)
            except BlockingIOError:
                break
        if not chunks:
            continue

        cmds = b"".join(chunks).decode("utf-8", errors="ignore").splitlines()
        cols, rows = shutil.get_terminal_size((90, 36))
        body_rows = max(1, rows - len(sticky_lines))
        max_top = max(0, len(body_lines) - body_rows)
        scrolled = False

        for cmd in cmds:
            cmd = cmd.strip()
            if not cmd:
                continue
            if cmd == "quit":
                running = False
                break
            elif cmd == "focus":
                new_focus = read_focus()
                if new_focus[0] != focus[0]:
                    focus = new_focus
                    if pmode == "pane":
                        follow = True
                    else:
                        follow = False
                        scroll_top = 0
                    need_fetch = True
                elif new_focus != focus:
                    focus = new_focus
                    need_fetch = True
            elif cmd == "mode":
                new_pm = read_pmode()
                if new_pm != pmode:
                    pmode = new_pm
                    if pmode == "pane":
                        follow = True
                    else:
                        follow = False
                        scroll_top = 0
                    need_fetch = True
            elif cmd == "refresh":
                need_fetch = True
            elif cmd == "up":
                cur_t = max_top if follow else scroll_top
                scroll_top = max(0, cur_t - 1)
                follow = False
                scrolled = True
            elif cmd == "down":
                cur_t = max_top if follow else scroll_top
                scroll_top = min(max_top, cur_t + 1)
                follow = (pmode == "pane" and scroll_top >= max_top)
                scrolled = True
            elif cmd == "half-up":
                step = max(1, body_rows // 2)
                cur_t = max_top if follow else scroll_top
                scroll_top = max(0, cur_t - step)
                follow = False
                scrolled = True
            elif cmd == "half-down":
                step = max(1, body_rows // 2)
                cur_t = max_top if follow else scroll_top
                scroll_top = min(max_top, cur_t + step)
                follow = (pmode == "pane" and scroll_top >= max_top)
                scrolled = True
            elif cmd == "top":
                scroll_top = 0
                follow = False
                scrolled = True
            elif cmd == "bottom":
                scroll_top = max_top
                follow = (pmode == "pane")
                scrolled = True

        if scrolled and not need_fetch:
            if not paint():
                break
finally:
    try:
        os.close(fifo_fd)
    except Exception:
        pass
    try:
        sys.stdout.write("\x1b[?2026l\x1b[0m\x1b[?25h")
        sys.stdout.flush()
    except Exception:
        pass
PY
}

pane_quota_daemon() {
	local run_dir="${1:-}"
	local inner_sock="${2:-}"
	local extra_h="${3:-8}"
	[ -n "$run_dir" ] || exit 1
	python3 - "$run_dir" "$AGY_ACCOUNTS_CACHE" "$QUOTA_CACHE" "$CREDITS_CACHE" "$CODEX_ACCOUNTS_CACHE" "$CODEX_QUOTA_CACHE" "$CLAUDE_QUOTA_CACHE" "$QUOTA_ERR" "$QUOTA_LOCK" <<'PY'
import glob, json, os, select, shutil, signal, subprocess, sys, time
from datetime import datetime

run_dir, agy_acc_p, qp, cp, cx_acc_p, cxp, clp, ep, lp = sys.argv[1:10]
rows_cache = os.path.join(run_dir, "rows")
focus_file = os.path.join(run_dir, "focus")
fifo_path = os.path.join(run_dir, "quota.fifo")

running = True
resized = True

def _stop(signum, frame):
    global running
    running = False

def _winch(signum, frame):
    global resized
    resized = True

signal.signal(signal.SIGTERM, _stop)
signal.signal(signal.SIGHUP, _stop)
signal.signal(signal.SIGINT, _stop)
signal.signal(signal.SIGWINCH, _winch)

def trunc(s, n):
    s = (s or "").replace("\r", " ").replace("\n", " ").strip()
    if n <= 0:
        return ""
    if len(s) <= n:
        return s
    return (s[: max(1, n - 2)] + "..") if n > 2 else s[:n]

def short_email(em, all_emails):
    local, sep, _ = (em or "").partition("@")
    if not sep:
        return em or ""
    same = sum(1 for x in all_emails if (x or "").partition("@")[0].lower() == local.lower())
    return local if same <= 1 else em

def fmt_tok(n):
    if n >= 1_000_000:
        return f"{n / 1_000_000:.2f}M"
    if n >= 1_000:
        return f"{n / 1_000:.1f}k"
    return str(n)

def parse_reset_ts(iso):
    if not iso or iso.startswith("1970-01-01"):
        return None
    try:
        return datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp()
    except Exception:
        return None

def cd_ts(ts, now_ts):
    if ts is None:
        return ""
    d = int(ts - now_ts)
    if d <= 0: return "now"
    if d < 3600: return f"{max(1, d // 60)}m"
    if d < 86400: return f"{d // 3600}h{(d % 3600) // 60:02d}m"
    return f"{d // 86400}d{(d % 86400) // 3600}h"

def win_label(mins):
    if not mins: return "win"
    if mins <= 360: return f"{mins // 60}h"
    if mins <= 1440: return "1d"
    if mins == 10080: return "wk"
    return f"{mins // 1440}d"

def bar(p, n):
    p = max(0, min(100, int(p)))
    f = int(round(p * n / 100.0))
    c = "\033[32m" if p >= 50 else ("\033[33m" if p >= 20 else "\033[31m")
    return f"{c}{'█' * f}\033[2m{'░' * (n - f)}\033[0m"

def ctx_bar(p, n):
    p = max(0, min(100, int(p)))
    f = int(round(p * n / 100.0))
    c = "\033[31m" if p >= 80 else ("\033[33m" if p >= 55 else "\033[36m")
    return f"{c}{'█' * f}\033[2m{'░' * (n - f)}\033[0m"

def load_json(p):
    try:
        with open(p, encoding="utf-8") as fh:
            return json.load(fh), max(0, int(time.time() - os.path.getmtime(p)))
    except Exception:
        return None, None

def eval_bucket(b, now_ts):
    if b.get("disabled"):
        return ("disabled", 0, None)
    fr = b.get("remaining_fraction")
    p = max(0, min(100, int(round(fr * 100)))) if isinstance(fr, (int, float)) else 0
    rts = parse_reset_ts(b.get("reset_time") or "")
    if rts is not None and now_ts >= rts:
        return ("reset", p, rts)
    if p > 0:
        return ("avail", p, rts)
    return ("exhausted", 0, rts)

def eval_group(g, now_ts):
    bs = [eval_bucket(b, now_ts) for b in (g.get("buckets") or []) if not b.get("disabled")]
    if not bs:
        return ("disabled", 0, None)
    ex = [s for s in bs if s[0] == "exhausted"]
    if ex:
        rts = [s[2] for s in ex if s[2] is not None]
        return ("exhausted", 0, max(rts) if rts else None)
    if any(s[0] == "reset" for s in bs):
        return ("reset", None, None)
    return ("avail", min(s[1] for s in bs), None)

def eval_agy_account(acc, now_ts):
    groups = acc.get("groups")
    if not isinstance(groups, list):
        return ("unsynced", [], None)
    gstats = []
    ready = False
    soonest = None
    for g in groups:
        gn = (g.get("name") or "?").lower()
        tag = "G" if "gemini" in gn else ("C" if ("claude" in gn or "gpt" in gn or "3p" in gn) else ((g.get("name") or "?")[0].upper()))
        st = eval_group(g, now_ts)
        gstats.append((tag, st))
        if st[0] in ("avail", "reset"):
            ready = True
        elif st[0] == "exhausted" and st[2] is not None:
            soonest = st[2] if soonest is None else min(soonest, st[2])
    return ("ready" if ready else "exhausted", gstats, soonest)

def read_focus():
    try:
        raw = open(focus_file, "r", encoding="utf-8", errors="ignore").read().rstrip("\r\n")
        parts = raw.split("\t")
        while len(parts) < 6:
            parts.append("")
        return tuple(parts[:6])
    except Exception:
        return ("", "", "", "", "", "")

def read_active_agents():
    active = set()
    try:
        with open(rows_cache, encoding="utf-8", errors="ignore") as fh:
            for ln in fh:
                parts = ln.rstrip("\n").split("\t")
                if len(parts) >= 8 and parts[7] != "pane":
                    active.add(parts[6])
    except Exception:
        pass
    return active

def read_git_branch(path_str):
    if not path_str:
        return ""
    cur = os.path.realpath(os.path.expanduser(path_str))
    for _ in range(6):
        head = os.path.join(cur, ".git", "HEAD")
        if os.path.isfile(head):
            try:
                txt = open(head, encoding="utf-8", errors="ignore").read().strip()
                if txt.startswith("ref: refs/heads/"):
                    return txt[len("ref: refs/heads/"):]
                return txt[:7]
            except Exception:
                return ""
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return ""

def read_agy_context(spath):
    if not spath:
        return None
    expanded = os.path.expanduser(spath)
    real_target = os.path.realpath(expanded)
    lc_path = os.path.expanduser("~/.gemini/antigravity-cli/cache/last_conversations.json")
    conv_id = None
    if os.path.isfile(lc_path):
        try:
            lc = json.load(open(lc_path, encoding="utf-8"))
            if expanded in lc:
                conv_id = lc[expanded]
            else:
                for k, v in lc.items():
                    if os.path.realpath(os.path.expanduser(k)) == real_target:
                        conv_id = v
                        break
        except Exception:
            pass
    if not conv_id:
        return None
    tpath = os.path.expanduser(f"~/.gemini/antigravity-cli/brain/{conv_id}/.system_generated/logs/transcript.jsonl")
    if not os.path.isfile(tpath):
        return None
    try:
        with open(tpath, "rb") as tf:
            tf.seek(0, os.SEEK_END)
            sz = tf.tell()
            tf.seek(max(0, sz - 65536))
            lines = tf.read().decode("utf-8", errors="ignore").splitlines()
        for ln in reversed(lines):
            ln = ln.strip()
            if not ln.startswith("{"):
                continue
            try:
                obj = json.loads(ln)
            except Exception:
                continue
            if obj.get("type") == "PLANNER_RESPONSE" and isinstance(obj.get("input_tokens"), int):
                in_tok = obj.get("input_tokens") or 0
                cache_tok = obj.get("cache_read_tokens") or 0
                out_tok = obj.get("output_tokens") or 0
                mod = obj.get("model") or ""
                ctx_max = 200_000 if "claude" in mod.lower() else 1_000_000
                return {
                    "model": mod,
                    "input_tokens": in_tok,
                    "cache_read_tokens": cache_tok,
                    "output_tokens": out_tok,
                    "ctx_max": ctx_max,
                }
    except Exception:
        pass
    return None

def read_connectors(pane_id):
    if not pane_id:
        return []
    short_tty = ""
    try:
        tty_raw = subprocess.check_output(
            ["tmux", "display-message", "-p", "-t", pane_id, "#{pane_tty}"],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=0.3,
        ).strip()
        short_tty = tty_raw.removeprefix("/dev/")
    except Exception:
        pass
    if not short_tty:
        return []

    tty_procs = ""
    try:
        ps_out = subprocess.check_output(
            ["ps", "-t", short_tty, "-o", "args="],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=0.3,
        )
        tty_procs = ps_out.lower()
    except Exception:
        return []

    found = []
    mcp_cfg = os.path.expanduser("~/.gemini/config/mcp_config.json")
    if os.path.isfile(mcp_cfg):
        try:
            servers = (json.load(open(mcp_cfg, encoding="utf-8")).get("mcpServers") or {})
            for name, cfg in servers.items():
                if not isinstance(cfg, dict) or cfg.get("disabled"):
                    continue
                tokens = [name.lower()]
                for a in (cfg.get("args") or []):
                    if isinstance(a, str) and len(a) >= 4 and not a.startswith("-"):
                        tokens.append(a.lower())
                if any(tok in tty_procs for tok in tokens):
                    tdir = os.path.expanduser(f"~/.gemini/antigravity-cli/mcp/{name}")
                    tcnt = len(glob.glob(os.path.join(tdir, "*.json"))) if os.path.isdir(tdir) else 0
                    found.append((name, "active", tcnt))
        except Exception:
            pass
    return found

def sec_hdr(title, right_meta, color, w):
    left = f"{color}\033[1m{title}\033[0m"
    if not right_meta:
        return left
    rm = trunc(right_meta, max(6, w - len(title) - 2))
    gap = max(1, w - len(title) - len(rm))
    return f"{left}{' ' * gap}\033[2m{rm}\033[0m"

def build_sections(w):
    now_ts = time.time()
    pane_id, label, state, target, spath, model = read_focus()

    # ── 1. CONTEXT (top third) ────────────────────────────────────────────────
    sec_ctx = []
    ctx_meta = f"{label} · {target}" if label and target else (label or target)
    sec_ctx.append(sec_hdr("CONTEXT", ctx_meta, "\033[36m", w))
    if spath:
        br = read_git_branch(spath)
        br_s = f" \033[33m({br})\033[0m" if br else ""
        path_budget = max(12, w - (len(br) + 4 if br else 2))
        sec_ctx.append(f"  \033[2m{trunc(spath, path_budget)}\033[0m{br_s}")
    ctx = read_agy_context(spath) if label == "agy" else None
    if ctx:
        in_tok = ctx["input_tokens"]
        cache_tok = ctx["cache_read_tokens"]
        total_ctx = in_tok + cache_tok
        ctx_max = ctx["ctx_max"]
        pct = min(100, int(round(total_ctx * 100.0 / max(1, ctx_max))))
        cache_pct = min(100, int(round(cache_tok * 100.0 / max(1, total_ctx)))) if total_ctx > 0 else 0
        mod_s = ctx["model"] or model
        if mod_s:
            sec_ctx.append(f"  \033[1m{trunc(mod_s, w - 2)}\033[0m")
        tok_s = f"{fmt_tok(total_ctx)}/{fmt_tok(ctx_max)}"
        bw_ctx = max(8, min(16, w - len(tok_s) - 9))
        sec_ctx.append(f"  {ctx_bar(pct, bw_ctx)} \033[1m{pct:>2}%\033[0m \033[2m{tok_s}\033[0m")
        sec_ctx.append(f"  \033[2mcache {cache_pct}% · out {fmt_tok(ctx['output_tokens'])}\033[0m")
    elif model:
        sec_ctx.append(f"  \033[1m{trunc(model, w - 2)}\033[0m")
    else:
        sec_ctx.append("  \033[2mNo token telemetry\033[0m")

    # ── 2. CONNECTORS (middle third) ──────────────────────────────────────────
    conns = read_connectors(pane_id)
    sec_conn = [sec_hdr("CONNECTORS", f"{len(conns)} MCP", "\033[34m", w)]
    if not conns:
        sec_conn.append("  \033[2mNo active connectors\033[0m")
    else:
        for name, st, tcnt in conns[:8]:
            dot = "\033[32m●\033[0m" if st == "active" else "\033[2m○\033[0m"
            t_s = f"{tcnt} tools" if tcnt > 0 else st
            nm_w = max(8, w - len(t_s) - 5)
            sec_conn.append(f"  {dot} \033[1m{trunc(name, nm_w):<{nm_w}}\033[0m \033[2m{t_s}\033[0m")

    # ── 3. QUOTA (bottom third — per-account logged-in view) ──────────────────
    sec_quota = []
    active = read_active_agents()
    agy_ledger, agy_l_age = load_json(agy_acc_p)
    q, q_age = load_json(qp)
    c, _ = load_json(cp)
    cx_ledger, cxl_age = load_json(cx_acc_p)
    cx, cx_age = load_json(cxp)
    cl, _ = load_json(clp)

    agy_accts = (agy_ledger.get("accounts") if isinstance(agy_ledger, dict) and isinstance(agy_ledger.get("accounts"), dict) else {})
    active_em = (agy_ledger.get("active_email") or "").strip() if isinstance(agy_ledger, dict) else ""
    all_ems = list(agy_accts.keys())
    agy_evals = {}
    ready_cnt = 0
    unk_cnt = 0
    for em, info in agy_accts.items():
        if isinstance(info, dict):
            ev = eval_agy_account(info, now_ts)
            agy_evals[em] = ev
            if ev[0] == "ready":
                ready_cnt += 1
            elif ev[0] == "unsynced":
                unk_cnt += 1

    fetching = os.path.isdir(lp)
    act_entry = agy_accts.get(active_em) if active_em else None
    act_upd = act_entry.get("updated_at") if isinstance(act_entry, dict) else None
    age = max(0, int(now_ts - act_upd)) if isinstance(act_upd, (int, float)) else (q_age if q_age is not None else (agy_l_age if agy_l_age is not None else cx_age))

    info_parts = []
    if agy_accts:
        r_tag = f"{ready_cnt}/{len(agy_accts)} ready"
        if unk_cnt > 0:
            r_tag += f" · {unk_cnt}?"
        info_parts.append(r_tag)
    if age is not None:
        info_parts.append(f"{age}s" if age < 60 else (f"{age // 60}m" if age < 3600 else f"{age // 3600}h"))
    if fetching:
        info_parts.append("⟳")

    sec_quota.append(sec_hdr("QUOTA", " · ".join(info_parts), "\033[35m", w))
    bw = max(6, min(10, w - 25))

    _raw_cx = (cx_ledger.get("accounts") if isinstance(cx_ledger, dict) and isinstance(cx_ledger.get("accounts"), dict) else {})
    cx_accts = {k: v for k, v in _raw_cx.items() if isinstance(v, dict)}
    if any(k != "default" for k in cx_accts):
        cx_accts.pop("default", None)
    cx_act = (cx_ledger.get("active_email") or "").strip() if isinstance(cx_ledger, dict) else ""
    if cx_act not in cx_accts and cx_accts:
        cx_act = next(iter(cx_accts.keys()))

    if not agy_accts and q is None and not cx_accts and cx is None and not (active & {"agy", "codex", "claude"}):
        sec_quota.append("  \033[2m" + ("syncing accounts..." if fetching else "No active agents") + "\033[0m")
        return sec_ctx, sec_conn, sec_quota

    # 3a. agy accounts (active with full bars + inactive 1-line summaries)
    if agy_accts or q is not None or "agy" in active:
        act_groups = (act_entry or {}).get("groups") if isinstance(act_entry, dict) else None
        if not isinstance(act_groups, list) and isinstance(q, dict):
            act_groups = ((q.get("command") or {}).get("data") or {}).get("groups")
        act_cred = (act_entry or {}).get("credits") if isinstance(act_entry, dict) else None
        if act_cred is None and isinstance(c, dict):
            act_cred = ((c.get("command") or {}).get("data") or {}).get("remaining_credits")

        act_lbl = short_email(active_em, all_ems) if active_em else ""
        if act_lbl:
            ast = agy_evals.get(active_em, ("ready", [], None))[0]
            dot = "\033[32m●\033[0m" if ast == "ready" else ("\033[31m●\033[0m" if ast == "exhausted" else "\033[33m●\033[0m")
            cred_s = f"cr {act_cred}" if isinstance(act_cred, (int, float)) and act_cred > 0 else ""
            lbl_budget = max(8, w - 8 - (len(cred_s) + 1 if cred_s else 0))
            lbl_t = trunc(act_lbl, lbl_budget)
            if cred_s:
                gap = max(1, w - 8 - len(lbl_t) - len(cred_s))
                sec_quota.append(f"\033[1;36m󱓞 agy\033[0m {dot} \033[1m{lbl_t}\033[0m{' ' * gap}\033[2m{cred_s}\033[0m")
            else:
                sec_quota.append(f"\033[1;36m󱓞 agy\033[0m {dot} \033[1m{lbl_t}\033[0m")
        else:
            sec_quota.append("\033[1;36m󱓞 agy\033[0m")

        if not isinstance(act_groups, list):
            err_hint = ""
            if ep and os.path.isfile(ep):
                try:
                    raw_e = open(ep, encoding="utf-8").read().strip()
                    err_hint = raw_e.split("\t", 1)[1] if "\t" in raw_e else raw_e
                except Exception:
                    pass
            if err_hint:
                sec_quota.append(f"  \033[33m{trunc(err_hint, w - 2)}\033[0m")
            else:
                sec_quota.append("  \033[2m" + ("loading..." if fetching else "no data yet") + "\033[0m")
        else:
            for g in act_groups:
                name = ((g.get("name") or "?").split() or ["?"])[0][:6]
                bs = sorted(g.get("buckets") or [], key=lambda b: 0 if b.get("window") == "weekly" else 1)
                for i, b in enumerate(bs):
                    win = b.get("window") or "?"
                    lab = "wk" if win == "weekly" else win
                    bst, p, rts = eval_bucket(b, now_ts)
                    nm = f"\033[1m{name:<6}\033[0m" if i == 0 else " " * 6
                    if bst == "disabled":
                        sec_quota.append(f"  {nm} \033[2m{lab:<3} {'─' * bw}  off\033[0m")
                    elif bst == "reset":
                        sec_quota.append(f"  {nm} \033[2m{lab:<3}\033[0m \033[36m{'▒' * bw} ↻ rst\033[0m")
                    else:
                        pc = "\033[32m" if p >= 50 else ("\033[33m" if p >= 20 else "\033[31m")
                        cds = "full" if rts is None else cd_ts(rts, now_ts)
                        sec_quota.append(f"  {nm} \033[2m{lab:<3}\033[0m {bar(p, bw)} {pc}{p:>3}%\033[0m \033[2m{cds}\033[0m")

        # Compact 1-line rows for inactive tracked agy accounts
        other_ems = [k for k in agy_accts.keys() if k != active_em]
        def _other_sort(em):
            st, _, soon = agy_evals.get(em, ("unsynced", [], None))
            ord_m = {"ready": 0, "exhausted": 1, "unsynced": 2}
            ls = -(agy_accts[em].get("last_seen_at") or 0)
            return (ord_m.get(st, 9), soon or 1e18, ls, em)
        for em in sorted(other_ems, key=_other_sort):
            st, gstats, soonest = agy_evals.get(em, ("unsynced", [], None))
            if st == "unsynced":
                dot = "\033[2m○\033[0m"
                s_plain = "? sync"
                s_fmt = "\033[2m? sync\033[0m"
            elif st == "exhausted":
                dot = "\033[31m○\033[0m"
                cds = cd_ts(soonest, now_ts) if soonest else "—"
                s_plain = f"0% · {cds}"
                s_fmt = f"\033[31m0%\033[0m \033[2m· {cds}\033[0m"
            else:
                dot = "\033[32m○\033[0m"
                if gstats and all(gs[1][0] == "reset" for gs in gstats):
                    s_plain = "↻ reset"
                    s_fmt = "\033[36m↻ reset\033[0m"
                else:
                    pf, pp = [], []
                    for tag, (gst, gp, _) in gstats:
                        if gst == "avail":
                            pc = "\033[32m" if gp >= 50 else ("\033[33m" if gp >= 20 else "\033[31m")
                            pf.append(f"\033[2m{tag}:\033[0m{pc}{gp}%\033[0m")
                            pp.append(f"{tag}:{gp}%")
                        elif gst == "reset":
                            pf.append(f"\033[2m{tag}:\033[36m↻\033[0m")
                            pp.append(f"{tag}:↻")
                        elif gst == "exhausted":
                            pf.append(f"\033[2m{tag}:\033[31m0%\033[0m")
                            pp.append(f"{tag}:0%")
                    s_fmt = " ".join(pf) if pf else "\033[32mready\033[0m"
                    s_plain = " ".join(pp) if pp else "ready"
            nm_budget = max(8, w - 5 - len(s_plain))
            nm = trunc(short_email(em, all_ems), nm_budget)
            gap = max(1, w - 4 - len(nm) - len(s_plain))
            sec_quota.append(f"  {dot} \033[2m{nm}\033[0m{' ' * gap}{s_fmt}")

    # 3b. codex accounts
    if cx_accts or cx is not None or "codex" in active:
        cx_entry = cx_accts.get(cx_act) if cx_act else None
        cx_rl = (cx_entry or {}).get("rateLimits") if isinstance(cx_entry, dict) else ((cx or {}).get("rateLimits") or {})
        cx_plan = (cx_entry or {}).get("planType") or cx_rl.get("planType") or ""
        cx_em = short_email((cx_entry or {}).get("email") or "", list(cx_accts.keys())) if isinstance(cx_entry, dict) else ""
        meta = " · ".join(x for x in (cx_em, cx_plan) if x)
        sec_quota.append("\033[1;32m󰚩 codex\033[0m" + (f" \033[2m· {trunc(meta, max(8, w - 10))}\033[0m" if meta else ""))
        if not cx_rl:
            sec_quota.append("  \033[2m" + ("loading..." if fetching else "no data yet") + "\033[0m")
        else:
            wins = [x for x in (cx_rl.get("secondary"), cx_rl.get("primary")) if isinstance(x, dict)]
            if not wins:
                sec_quota.append("  \033[2munlimited / no rate limit\033[0m")
            for x in wins:
                used = x.get("usedPercent") or 0
                rem = max(0, min(100, int(round(100 - used))))
                lab = win_label(x.get("windowDurationMins"))
                rts = x.get("resetsAt")
                if isinstance(rts, (int, float)) and now_ts >= rts:
                    sec_quota.append(f"         \033[2m{lab:<3}\033[0m \033[36m{'▒' * bw} ↻ rst\033[0m")
                else:
                    pc = "\033[32m" if rem >= 50 else ("\033[33m" if rem >= 20 else "\033[31m")
                    sec_quota.append(f"         \033[2m{lab:<3}\033[0m {bar(rem, bw)} {pc}{rem:>3}%\033[0m \033[2m{cd_ts(rts, now_ts)}\033[0m")
        for ck in sorted(k for k in cx_accts.keys() if k != cx_act):
            ci = cx_accts[ck]
            crl = ci.get("rateLimits") or {}
            cwins = [x for x in (crl.get("secondary"), crl.get("primary")) if isinstance(x, dict)]
            if not cwins:
                dot, sp, sf = "\033[32m○\033[0m", "ok", "\033[32mok\033[0m"
            else:
                rems = []
                resets = []
                any_rst = False
                for x in cwins:
                    rts = x.get("resetsAt")
                    if isinstance(rts, (int, float)) and now_ts >= rts:
                        any_rst = True
                    else:
                        rems.append(max(0, min(100, int(round(100 - (x.get("usedPercent") or 0))))))
                        if isinstance(rts, (int, float)):
                            resets.append(rts)
                if any_rst and (not rems or min(rems) > 0):
                    dot, sp, sf = "\033[32m○\033[0m", "↻ reset", "\033[36m↻ reset\033[0m"
                elif rems and min(rems) <= 0:
                    cds = cd_ts(min(resets), now_ts) if resets else "—"
                    dot, sp, sf = "\033[31m○\033[0m", f"0% · {cds}", f"\033[31m0%\033[0m \033[2m· {cds}\033[0m"
                else:
                    mp = min(rems) if rems else 100
                    pc = "\033[32m" if mp >= 50 else ("\033[33m" if mp >= 20 else "\033[31m")
                    dot, sp, sf = "\033[32m○\033[0m", f"{mp}%", f"{pc}{mp}%\033[0m"
            nm = trunc(short_email(ci.get("email") or ck, list(cx_accts.keys())), max(8, w - 5 - len(sp)))
            gap = max(1, w - 4 - len(nm) - len(sp))
            sec_quota.append(f"  {dot} \033[2m{nm}\033[0m{' ' * gap}{sf}")

    # 3c. claude (when active in a pane)
    if "claude" in active:
        sec_quota.append("\033[1;33m󰜡 claude\033[0m")
        if cl is None:
            sec_quota.append("  \033[2m" + ("loading..." if fetching else "no data yet") + "\033[0m")
        elif cl.get("status") == "ok" and isinstance(cl.get("data"), dict):
            d = cl["data"]
            lim, rem_usd, usg = d.get("limit"), d.get("limit_remaining"), d.get("usage")
            if isinstance(lim, (int, float)) and lim > 0 and isinstance(rem_usd, (int, float)):
                pct = max(0, min(100, int(round(rem_usd * 100 / lim))))
                pc = "\033[32m" if pct >= 50 else ("\033[33m" if pct >= 20 else "\033[31m")
                sec_quota.append(f"      \033[2mkey\033[0m {bar(pct, bw)} {pc}{pct:>3}%\033[0m \033[2m${rem_usd:.2f}\033[0m")
            elif isinstance(usg, (int, float)):
                sec_quota.append(f"  \033[2mOpenRouter used ${usg:.2f}\033[0m")
            else:
                sec_quota.append("  \033[2mOpenRouter unlimited\033[0m")
        elif cl.get("source") == "openrouter":
            st = cl.get("status", "err")
            msg = "key expired/401" if st == "http_401" else st
            sec_quota.append(f"  \033[2mOpenRouter · {msg}\033[0m")
        else:
            sec_quota.append("  \033[2mOAuth not signed in\033[0m")

    return sec_ctx, sec_conn, sec_quota

fifo_fd = os.open(fifo_path, os.O_RDWR | os.O_NONBLOCK)
last_frame = None

try:
    sys.stdout.write("\x1b[?25l\x1b[2J")
    sys.stdout.flush()
    while running and os.path.isdir(run_dir):
        cols, rows = shutil.get_terminal_size((42, 38))
        w = max(24, cols - 2)
        rule = "\033[2m" + ("─" * max(12, w)) + "\033[0m"
        s_ctx, s_conn, s_quota = build_sections(w)

        # Divide height evenly into 3 thirds (with 2 hairline dividers), expanding Quota safely if needed
        avail = max(3, rows - 2)
        min_ctx = min(len(s_ctx), max(4, avail // 4))
        min_conn = min(len(s_conn), max(2, avail // 4))
        max_q = max(avail // 3, avail - min_ctx - min_conn)
        h3 = max(avail // 3, min(len(s_quota), max_q))
        rem = max(2, avail - h3)
        h1 = max(rem // 2, min(len(s_ctx), rem - min_conn))
        h2 = max(1, rem - h1)

        def pad_sec(arr, h):
            return (arr[:h] + [""] * max(0, h - len(arr)))

        lines = pad_sec(s_ctx, h1) + [rule] + pad_sec(s_conn, h2) + [rule] + pad_sec(s_quota, h3)

        buf = ["\x1b[?25l\x1b[?2026h"]
        for r in range(rows):
            ln = lines[r] if r < len(lines) else ""
            buf.append(f"\x1b[{r + 1};1H {ln}\x1b[0m\x1b[K")
        buf.append("\x1b[?2026l")
        frame = "".join(buf)
        if resized or frame != last_frame:
            try:
                sys.stdout.write(frame)
                sys.stdout.flush()
            except BrokenPipeError:
                break
            last_frame = frame
            resized = False

        try:
            rlist, _, _ = select.select([fifo_fd], [], [], 2.0)
        except InterruptedError:
            continue
        if rlist:
            chunks = []
            while True:
                try:
                    data = os.read(fifo_fd, 4096)
                    if not data:
                        break
                    chunks.append(data)
                except BlockingIOError:
                    break
            if b"quit" in b"".join(chunks):
                break
finally:
    try:
        os.close(fifo_fd)
    except Exception:
        pass
    try:
        sys.stdout.write("\x1b[?2026l\x1b[0m\x1b[?25h")
        sys.stdout.flush()
    except Exception:
        pass
PY
}

pane_skills_daemon() {
	local run_dir="${1:-}"
	local once_flag="${2:-}"
	[ -n "$run_dir" ] || exit 1
	python3 - "$run_dir" "$once_flag" <<'PY'
import json, os, re, select, shutil, signal, sys, time
try:
    import tomllib
except Exception:
    tomllib = None

run_dir = sys.argv[1]
once_mode = (len(sys.argv) > 2 and sys.argv[2] == "--once")
focus_file = os.path.join(run_dir, "focus")
fifo_path = os.path.join(run_dir, "skills.fifo")

running = True
resized = True

def _stop(signum, frame):
    global running
    running = False

def _winch(signum, frame):
    global resized
    resized = True

signal.signal(signal.SIGTERM, _stop)
signal.signal(signal.SIGHUP, _stop)
signal.signal(signal.SIGINT, _stop)
signal.signal(signal.SIGWINCH, _winch)

NAME_RE = re.compile(r"^name:\s*(.+)$", re.MULTILINE)
SLASH_RE = re.compile(r"^disable-model-invocation:\s*true\b", re.MULTILINE | re.IGNORECASE)
SKILL_PATH_RE = re.compile(r"/([^/\s\"']+)/SKILL\.md\b")
USER_SLASH_RE = re.compile(r"^/([a-zA-Z0-9_:-]+)")

PLUGIN_SHORT = {
    "oh-my-claudecode": "omc",
    "mattpocock-skills": "mattpocock",
    "taste-skill": "taste",
    "ui-ux-pro-max": "ui-ux",
}

def trunc(s, n):
    s = (s or "").replace("\r", " ").replace("\n", " ").strip()
    if n <= 0:
        return ""
    if len(s) <= n:
        return s
    return (s[: max(1, n - 2)] + "..") if n > 2 else s[:n]

def sec_hdr(title, right_meta, color, w):
    left = f"{color}\033[1m{title}\033[0m"
    if not right_meta:
        return left
    rm = trunc(right_meta, max(6, w - len(title) - 2))
    gap = max(1, w - len(title) - len(rm))
    return f"{left}{' ' * gap}\033[2m{rm}\033[0m"

def read_focus():
    try:
        raw = open(focus_file, "r", encoding="utf-8", errors="ignore").read().rstrip("\r\n")
        parts = raw.split("\t")
        while len(parts) < 6:
            parts.append("")
        return tuple(parts[:6])
    except Exception:
        return ("", "", "", "", "", "")

def parse_skill_md(skill_md_path, fallback_dir):
    name = fallback_dir
    slash_only = False
    try:
        with open(skill_md_path, "rb") as f:
            head = f.read(512).decode("utf-8", errors="ignore")
        if head.startswith("---"):
            parts = head.split("---", 2)
            fm = parts[1] if len(parts) >= 2 else head
            m = NAME_RE.search(fm)
            if m:
                cand = m.group(1).strip().strip("'\"")
                if cand:
                    name = cand
            if SLASH_RE.search(fm):
                slash_only = True
    except Exception:
        pass
    return name, slash_only

def scan_skills_dir(dir_path, seen_reals=None, disabled_reals=None):
    out = []
    if not dir_path or not os.path.isdir(dir_path):
        return out
    try:
        entries = list(os.scandir(dir_path))
    except Exception:
        return out
    for ent in entries:
        try:
            if not ent.is_dir(follow_symlinks=True):
                continue
            smd = os.path.join(ent.path, "SKILL.md")
            if not os.path.isfile(smd):
                continue
            rp = os.path.realpath(smd)
            if seen_reals is not None:
                if rp in seen_reals:
                    continue
                seen_reals.add(rp)
            nm, slash_only = parse_skill_md(smd, ent.name)
            is_dis = bool(disabled_reals and rp in disabled_reals)
            out.append({
                "name": nm,
                "dir": ent.name,
                "slash_only": slash_only,
                "disabled": is_dis,
                "real": rp,
            })
        except Exception:
            pass
    out.sort(key=lambda x: x["name"].lower())
    return out

def load_codex_disabled():
    dis = set()
    cfg_p = os.path.expanduser("~/.codex/config.toml")
    if not tomllib or not os.path.isfile(cfg_p):
        return dis
    try:
        with open(cfg_p, "rb") as f:
            cfg = tomllib.load(f)
        for item in ((cfg.get("skills") or {}).get("config") or []):
            if isinstance(item, dict) and item.get("enabled") is False:
                p = item.get("path")
                if isinstance(p, str) and p:
                    dis.add(os.path.realpath(os.path.expanduser(p)))
    except Exception:
        pass
    return dis

def count_plugin_skills(pdir):
    seen = set()
    cand_dirs = [os.path.join(pdir, "skills")]
    has_default = False
    if os.path.isdir(cand_dirs[0]):
        found = scan_skills_dir(cand_dirs[0], seen)
        if found:
            has_default = True
            return found
    if not has_default:
        for mf in (os.path.join(pdir, ".claude-plugin", "plugin.json"), os.path.join(pdir, "plugin.json")):
            if not os.path.isfile(mf):
                continue
            try:
                mdata = json.load(open(mf, encoding="utf-8"))
                sref = mdata.get("skills")
                refs = [sref] if isinstance(sref, str) else (sref if isinstance(sref, list) else [])
                found = []
                for r in refs:
                    if not isinstance(r, str):
                        continue
                    sd = os.path.normpath(os.path.join(pdir, r))
                    if os.path.isdir(sd):
                        found.extend(scan_skills_dir(sd, seen))
                if found:
                    return found
            except Exception:
                pass
    return []

def scan_global_inventory():
    home = os.path.expanduser("~")

    # 1. agy user skills (dedup ~/.gemini/config/skills + ~/.agents/skills)
    agy_seen = set()
    agy_user = []
    for d in (os.path.join(home, ".gemini", "config", "skills"), os.path.join(home, ".agents", "skills")):
        agy_user.extend(scan_skills_dir(d, agy_seen))
    agy_user.sort(key=lambda x: x["name"].lower())

    # 2. claude user skills
    claude_user = scan_skills_dir(os.path.join(home, ".claude", "skills"), set())

    # 3. codex user skills (+ disabled paths from config.toml)
    codex_dis = load_codex_disabled()
    codex_user = scan_skills_dir(os.path.join(home, ".codex", "skills"), set(), codex_dis)

    # 4. agy plugins (~/.gemini/config/plugins + config.json enabled flag)
    plugins_cfg = {}
    cfg_p = os.path.join(home, ".gemini", "config", "config.json")
    if os.path.isfile(cfg_p):
        try:
            plugins_cfg = (json.load(open(cfg_p, encoding="utf-8")).get("plugins") or {})
        except Exception:
            plugins_cfg = {}

    enabled_plugins = []
    disabled_plugins = []
    plugin_skill_names = {}
    p_root = os.path.join(home, ".gemini", "config", "plugins")
    if os.path.isdir(p_root):
        try:
            for ent in sorted(os.scandir(p_root), key=lambda e: e.name.lower()):
                if not ent.is_dir(follow_symlinks=True):
                    continue
                pname = ent.name
                pcfg = plugins_cfg.get(pname) if isinstance(plugins_cfg.get(pname), dict) else {}
                if pcfg.get("enabled") is False:
                    disabled_plugins.append(pname)
                    continue
                pskills = count_plugin_skills(ent.path)
                enabled_plugins.append((pname, len(pskills)))
                for s in pskills:
                    plugin_skill_names[s["dir"].lower()] = s["name"]
                    plugin_skill_names[s["name"].lower()] = s["name"]
                    plugin_skill_names[f"{pname}:{s['name']}".lower()] = s["name"]
        except Exception:
            pass
    enabled_plugins.sort(key=lambda x: (-x[1], x[0].lower()))
    disabled_plugins.sort(key=str.lower)

    # 5. agy built-in skills
    builtin_skills = scan_skills_dir(os.path.join(home, ".gemini", "antigravity-cli", "builtin", "skills"), set())

    # Known map (folder_name / skill_name -> canonical display name) for transcript lookup
    known_map = dict(plugin_skill_names)
    for arr in (agy_user, builtin_skills):
        for s in arr:
            known_map[s["dir"].lower()] = s["name"]
            known_map[s["name"].lower()] = s["name"]

    return {
        "agy_user": agy_user,
        "claude_user": claude_user,
        "codex_user": codex_user,
        "enabled_plugins": enabled_plugins,
        "disabled_plugins": disabled_plugins,
        "builtin_skills": builtin_skills,
        "known_map": known_map,
    }

def scan_workspace_skills(spath):
    if not spath:
        return []
    home_real = os.path.realpath(os.path.expanduser("~"))
    cur = os.path.realpath(os.path.expanduser(spath))
    if not os.path.isdir(cur):
        return []
    seen = set()
    found = []
    rel_dirs = (
        os.path.join(".agents", "skills"),
        os.path.join(".agent", "skills"),
        os.path.join(".gemini", "skills"),
        os.path.join(".claude", "skills"),
        os.path.join(".codex", "skills"),
    )
    for _ in range(6):
        if cur == home_real or cur == "/":
            break
        for rd in rel_dirs:
            d = os.path.join(cur, rd)
            if os.path.isdir(d):
                found.extend(scan_skills_dir(d, seen))
        if os.path.exists(os.path.join(cur, ".git")):
            break
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    found.sort(key=lambda x: x["name"].lower())
    return found

transcript_cache = {}  # tpath -> (mtime, size, used_list)

def read_used_skills(spath, known_map):
    if not spath:
        return []
    expanded = os.path.expanduser(spath)
    real_target = os.path.realpath(expanded)
    lc_path = os.path.expanduser("~/.gemini/antigravity-cli/cache/last_conversations.json")
    conv_id = None
    if os.path.isfile(lc_path):
        try:
            lc = json.load(open(lc_path, encoding="utf-8"))
            if expanded in lc:
                conv_id = lc[expanded]
            else:
                for k, v in lc.items():
                    if os.path.realpath(os.path.expanduser(k)) == real_target:
                        conv_id = v
                        break
        except Exception:
            pass
    if not conv_id:
        return []
    tpath = os.path.expanduser(f"~/.gemini/antigravity-cli/brain/{conv_id}/.system_generated/logs/transcript.jsonl")
    if not os.path.isfile(tpath):
        return []
    try:
        st = os.stat(tpath)
        sig = (st.st_mtime, st.st_size)
    except Exception:
        return []
    cached = transcript_cache.get(tpath)
    if cached and cached[0] == sig[0] and cached[1] == sig[1]:
        return cached[2]

    used = []
    used_seen = set()
    def _add(raw_name):
        key = raw_name.strip().lower()
        if not key:
            return
        canon = known_map.get(key, raw_name.strip())
        ckey = canon.lower()
        if ckey not in used_seen:
            used_seen.add(ckey)
            used.append(canon)

    try:
        with open(tpath, "r", encoding="utf-8", errors="ignore") as f:
            for ln in f:
                if "SKILL.md" in ln:
                    try:
                        obj = json.loads(ln)
                    except Exception:
                        continue
                    if obj.get("type") == "PLANNER_RESPONSE":
                        for tc in (obj.get("tool_calls") or []):
                            if tc.get("name") in ("read_file", "view_file"):
                                args = tc.get("args") or tc.get("arguments") or {}
                                if isinstance(args, dict):
                                    for k in ("Path", "AbsolutePath", "path"):
                                        v = args.get(k)
                                        if isinstance(v, str) and "SKILL.md" in v:
                                            m = SKILL_PATH_RE.search(v)
                                            if m:
                                                _add(m.group(1))
                elif '"USER_INPUT"' in ln:
                    try:
                        obj = json.loads(ln)
                    except Exception:
                        continue
                    if obj.get("type") == "USER_INPUT":
                        txt = (obj.get("content") or obj.get("text") or obj.get("prompt") or "").strip()
                        m = USER_SLASH_RE.match(txt)
                        if m:
                            tok = m.group(1).lower()
                            if tok in known_map:
                                _add(known_map[tok])
    except Exception:
        pass

    # Keep cache bounded
    if len(transcript_cache) > 32:
        transcript_cache.clear()
    transcript_cache[tpath] = (sig[0], sig[1], used)
    return used

def wrap_chips(items, max_w, max_rows, sep=" · ", color_fn=None):
    lines = []
    if not items or max_rows <= 0:
        return lines
    cur_plain = ""
    cur_fmt = ""
    idx = 0
    while idx < len(items):
        item = items[idx]
        fmt_item = color_fn(item) if color_fn else item
        cand_plain = (cur_plain + sep + item) if cur_plain else item
        if len(cand_plain) <= max_w:
            cur_plain = cand_plain
            cur_fmt = (cur_fmt + f"\033[2m{sep}\033[0m" + fmt_item) if cur_fmt else fmt_item
            idx += 1
        else:
            if cur_plain:
                if len(lines) + 1 >= max_rows:
                    rem = len(items) - idx
                    more_s = f" +{rem}"
                    if len(cur_plain) + len(more_s) <= max_w:
                        cur_fmt += f"\033[2m{more_s}\033[0m"
                    lines.append(cur_fmt)
                    return lines
                lines.append(cur_fmt)
                cur_plain = ""
                cur_fmt = ""
            else:
                t = trunc(item, max_w)
                lines.append(color_fn(t) if color_fn else t)
                idx += 1
                if len(lines) >= max_rows:
                    return lines
    if cur_plain:
        lines.append(cur_fmt)
    return lines

def render_two_col(skills, used_lower, w, max_rows):
    lines = []
    if not skills or max_rows <= 0:
        return lines
    two_col = (w >= 30)
    cols_n = 2 if two_col else 1
    cap = max_rows * cols_n
    overflow = len(skills) > cap
    show_list = skills[: cap - 1] if overflow else skills
    rem_cnt = len(skills) - len(show_list) if overflow else 0
    col_w = ((w - 4) // 2) if two_col else (w - 2)

    def fmt_cell(s):
        nm = s["name"]
        is_used = nm.lower() in used_lower or s["dir"].lower() in used_lower
        if is_used:
            return f"\033[32m●\033[0m \033[1m{trunc(nm, col_w - 2):<{col_w - 2}}\033[0m"
        if s.get("disabled"):
            return f"\033[2m× {trunc(nm, col_w - 2):<{col_w - 2}}\033[0m"
        if s.get("slash_only"):
            return f"\033[2m/{trunc(nm, col_w - 1):<{col_w - 1}}\033[0m"
        return f"\033[36m·\033[0m {trunc(nm, col_w - 2):<{col_w - 2}}"

    cells = [fmt_cell(s) for s in show_list]
    if overflow:
        more_txt = f"+{rem_cnt} more"
        cells.append(f"\033[2m{trunc(more_txt, col_w):<{col_w}}\033[0m")

    if not two_col:
        for c in cells:
            lines.append(f"  {c}")
        return lines

    for i in range(0, len(cells), 2):
        left_c = cells[i]
        right_c = cells[i + 1] if i + 1 < len(cells) else ""
        if right_c:
            lines.append(f"  {left_c}  {right_c}")
        else:
            lines.append(f"  {left_c}")
    return lines

global_inv = None
global_inv_ts = 0.0

def get_inventory(force=False):
    global global_inv, global_inv_ts
    now = time.monotonic()
    if force or global_inv is None or (now - global_inv_ts >= 10.0):
        global_inv = scan_global_inventory()
        global_inv_ts = now
    return global_inv

def build_frame_lines(w, rows, force_inv=False):
    inv = get_inventory(force=force_inv)
    _, label, _, _, spath, _ = read_focus()
    ag = label if label in ("agy", "claude", "codex") else "agy"

    ws_skills = scan_workspace_skills(spath)
    known_map = dict(inv["known_map"])
    for s in ws_skills:
        known_map[s["dir"].lower()] = s["name"]
        known_map[s["name"].lower()] = s["name"]

    used_skills = read_used_skills(spath, known_map) if ag == "agy" else []
    used_lower = {u.lower() for u in used_skills}

    if ag == "claude":
        user_skills = inv["claude_user"]
    elif ag == "codex":
        user_skills = inv["codex_user"]
    else:
        user_skills = inv["agy_user"]

    enabled_plugins = inv["enabled_plugins"]
    disabled_plugins = inv["disabled_plugins"]
    total_plug_skills = sum(cnt for _, cnt in enabled_plugins)
    builtin_cnt = len(inv["builtin_skills"])

    # Header
    if ag == "agy":
        hdr_meta = f"agy · {len(ws_skills) + len(user_skills)} + {total_plug_skills}p"
    elif ag == "codex":
        en_u = sum(1 for s in user_skills if not s.get("disabled"))
        hdr_meta = f"codex · {len(ws_skills) + en_u}/{len(ws_skills) + len(user_skills)}"
    else:
        hdr_meta = f"{ag} · {len(ws_skills) + len(user_skills)}"

    top_lines = [sec_hdr("SKILLS", hdr_meta, "\033[32m", w)]

    # Used in conversation (agy)
    if ag == "agy":
        if used_skills:
            top_lines.append(f"\033[32m●\033[0m \033[1mUsed\033[0m \033[2m({len(used_skills)})\033[0m")
            for ln in wrap_chips(used_skills, max(12, w - 2), 2, sep=" · ", color_fn=lambda s: f"\033[32m{s}\033[0m"):
                top_lines.append(f"  {ln}")
        else:
            top_lines.append("  \033[2m◌ No skills loaded yet\033[0m")

    # Workspace skills
    if ws_skills:
        ws_sorted = sorted(ws_skills, key=lambda s: (0 if s["name"].lower() in used_lower else 1, 1 if s["slash_only"] else 0, s["name"].lower()))
        top_lines.append(f"\033[1mWorkspace\033[0m \033[2m({len(ws_skills)})\033[0m")
        ws_cap_rows = 3 if rows >= 18 else 2
        top_lines.extend(render_two_col(ws_sorted, used_lower, w, ws_cap_rows))
    else:
        top_lines.append("\033[2mWorkspace · none\033[0m")

    # Footer (Plugins + Built-in for agy; disabled note for codex)
    footer_lines = []
    rule = "\033[2m" + ("─" * max(12, w)) + "\033[0m"
    if ag == "agy":
        footer_lines.append(rule)
        footer_lines.append(f"\033[1mPlugins\033[0m \033[2m({len(enabled_plugins)} · {total_plug_skills})\033[0m")
        chips = [f"{PLUGIN_SHORT.get(nm, nm)}({cnt})" for nm, cnt in enabled_plugins if cnt > 0]
        if chips:
            max_chip_rows = 2 if rows >= 16 else 1
            for ln in wrap_chips(chips, max(12, w - 2), max_chip_rows, sep=" ", color_fn=lambda s: f"\033[2m{s}\033[0m"):
                footer_lines.append(f"  {ln}")
        dis_note = f" · Disabled {len(disabled_plugins)} ({', '.join(disabled_plugins)})" if disabled_plugins else ""
        footer_lines.append(f"\033[2m{trunc(f'Built-in {builtin_cnt}{dis_note}', w)}\033[0m")
    elif ag == "codex":
        dis_u = sum(1 for s in user_skills if s.get("disabled"))
        if dis_u:
            footer_lines.append(rule)
            footer_lines.append(f"\033[2m{trunc(f'Disabled in config.toml: {dis_u}', w)}\033[0m")

    # User skills (middle flexible block filling remaining viewport rows)
    rem_rows = rows - len(top_lines) - len(footer_lines)
    mid_lines = []
    if rem_rows >= 2:
        slash_cnt = sum(1 for s in user_skills if s.get("slash_only"))
        u_meta = f"({len(user_skills)}" + (f" · {slash_cnt} slash" if slash_cnt else "") + ")"
        mid_lines.append(f"\033[1mUser\033[0m \033[2m{trunc(u_meta, max(8, w - 6))}\033[0m")
        if user_skills:
            u_sorted = sorted(
                user_skills,
                key=lambda s: (
                    0 if s["name"].lower() in used_lower else 1,
                    1 if s.get("disabled") else 0,
                    1 if s.get("slash_only") else 0,
                    s["name"].lower(),
                ),
            )
            mid_lines.extend(render_two_col(u_sorted, used_lower, w, rem_rows - 1))
        else:
            mid_lines.append("  \033[2mNone installed\033[0m")
    elif rem_rows == 1:
        mid_lines.append(f"\033[1mUser\033[0m \033[2m({len(user_skills)})\033[0m")

    # Combine with padding so footer stays neatly anchored at the bottom
    body = top_lines + mid_lines
    pad_n = max(0, rows - len(body) - len(footer_lines))
    return (body + [""] * pad_n + footer_lines)[:rows]

if once_mode:
    cols, rows = shutil.get_terminal_size((46, 24))
    w = max(24, cols - 2)
    for ln in build_frame_lines(w, max(6, rows), force_inv=True):
        print(ln)
    sys.exit(0)

fifo_fd = os.open(fifo_path, os.O_RDWR | os.O_NONBLOCK)
last_frame = None
force_next = False

try:
    sys.stdout.write("\x1b[?25l\x1b[2J")
    sys.stdout.flush()
    while running and os.path.isdir(run_dir):
        cols, rows = shutil.get_terminal_size((46, 24))
        w = max(24, cols - 2)
        rows = max(6, rows)
        lines = build_frame_lines(w, rows, force_inv=force_next)
        force_next = False

        buf = ["\x1b[?25l\x1b[?2026h"]
        for r in range(rows):
            ln = lines[r] if r < len(lines) else ""
            buf.append(f"\x1b[{r + 1};1H {ln}\x1b[0m\x1b[K")
        buf.append("\x1b[?2026l")
        frame = "".join(buf)
        if resized or frame != last_frame:
            try:
                sys.stdout.write(frame)
                sys.stdout.flush()
            except BrokenPipeError:
                break
            last_frame = frame
            resized = False

        try:
            rlist, _, _ = select.select([fifo_fd], [], [], 2.0)
        except InterruptedError:
            continue
        if rlist:
            chunks = []
            while True:
                try:
                    data = os.read(fifo_fd, 4096)
                    if not data:
                        break
                    chunks.append(data)
                except BlockingIOError:
                    break
            raw_cmds = b"".join(chunks)
            if b"quit" in raw_cmds:
                break
            if b"refresh" in raw_cmds:
                force_next = True
finally:
    try:
        os.close(fifo_fd)
    except Exception:
        pass
    try:
        sys.stdout.write("\x1b[?2026l\x1b[0m\x1b[?25h")
        sys.stdout.flush()
    except Exception:
        pass
PY
}

pane_fzf_main() {
	local run_dir="${1:-}"
	local src_pane="${2:-}"
	local left_text_w="${3:-48}"
	local inner_sock="${4:-}"
	[ -n "$run_dir" ] || exit 1

	local self_path q_self q_src q_run_dir q_inner_sock
	self_path="$(realpath "${BASH_SOURCE[0]}")"
	q_self="$(shell_quote "$self_path")"
	q_src="$(shell_quote "$src_pane")"
	q_run_dir="$(shell_quote "$run_dir")"
	q_inner_sock="$(shell_quote "$inner_sock")"

	local mode_file="${run_dir}/mode"
	local pmode_file="${run_dir}/pmode"
	local rows_cache="${run_dir}/rows"
	local focus_file="${run_dir}/focus"
	local result_file="${run_dir}/result"
	local sock_file="${run_dir}/anim.sock"
	local prev_fifo="${run_dir}/prev.fifo"
	local quota_fifo="${run_dir}/quota.fifo"
	local skills_fifo="${run_dir}/skills.fifo"
	_FZF_ANIM_PID=""
	_FZF_SOCK_FILE="$sock_file"
	_FZF_INNER_SOCK="$inner_sock"
	_FZF_PREV_FIFO="$prev_fifo"
	_FZF_QUOTA_FIFO="$quota_fifo"
	_FZF_SKILLS_FIFO="$skills_fifo"

	cleanup_fzf() {
		if [ -n "${_FZF_ANIM_PID:-}" ]; then
			kill "$_FZF_ANIM_PID" 2>/dev/null || true
			_FZF_ANIM_PID=""
		fi
		[ -n "${_FZF_SOCK_FILE:-}" ] && rm -f "$_FZF_SOCK_FILE" 2>/dev/null || true
		[ -p "${_FZF_PREV_FIFO:-}" ] && printf 'quit\n' 1<>"$_FZF_PREV_FIFO" 2>/dev/null || true
		[ -p "${_FZF_QUOTA_FIFO:-}" ] && printf 'quit\n' 1<>"$_FZF_QUOTA_FIFO" 2>/dev/null || true
		[ -p "${_FZF_SKILLS_FIFO:-}" ] && printf 'quit\n' 1<>"$_FZF_SKILLS_FIFO" 2>/dev/null || true
		if [ -n "${_FZF_INNER_SOCK:-}" ]; then
			env -u TMUX tmux -L "$_FZF_INNER_SOCK" kill-server 2>/dev/null || true
		fi
	}
	trap cleanup_fzf EXIT INT TERM HUP

	local q_mode_file q_rows_cache q_focus_file q_prev_fifo q_quota_fifo q_skills_fifo
	q_mode_file="$(shell_quote "$mode_file")"
	q_rows_cache="$(shell_quote "$rows_cache")"
	q_focus_file="$(shell_quote "$focus_file")"
	q_prev_fifo="$(shell_quote "$prev_fifo")"
	q_quota_fifo="$(shell_quote "$quota_fifo")"
	q_skills_fifo="$(shell_quote "$skills_fifo")"

	local mode="agents"
	[ -f "$mode_file" ] && mode="$(cat "$mode_file" 2>/dev/null || echo agents)"
	local prompt="Agents > "
	[ "$mode" = "all" ] && prompt="All > "

	local initial_list
	if [ -s "$rows_cache" ]; then
		initial_list="$(render_cached_rows "$rows_cache" 0)"
	else
		initial_list="$(list_entries "$mode" "$src_pane" "$left_text_w" 0 0 "$rows_cache")"
	fi

	# Background animator: ticks every 180ms via fzf's Unix socket + reload-sync (zero flicker).
	if command -v curl >/dev/null 2>&1; then
		(
			local tick=0
			while [ ! -S "$sock_file" ] && [ "$tick" -lt 25 ]; do
				sleep 0.04
				tick=$((tick + 1))
			done
			tick=1
			while [ -S "$sock_file" ]; do
				sleep 0.18 || break
				[ -S "$sock_file" ] || break
				local cur_m="agents"
				[ -f "$mode_file" ] && cur_m="$(cat "$mode_file" 2>/dev/null || echo agents)"
				local pinned_id=""
				[ -n "${focus_file:-}" ] && [ -f "$focus_file" ] && IFS=$'\t' read -r pinned_id _ <"$focus_file" 2>/dev/null || true
				local q_pinned
				q_pinned="$(shell_quote "$pinned_id")"
				if [ $((tick % 8)) -eq 0 ]; then
					curl -fsS --max-time 1 --unix-socket "$sock_file" http://localhost \
						-d "reload-sync(${q_self} --list ${cur_m} ${q_src} ${left_text_w} ${tick} 0 ${q_rows_cache})+transform(${q_self} --restore-pos ${q_rows_cache} ${q_pinned})" >/dev/null 2>&1 || true
				elif [ -s "$rows_cache" ] && grep -qE $'\t(working|blocked|done)\t' "$rows_cache" 2>/dev/null; then
					curl -fsS --max-time 1 --unix-socket "$sock_file" http://localhost \
						-d "reload-sync(${q_self} --list ${cur_m} ${q_src} ${left_text_w} ${tick} 1 ${q_rows_cache})+transform(${q_self} --restore-pos ${q_rows_cache} ${q_pinned})" >/dev/null 2>&1 || true
				fi
				# Check quota TTL (60s) and instant account-switch detection every ~2s (<2ms no-op when fresh).
				if [ $((tick % 11)) -eq 0 ]; then
					spawn_quota_refresh 0 "$run_dir" "$QUOTA_TTL" "$rows_cache"
				fi
				tick=$((tick + 1))
			done
		) &
		_FZF_ANIM_PID=$!
	fi

	local reload_cmd="m=\$(cat ${q_mode_file} 2>/dev/null || echo agents); ${q_self} --list \"\$m\" ${q_src} ${left_text_w} 0 0 ${q_rows_cache}"
	local toggle_cmd="${q_self} --toggle-mode ${q_mode_file} ${q_src} ${left_text_w} ${q_rows_cache}"
	local focus_cmd="printf '%s\t%s\t%s\t%s\t%s\t%s\n' {1} {3} {4} {5} {6} {7} > ${q_focus_file}.\$\$ && mv -f ${q_focus_file}.\$\$ ${q_focus_file} && { [ -p ${q_prev_fifo} ] && printf 'focus\n' 1<>${q_prev_fifo} || true; } && { [ -p ${q_quota_fifo} ] && printf 'focus\n' 1<>${q_quota_fifo} || true; } && { [ -p ${q_skills_fifo} ] && printf 'focus\n' 1<>${q_skills_fifo} || true; }"

	local color_arg
	color_arg="$(fzf_theme_args || true)"

	local selected
	selected="$(
		printf '%s\n' "$initial_list" | SHELL=/bin/bash fzf \
			--ansi \
			${color_arg:+"$color_arg"} \
			--height=100% \
			--border=none \
			--margin=0 \
			--padding=0,1 \
			--layout=reverse \
			--no-scrollbar \
			--no-separator \
			--info=inline-right \
			--pointer='▌' \
			--listen-unsafe="$sock_file" \
			--delimiter=$'\t' \
			--with-nth=2 \
			--prompt="$prompt" \
			--bind="start:hide-input" \
			--bind="focus:execute-silent(${focus_cmd})" \
			--bind="j:down,k:up,l:accept,q:abort" \
			--bind="s:execute-silent(${q_self} --toggle-pmode-pane roster ${q_run_dir})" \
			--bind="u:execute-silent(${q_self} --toggle-pmode-pane quota ${q_run_dir})" \
			--bind="/:show-input+unbind(j,k,l,q,/,?,s,u,x)" \
			--bind='esc:transform:if [ "$FZF_INPUT_STATE" = hidden ]; then echo abort; else echo "hide-input+rebind(j,k,l,q,/,?,s,u,x)"; fi' \
			--bind="ctrl-r:execute-silent(${q_self} --refresh-quota-smart-pane ${q_run_dir})+reload-sync(${reload_cmd})" \
			--bind="tab:transform(${toggle_cmd})" \
			--bind="ctrl-a:transform(${toggle_cmd})" \
			--bind="ctrl-y:execute-silent(${q_self} --approve {1}; [ -p ${q_prev_fifo} ] && printf 'refresh\n' 1<>${q_prev_fifo})+reload-sync(${reload_cmd})" \
			--bind="alt-e:execute-silent(${q_self} --interrupt {1}; [ -p ${q_prev_fifo} ] && printf 'refresh\n' 1<>${q_prev_fifo})+reload-sync(${reload_cmd})" \
			--bind="ctrl-s:execute-silent(${q_self} --mark-seen {1})+reload-sync(${reload_cmd})" \
			--bind="alt-d:execute-silent(${q_self} --mark-seen {1})+reload-sync(${reload_cmd})" \
			--bind="ctrl-d:execute-silent([ -p ${q_prev_fifo} ] && printf 'half-down\n' 1<>${q_prev_fifo})" \
			--bind="ctrl-u:execute-silent([ -p ${q_prev_fifo} ] && printf 'half-up\n' 1<>${q_prev_fifo})" \
			--bind="pgdn:execute-silent([ -p ${q_prev_fifo} ] && printf 'half-down\n' 1<>${q_prev_fifo})" \
			--bind="pgup:execute-silent([ -p ${q_prev_fifo} ] && printf 'half-up\n' 1<>${q_prev_fifo})" \
			--bind="alt-j:execute-silent([ -p ${q_prev_fifo} ] && printf 'down\n' 1<>${q_prev_fifo})" \
			--bind="alt-k:execute-silent([ -p ${q_prev_fifo} ] && printf 'up\n' 1<>${q_prev_fifo})" \
			--bind="x:execute-silent(${q_self} --kill-session {1}; [ -p ${q_prev_fifo} ] && printf 'refresh\n' 1<>${q_prev_fifo}; [ -p ${q_quota_fifo} ] && printf 'refresh\n' 1<>${q_quota_fifo}; [ -p ${q_skills_fifo} ] && printf 'refresh\n' 1<>${q_skills_fifo})+reload-sync(${reload_cmd})" \
			--bind="alt-x:execute-silent(tmux kill-pane -t {1} 2>/dev/null || true; [ -p ${q_prev_fifo} ] && printf 'refresh\n' 1<>${q_prev_fifo}; [ -p ${q_quota_fifo} ] && printf 'refresh\n' 1<>${q_quota_fifo}; [ -p ${q_skills_fifo} ] && printf 'refresh\n' 1<>${q_skills_fifo})+reload-sync(${reload_cmd})" \
			--bind="ctrl-x:execute-silent(tmux kill-pane -t {1} 2>/dev/null || true; [ -p ${q_prev_fifo} ] && printf 'refresh\n' 1<>${q_prev_fifo}; [ -p ${q_quota_fifo} ] && printf 'refresh\n' 1<>${q_quota_fifo}; [ -p ${q_skills_fifo} ] && printf 'refresh\n' 1<>${q_skills_fifo})+reload-sync(${reload_cmd})" \
			--bind="ctrl-/:execute-silent(${q_self} --toggle-preview-pane ${q_inner_sock})" \
			--bind="?:execute-silent(${q_self} --open-keymaps-popup ${q_inner_sock} ${q_self})" \
			--bind="f1:execute-silent(${q_self} --open-keymaps-popup ${q_inner_sock} ${q_self})" || true
	)"

	if [ -n "$selected" ]; then
		local target_pane
		target_pane="$(printf '%s\n' "$selected" | cut -f1)"
		[ -n "$target_pane" ] && printf '%s\n' "$target_pane" >"$result_file"
	fi

	cleanup_fzf
	trap - EXIT INT TERM HUP
}

popup_monitor_single() {
	if ! command -v fzf >/dev/null 2>&1; then
		tmux display-message "tmux-agents: missing required command 'fzf'"
		exit 1
	fi

	local src_pane="${1:-}"
	if [ -z "$src_pane" ] || [[ "$src_pane" == *"#{"* ]]; then
		src_pane="$(tmux display-message -p '#{pane_id}' 2>/dev/null || true)"
	fi

	local self_path q_self q_src
	self_path="$(realpath "${BASH_SOURCE[0]}")"
	q_self="$(shell_quote "$self_path")"
	q_src="$(shell_quote "$src_pane")"

	mkdir -p -m 700 "$CACHE_BASE"
	chmod 700 "$CACHE_BASE" 2>/dev/null || true
	local mode_file="${CACHE_BASE}/mode.$$"
	local pmode_file="${CACHE_BASE}/pmode.$$"
	local rows_cache="${CACHE_BASE}/rows.$$"
	local sock_file="${CACHE_BASE}/anim.$$.sock"
	local anim_pid=""

	cleanup() {
		if [ -n "$anim_pid" ]; then
			kill "$anim_pid" 2>/dev/null || true
		fi
		rm -f "$mode_file" "$pmode_file" "$rows_cache" "$sock_file"
	}
	trap cleanup EXIT INT TERM

	local q_mode_file q_pmode_file q_rows_cache q_sock_file
	q_mode_file="$(shell_quote "$mode_file")"
	q_pmode_file="$(shell_quote "$pmode_file")"
	q_rows_cache="$(shell_quote "$rows_cache")"
	q_sock_file="$(shell_quote "$sock_file")"
	printf 'pane\n' >"$pmode_file"

	local stty_sz inner_h inner_w left_text_w
	stty_sz="$(stty size </dev/tty 2>/dev/null || echo '30 124')"
	read -r inner_h inner_w <<<"$stty_sz"
	[ "${inner_w:-0}" -gt 0 ] 2>/dev/null || inner_w=124
	left_text_w=$(( (inner_w - 2) * 38 / 100 - 3 ))
	[ "$left_text_w" -lt 39 ] && left_text_w=39

	local mode="agents"
	local prompt="Agents > "
	local initial_list
	initial_list="$(list_entries "agents" "$src_pane" "$left_text_w" 0 0 "$rows_cache")"
	if [ -z "$initial_list" ]; then
		mode="all"
		prompt="All > "
		initial_list="$(list_entries "all" "$src_pane" "$left_text_w" 0 0 "$rows_cache")"
	fi
	printf '%s\n' "$mode" >"$mode_file"

	if [ -z "$initial_list" ]; then
		tmux display-message "tmux-agents: no tmux panes available"
		exit 0
	fi

	# Background animator: ticks every 180ms via fzf's Unix socket + reload-sync (zero flicker).
	# Fast frames (use_cache=1) take <2ms and only fire when an animated state (working/blocked/done) is present.
	# Full live scans (use_cache=0) fire every 8th tick (~1.44s).
	if command -v curl >/dev/null 2>&1; then
		(
			local tick=0
			while [ ! -S "$sock_file" ] && [ "$tick" -lt 20 ]; do
				sleep 0.05
				tick=$((tick + 1))
			done
			tick=1
			while [ -S "$sock_file" ]; do
				sleep 0.18 || break
				[ -S "$sock_file" ] || break
				local cur_m="agents"
				[ -f "$mode_file" ] && cur_m="$(cat "$mode_file" 2>/dev/null || echo agents)"
				local pinned_id=""
				[ -n "${focus_file:-}" ] && [ -f "$focus_file" ] && IFS=$'\t' read -r pinned_id _ <"$focus_file" 2>/dev/null || true
				local q_pinned
				q_pinned="$(shell_quote "$pinned_id")"
				if [ $((tick % 8)) -eq 0 ]; then
					curl -fsS --max-time 1 --unix-socket "$sock_file" http://localhost \
						-d "reload-sync(${q_self} --list ${cur_m} ${q_src} ${left_text_w} ${tick} 0 ${q_rows_cache})+transform(${q_self} --restore-pos ${q_rows_cache} ${q_pinned})" >/dev/null 2>&1 || true
				elif [ -s "$rows_cache" ] && grep -qE $'\t(working|blocked|done)\t' "$rows_cache" 2>/dev/null; then
					curl -fsS --max-time 1 --unix-socket "$sock_file" http://localhost \
						-d "reload-sync(${q_self} --list ${cur_m} ${q_src} ${left_text_w} ${tick} 1 ${q_rows_cache})+transform(${q_self} --restore-pos ${q_rows_cache} ${q_pinned})" >/dev/null 2>&1 || true
				fi
				# Animate roster view (180ms) and pane+compact-roster view (360ms).
				local cur_pm="pane"
				[ -f "$pmode_file" ] && cur_pm="$(cat "$pmode_file" 2>/dev/null || echo pane)"
				if [ "$cur_pm" = "roster" ] || { [ "$cur_pm" = "pane" ] && [ $((tick % 2)) -eq 0 ]; }; then
					curl -fsS --max-time 1 --unix-socket "$sock_file" http://localhost -d 'refresh-preview' >/dev/null 2>&1 || true
				fi
				# Check quota TTL (60s) & switch detection every ~2s; update local footer countdowns.
				if [ $((tick % 11)) -eq 0 ]; then
					spawn_quota_refresh 0 "$sock_file" "$QUOTA_TTL" "$rows_cache"
					curl -fsS --max-time 1 --unix-socket "$sock_file" http://localhost \
						-d "transform-footer(${q_self} --footer-quota ${left_text_w} ${q_rows_cache})" >/dev/null 2>&1 || true
					if [ "$cur_pm" = "quota" ]; then
						curl -fsS --max-time 1 --unix-socket "$sock_file" http://localhost -d 'refresh-preview' >/dev/null 2>&1 || true
					fi
				fi
				tick=$((tick + 1))
			done
		) &
		anim_pid=$!
	fi

	# Warm quota/credits cache asynchronously (never blocks popup).
	spawn_quota_refresh 0 "$sock_file" "$QUOTA_TTL" "$rows_cache"

	local reload_cmd="m=\$(cat ${q_mode_file} 2>/dev/null || echo agents); ${q_self} --list \"\$m\" ${q_src} ${left_text_w} 0 0 ${q_rows_cache}"
	local toggle_cmd="${q_self} --toggle-mode ${q_mode_file} ${q_src} ${left_text_w} ${q_rows_cache}"

	local color_arg
	color_arg="$(fzf_theme_args || true)"

	local selected
	selected="$(
		printf '%s\n' "$initial_list" | SHELL=/bin/bash fzf \
			--ansi \
			${color_arg:+"$color_arg"} \
			--height=100% \
			--border=none \
			--margin=0 \
			--padding=0,1 \
			--layout=reverse \
			--no-scrollbar \
			--no-separator \
			--info=inline-right \
			--pointer='▌' \
			--listen-unsafe="$sock_file" \
			--footer="$(footer_quota "$left_text_w" "$rows_cache")" \
			--footer-border=line \
			--delimiter=$'\t' \
			--with-nth=2 \
			--prompt="$prompt" \
			--bind="start:hide-input" \
			--bind="j:down,k:up,l:accept,q:abort" \
			--bind="s:transform(${q_self} --toggle-pmode roster ${q_pmode_file} ${q_sock_file})" \
			--bind="u:transform(${q_self} --toggle-pmode quota ${q_pmode_file} ${q_sock_file})" \
			--bind="/:show-input+unbind(j,k,l,q,/,?,s,u,x)" \
			--bind='esc:transform:if [ "$FZF_INPUT_STATE" = hidden ]; then echo abort; else echo "hide-input+rebind(j,k,l,q,/,?,s,u,x)"; fi' \
			--bind="ctrl-r:execute-silent(${q_self} --refresh-quota-smart ${q_pmode_file} ${q_sock_file})+reload-sync(${reload_cmd})+refresh-preview" \
			--bind="tab:transform(${toggle_cmd})" \
			--bind="ctrl-a:transform(${toggle_cmd})" \
			--bind="ctrl-y:execute-silent(${q_self} --approve {1})+reload-sync(${reload_cmd})+refresh-preview" \
			--bind="alt-e:execute-silent(${q_self} --interrupt {1})+reload-sync(${reload_cmd})+refresh-preview" \
			--bind="ctrl-s:execute-silent(${q_self} --mark-seen {1})+reload-sync(${reload_cmd})" \
			--bind="alt-d:execute-silent(${q_self} --mark-seen {1})+reload-sync(${reload_cmd})" \
			--bind="ctrl-d:preview-half-page-down" \
			--bind="ctrl-u:preview-half-page-up" \
			--bind="pgdn:preview-half-page-down" \
			--bind="pgup:preview-half-page-up" \
			--bind="alt-j:preview-down" \
			--bind="alt-k:preview-up" \
			--bind="x:execute-silent(${q_self} --kill-session {1})+reload-sync(${reload_cmd})+refresh-preview" \
			--bind="alt-x:execute-silent(tmux kill-pane -t {1} 2>/dev/null || true)+reload-sync(${reload_cmd})" \
			--bind="ctrl-x:execute-silent(tmux kill-pane -t {1} 2>/dev/null || true)+reload-sync(${reload_cmd})" \
			--bind="ctrl-/:toggle-preview" \
			--bind="?:execute(${q_self} --keymaps)" \
			--bind="f1:execute(${q_self} --keymaps)" \
			--preview="${q_self} --preview ${q_pmode_file} {1} {3} {4} {5} {6} {7}" \
			--preview-window='right,62%,border-left,wrap,follow' || true
	)"

	cleanup
	trap - EXIT INT TERM

	[ -n "$selected" ] || exit 0
	local target_pane
	target_pane="$(printf '%s\n' "$selected" | cut -f1)"
	[ -n "$target_pane" ] || exit 0

	jump_to_pane "$target_pane"
}

popup_monitor() {
	if ! command -v fzf >/dev/null 2>&1; then
		tmux display-message "tmux-agents: missing required command 'fzf'"
		exit 1
	fi

	local src_pane="${1:-}"
	if [ -z "$src_pane" ] || [[ "$src_pane" == *"#{"* ]]; then
		src_pane="$(tmux display-message -p '#{pane_id}' 2>/dev/null || true)"
	fi

	local stty_sz inner_h inner_w
	stty_sz="$(stty size </dev/tty 2>/dev/null || true)"
	if [ -n "$stty_sz" ]; then
		read -r inner_h inner_w <<<"$stty_sz"
	else
		inner_h="$(tput lines 2>/dev/null || echo 38)"
		inner_w="$(tput cols 2>/dev/null || echo 154)"
	fi
	[ "${inner_w:-0}" -gt 0 ] 2>/dev/null || inner_w=154
	[ "${inner_h:-0}" -gt 0 ] 2>/dev/null || inner_h=38

	# Fallback to single-fzf layout if python3 is unavailable or viewport is too compact.
	if ! command -v python3 >/dev/null 2>&1 || [ "$inner_w" -lt 76 ] || [ "$inner_h" -lt 20 ]; then
		popup_monitor_single "$src_pane"
		return
	fi

	local self_path outer_tmux
	self_path="$(realpath "${BASH_SOURCE[0]}")"
	outer_tmux="${TMUX:-}"

	mkdir -p -m 700 "$CACHE_BASE"
	chmod 700 "$CACHE_BASE" 2>/dev/null || true
	local run_dir="${CACHE_BASE}/run.$$"
	mkdir -p -m 700 "$run_dir"
	local sock="popup-agents-$$"
	local sock_dir="${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)"
	local tmp_conf="${run_dir}/tmux.conf"
	local mode_file="${run_dir}/mode"
	local pmode_file="${run_dir}/pmode"
	local rows_cache="${run_dir}/rows"
	local focus_file="${run_dir}/focus"
	local result_file="${run_dir}/result"
	local prev_fifo="${run_dir}/prev.fifo"
	local quota_fifo="${run_dir}/quota.fifo"
	local skills_fifo="${run_dir}/skills.fifo"

	_MULTI_SOCK="$sock"
	_MULTI_SOCK_DIR="$sock_dir"
	_MULTI_RUN_DIR="$run_dir"

	cleanup_multi() {
		if [ -n "${_MULTI_RUN_DIR:-}" ]; then
			[ -p "${_MULTI_RUN_DIR}/prev.fifo" ] && printf 'quit\n' 1<>"${_MULTI_RUN_DIR}/prev.fifo" 2>/dev/null || true
			[ -p "${_MULTI_RUN_DIR}/quota.fifo" ] && printf 'quit\n' 1<>"${_MULTI_RUN_DIR}/quota.fifo" 2>/dev/null || true
			[ -p "${_MULTI_RUN_DIR}/skills.fifo" ] && printf 'quit\n' 1<>"${_MULTI_RUN_DIR}/skills.fifo" 2>/dev/null || true
		fi
		[ -n "${_MULTI_SOCK:-}" ] && env -u TMUX tmux -L "$_MULTI_SOCK" kill-server 2>/dev/null || true
		[ -n "${_MULTI_SOCK:-}" ] && [ -n "${_MULTI_SOCK_DIR:-}" ] && rm -f "${_MULTI_SOCK_DIR}/${_MULTI_SOCK}" 2>/dev/null || true
		[ -n "${_MULTI_RUN_DIR:-}" ] && rm -rf "$_MULTI_RUN_DIR" 2>/dev/null || true
	}
	trap cleanup_multi EXIT INT TERM HUP

	mkfifo -m 600 "$prev_fifo" "$quota_fifo" "$skills_fifo"
	printf 'pane\n' >"$pmode_file"

	# 3-column widths: Left ~30% (Agents + Skills), Middle ~42% (Conversation), Right ~28% (Context/Connectors/Quota)
	local left_w=$(( inner_w * 30 / 100 ))
	[ "$left_w" -lt 42 ] && left_w=42
	[ "$left_w" -gt 52 ] && left_w=52
	local right_total=$(( inner_w - left_w - 1 ))
	local info_w=$(( inner_w * 28 / 100 ))
	[ "$info_w" -lt 36 ] && info_w=36
	[ "$info_w" -gt 48 ] && info_w=48
	if [ $(( right_total - info_w - 1 )) -lt 36 ]; then
		info_w=$(( right_total / 2 ))
	fi
	local right_w=$(( right_total - info_w - 1 ))
	local left_text_w=$(( left_w - 3 ))
	[ "$left_text_w" -lt 39 ] && left_text_w=39

	local mode="agents"
	local initial_list
	initial_list="$(list_entries "agents" "$src_pane" "$left_text_w" 0 0 "$rows_cache")"
	if [ -z "$initial_list" ]; then
		mode="all"
		initial_list="$(list_entries "all" "$src_pane" "$left_text_w" 0 0 "$rows_cache")"
	fi
	printf '%s\n' "$mode" >"$mode_file"

	if [ -z "$initial_list" ]; then
		cleanup_multi
		trap - EXIT INT TERM HUP
		tmux display-message "tmux-agents: no tmux panes available"
		exit 0
	fi

	# Pre-populate focus_file with the first entry so Preview, Skills & Context paint immediately on frame 0.
	printf '%s\n' "$initial_list" | head -n 1 | awk -F '\t' '{ printf "%s\t%s\t%s\t%s\t%s\t%s\n", $1, $3, $4, $5, $6, $7 }' >"$focus_file"

	# Skills pane height at bottom of left column (~64% of height, keeping >= 8 rows for Agents list).
	local skills_h=$(( inner_h * 64 / 100 ))
	[ "$skills_h" -lt 10 ] && skills_h=10
	while [ $(( inner_h - skills_h - 1 )) -lt 8 ] && [ "$skills_h" -gt 8 ]; do
		skills_h=$(( skills_h - 1 ))
	done

	# Warm per-account quota/credits cache asynchronously (never blocks popup).
	spawn_quota_refresh 0 "$run_dir" "$QUOTA_TTL" "$rows_cache"

	local border_fg
	border_fg="$(tmux display-message -p '#{E:@theme-surface}' 2>/dev/null || true)"
	if ! [[ "$border_fg" =~ ^#[0-9a-fA-F]{6}$ ]]; then
		border_fg="#262626"
	fi

	cat >"$tmp_conf" <<EOF
set -g default-shell /bin/sh
set -g default-terminal 'xterm-256color'
set -as terminal-overrides ',*:Tc'
set -s extended-keys on
set -as terminal-features ',*:extkeys'
set -g status off
set -g mouse off
set -sg escape-time 10
set -g focus-events on
set -g pane-border-style 'fg=${border_fg}'
set -g pane-active-border-style 'fg=${border_fg}'
set -g pane-border-lines single
bind-key -n C-q kill-server
set-hook -g pane-exited 'if-shell -F "#{==:#{hook_pane},#{@fzf_pane}}" "kill-server" "if-shell -F \"#{m:* #{@fzf_pane} *, #{W:#{P:#{pane_id} }} }\" \"select-pane -t #{@fzf_pane}\" \"kill-server\""'
EOF

	local cmd_fzf cmd_prev cmd_quota cmd_skills
	printf -v cmd_fzf 'exec env TMUX=%q INNER_SOCK=%q %q --pane-fzf %q %q %q %q' \
		"$outer_tmux" "$sock" "$self_path" "$run_dir" "$src_pane" "$left_text_w" "$sock"
	printf -v cmd_prev 'exec env TMUX=%q %q --pane-preview %q %q' \
		"$outer_tmux" "$self_path" "$run_dir" "$self_path"
	printf -v cmd_quota 'exec env TMUX=%q %q --pane-quota %q %q %q' \
		"$outer_tmux" "$self_path" "$run_dir" "$sock" "$skills_h"
	printf -v cmd_skills 'exec env TMUX=%q %q --pane-skills %q' \
		"$outer_tmux" "$self_path" "$run_dir"

	local p_fzf p_prev p_quota p_skills
	p_fzf="$(env -u TMUX tmux -L "$sock" -f "$tmp_conf" new-session -d -P -F '#{pane_id}' -x "$inner_w" -y "$inner_h" -s agents "$cmd_fzf")"
	p_prev="$(env -u TMUX tmux -L "$sock" split-window -d -h -l "$right_total" -t "$p_fzf" -P -F '#{pane_id}' "$cmd_prev")"
	p_quota="$(env -u TMUX tmux -L "$sock" split-window -d -h -l "$info_w" -t "$p_prev" -P -F '#{pane_id}' "$cmd_quota")"
	p_skills="$(env -u TMUX tmux -L "$sock" split-window -d -v -l "$skills_h" -t "$p_fzf" -P -F '#{pane_id}' "$cmd_skills")"

	env -u TMUX tmux -L "$sock" set-option -g @fzf_pane "$p_fzf"
	env -u TMUX tmux -L "$sock" set-option -g @prev_pane "$p_prev"
	env -u TMUX tmux -L "$sock" set-option -g @quota_pane "$p_quota"
	env -u TMUX tmux -L "$sock" set-option -g @skills_pane "$p_skills"
	env -u TMUX tmux -L "$sock" set-option -g @prev_width "$right_w"
	env -u TMUX tmux -L "$sock" select-pane -t "$p_fzf"

	env -u TMUX tmux -L "$sock" attach-session -t agents || true

	local target_pane=""
	[ -f "$result_file" ] && target_pane="$(cat "$result_file" 2>/dev/null || true)"

	cleanup_multi
	trap - EXIT INT TERM HUP

	[ -n "$target_pane" ] || exit 0
	jump_to_pane "$target_pane"
}

case "${1:-}" in
	--list)
		list_entries "${2:-agents}" "${3:-}" "${4:-42}" "${5:-0}" "${6:-0}" "${7:-}"
		;;
	--preview)
		shift
		preview_dispatch "$@"
		;;
	--preview-roster)
		preview_roster "${2:-}"
		;;
	--footer-quota)
		footer_quota "${2:-40}" "${3:-}"
		;;
	--preview-quota)
		preview_quota
		;;
	--refresh-quota)
		spawn_quota_refresh "${2:-0}" "${3:-}"
		;;
	--refresh-quota-worker)
		shift
		quota_refresh_worker "$@"
		;;
	--refresh-quota-smart)
		refresh_quota_smart "${2:-}" "${3:-}"
		;;
	--refresh-quota-smart-pane)
		refresh_quota_smart_pane "${2:-}"
		;;
	--toggle-pmode)
		toggle_pmode "${2:-roster}" "${3:-}" "${4:-}"
		;;
	--toggle-pmode-pane)
		toggle_pmode_pane "${2:-roster}" "${3:-}"
		;;
	--toggle-mode)
		toggle_mode_action "${2:-}" "${3:-}" "${4:-48}" "${5:-}"
		;;
	--restore-pos)
		restore_pos_action "${2:-}" "${3:-}"
		;;
	--toggle-preview-pane)
		toggle_preview_pane "${2:-}"
		;;
	--open-keymaps-popup)
		open_keymaps_popup "${2:-}" "${3:-}"
		;;
	--pane-fzf)
		pane_fzf_main "${2:-}" "${3:-}" "${4:-48}" "${5:-}"
		;;
	--pane-preview)
		pane_preview_daemon "${2:-}" "${3:-}"
		;;
	--pane-quota)
		pane_quota_daemon "${2:-}" "${3:-}" "${4:-7}"
		;;
	--pane-skills)
		pane_skills_daemon "${2:-}" "${3:-}"
		;;
	--mark-seen)
		mark_seen_pane "${2:-}"
		;;
	--approve)
		approve_pane "${2:-}"
		;;
	--interrupt)
		interrupt_pane "${2:-}"
		;;
	--kill-session)
		kill_agent_session "${2:-}"
		;;
	--keymaps)
		run_keymaps_finder
		;;
	--plain)
		popup_monitor_single "${2:-}"
		;;
	*)
		popup_monitor "${1:-}"
		;;
esac
