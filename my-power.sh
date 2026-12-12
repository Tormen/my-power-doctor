#!/bin/sh
# my-power — diagnose & manage what's keeping macOS awake
#
# POSIX sh / dash compatible. Targets macOS (BSD userland).
#
# Primary signals used:
#   pmset -g assertions     — who holds PreventUserIdleSystemSleep etc.
#   pmset -g log            — sleep/wake history & wake reasons
#   pmset -g sched          — scheduled wakes (Time Machine, calendar, ...)
#   launchctl list / print  — map PID → launchd label (for persistent prevent)
#
# Actions:
#   status              show summary + active sleep blockers (default)
#   assertions          full pmset assertion dump (parsed)
#   wake-history        recent sleep/wake events from pmset log
#   scheduled           scheduled wakes
#   culprits            just the list of processes blocking sleep
#   kill <SEL>          SIGTERM blocker(s)        — one-shot (launchd may restart)
#   prevent <SEL>       launchctl disable+bootout — persistent (won't restart)
#   restore <SEL>|all   undo prevent (launchctl enable + kickstart)
#   state               show what we have disabled (state file)
#
# Selectors (for kill / prevent / restore):
#   all                 every non-whitelisted blocker
#   <pid>               numeric PID
#   <name>              process name substring (e.g. coreaudiod)
#   <label>             launchd label (e.g. com.apple.rapportd)
#
# Klaus conventions:
#   - site.conf first (see read_site), then the config:
#     the site's search dir → ~/ → /etc → /usr/local/etc (first hit)
#   - --config PATH      override resolved config (and print it)
#   - --create-config [PATH]   write default to PATH or stdout (never auto-writes)
#   - -D | --debug       log to debug file (configurable)
#   - Ships with README.md

set -u

PROG="my-power"
SITE_CONF="/LINKS/default/site.conf"   # the ONE site path in this tool: read_site
# VERSION names the release these bytes are BASED on -- only a release commit
# sets it ('my-rollout release', which does not tag). SCRIPT_COMMIT is the
# commit this file was released from, so a deployed copy with no git can still
# say what it is; a release writes it, and so does 'stamp-version'.
VERSION="1.5.4"
SCRIPT_COMMIT="cb496fc"

# The first 12 hex of this file's own SHA-256: the value that identifies the
# bytes, so comparing two installs is running --version on each and diffing.
_build_id() {
    _bi=$(shasum -a 256 "$0" 2>/dev/null | cut -c1-12)
    [ -n "$_bi" ] || _bi=$(cksum < "$0" 2>/dev/null | cut -d" " -f1)
    printf '%s' "${_bi:-unknown}"
}

# The directory holding the REAL file, symlinks resolved. /LINKS/bin/<tool> is
# a farm link into ANOTHER repo, so asking git from there answers about THAT
# repo -- and would report a stranger's history as this tool's.
_self_dir() {
  _sd_p=$0
  while [ -L "$_sd_p" ]; do
    _sd_t=$(readlink "$_sd_p") || break
    case "$_sd_t" in
      /*) _sd_p=$_sd_t ;;
      *)  _sd_p=$(dirname "$_sd_p")/$_sd_t ;;
    esac
  done
  (cd "$(dirname "$_sd_p")" 2>/dev/null && pwd -P)
}

# The version line: the command's name, VERSION, then how these bytes stand to
# that release, with the raw values the reading rests on.
#   my-power 1.5.2 (cc7585d: the 1.5.2 release commit, build 1a2b3c4d5e6f)
#   my-power 1.5.2+2 (cc7585d..9f0e1d2: 2 commit(s) past the 1.5.2 release, unreleased, build ...)
#   my-power 1.5.2 (commit 77451bd, build ...)       a copy with no git
# The name is the file's, a .sh dropped -- the name my-rollout deploys it under
# and checks the line opens with.
# The base is the RELEASE COMMIT -- the last commit that changed the VERSION
# line -- never the nearest tag: releases are not tagged, so a tag names an
# older release than the number (my-appleRAID, 2026-12-09: 'v8.3+27 (v8.2-27-
# g6f0cfe9: 27 commit(s) past v8.2 ...)' right after the v8.3 release). Only
# commits to this file count: in /LINKS/src it shares a repo with every other
# tool. A copy with no git cannot count: it shows its stamp, SCRIPT_COMMIT.
_version_string() {
    _vs_b=$(_build_id)
    _vs_dir=$(_self_dir)
    _vs_f=$(basename "$0")
    _vs_cmd=${_vs_f%.sh}
    _vs_rel=""
    # git answers about WHERE this file sits, not about what it is: a copy in a
    # foreign repo (/LINKS/global holds the copies my-rollout promotes) would
    # read THAT repo's history. The stamped commit is the proof -- a repo
    # without it is not this tool's repo.
    if [ -z "$SCRIPT_COMMIT" ] \
       || git -c safe.directory='*' -C "$_vs_dir" cat-file -e "${SCRIPT_COMMIT}^{commit}" 2>/dev/null; then
        _vs_rel=$(git -c safe.directory='*' -C "$_vs_dir" log -n 1 --format=%h -G '^VERSION=' -- "$_vs_f" 2>/dev/null)
    fi
    if [ -n "$_vs_rel" ]; then
        _vs_last=$(git -c safe.directory='*' -C "$_vs_dir" log -n 1 --format=%h -- "$_vs_f" 2>/dev/null)
        _vs_n=$(git -c safe.directory='*' -C "$_vs_dir" rev-list --count "$_vs_rel..HEAD" -- "$_vs_f" 2>/dev/null)
        if [ "$_vs_n" = 0 ]; then
            printf '%s %s (%s: the %s release commit, build %s)\n' "$_vs_cmd" "$VERSION" "$_vs_rel" "$VERSION" "$_vs_b"
        else
            printf '%s %s+%s (%s..%s: %s commit(s) past the %s release, unreleased, build %s)\n' \
                "$_vs_cmd" "$VERSION" "$_vs_n" "$_vs_rel" "$_vs_last" "$_vs_n" "$VERSION" "$_vs_b"
        fi
    elif [ -n "$SCRIPT_COMMIT" ]; then
        printf '%s %s (commit %s, build %s)\n' "$_vs_cmd" "$VERSION" "$SCRIPT_COMMIT" "$_vs_b"
    else
        printf '%s %s (build %s, unstamped)\n' "$_vs_cmd" "$VERSION" "$_vs_b"
    fi
}

# Record HEAD in this file (SCRIPT_COMMIT), then AMEND the commit it belongs
# to. Run it after committing and BEFORE pushing (the amend rewrites the
# commit). The stamped sha lags HEAD by one, which is expected.
_stamp_version() {
    _sv_dir=$(cd "$(dirname "$0")" 2>/dev/null && pwd) || { echo "stamp-version: cannot resolve my own directory" >&2; exit 1; }
    _sv_self="$_sv_dir/$(basename "$0")"
    git -C "$_sv_dir" rev-parse --git-dir >/dev/null 2>&1 \
        || { echo "stamp-version: not a git checkout -- nothing to stamp" >&2; exit 1; }
    _sv_sha=$(git -C "$_sv_dir" rev-parse --short HEAD 2>/dev/null)
    [ -n "$_sv_sha" ] || { echo "stamp-version: no commit to stamp from" >&2; exit 1; }
    if git -C "$_sv_dir" rev-parse -q --verify '@{upstream}' >/dev/null 2>&1 \
       && git -C "$_sv_dir" merge-base --is-ancestor HEAD '@{upstream}' 2>/dev/null; then
        echo "stamp-version: HEAD $_sv_sha is already pushed -- amending it would rewrite published history. Commit, stamp, THEN push." >&2
        exit 1
    fi
    # The repo may be SHARED -- other sessions commit here too -- and an amend
    # rewrites whatever HEAD happens to be. Stamp only the commit that carries
    # THIS file: if HEAD does not touch it, HEAD is somebody else's work.
    [ -n "$(git -C "$_sv_dir" show --name-only --format= HEAD -- "$(basename "$0")" 2>/dev/null)" ] \
       || { echo "stamp-version: HEAD does not touch this file -- it is not this file's commit (commit it first; in a shared repo the amend would rewrite someone else's)." >&2; exit 1; }
    _sv_staged=$(git -C "$_sv_dir" diff --cached --name-only 2>/dev/null)
    if [ -n "$_sv_staged" ]; then
        echo "stamp-version: something is staged -- the amend would fold it in:" >&2
        printf '%s\n' "$_sv_staged" | sed 's/^/    > /' >&2
        exit 1
    fi
    git -C "$_sv_dir" diff --quiet -- "$(basename "$0")" 2>/dev/null \
        || { echo "stamp-version: this script has uncommitted edits -- commit them first" >&2; exit 1; }
    _sv_tmp=$(mktemp "${TMPDIR:-/tmp}/my-power.stamp.XXXXXX") || { echo "stamp-version: mktemp failed" >&2; exit 1; }
    cp -p "$_sv_self" "$_sv_tmp" 2>/dev/null
    sed -e "s|^SCRIPT_COMMIT=.*|SCRIPT_COMMIT=\"$_sv_sha\"|" "$_sv_self" > "$_sv_tmp" \
        || { rm -f "$_sv_tmp"; echo "stamp-version: could not rewrite the stamp" >&2; exit 1; }
    grep -q "^SCRIPT_COMMIT=\"$_sv_sha\"\$" "$_sv_tmp" \
        || { rm -f "$_sv_tmp"; echo "stamp-version: the rewritten file carries no stamp -- refusing to install it" >&2; exit 1; }
    mv -f "$_sv_tmp" "$_sv_self" || { rm -f "$_sv_tmp"; echo "stamp-version: could not install the stamped file" >&2; exit 1; }
    git -C "$_sv_dir" add -- "$(basename "$0")" || { echo "stamp-version: git add failed" >&2; exit 1; }
    git -C "$_sv_dir" commit -q --amend --no-edit || { echo "stamp-version: git amend failed" >&2; exit 1; }
    printf 'stamped SCRIPT_COMMIT=%s -- HEAD is now %s\n' \
        "$_sv_sha" "$(git -C "$_sv_dir" rev-parse --short HEAD)"
    printf '  > the stamped sha lags HEAD by one: amending changes it.\n'
}

# ----------------------------------------------------------------------------
# DEFAULTS (overridable by config file)
# ----------------------------------------------------------------------------

# STATE_DIR (where we record what we've disabled so we can restore) and
# DEBUG_LOG lie under the site's bases: site_defaults, once read_site ran.

# Which assertion types we treat as "blocks sleep". Space-separated.
# Display-sleep blockers are listed too but flagged differently.
SLEEP_ASSERTIONS="PreventUserIdleSystemSleep PreventSystemSleep NoIdleSleepAssertion"
DISPLAY_ASSERTIONS="PreventUserIdleDisplaySleep NoDisplaySleepAssertion"

# Whitelist (space-separated tokens). A token matches if it appears as:
#   - exact PID
#   - substring of process name
#   - substring of launchd label
#   - exact assertion type
WHITELIST=""

# How many lines of wake-history to show
WAKE_HISTORY_LINES=40

# How many extracted power events to show in 'wake-history' (narrative view).
# Events are: display on/off, dark/maintenance wakes, sleep blockers started/ended,
# battery health, hibernate/sleep transitions. Counts back across the full
# pmset log regardless of age.
WAKE_HISTORY_EVENTS=10

# ----------------------------------------------------------------------------
# Runtime state
# ----------------------------------------------------------------------------
DEBUG=0
DRY_RUN=0
FORCE=0                  # --force: act on whitelisted rows
CONFIG_FILE=""           # resolved
CONFIG_FILE_ARG=""       # if user gave --config
SITE_ERR=""              # read_site: why the site file could not be read
ACTION=""
SELECTOR=""
SET_KNOB=""              # 'set' action: knob short-name
SET_VAL=""               # 'set' action: new value
SET_SCOPE="-a"           # 'set' action: pmset scope (-a/-b/-c/-u)

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
die() {
    printf '%s: error: %s\n' "$PROG" "$*" >&2
    exit 1
}

warn() {
    printf '%s: warning: %s\n' "$PROG" "$*" >&2
}

log_debug() {
    [ "$DEBUG" -eq 1 ] || return 0
    _ts=$(date '+%Y-%m-%d %H:%M:%S')
    printf '%s [%s] %s\n' "$_ts" "$$" "$*" >> "$DEBUG_LOG" 2>/dev/null || true
}

need_macos() {
    [ "$(uname -s)" = "Darwin" ] || die "this script targets macOS (Darwin) only"
}

need_root() {
    [ "$(id -u)" -eq 0 ] || die "$1 requires root (re-run as root)"
}

is_root() {
    [ "$(id -u)" -eq 0 ]
}

confirm() {
    # confirm "Prompt text"  → returns 0 on yes, 1 on no
    _prompt="$1"
    printf '%s [y/N] ' "$_prompt" >&2
    read -r _ans || return 1
    case "$_ans" in
        y|Y|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

usage() {
    cat <<EOF
$PROG $VERSION — diagnose & manage macOS sleep blockers

USAGE:
    $PROG [GLOBAL OPTS] <action> [args...]

ACTIONS:
    (no action)             Default: ONLY the synthesised one-screen summary
                            (current blockers + recent events + wake-reason
                            patterns). Add -D to see the full raw blocks
                            (culprits table + state file + 10-event timeline
                            + raw wake-reason lines) BEFORE the summary.
    status                  Verbose superset: host info + 'pmset -g' settings
                            + scheduled wakes, then the raw blocks AND the
                            summary (independent of -D).
    assertions              Full parsed dump of pmset -g assertions.
    culprits                Compact list of PID/name/label/assertion.
    wake-history            Narrative timeline of the last N (default 10)
                            real power events extracted from pmset -g log
                            (display on/off, dark/maintenance wakes, sleep
                            blockers started/ended, hibernate, battery health).
                            N is set by WAKE_HISTORY_EVENTS in the config.
    wake-history-raw        Underlying raw pmset -g log lines (sleep|wake|
                            assertion|battery), tail-N. Use when the narrative
                            view is hiding something you want to see.
    scheduled               Scheduled wakes (pmset -g sched).
    kill <selector>         SIGTERM blocker(s). One-shot — launchd may restart.
    prevent <selector>      Persistently disable via launchctl.
                            Survives restart until 'restore'.
    restore <selector|all>  Re-enable previously prevented services.
    state                   Show what we've disabled & when.
    get [<short>]           Show pmset power-management knobs by CLI short-
                            name with their current value and description.
                            With no arg: full table. With <short>: one row.
    set <short> <val> [-b|-c|-u]
                            Set a knob (root required). Default scope -a
                            (all sources). -b = battery only, -c = AC/charger,
                            -u = UPS. Prints the old value before changing.
                            Example: sudo my-power set tka 0   (disable WoW)

SELECTORS:
    all                     Every non-whitelisted blocker.
    #N | N                  Row number from the most recent culprits/state list.
                            For kill/prevent: refers to last 'culprits' output.
                            For restore:      refers to current 'state' output.
    <pid>                   Numeric PID (use #N for unambiguous "row number").
    <name>                  Process name substring (e.g. coreaudiod, rapportd).
    <label>                 Launchd label or substring (e.g. com.apple.rapportd).

    Note: The whitelist ALWAYS applies — including to targeted selectors
    (#N, name, label, pid). Use --force to override it for whitelisted
    rows you really do want to act on (e.g. a row you've added to the
    whitelist but want to act on just this once).

GLOBAL OPTS:
    --config <PATH>         Use this config file (and print which one).
    --create-config [PATH]  Write default config to PATH or stdout. Never
                            auto-writes existing files.
    -D | --debug            Verbose mode: show full raw blocks (culprits,
                            state, 10-event timeline, raw wake-reason lines)
                            BEFORE the synthesised summary. Also appends a
                            debug trace to \$DEBUG_LOG.
    -n | --dry-run          Print intended actions, do nothing.
    -f | --force            Act on whitelisted rows too (the whitelist normally
                            protects ALL selectors, including #N and by-name).
    -y | --yes              Don't prompt for confirmation on destructive ops.
    -h | --help             This help.
    -V | --version          Print version, commits past its release commit
                            (in a checkout; a copy: its stamp) and build id.
    stamp-version           Record this commit (SCRIPT_COMMIT) in the file
                            and amend, so a deployed copy can say what it is.
    --run-tests [FILTER]    Run the built-in tests (TAP); FILTER: only those
                            whose name contains it.

SITE ($SITE_CONF, read first when there -- its DATA_BASE_DIR,
LOG_BASE_DIR and CONFIG_SEARCH_DIR; /var/db and /var/log without it):
    state dir:  <DATA_BASE_DIR>/<user>/$PROG   here: $STATE_DIR
    debug log:  <LOG_BASE_DIR>/<user>/$PROG.log   here: $DEBUG_LOG
    (STATE_DIR / DEBUG_LOG in the config override both)

CONFIG SEARCH ORDER (first hit wins):
$(config_search_paths | sed 's/^/    /')

EXAMPLES:
    $PROG                                  # default: culprits + state
    $PROG status                           # verbose overview
    sudo $PROG culprits
    sudo $PROG kill rapportd               # by name
    sudo $PROG kill 2                      # by row number from last culprits
    sudo $PROG prevent #2                  # # is optional
    sudo $PROG prevent com.apple.rapportd  # by label
    sudo $PROG restore 1                   # row 1 of 'state' list
    sudo $PROG restore all
$(config_offer_lines | sed -n 1p)

EXIT STATUS:
    0  ok                 1  generic error
    2  usage error        3  no blockers found / nothing to do
EOF
    [ -z "$SITE_ERR" ] || printf '\n!!! %s\n' "$SITE_ERR"
}

# ----------------------------------------------------------------------------
# CONFIG
# ----------------------------------------------------------------------------
print_default_config() {
    cat <<'EOF'
# my-power.conf — sourced as POSIX sh
#
# All values are optional; commented entries show defaults.

# State directory (where we record disabled services for restore) and debug
# log. DATA_BASE_DIR / LOG_BASE_DIR come from the site file
# (/LINKS/default/site.conf; /var/db and /var/log without it).
# STATE_DIR="$DATA_BASE_DIR/$(id -un)/my-power"
# DEBUG_LOG="$LOG_BASE_DIR/$(id -un)/my-power.log"

# Assertion types that "block sleep" (system / display)
# SLEEP_ASSERTIONS="PreventUserIdleSystemSleep PreventSystemSleep NoIdleSleepAssertion"
# DISPLAY_ASSERTIONS="PreventUserIdleDisplaySleep NoDisplaySleepAssertion"

# Whitelist — space-separated tokens. Each token is matched against:
#   - exact PID
#   - substring of process name
#   - substring of launchd label
#   - exact assertion type
# Whitelisted entries are *never* killed/prevented (even with 'all').
#
# Reasonable starting point — these are almost always benign or essential:
WHITELIST="WindowServer loginwindow coreaudiod hidd \
           com.apple.WindowServer com.apple.loginwindow \
           NoDisplaySleepAssertion"

# How many lines of wake-history to show by default
# WAKE_HISTORY_LINES=40

# How many extracted power events to show in 'wake-history' (narrative view).
# WAKE_HISTORY_EVENTS=10
EOF
}

# sh: 0 not there, 1 there ([ -r ] it: unreadable is the error), 2 cannot tell
# Judged by the system's own answer, never by mode bits: macOS can refuse a
# look the bits allow (TCC). On 2, _sa_m says why, for the error message.
site_absent() {
	[ -e "$1" ] && return 1
	_sa_m=$(LC_ALL=C ls -d -- "$1" 2>&1 > /dev/null)
	case $_sa_m in *": No such file or directory") return 0 ;; esac
	if [ -n "$_sa_m" ]; then _sa_m="the system says: ${_sa_m##*: }"
	elif [ -L "$1" ]; then _sa_m="a link to nothing"
	else _sa_m="listed, but it cannot be looked at"; fi
	return 2
}

# The site's values for every tool, from SITE_CONF -- the one site path this
# tool knows. The neutral values first, so an exported variable never takes
# their place; then the file's plain KEY="value" lines, when it is there.
# There but unreadable is an error (SITE_ERR, returns 1), never the neutral
# values: they would keep this user's state apart from everyone else's. The
# caller decides when to die, so --help still works on a broken site.
read_site() {
    DATA_BASE_DIR="/var/db"; LOG_BASE_DIR="/var/log"
    CONFIG_SEARCH_DIR=""; CONFIG_OFFER_DIR=""; CONFIG_OFFER_NOTE=""
    SITE_ERR=""
    # cannot tell (a link to nothing, a folder on the way this user cannot
    # search -- where [ -e ] says "no") is the same error as unreadable
    site_absent "$SITE_CONF"
    case $? in
        0) return 0 ;;
        2) SITE_ERR="cannot tell whether '$SITE_CONF' is there ($_sa_m) -- the site's directories for every tool; its group must include $(id -un)"
           return 1 ;;
    esac
    if [ ! -r "$SITE_CONF" ]; then
        SITE_ERR="cannot read '$SITE_CONF' -- the site's directories for every tool; its group must include $(id -un)"
        return 1
    fi
    # shellcheck disable=SC1090  # the site file's path is a variable (tests point it elsewhere)
    . "$SITE_CONF" || { SITE_ERR="'$SITE_CONF' failed to load"; return 1; }
}

# The defaults that lie under the site's bases: the user it runs as, then
# this tool. The config, loaded after, may set either.
site_defaults() {
    STATE_DIR="$DATA_BASE_DIR/$(id -un)/$PROG"
    DEBUG_LOG="$LOG_BASE_DIR/$(id -un)/$PROG.log"
}

# Where the config is looked for, first hit wins: the site's search directory
# (both spellings, .conf first), then ~, /etc, /usr/local/etc.
config_search_paths() {
    [ -z "$CONFIG_SEARCH_DIR" ] || printf '%s\n' "$CONFIG_SEARCH_DIR/$PROG.conf" "$CONFIG_SEARCH_DIR/$PROG"
    printf '%s\n' "$HOME/.$PROG.conf" "/etc/$PROG.conf" "/usr/local/etc/$PROG.conf"
}

# Where to write a config, most common place first: the site's offer
# directory -- only where the site's search directory is searched, which a
# file there reaches as the note says; never the search directory itself, a
# farm -- then /etc, then ~. Only paths the search reads.
config_offer_paths() {
    if [ -n "$CONFIG_OFFER_DIR" ] && [ -n "$CONFIG_SEARCH_DIR" ]; then printf '%s\n' "$CONFIG_OFFER_DIR/$PROG.conf"; fi
    _s=$(config_search_paths)
    for _o in "/etc/$PROG.conf" "$HOME/.$PROG.conf"; do
        is_line_of "$_o" "$_s" && printf '%s\n' "$_o"
    done
}

# is_line_of LINE LIST  -- true when LINE is a whole line of LIST.
# A case, never a pipe into grep -q: grep -q exits at its first match, and
# the writer's next line then fails with "write error: Broken pipe".
is_line_of() {
    case "
$2
" in *"
$1
"*) return 0 ;; esac
    return 1
}

# Each offered place as a paste-ready line, the site's note beside its own.
config_offer_lines() {
    config_offer_paths | while IFS= read -r _o; do
        if [ "$_o" = "$CONFIG_OFFER_DIR/$PROG.conf" ] && [ -n "$CONFIG_OFFER_NOTE" ]; then
            printf '    %s --create-config %s   (%s)\n' "$PROG" "$_o" "$CONFIG_OFFER_NOTE"
        else
            printf '    %s --create-config %s\n' "$PROG" "$_o"
        fi
    done
}

resolve_config() {
    # If user passed --config <PATH>, use that (must exist).
    if [ -n "$CONFIG_FILE_ARG" ]; then
        [ -f "$CONFIG_FILE_ARG" ] || die "--config: file not found: $CONFIG_FILE_ARG"
        CONFIG_FILE="$CONFIG_FILE_ARG"
        return 0
    fi
    # Otherwise walk the search path.
    CONFIG_FILE=""
    while IFS= read -r _f; do
        if [ -f "$_f" ]; then
            CONFIG_FILE="$_f"
            return 0
        fi
    done <<_EOF
$(config_search_paths)
_EOF
}

load_config() {
    if [ -n "$CONFIG_FILE" ]; then
        log_debug "loading config: $CONFIG_FILE"
        # shellcheck disable=SC1090
        . "$CONFIG_FILE" || warn "failed to source $CONFIG_FILE"
    fi
}

# ----------------------------------------------------------------------------
# WHITELIST matching
# ----------------------------------------------------------------------------
# Returns 0 if any of (pid, name, label, type) matches a whitelist token.
# True for assertions that are technically "blockers" but functionally
# benign: the same ones we filter from the event timeline as noise.
# Currently: powerd's "Powerd - Prevent sleep while display is on" — this
# just means the display is on, it is NOT a runaway app.
_is_benign_blocker() {
    _bb_name="$1"; _bb_type="$2"; _bb_aname="$3"
    if [ "$_bb_name" = "powerd" ] && [ "$_bb_type" = "PreventUserIdleSystemSleep" ]; then
        case "$_bb_aname" in
            *"Prevent sleep while display is on"*) return 0 ;;
        esac
    fi
    return 1
}

is_whitelisted() {
    _pid="$1"; _name="$2"; _label="$3"; _type="$4"
    [ -n "$WHITELIST" ] || return 1
    for _tok in $WHITELIST; do
        [ "$_tok" = "$_pid"  ] && return 0
        [ "$_tok" = "$_type" ] && return 0
        case "$_name"  in *"$_tok"*) return 0 ;; esac
        case "$_label" in *"$_tok"*) return 0 ;; esac
    done
    return 1
}

# ----------------------------------------------------------------------------
# pmset assertion parsing
# ----------------------------------------------------------------------------
# Emits, one per line, TAB-separated:
#   PID<TAB>PROCNAME<TAB>ASSERTION_TYPE<TAB>HELD_FOR<TAB>NAME
#
# Example pmset -g assertions excerpt:
#   pid 396(rapportd): [0x00...] 03:19:31 PreventUserIdleSystemSleep named: "..."
#       Created for PID: 396.
# Some lines have no `named:` part — we set NAME to "-".
parse_assertions() {
    pmset -g assertions 2>/dev/null | awk '
        BEGIN { in_listed = 0 }
        /^Listed by owning process:/ { in_listed = 1; next }
        /^Kernel Assertions/         { in_listed = 0 }
        /^Idle sleep preventers/     { in_listed = 0 }
        in_listed && /^[[:space:]]*pid[[:space:]]+[0-9]+\(/ {
            line = $0
            # extract PID
            sub(/^[[:space:]]*pid[[:space:]]+/, "", line)
            pid = line + 0
            # extract proc name between ( and )
            n = index(line, "(")
            rest = substr(line, n + 1)
            cl  = index(rest, ")")
            procname = substr(rest, 1, cl - 1)
            after = substr(rest, cl + 1)
            # after looks like: ": [0x...] 03:19:31 PreventUserIdleSystemSleep named: \"...\" ..."
            # strip leading ": ["
            sub(/^[: \t]*\[[^]]*\][[:space:]]*/, "", after)
            # next token: held-for duration
            split(after, parts, /[[:space:]]+/)
            held = parts[1]
            atype = parts[2]
            # named: "..." — extract content between first pair of double quotes
            name = "-"
            qi = index(after, "named:")
            if (qi > 0) {
                tail = substr(after, qi)
                q1 = index(tail, "\"")
                if (q1 > 0) {
                    tail2 = substr(tail, q1 + 1)
                    q2 = index(tail2, "\"")
                    if (q2 > 0) name = substr(tail2, 1, q2 - 1)
                }
            }
            printf "%s\t%s\t%s\t%s\t%s\n", pid, procname, atype, held, name
        }
    '
}

# Filter parse_assertions output to sleep blockers only (system+display by default).
filter_sleep_blockers() {
    # arg 1: "all" | "system" | "display"   (default "all")
    _mode="${1:-all}"
    case "$_mode" in
        system)  _types="$SLEEP_ASSERTIONS" ;;
        display) _types="$DISPLAY_ASSERTIONS" ;;
        *)       _types="$SLEEP_ASSERTIONS $DISPLAY_ASSERTIONS" ;;
    esac
    awk -v types="$_types" '
        BEGIN { n = split(types, T, " "); for (i=1;i<=n;i++) wanted[T[i]] = 1 }
        { if ($3 in wanted) print }
    '
}

# ----------------------------------------------------------------------------
# PID → launchd label mapping
# ----------------------------------------------------------------------------
# Echoes:  LABEL<TAB>DOMAIN   (DOMAIN like "system" or "gui/501")
# Echoes empty on failure.
pid_to_launchd() {
    _pid="$1"
    [ -n "$_pid" ] || { printf '\t'; return 1; }

    # Try `launchctl procinfo` (requires root for most system services).
    # Output contains lines like "service name = com.apple.foo"
    # and "domain = system" or "domain = gui/501 ..."
    _info=$(launchctl procinfo "$_pid" 2>/dev/null || true)
    if [ -n "$_info" ]; then
        _label=$(printf '%s\n' "$_info" \
            | awk -F'=' '/^[[:space:]]*service name[[:space:]]*=/{
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit
            }')
        _domain=$(printf '%s\n' "$_info" \
            | awk -F'=' '/^[[:space:]]*domain[[:space:]]*=/{
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
                # take first word only ("system" or "gui/501" etc.)
                split($2, a, /[[:space:]]+/); print a[1]; exit
            }')
        if [ -n "$_label" ]; then
            printf '%s\t%s\n' "$_label" "${_domain:-system}"
            return 0
        fi
    fi

    # Fallback: `launchctl list | awk '$1==pid {print $3}'` (user domain only)
    _label=$(launchctl list 2>/dev/null \
        | awk -v p="$_pid" 'NR>1 && $1==p { print $3; exit }')
    if [ -n "$_label" ]; then
        # user domain — guess gui/<uid>
        _uid=$(id -u)
        printf '%s\tgui/%s\n' "$_label" "$_uid"
        return 0
    fi

    printf '\t'
    return 1
}

# ----------------------------------------------------------------------------
# POWER KNOBS  (pmset settings, short-name registry)
# ----------------------------------------------------------------------------
# Single source of truth: SHORT<TAB>pmset_name<TAB>description
# Add a row here and it appears in `get`, `set`, and the summary.  No
# other code references these names individually.
knob_table() {
    cat <<'EOF'
tka	tcpkeepalive	keep TCP alive during sleep (Wake-on-WiFi driver)
pn	powernap	Power Nap (umbrella: sleep-time maintenance/iCloud sync)
dw	darkwakes	background tasks during darkwake (Time Machine, iCloud, ...)
nos	networkoversleep	stay awake while a network connection is in use
womp	womp	Wake-On-LAN magic packet (Ethernet)
pw	proximitywake	wake when a nearby iPhone receives a call/message
ds	displaysleep	display sleep timer (minutes; 0 = never)
disks	disksleep	disk spindown timer (minutes; 0 = never)
sleep	sleep	system sleep timer (minutes; 0 = never / disabled)
hib	hibernatemode	0 = sleep only, 3 = safe sleep (default), 25 = hibernate only
tts	ttyskeepawake	stay awake while an SSH/TTY session is open
lid	lidwake	wake on lid open
acwake	acwake	wake when AC power source changes
sb	standby	enable standby (deep sleep after standbydelay)
EOF
}

# Echo "FULL_NAME<TAB>DESCRIPTION" for SHORT, empty on miss.
knob_lookup() {
    knob_table | awk -F'\t' -v s="$1" '$1==s {print $2 "\t" $3; exit}'
}

# Map pmset CLI name -> persisted plist key name.  Most are identical;
# the few that differ are hardcoded.  Used as a fallback source when
# `pmset -g` / `pmset -g custom` don't surface the knob (Apple Silicon
# hides several historically-Intel knobs from the active-settings view
# even though pmset itself still accepts the set).
_pmset_to_plist_key() {
    case "$1" in
        darkwakes)     printf 'DarkWakeBackgroundTasks' ;;
        disksleep)     printf 'Disk Sleep Timer' ;;
        displaysleep)  printf 'Display Sleep Timer' ;;
        sleep)         printf 'System Sleep Timer' ;;
        womp)          printf 'Wake On LAN' ;;
        lidwake)       printf 'LidWake' ;;
        acwake)        printf 'Wake on AC Change' ;;
        proximitywake) printf 'ProximityWake' ;;
        *)             printf '%s' "$1" ;;
    esac
}

# Resolve a pmset knob's current value.  Sources tried in order:
#   1. `pmset -g` + `pmset -g custom` (passed in as $1, captured by caller
#      so we don't fork pmset N times for a full-table print).
#   2. /Library/Preferences/com.apple.PowerManagement.plist (the persisted
#      store; covers knobs pmset accepts but doesn't echo).
# Echos the value, or empty on total miss.  Boolean true/false get
# normalised to 1/0 so the table column is uniform.
_resolve_knob_value() {
    _pg_blob="$1"; _full="$2"
    _v=$(printf '%s\n' "$_pg_blob" | awk -v k="$_full" '$1==k {print $2; exit}')
    if [ -n "$_v" ]; then printf '%s' "$_v"; return; fi
    _plist=/Library/Preferences/com.apple.PowerManagement.plist
    [ -r "$_plist" ] || return
    _pkey=$(_pmset_to_plist_key "$_full")
    for _src in 'AC Power' 'Battery Power' 'SystemPowerSettings'; do
        _v=$(plutil -extract "$_src.$_pkey" raw "$_plist" 2>/dev/null)
        if [ -n "$_v" ]; then
            case "$_v" in
                true)  printf '1'  ;;
                false) printf '0'  ;;
                *)     printf '%s' "$_v" ;;
            esac
            return
        fi
    done
}

# Echo SHORT for FULL_NAME, empty on miss (used by status to label rows).
knob_short_for_full() {
    knob_table | awk -F'\t' -v f="$1" '$2==f {print $1; exit}'
}

# Print every knob with its currently-active value (one row per knob).
# Used by both `my-power get` (full table) and the summary (compact view).
# Reads pmset -g once and joins.
_print_knob_table() {
    _mode="${1:-full}"  # "full" or "compact"
    # Active settings + per-source defaults — some knobs (lidwake,
    # acwake, darkwakes, proximitywake, ...) only appear in -g custom.
    _pg=$( { pmset -g 2>/dev/null; pmset -g custom 2>/dev/null; } )
    if [ "$_mode" = "full" ]; then
        printf '  %-6s %-20s %-5s %s\n' 'short' 'pmset-name' 'now' 'description'
        printf '  %-6s %-20s %-5s %s\n' '------' '--------------------' '-----' \
            '------------------------------------------------'
    fi
    _saw_unknown=0
    _ut=$(mktemp 2>/dev/null || printf '/tmp/mpd.knobs.%s' "$$")
    knob_table > "$_ut"
    while IFS='	' read -r _s _f _d; do
        [ -n "$_s" ] || continue
        _v=$(_resolve_knob_value "$_pg" "$_f")
        if [ -z "$_v" ]; then
            _saw_unknown=1
            printf '  %-6s %-20s %-5s %s\n' "$_s" "$_f" '?' "$_d"
        else
            printf '  %-6s %-20s %-5s %s\n' "$_s" "$_f" "$_v" "$_d"
        fi
    done < "$_ut"
    rm -f "$_ut"
    if [ "$_mode" = "full" ] && [ "$_saw_unknown" -eq 1 ]; then
        printf '\n  ?  = not surfaced by pmset or the persisted plist on this\n'
        printf '       build.  On Apple Silicon, a few knobs (proximitywake,\n'
        printf '       lidwake, acwake) are "set-only" -- pmset accepts the\n'
        printf '       command but the value is not readable here.  The setting\n'
        printf '       may still take effect; you just cannot verify via my-power.\n'
    fi
}

action_get() {
    if [ -n "$SELECTOR" ]; then
        # Single-knob mode
        _info=$(knob_lookup "$SELECTOR")
        if [ -z "$_info" ]; then
            warn "unknown knob short-name: '$SELECTOR'"
            printf '\nKnown knobs:\n' >&2
            knob_table | awk -F'\t' '{printf "  %-6s %s\n", $1, $2}' >&2
            exit 2
        fi
        _full=$(printf '%s' "$_info" | cut -f1)
        _desc=$(printf '%s' "$_info" | cut -f2)
        _v=$(_resolve_knob_value \
            "$( { pmset -g 2>/dev/null; pmset -g custom 2>/dev/null; } )" \
            "$_full")
        printf '== power knob: %s ==\n' "$SELECTOR"
        printf '  short:      %s\n' "$SELECTOR"
        printf '  pmset name: %s\n' "$_full"
        printf '  current:    %s\n' "${_v:-?}"
        printf '  meaning:    %s\n' "$_desc"
        printf '\n  Set with:   sudo %s set %s <value> [-b|-c|-u]\n' \
            "$PROG" "$SELECTOR"
        return 0
    fi
    printf '== power knobs (active values) ==\n'
    _print_knob_table full
    printf '\n  Set with:    sudo %s set <short> <value> [-b|-c|-u]\n' "$PROG"
    printf '  Examples:    sudo %s set tka 0          # disable Wake-on-WiFi globally\n' \
        "$PROG"
    printf '               sudo %s set ds 5 -b        # 5-min display sleep on battery only\n' \
        "$PROG"
    printf '               sudo %s set pn 0           # disable Power Nap\n' \
        "$PROG"
    printf '\n  Power-source scope:  -a all (default)  -b battery  -c AC/charger  -u UPS\n'
}

action_set() {
    is_root || die "set requires root (re-run with sudo)"
    [ -n "${SET_KNOB:-}" ] || die "set: <short> required (see 'my-power get' for list)"
    [ -n "${SET_VAL:-}" ]  || die "set: <value> required"

    _info=$(knob_lookup "$SET_KNOB")
    if [ -z "$_info" ]; then
        warn "unknown knob short-name: '$SET_KNOB'"
        printf '\nKnown knobs:\n' >&2
        knob_table | awk -F'\t' '{printf "  %-6s %s\n", $1, $2}' >&2
        exit 2
    fi
    _full=$(printf '%s' "$_info" | cut -f1)
    _desc=$(printf '%s' "$_info" | cut -f2)

    # Validate value: pmset knobs all take non-negative integers.
    case "$SET_VAL" in
        ''|*[!0-9]*) die "set: value must be a non-negative integer (got '$SET_VAL')" ;;
    esac

    _old=$(_resolve_knob_value \
        "$( { pmset -g 2>/dev/null; pmset -g custom 2>/dev/null; } )" \
        "$_full")
    _scope="${SET_SCOPE:--a}"
    _scope_desc="all sources"
    case "$_scope" in
        -b) _scope_desc="battery only" ;;
        -c) _scope_desc="AC/charger only" ;;
        -u) _scope_desc="UPS only" ;;
        -a) _scope_desc="all sources" ;;
    esac

    printf '%s: set %s (%s) from %s to %s, scope=%s\n' \
        "$PROG" "$SET_KNOB" "$_full" "${_old:-?}" "$SET_VAL" "$_scope_desc"
    printf '       (%s)\n' "$_desc"
    printf '       command: pmset %s %s %s\n' "$_scope" "$_full" "$SET_VAL"

    if [ "$DRY_RUN" -eq 1 ]; then
        printf '       (dry-run; not running)\n'
        return 0
    fi
    pmset "$_scope" "$_full" "$SET_VAL" \
        || die "pmset $_scope $_full $SET_VAL failed (exit $?)"

    _new=$(_resolve_knob_value \
        "$( { pmset -g 2>/dev/null; pmset -g custom 2>/dev/null; } )" \
        "$_full")
    if [ -n "$_new" ]; then
        printf '       OK; %s is now: %s\n' "$_full" "$_new"
    else
        printf '       OK; pmset accepted the command.  The current value of\n'
        printf '       %s is not surfaced by pmset or the persisted plist on\n' "$_full"
        printf '       this build (likely Apple Silicon -- proximitywake / lidwake\n'
        printf '       / acwake fall in this bucket); the setting may still take\n'
        printf '       effect, but my-power cannot verify it for you.\n'
    fi
}

# ----------------------------------------------------------------------------
# DISPLAY: default / status / culprits / wake-history / scheduled
# ----------------------------------------------------------------------------
# Default action when no verb is given:
#   - bare:  only the synthesised one-screen summary.
#   - -D:    full raw view first (culprits + state + 10-event timeline +
#            wake reasons), then the summary at the bottom.
action_default() {
    if [ "$DEBUG" -eq 1 ]; then
        action_default_raw
        printf '\n'
    fi
    action_summary
}

# The pre-1.2 default output: raw blocks. Now only printed under -D, or as
# the body of 'status' which prepends the verbose host/settings header.
action_default_raw() {
    action_culprits
    printf '\n'
    action_state
    printf '\n'
    action_wake_history
}

action_status() {
    printf '== %s status ==\n' "$PROG"
    printf '  host:      %s\n' "$(hostname -s)"
    printf '  uname:     %s\n' "$(uname -srm)"
    printf '  config:    %s\n' "${CONFIG_FILE:-<none>}"
    printf '  state dir: %s\n' "$STATE_DIR"
    printf '  whitelist: %s\n' "${WHITELIST:-<empty>}"
    printf '\n'

    printf '== sleep settings (pmset -g) ==\n'
    pmset -g 2>/dev/null | sed 's/^/  /'
    printf '\n'

    printf '== scheduled wakes (pmset -g sched) ==\n'
    pmset -g sched 2>/dev/null | sed 's/^/  /'
    printf '\n'

    # status is always verbose: include the raw blocks AND the summary,
    # regardless of -D. -D adds no extra information here.
    action_default_raw
    printf '\n'
    action_summary
    printf '\n'

    printf 'Tip:  %s wake-history    %s prevent <name>    %s restore all\n' \
        "$PROG" "$PROG" "$PROG"
}

# ----------------------------------------------------------------------------
# SYNTHESISED SUMMARY  (the default top-of-screen output)
# ----------------------------------------------------------------------------
# One-screen synthesis of: active blockers, prevented state, recent power
# events (deduped narrative), and unified-log wake reasons (root only).
# Designed to answer "is anything weird?" in <20 lines.
action_summary() {
    _events_n="${WAKE_HISTORY_EVENTS:-10}"
    _tmp=$(mktemp 2>/dev/null || printf '/tmp/mpd.sum.%s' "$$")
    _ev="${_tmp}.events"
    _dd="${_tmp}.dedup"

    pmset -g log > "$_tmp" 2>/dev/null
    extract_power_events "$_tmp" > "$_ev"
    awk -F'\t' '
        function emit() {
            if (prev_cat == "") return
            if (n > 1) {
                if (first_ts != last_ts)
                    printf "%s..%s\t%s\t%s (x%d)\n",
                           first_ts, substr(last_ts, 12), prev_cat, prev_desc, n
                else
                    printf "%s\t%s\t%s (x%d)\n",
                           first_ts, prev_cat, prev_desc, n
            } else printf "%s\t%s\t%s\n", first_ts, prev_cat, prev_desc
        }
        { if ($2==prev_cat && $3==prev_desc) { n++; last_ts=$1; next }
          emit(); first_ts=$1; last_ts=$1; prev_cat=$2; prev_desc=$3; n=1 }
        END { emit() }
    ' "$_ev" > "$_dd"

    printf '== summary ==\n'

    # ---- Right now: active blockers ----
    _rows=$(parse_assertions | filter_sleep_blockers all)
    _b_total=0
    _b_benign=0
    _b_real=0
    if [ -n "$_rows" ]; then
        _b_total=$(printf '%s\n' "$_rows" | awk 'END{print NR}')
        _bw_tmp=$(mktemp 2>/dev/null || printf '/tmp/mpd.sumbw.%s' "$$")
        printf '%s\n' "$_rows" > "$_bw_tmp"
        while IFS='	' read -r _p _n _t _h _a; do
            [ -n "$_p" ] || continue
            if _is_benign_blocker "$_n" "$_t" "$_a"; then
                _b_benign=$((_b_benign + 1))
            elif is_whitelisted "$_p" "$_n" "" "$_t"; then
                _b_benign=$((_b_benign + 1))
            else
                _b_real=$((_b_real + 1))
            fi
        done < "$_bw_tmp"
        rm -f "$_bw_tmp"
    fi

    printf '  Right now:\n'
    if [ "$_b_total" -eq 0 ]; then
        printf '    - no active sleep blockers\n'
    elif [ "$_b_real" -eq 0 ]; then
        printf '    - %s active sleep blocker(s), all benign\n' "$_b_total"
    else
        printf '    - %s active sleep blocker(s): %s real, %s benign\n' \
            "$_b_total" "$_b_real" "$_b_benign"
    fi
    if [ "$_b_total" -gt 0 ]; then
        _bx=$(mktemp 2>/dev/null || printf '/tmp/mpd.sumbx.%s' "$$")
        printf '%s\n' "$_rows" > "$_bx"
        while IFS='	' read -r _p _n _t _h _a; do
            [ -n "$_p" ] || continue
            _flag=""
            if _is_benign_blocker "$_n" "$_t" "$_a"; then
                _flag=' (benign -- "display is on")'
            elif is_whitelisted "$_p" "$_n" "" "$_t"; then
                _flag=' (whitelisted)'
            fi
            printf '        %s (pid %s) %s, held %s%s\n' \
                "$_n" "$_p" "$_t" "$_h" "$_flag"
        done < "$_bx"
        rm -f "$_bx"
    fi

    # ---- prevented services ----
    _sf=$(state_file)
    _s_count=0
    if [ -f "$_sf" ] && [ -s "$_sf" ]; then
        _s_count=$(awk 'END{print NR}' "$_sf")
    fi
    if [ "$_s_count" -eq 0 ]; then
        printf '    - 0 services prevented\n'
    else
        printf '    - %s service(s) prevented (see "%s state")\n' "$_s_count" "$PROG"
    fi
    printf '\n'

    # ---- Power knobs (short-name -> pmset name -> current value -> meaning) ----
    printf '  Power knobs (short = pmset name; toggle with: sudo %s set <short> <value>):\n' \
        "$PROG"
    _print_knob_table full
    printf '\n'

    # ---- Recent activity ----
    if [ -s "$_dd" ]; then
        _last_lines=$(tail -n "$_events_n" "$_dd")
        _first_ts=$(printf '%s\n' "$_last_lines" | head -n 1 | cut -f1 | cut -c1-16)
        _last_ts=$(printf '%s\n' "$_last_lines" | tail -n 1 | cut -f1 | cut -c1-16)
        _shown=$(printf '%s\n' "$_last_lines" | awk 'END{print NR}')
        printf '  Recent activity (last %s events, %s -> %s):\n' \
            "$_shown" "$_first_ts" "$_last_ts"
        printf '%s\n' "$_last_lines" | awk -F'\t' '{
            ts = $1
            # Show just HH:MM (or HH:MM..HH:MM for ranges)
            if (ts ~ /\.\./) {
                # "YYYY-MM-DD HH:MM:SS..HH:MM:SS" -> "HH:MM..HH:MM"
                split(ts, a, "\\.\\.")
                sub(/^[^ ]+ /, "", a[1])    # strip date
                sub(/:[0-9][0-9]$/, "", a[1])
                sub(/:[0-9][0-9]$/, "", a[2])
                shown = a[1] ".." a[2]
            } else {
                sub(/^[^ ]+ /, "", ts)       # strip date
                sub(/:[0-9][0-9]$/, "", ts)  # strip :SS
                shown = ts
            }
            # Tag category compactly
            tag = $2
            if (tag == "DISPLAY-ON")  tag = "display ON "
            else if (tag == "DISPLAY-OFF") tag = "display OFF"
            else if (tag == "SLEEP")       tag = "SLEEP      "
            else if (tag == "WAKE")        tag = "WAKE       "
            else if (tag == "HIBERNATE")   tag = "HIBERNATE  "
            else if (tag == "DARK-WAKE")   tag = "dark wake  "
            else if (tag == "DARK-PROBE")  tag = "dark probe "
            else if (tag == "PREVENT")     tag = "prevent    "
            else if (tag == "PREVENT-END") tag = "prev. end  "
            else if (tag == "CAFFEINATE")  tag = "caffeinate "
            else if (tag == "NOTIF-WAKE")  tag = "notif. wake"
            else if (tag == "BATTERY")     tag = "battery    "
            printf "    %s  %s  %s\n", shown, tag, $3
        }'
    else
        printf '  Recent activity: (no events extracted)\n'
    fi
    printf '\n'

    # ---- Power events from unified log (root only, grouped) ----
    printf '  Power events (unified log, last 24h):\n'
    if is_root; then
        _wr_tmp="${_tmp}.wr"
        log show --last 24h --predicate \
            'eventMessage CONTAINS[c] "Wake reason"
              OR eventMessage CONTAINS[c] "Sleep transition"
              OR eventMessage CONTAINS[c] "Entering Sleep"
              OR eventMessage CONTAINS[c] "Going to sleep"
              OR eventMessage CONTAINS[c] "Hibernate"
              OR eventMessage CONTAINS[c] "PerfMode:"
              OR eventMessage CONTAINS[c] "ClamshellState"
              OR eventMessage CONTAINS[c] "Settings change for power source"' \
            --style compact 2>/dev/null > "$_wr_tmp" || true
        # Drop our own "log show" self-mention if present (the predicate
        # itself contains the keywords, so the log line that records the
        # invocation matches).
        if [ -s "$_wr_tmp" ]; then
            _tmp2="${_wr_tmp}.f"
            grep -v "log run noninteractively" "$_wr_tmp" > "$_tmp2" || true
            mv "$_tmp2" "$_wr_tmp"
        fi

        if [ ! -s "$_wr_tmp" ]; then
            printf '    - (no sleep/wake/hibernate events in last 24h)\n'
        else
            # Classify each line into one bucket and emit "BUCKET\tHH:MM".
            # Three sources of bugs the older per-bucket awks had:
            #   1. Continuation lines of powerd's multi-line "Settings
            #      change for power source" dumps were time-extracted
            #      from garbage (e.g. `"Hibernate File"` -> `File"`).
            #      Fix: only consider lines that START with a timestamp.
            #   2. WindowServer logs "System going to sleep" (lowercase),
            #      but the awk patterns were case-sensitive while the
            #      predicate's CONTAINS[c] is case-insensitive.
            #      Fix: tolower() before matching.
            #   3. `Setting Hibernate mode to 3` and `"Hibernate File"` /
            #      `"Hibernate Mode"` are config noise, not hibernate
            #      transitions.  Tighten the hibernate match to real
            #      transition verbs and explicitly exclude the config
            #      strings.
            # Emit rows as "TIMESTAMP\tBUCKET" so a chronological sort gives
            # us both event ordering AND deterministic ordering of distinct
            # events at the same second.  Timestamp precision is seconds
            # (YYYY-MM-DD HH:MM:SS) so the timeline phase-builder can
            # measure durations accurately.
            _class=$(awk '
                function ts_to_seconds(line) {
                    if (!match(line, /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]/))
                        return ""
                    return substr(line, RSTART, RLENGTH)
                }
                {
                    t = ts_to_seconds($0); if (t == "") next
                    low = tolower($0)

                    if (low ~ /systemwokenbywifi/) { print t "\tWIFI"; next }

                    if (low ~ /clamshellstate.*closed[[:space:]]*:[[:space:]]*1/) { print t "\tLID-CLOSE"; next }
                    if (low ~ /clamshellstate.*closed[[:space:]]*:[[:space:]]*0/) { print t "\tLID-OPEN";  next }

                    if (low ~ /settings change for power source change to ac power/)      { print t "\tAC";   next }
                    if (low ~ /settings change for power source change to battery power/) { print t "\tBATT"; next }

                    if (low ~ /current perfmode: unrestricted, target perfmode: restricted/) { print t "\tSLEEP"; next }
                    if (low ~ /current perfmode: restricted, target perfmode: unrestricted/) { print t "\tWAKE";  next }

                    if (low ~ /entering sleep|going to sleep|sleep transition.*to[[:space:]]+sleep|pmrd: system sleep/) {
                        print t "\tSLEEP"; next
                    }
                    if (low ~ /wake reason|wake from|pmrd: system wake/) {
                        print t "\tWAKE"; next
                    }

                    if (low ~ /hibernate/) {
                        if ($0 ~ /Setting Hibernate mode|"Hibernate File"|"Hibernate Mode"|HibernateMode/) next
                        if (low ~ /going to hibernate|hibernating|hibernate image|hibernate restore|hibernate complete|sleepimage/) {
                            print t "\tHIB"; next
                        }
                    }
                }
            ' "$_wr_tmp" | sort -u)

            _sleep_times=$(    printf '%s\n' "$_class" | awk -F'\t' '$2=="SLEEP"     {print $1}')
            _wake_times=$(     printf '%s\n' "$_class" | awk -F'\t' '$2=="WAKE"      {print $1}')
            _wifi_times=$(     printf '%s\n' "$_class" | awk -F'\t' '$2=="WIFI"      {print $1}')
            _hib_times=$(      printf '%s\n' "$_class" | awk -F'\t' '$2=="HIB"       {print $1}')
            _lid_close_times=$(printf '%s\n' "$_class" | awk -F'\t' '$2=="LID-CLOSE" {print $1}')
            _lid_open_times=$( printf '%s\n' "$_class" | awk -F'\t' '$2=="LID-OPEN"  {print $1}')
            _ac_times=$(       printf '%s\n' "$_class" | awk -F'\t' '$2=="AC"        {print $1}')
            _batt_times=$(     printf '%s\n' "$_class" | awk -F'\t' '$2=="BATT"      {print $1}')

            _sleep_n=$(    printf '%s' "$_sleep_times"     | awk 'NF{c++} END{print c+0}')
            _wake_n=$(     printf '%s' "$_wake_times"      | awk 'NF{c++} END{print c+0}')
            _wifi_n=$(     printf '%s' "$_wifi_times"      | awk 'NF{c++} END{print c+0}')
            _hib_n=$(      printf '%s' "$_hib_times"       | awk 'NF{c++} END{print c+0}')
            _lid_close_n=$(printf '%s' "$_lid_close_times" | awk 'NF{c++} END{print c+0}')
            _lid_open_n=$( printf '%s' "$_lid_open_times"  | awk 'NF{c++} END{print c+0}')
            _ac_n=$(       printf '%s' "$_ac_times"        | awk 'NF{c++} END{print c+0}')
            _batt_n=$(     printf '%s' "$_batt_times"      | awk 'NF{c++} END{print c+0}')

            # Format a time list down to "HH:MM HH:MM ..." for compactness.
            _fmt_times() {
                printf '%s\n' "$1" | awk '{print substr($2,1,5)}' \
                    | tr '\n' ' ' | sed 's/ $//'
            }

            if [ "$_sleep_n" -gt 0 ]; then
                printf '    - %s sleep transition(s): %s\n' \
                    "$_sleep_n" "$(_fmt_times "$_sleep_times")"
            fi
            if [ "$_wake_n" -gt 0 ]; then
                printf '    - %s wake transition(s): %s\n' \
                    "$_wake_n" "$(_fmt_times "$_wake_times")"
            fi
            if [ "$_wifi_n" -gt 0 ]; then
                printf '    - %s Wake-on-WiFi darkwake(s): %s\n' \
                    "$_wifi_n" "$(_fmt_times "$_wifi_times")"
                printf '      (airportd "Wake Reason not found" -- housekeeping; no user wake)\n'
            fi
            if [ "$_hib_n" -gt 0 ]; then
                printf '    - %s hibernate event(s): %s\n' \
                    "$_hib_n" "$(_fmt_times "$_hib_times")"
            fi
            if [ "$_lid_close_n" -gt 0 ] || [ "$_lid_open_n" -gt 0 ]; then
                printf '    - lid: %s close(s)' "$_lid_close_n"
                if [ "$_lid_close_n" -gt 0 ]; then
                    printf ' at %s' "$(_fmt_times "$_lid_close_times")"
                fi
                printf ', %s open(s)' "$_lid_open_n"
                if [ "$_lid_open_n" -gt 0 ]; then
                    printf ' at %s' "$(_fmt_times "$_lid_open_times")"
                fi
                printf '\n'
            fi
            if [ "$_ac_n" -gt 0 ] || [ "$_batt_n" -gt 0 ]; then
                printf '    - power source: %s -> AC' "$_ac_n"
                if [ "$_ac_n" -gt 0 ]; then
                    printf ' at %s' "$(_fmt_times "$_ac_times")"
                fi
                printf ', %s -> battery' "$_batt_n"
                if [ "$_batt_n" -gt 0 ]; then
                    printf ' at %s' "$(_fmt_times "$_batt_times")"
                fi
                printf '\n'
            fi
            if [ "$_sleep_n" -eq 0 ] && [ "$_wake_n" -eq 0 ] \
                    && [ "$_wifi_n" -eq 0 ] && [ "$_hib_n" -eq 0 ] \
                    && [ "$_lid_close_n" -eq 0 ] && [ "$_lid_open_n" -eq 0 ] \
                    && [ "$_ac_n" -eq 0 ] && [ "$_batt_n" -eq 0 ]; then
                printf '    - %s line(s), none classifiable (use -D for raw)\n' \
                    "$(awk 'END{print NR}' "$_wr_tmp")"
            fi

            # ---- Power-state TIMELINE ----
            # Reconstruct the AWAKE / SLEEP / HIBERNATE phase machine from
            # the classified events.  SLEEP / WAKE / HIB events change
            # state; WIFI / LID-* / AC / BATT events annotate the current
            # phase.  Each phase is emitted as TAB-separated:
            #     T_START \t T_END \t STATE \t ANNOTATIONS
            # then the shell loop formats with human-readable durations.
            _phases=$(printf '%s\n' "$_class" | awk -F'\t' '
                function emit(state, t1, t2, ann) {
                    if (state == "" || t1 == "") return
                    print t1 "\t" t2 "\t" state "\t" ann
                }
                function reset_phase(newstate, ts) {
                    state = newstate; phase_start = ts; ann = ""
                    # Clear the per-phase dedup map.  awk has no `delete arr`
                    # in strict POSIX but `for (k in seen) delete seen[k]`
                    # works on both gawk and BSD awk.
                    for (k in seen) delete seen[k]
                }
                BEGIN { state = ""; phase_start = ""; ann = ""; split("", seen) }
                {
                    ts = $1; cat = $2
                    if (cat == "SLEEP" || cat == "WAKE" || cat == "HIB") {
                        newstate = (cat == "SLEEP") ? "SLEEP" : \
                                   (cat == "WAKE")  ? "AWAKE" : "HIBERNATE"
                        if (newstate != state) {
                            emit(state, phase_start, ts, ann)
                            reset_phase(newstate, ts)
                        }
                        next
                    }
                    # Annotation events — attach to current phase, deduped
                    # at minute precision (powerd:displayState logs each
                    # lid event twice within the same minute).
                    label = cat
                    if (cat == "WIFI")      label = "WoW"
                    if (cat == "LID-CLOSE") label = "lid-CLOSE"
                    if (cat == "LID-OPEN")  label = "lid-OPEN"
                    if (cat == "BATT")      label = "->battery"
                    if (cat == "AC")        label = "->AC"
                    tag = label "@" substr(ts, 12, 5)
                    if (tag in seen) next
                    seen[tag] = 1
                    ann = ann " " tag
                }
                END { emit(state, phase_start, "now", ann) }
            ')

            if [ -n "$_phases" ]; then
                printf '\n  Power state timeline (last 24h, oldest first):\n'
                _now=$(date '+%Y-%m-%d %H:%M:%S')
                _now_epoch=$(date '+%s')
                # POSIX-safe field walk; can't use a here-string in dash.
                _pt=$(mktemp 2>/dev/null || printf '/tmp/mpd.pt.%s' "$$")
                printf '%s\n' "$_phases" > "$_pt"
                while IFS='	' read -r _t1 _t2 _state _ann; do
                    [ -n "$_t1" ] || continue
                    if [ "$_t2" = "now" ]; then
                        _t2_disp="now"
                        _e2="$_now_epoch"
                    else
                        _t2_disp=$(printf '%s' "$_t2" | cut -c12-16)
                        _e2=$(date -j -f '%Y-%m-%d %H:%M:%S' "$_t2" '+%s' 2>/dev/null || echo 0)
                    fi
                    _t1_disp=$(printf '%s' "$_t1" | cut -c12-16)
                    _e1=$(date -j -f '%Y-%m-%d %H:%M:%S' "$_t1" '+%s' 2>/dev/null || echo 0)
                    _diff=$((_e2 - _e1))
                    if [ "$_diff" -lt 0 ]; then _diff=0; fi
                    if   [ "$_diff" -lt 60 ];   then _dur=$(printf '%ds' "$_diff")
                    elif [ "$_diff" -lt 3600 ]; then _dur=$(printf '%dm %ds' $((_diff / 60)) $((_diff % 60)))
                    elif [ "$_diff" -lt 86400 ];then _dur=$(printf '%dh %dm' $((_diff / 3600)) $(((_diff % 3600) / 60)))
                    else                              _dur=$(printf '%dd %dh' $((_diff / 86400)) $(((_diff % 86400) / 3600)))
                    fi
                    # Trim leading space from annotations.
                    _ann_trim=$(printf '%s' "$_ann" | sed 's/^ *//')
                    if [ -n "$_ann_trim" ]; then
                        printf '    %s -> %-5s  %-9s  (%s)  -- %s\n' \
                            "$_t1_disp" "$_t2_disp" "$_state" "$_dur" "$_ann_trim"
                    else
                        printf '    %s -> %-5s  %-9s  (%s)\n' \
                            "$_t1_disp" "$_t2_disp" "$_state" "$_dur"
                    fi
                done < "$_pt"
                rm -f "$_pt"
            fi
        fi
        rm -f "$_wr_tmp"
    else
        printf '    - (run as root for unified-log sleep/wake/hibernate events)\n'
    fi

    rm -f "$_tmp" "$_ev" "$_dd"
}


# Compact culprit list, one per line, with launchd label resolution.
# Side-effect: writes $STATE_DIR/last-culprits.tsv so 'prevent N' works.
action_culprits() {
    printf '== sleep blockers (active assertions) ==\n'
    _rows=$(parse_assertions | filter_sleep_blockers all)
    if [ -z "$_rows" ]; then
        printf '  (none — nothing is currently blocking sleep)\n'
        # Truncate stale cache so 'prevent N' can't resurrect old entries.
        _cf=$(last_culprits_file)
        if [ -f "$_cf" ]; then
            : > "$_cf" 2>/dev/null || true
        fi
        return 0
    fi
    printf '  %-3s %1s %-5s %-22s %-32s %-10s %s\n' \
        '#'   ''  'PID'   'PROCESS' 'ASSERTION' 'HELD' 'LABEL [domain]'
    printf '  %-3s %1s %-5s %-22s %-32s %-10s %s\n' \
        '---' '-' '-----' '----------------------' \
        '--------------------------------' '----------' \
        '----------------------------------------'

    # Prepare cache file (best-effort: don't die if we can't create state dir
    # for non-destructive ops).
    _cf=$(last_culprits_file)
    if mkdir -p "$STATE_DIR" 2>/dev/null; then
        : > "$_cf" 2>/dev/null || _cf=""
    else
        _cf=""
    fi

    # Use a temp file so the while-loop counter is preserved (no pipe-subshell).
    _tmp=$(mktemp 2>/dev/null || printf '/tmp/mpd.c.%s' $$)
    printf '%s\n' "$_rows" > "$_tmp"
    _n=0
    while IFS='	' read -r pid name atype held aname; do
        _n=$((_n + 1))
        _ll=$(pid_to_launchd "$pid")
        _label=$(printf '%s' "$_ll" | cut -f1)
        _dom=$(  printf '%s' "$_ll" | cut -f2)
        _flag=' '
        if is_whitelisted "$pid" "$name" "$_label" "$atype"; then
            _flag='W'
        fi
        _disp_label="${_label:-?}"
        [ -n "$_dom" ] && _disp_label="$_disp_label [$_dom]"
        printf '  #%-2d %1s %-5s %-22s %-32s %-10s %s\n' \
            "$_n" "$_flag" "$pid" "$name" "$atype" "$held" "$_disp_label"
        if [ -n "$_cf" ]; then
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$_n" "$pid" "$name" "${_label:-}" "${_dom:-}" \
                "$atype" "$held" "$aname" >> "$_cf"
        fi
    done < "$_tmp"
    rm -f "$_tmp"
    printf '\n  (W = whitelisted: protected from kill/prevent;\n'
    printf '   use --force to act on whitelisted rows)\n'
}

action_assertions() {
    printf '== pmset -g assertions (raw) ==\n'
    pmset -g assertions 2>/dev/null
}

# Extract a narrative timeline of "real" power events from pmset -g log
# (display on/off, sleep blockers started/ended, dark/maintenance wakes,
# hibernate transitions, battery-health notices). One row per event,
# TAB-separated:  TIMESTAMP \t CATEGORY \t DESCRIPTION
# Writes to stdout; designed to be tail-clipped by the caller.
extract_power_events() {
    _src="$1"   # path to captured pmset -g log
    awk '
        # ----- helpers -----
        function ts(s)         { return substr(s, 1, 19) }
        function strip_q(s)    { gsub(/^"|"$/, "", s); return s }
        function action_verb(a) {
            if (a == "Created")  return "started"
            if (a == "Released") return "ended"
            if (a == "TimedOut") return "timed out"
            return a
        }

        # ----- Notification: display backlight toggles -----
        /^[0-9]{4}-[0-9]{2}-[0-9]{2}.*Notification.*Display is turned on/ {
            printf "%s\tDISPLAY-ON\tDisplay turned ON\n", ts($0); next
        }
        /^[0-9]{4}-[0-9]{2}-[0-9]{2}.*Notification.*Display is turned off/ {
            printf "%s\tDISPLAY-OFF\tDisplay turned OFF\n", ts($0); next
        }

        # ----- Notification: explicit Sleep / Wake / Hibernate lines     -----
        # ----- (present on some macOS releases, absent on others)        -----
        /^[0-9]{4}-[0-9]{2}-[0-9]{2}.*Notification.*(Entering Sleep|Going to sleep)/ {
            printf "%s\tSLEEP\tSystem entering sleep\n", ts($0); next
        }
        /^[0-9]{4}-[0-9]{2}-[0-9]{2}.*Notification.*(Wake from|Waking from sleep)/ {
            line = $0
            sub(/.*Notification[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            printf "%s\tWAKE\t%s\n", ts($0), line; next
        }
        /^[0-9]{4}-[0-9]{2}-[0-9]{2}.*(Hibernate|hibernat)/ {
            line = $0
            sub(/.*(Notification|Assertions|Sleep)[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            printf "%s\tHIBERNATE\t%s\n", ts($0), line; next
        }

        # ----- BatteryHealth -----
        /^[0-9]{4}-[0-9]{2}-[0-9]{2}.*BatteryHealth/ {
            _ts = ts($0); msg = $0
            sub(/.*BatteryHealth[[:space:]]+/, "", msg)
            sub(/[[:space:]]+$/, "", msg)
            printf "%s\tBATTERY\tBattery: %s\n", _ts, msg
            next
        }

        # ----- Assertions: parse PID, proc, action, type, named, held -----
        /^[0-9]{4}-[0-9]{2}-[0-9]{2}.*Assertions/ {
            if (!match($0, /PID [0-9]+\(/)) next
            tail = substr($0, RSTART + 4)               # "127(powerd) Created ..."
            paren = index(tail, ")")
            pid  = substr(tail, 1, index(tail, "(") - 1)
            proc = substr(tail, index(tail, "(") + 1, paren - index(tail, "(") - 1)
            rest = substr(tail, paren + 2)              # "Created PreventUserIdleSystemSleep \"...\" 00:09:10 ..."
            # action verb
            if (!match(rest, /^(Created|Released|TimedOut|Summary)/)) next
            action = substr(rest, RSTART, RLENGTH)
            rest = substr(rest, RLENGTH + 2)
            # assertion type
            n = split(rest, parts, /[[:space:]]+/)
            atype = parts[1]
            # named: first quoted string
            name = "-"
            if (match($0, /"[^"]*"/)) name = substr($0, RSTART + 1, RLENGTH - 2)
            # held duration: pattern HH:MM:SS (last one wins — there is exactly one in the asserttion body)
            held = "-"
            t = $0
            while (match(t, / [0-9][0-9]:[0-9][0-9]:[0-9][0-9] /)) {
                held = substr(t, RSTART + 1, 8)
                t = substr(t, RSTART + RLENGTH)
            }

            # ---- normalize chatty per-channel names so dedupe can collapse them ----
            # coreaudiod registers one assertion per audio context; treat them
            # all as a single "audio playback" hold.
            if (proc == "coreaudiod" && name ~ /context[0-9]+\./) name = "audio playback"

            # ---- noise filters ----
            if (action == "Summary")  next     # mid-assertion progress; not state-changes
            # chatty types we never care about
            if (atype == "BackgroundTask")           next
            if (atype == "ApplePushServiceTask")     next
            if (atype == "InteractivePushServiceTask") next
            if (atype == "NetworkClientActive")      next
            if (atype == "UserIsActive")             next
            if (atype == "SystemIsActive")           next
            if (atype == "ExternalMedia")            next
            if (atype == "PreventUserIdleDisplaySleep") next   # too granular
            if (atype == "InternalPreventDisplaySleep") next

            # ---- classify ----

            # MaintenanceWake: dark wake for system housekeeping (TM, iCloud, ...)
            if (atype == "MaintenanceWake") {
                if (action == "Created")
                    printf "%s\tDARK-WAKE\tMaintenance darkwake started (by %s)\n",
                           ts($0), proc
                else if (action == "Released")
                    printf "%s\tDARK-WAKE\tMaintenance darkwake ended (held %s)\n",
                           ts($0), held
                next
            }

            # InternalPreventSleep "Holding in darkwake ..." — powerd hourly probe
            if (atype == "InternalPreventSleep" && name ~ /Holding in darkwake/) {
                if (action == "Created")
                    printf "%s\tDARK-PROBE\tDarkwake (powerd inactivity probe)\n",
                           ts($0)
                next                            # ignore the matching Released (instant)
            }

            # PreventSystemSleep: full sleep blocker. Skip WindowServer.DMGrace
            # (its DM-grace assertion is a brief hardware-debounce window, not user-meaningful).
            if (atype == "PreventSystemSleep") {
                if (name ~ /WindowServer\.DMGrace/) next
                v = action_verb(action)
                if (action == "Created")
                    printf "%s\tPREVENT\t%s %s blocking system sleep (\"%s\")\n",
                           ts($0), proc, v, name
                else
                    printf "%s\tPREVENT-END\t%s %s blocking system sleep (\"%s\", held %s)\n",
                           ts($0), proc, v, name, held
                next
            }

            # PreventUserIdleSystemSleep: skip the chatty powerd / "display is on" pair
            # (it duplicates the DISPLAY-ON/ DISPLAY-OFF notifications).
            if (atype == "PreventUserIdleSystemSleep") {
                if (proc == "powerd" && name ~ /Prevent sleep while display is on/) next
                v = action_verb(action)
                if (action == "Created")
                    printf "%s\tPREVENT\t%s %s preventing idle sleep (\"%s\")\n",
                           ts($0), proc, v, name
                else
                    printf "%s\tPREVENT-END\t%s %s preventing idle sleep (\"%s\", held %s)\n",
                           ts($0), proc, v, name, held
                next
            }

            # NoIdleSleep / NoDisplaySleep — caffeinate / explicit holds
            if (atype == "NoIdleSleepAssertion" || atype == "NoDisplaySleepAssertion") {
                v = action_verb(action)
                if (action == "Created")
                    printf "%s\tCAFFEINATE\t%s %s no-sleep hold (%s, \"%s\")\n",
                           ts($0), proc, v, atype, name
                else
                    printf "%s\tCAFFEINATE\t%s %s no-sleep hold (%s, held %s)\n",
                           ts($0), proc, v, atype, held
                next
            }

            # DisplayWake — typically NotificationCenter lighting the screen for a banner.
            # Skip the matching Released (uninteresting); keep Created and TimedOut.
            if (atype == "DisplayWake") {
                if (action == "Released") next
                printf "%s\tNOTIF-WAKE\tDisplay lit by %s (notification, \"%s\")\n",
                       ts($0), proc, name
                next
            }
        }
    ' "$_src"
}

action_wake_history() {
    _n="${WAKE_HISTORY_EVENTS:-10}"
    _tmp=$(mktemp 2>/dev/null || printf '/tmp/mpd.wh.%s' "$$")
    _ev="${_tmp}.events"
    _dd="${_tmp}.dedup"
    pmset -g log > "$_tmp" 2>/dev/null
    log_debug "pmset -g log: $(wc -l < "$_tmp" | tr -d ' ') lines captured to $_tmp"

    extract_power_events "$_tmp" > "$_ev"
    _raw_total=$(wc -l < "$_ev" | tr -d ' ')

    # Collapse adjacent identical (category, description) rows into one with
    # an (×N) multiplier and time-range. coreaudiod is normalised in the
    # extractor, but other bursts (e.g. ShipIt update sweeps) still benefit.
    awk -F'\t' '
        function emit(  span) {
            if (prev_cat == "") return
            if (n > 1) {
                # If first and last timestamps differ, show range.
                if (first_ts != last_ts)
                    printf "%s..%s\t%s\t%s (x%d)\n",
                           first_ts, substr(last_ts, 12), prev_cat, prev_desc, n
                else
                    printf "%s\t%s\t%s (x%d)\n",
                           first_ts, prev_cat, prev_desc, n
            } else {
                printf "%s\t%s\t%s\n", first_ts, prev_cat, prev_desc
            }
        }
        {
            if ($2 == prev_cat && $3 == prev_desc) {
                n++; last_ts = $1; next
            }
            emit()
            first_ts = $1; last_ts = $1; prev_cat = $2; prev_desc = $3; n = 1
        }
        END { emit() }
    ' "$_ev" > "$_dd"
    _dedup_total=$(wc -l < "$_dd" | tr -d ' ')

    printf '== last %s power events (oldest first; "*" marks a power-state change) ==\n' "$_n"
    if [ ! -s "$_dd" ]; then
        printf '  (no power events found in pmset log — log may be empty or in an unrecognised format)\n'
        rm -f "$_tmp" "$_ev" "$_dd"
        return 0
    fi

    # Format: " * YYYY-MM-DD HH:MM:SS  CATEGORY      description"
    tail -n "$_n" "$_dd" | awk -F'\t' '
        function flag(cat) {
            if (cat == "DISPLAY-ON")  return "*"
            if (cat == "DISPLAY-OFF") return "*"
            if (cat == "SLEEP"     )  return "*"
            if (cat == "WAKE"      )  return "*"
            if (cat == "HIBERNATE" )  return "*"
            if (cat == "DARK-WAKE" )  return "*"
            return " "
        }
        { printf "  %s  %-21s  %-11s  %s\n", flag($2), $1, $2, $3 }
    '

    printf '\n  (showing last %s of %s deduped events; %s raw events; %s pmset log lines)\n' \
        "$_n" "$_dedup_total" "$_raw_total" "$(wc -l < "$_tmp" | tr -d ' ')"
    printf '  (re-run with "%s wake-history-raw" for the underlying pmset log lines)\n' \
        "$PROG"

    rm -f "$_tmp" "$_ev" "$_dd"

    printf '\n== sleep/wake/hibernate (from unified log, last 24h, needs root for full data) ==\n'
    if is_root; then
        log show --last 24h --predicate \
            'eventMessage CONTAINS[c] "Wake reason"
              OR eventMessage CONTAINS[c] "Sleep transition"
              OR eventMessage CONTAINS[c] "Entering Sleep"
              OR eventMessage CONTAINS[c] "Going to sleep"
              OR eventMessage CONTAINS[c] "Hibernate"' \
            --style compact 2>/dev/null \
            | grep -v "log run noninteractively" \
            | tail -n 30 \
            | sed 's/^/  /'
    else
        printf '  (run as root for full unified-log sleep/wake/hibernate events)\n'
    fi
}

# Raw pmset log view — kept for when the narrative extractor is hiding
# something the user wants to see.
action_wake_history_raw() {
    printf '== sleep/wake history (last %s relevant pmset log lines) ==\n' \
        "$WAKE_HISTORY_LINES"
    pmset -g log 2>/dev/null \
        | grep -iE 'sleep|wake|darkwake|assertion|hibernat|battery' \
        | tail -n "$WAKE_HISTORY_LINES" \
        | sed 's/^/  /'
}

action_scheduled() {
    printf '== scheduled wakes (pmset -g sched) ==\n'
    pmset -g sched 2>/dev/null | sed 's/^/  /'
    printf '\n'
    printf '== power-related launchd plists with StartCalendarInterval ==\n'
    # Best-effort; doesn't require root, but coverage improves with it.
    for _d in /System/Library/LaunchDaemons /Library/LaunchDaemons \
              /System/Library/LaunchAgents /Library/LaunchAgents; do
        [ -d "$_d" ] || continue
        grep -l -E 'StartCalendarInterval|StartInterval' "$_d"/*.plist 2>/dev/null \
            | sed 's/^/  /'
    done
}

# ----------------------------------------------------------------------------
# KILL / PREVENT / RESTORE
# ----------------------------------------------------------------------------
# Selector matching against a single blocker row.
# Returns 0 on match. Selector "all" matches everything (excl. whitelist).
selector_matches() {
    _sel="$1"; _pid="$2"; _name="$3"; _label="$4"; _atype="$5"
    case "$_sel" in
        all) return 0 ;;
    esac
    [ "$_sel" = "$_pid" ] && return 0
    case "$_name"  in *"$_sel"*) return 0 ;; esac
    case "$_label" in *"$_sel"*) return 0 ;; esac
    case "$_atype" in *"$_sel"*) return 0 ;; esac
    return 1
}

# If SELECTOR is "#N" or pure digits, expand it via the appropriate cache.
# Mutates SELECTOR in place. Dies on resolution failure.
#
# Usage: expand_selector <action>
#   action = kill     -> resolve N from last-culprits cache, replace with PID
#   action = prevent  -> resolve N from last-culprits cache, replace with LABEL
#                        (or PID if no launchd label found)
#   action = restore  -> resolve N from state file (line N), replace with LABEL
expand_selector() {
    _act="$1"
    # Strip leading '#'
    case "$SELECTOR" in
        \#*) SELECTOR="${SELECTOR#\#}" ;;
    esac
    # Anything that isn't purely digits stays untouched.
    case "$SELECTOR" in
        ''|*[!0-9]*) return 0 ;;
    esac
    # 0 makes no sense (1-indexed)
    [ "$SELECTOR" -ge 1 ] 2>/dev/null \
        || die "selector '#$SELECTOR' must be >= 1"

    case "$_act" in
        restore)
            _sf=$(state_file)
            if [ ! -f "$_sf" ] || [ ! -s "$_sf" ]; then
                die "no state file — nothing has been prevented yet"
            fi
            _line=$(awk -F'\t' -v n="$SELECTOR" 'NR==n {print; exit}' "$_sf")
            [ -n "$_line" ] \
                || die "no entry #$SELECTOR in state file (use '$PROG state')"
            _new=$(printf '%s' "$_line" | cut -f2)
            [ -n "$_new" ] || die "state entry #$SELECTOR has no label"
            printf '%s: #%s -> label %s\n' "$PROG" "$SELECTOR" "$_new"
            SELECTOR="$_new"
            ;;
        kill|prevent)
            _cf=$(last_culprits_file)
            if [ ! -f "$_cf" ] || [ ! -s "$_cf" ]; then
                die "no culprits cache yet — run '$PROG culprits' first"
            fi
            _line=$(awk -F'\t' -v n="$SELECTOR" '$1==n {print; exit}' "$_cf")
            [ -n "$_line" ] \
                || die "no culprit #$SELECTOR in cache (run '$PROG culprits')"
            _c_pid=$(  printf '%s' "$_line" | cut -f2)
            _c_name=$( printf '%s' "$_line" | cut -f3)
            _c_label=$(printf '%s' "$_line" | cut -f4)
            if [ "$_act" = "kill" ]; then
                [ -n "$_c_pid" ] || die "culprit #$SELECTOR has no PID??"
                printf '%s: #%s -> pid %s (%s)\n' \
                    "$PROG" "$SELECTOR" "$_c_pid" "$_c_name"
                SELECTOR="$_c_pid"
            else
                # prevent: prefer label
                if [ -n "$_c_label" ]; then
                    printf '%s: #%s -> label %s (%s, pid %s)\n' \
                        "$PROG" "$SELECTOR" "$_c_label" "$_c_name" "$_c_pid"
                    SELECTOR="$_c_label"
                else
                    warn "culprit #$SELECTOR ($_c_name, pid $_c_pid) has no \
launchd label; 'prevent' won't persist. Use 'kill #$SELECTOR' for a \
one-shot stop instead."
                    die "cannot 'prevent' #$SELECTOR (no launchd label)"
                fi
            fi
            ;;
        *)
            die "expand_selector: unknown action '$_act'"
            ;;
    esac
}

# Ensure state dir exists.
ensure_state_dir() {
    if [ ! -d "$STATE_DIR" ]; then
        mkdir -p "$STATE_DIR" 2>/dev/null \
            || die "cannot create state dir: $STATE_DIR"
    fi
}

state_file() {
    printf '%s/disabled.tsv' "$STATE_DIR"
}

# Where action_culprits caches the numbered row list so that
# 'prevent N' / 'kill N' can resolve.
last_culprits_file() {
    printf '%s/last-culprits.tsv' "$STATE_DIR"
}

# record_disabled  LABEL  DOMAIN  PID  NAME  ATYPE
record_disabled() {
    ensure_state_dir
    _sf=$(state_file)
    _ts=$(date '+%Y-%m-%dT%H:%M:%S%z')
    # Don't duplicate (label,domain) pairs
    if [ -f "$_sf" ]; then
        if awk -F'\t' -v l="$1" -v d="$2" \
            'BEGIN{r=1} $2==l && $3==d {r=0} END{exit r}' "$_sf"; then
            return 0
        fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$_ts" "$1" "$2" "$3" "$4" "$5" >> "$_sf"
}

# remove_disabled LABEL DOMAIN
remove_disabled() {
    _sf=$(state_file)
    [ -f "$_sf" ] || return 0
    _tmp="${_sf}.tmp.$$"
    awk -F'\t' -v l="$1" -v d="$2" '$2!=l || $3!=d' "$_sf" > "$_tmp" \
        && mv "$_tmp" "$_sf"
}

action_state() {
    _sf=$(state_file)
    printf '== prevented services (state file: %s) ==\n' "$_sf"
    if [ ! -f "$_sf" ] || [ ! -s "$_sf" ]; then
        printf '  (none recorded)\n'
        return 0
    fi
    printf '  %-3s %-25s %-40s %-12s %s\n' \
        '#' 'WHEN' 'LABEL' 'DOMAIN' 'WAS PROC/ASSERTION'
    awk -F'\t' '{
        printf "  #%-2d %-25s %-40s %-12s %s/%s\n", NR, $1, $2, $3, $5, $6
    }' "$_sf"
    printf '\n  (use "restore #N" or "restore <label>" to undo)\n'
}

# Iterate matching blockers and run a callback per row.
# usage: iterate_blockers SELECTOR CALLBACK
# CALLBACK receives: PID NAME LABEL DOMAIN ATYPE HELD ANAME
iterate_blockers() {
    _sel="$1"; _cb="$2"
    _rows=$(parse_assertions | filter_sleep_blockers all)
    if [ -z "$_rows" ]; then
        printf '%s: no sleep blockers active.\n' "$PROG"
        return 3
    fi
    _matched=0
    _hit=0
    # Use a temp file so subshell pipe doesn't lose counters.
    _tmp=$(mktemp 2>/dev/null || printf '/tmp/mpd.%s' $$)
    printf '%s\n' "$_rows" > "$_tmp"
    while IFS='	' read -r pid name atype held aname; do
        _ll=$(pid_to_launchd "$pid")
        label=$(printf '%s' "$_ll" | cut -f1)
        domain=$(printf '%s' "$_ll" | cut -f2)
        if ! selector_matches "$_sel" "$pid" "$name" "$label" "$atype"; then
            continue
        fi
        _matched=$((_matched + 1))
        # Whitelist applies to ALL selectors. --force is the explicit override
        # — when used, we still log loudly so the user sees what happened.
        if is_whitelisted "$pid" "$name" "$label" "$atype"; then
            if [ "$FORCE" -eq 1 ]; then
                printf '  [force: whitelist overridden] pid=%s name=%s label=%s atype=%s\n' \
                    "$pid" "$name" "${label:-?}" "$atype"
                log_debug "force-override whitelist: pid=$pid name=$name \
label=$label atype=$atype"
            else
                log_debug "skip whitelisted: pid=$pid name=$name label=$label atype=$atype"
                printf '  [skip-whitelist] pid=%s name=%s label=%s atype=%s (use --force to override)\n' \
                    "$pid" "$name" "${label:-?}" "$atype"
                continue
            fi
        fi
        _hit=$((_hit + 1))
        "$_cb" "$pid" "$name" "${label:-}" "${domain:-system}" \
               "$atype" "$held" "$aname"
    done < "$_tmp"
    rm -f "$_tmp"
    if [ "$_matched" -eq 0 ]; then
        printf '%s: selector "%s" matched nothing.\n' "$PROG" "$_sel"
        return 3
    fi
    if [ "$_hit" -eq 0 ]; then
        printf '%s: selector "%s" matched %s row(s), all whitelisted. \
Use --force to act on them.\n' \
            "$PROG" "$_sel" "$_matched"
        return 3
    fi
    return 0
}

# Callback: kill (one-shot)
_cb_kill() {
    _pid="$1"; _name="$2"; _label="$3"; _domain="$4"
    _atype="$5"; _held="$6"; _aname="$7"
    printf '  [kill] pid=%s name=%s label=%s (assertion=%s held=%s)\n' \
        "$_pid" "$_name" "${_label:-?}" "$_atype" "$_held"
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '          (dry-run) would: kill %s\n' "$_pid"
        return 0
    fi
    if kill "$_pid" 2>/dev/null; then
        log_debug "killed pid=$_pid name=$_name"
    else
        warn "kill pid=$_pid failed (need root for system processes?)"
    fi
}

# Callback: prevent (persistent)
_cb_prevent() {
    _pid="$1"; _name="$2"; _label="$3"; _domain="$4"
    _atype="$5"; _held="$6"; _aname="$7"
    if [ -z "$_label" ]; then
        warn "no launchd label for pid=$_pid name=$_name — cannot 'prevent'. \
Use 'kill' to terminate this run only."
        return 1
    fi
    printf '  [prevent] label=%s domain=%s (pid=%s name=%s assertion=%s)\n' \
        "$_label" "$_domain" "$_pid" "$_name" "$_atype"
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '            (dry-run) would: launchctl disable %s/%s\n' \
            "$_domain" "$_label"
        printf '            (dry-run) would: launchctl bootout  %s/%s\n' \
            "$_domain" "$_label"
        return 0
    fi
    # disable = persistent (survives reboot); bootout = stop now.
    if launchctl disable "${_domain}/${_label}" 2>/dev/null; then
        log_debug "launchctl disable ${_domain}/${_label} OK"
    else
        warn "launchctl disable ${_domain}/${_label} failed"
    fi
    if launchctl bootout "${_domain}/${_label}" 2>/dev/null; then
        log_debug "launchctl bootout ${_domain}/${_label} OK"
    else
        # Some labels can be disabled but not booted out (already gone, or no perms)
        log_debug "launchctl bootout ${_domain}/${_label} returned non-zero \
(may be already stopped)"
    fi
    record_disabled "$_label" "$_domain" "$_pid" "$_name" "$_atype"
}

action_kill() {
    [ -n "$SELECTOR" ] || die "kill: selector required (pid|name|label|#N|all)"
    expand_selector kill
    if [ "$SELECTOR" = "all" ] && [ "${MPD_YES:-0}" -ne 1 ]; then
        if [ "$FORCE" -eq 1 ]; then
            confirm "Kill ALL active sleep blockers INCLUDING WHITELISTED \
entries (--force)?" || die "aborted"
        else
            confirm "Kill ALL active (non-whitelisted) sleep blockers?" \
                || die "aborted"
        fi
    fi
    iterate_blockers "$SELECTOR" _cb_kill
}

action_prevent() {
    is_root || die "prevent requires root (launchctl disable system/*)"
    [ -n "$SELECTOR" ] || die "prevent: selector required (pid|name|label|#N|all)"
    expand_selector prevent
    if [ "$SELECTOR" = "all" ] && [ "${MPD_YES:-0}" -ne 1 ]; then
        if [ "$FORCE" -eq 1 ]; then
            confirm "Persistently disable ALL active sleep blockers \
INCLUDING WHITELISTED entries (--force)? They will NOT restart until \
'restore'." || die "aborted"
        else
            confirm "Persistently disable ALL active (non-whitelisted) sleep \
blockers? They will NOT restart until 'restore'." || die "aborted"
        fi
    fi
    iterate_blockers "$SELECTOR" _cb_prevent
}

action_restore() {
    is_root || die "restore requires root (launchctl enable system/*)"
    _sf=$(state_file)
    if [ ! -f "$_sf" ] || [ ! -s "$_sf" ]; then
        printf '%s: nothing to restore (state file empty).\n' "$PROG"
        return 3
    fi
    [ -n "$SELECTOR" ] || die "restore: selector required (label|#N|all)"
    expand_selector restore

    _tmp=$(mktemp 2>/dev/null || printf '/tmp/mpd.r.%s' $$)
    cp "$_sf" "$_tmp"
    _kept="${_sf}.tmp.$$"
    : > "$_kept"
    _n=0
    while IFS='	' read -r ts label domain pid name atype; do
        [ -n "$label" ] || continue
        _match=0
        if [ "$SELECTOR" = "all" ]; then
            _match=1
        else
            case "$label" in *"$SELECTOR"*) _match=1 ;; esac
            [ "$SELECTOR" = "$pid" ]  && _match=1
            case "$name" in *"$SELECTOR"*) _match=1 ;; esac
        fi
        if [ "$_match" -eq 0 ]; then
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$ts" "$label" "$domain" "$pid" "$name" "$atype" >> "$_kept"
            continue
        fi
        printf '  [restore] label=%s domain=%s\n' "$label" "$domain"
        if [ "$DRY_RUN" -eq 1 ]; then
            printf '            (dry-run) would: launchctl enable    %s/%s\n' \
                "$domain" "$label"
            printf '            (dry-run) would: launchctl kickstart %s/%s\n' \
                "$domain" "$label"
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$ts" "$label" "$domain" "$pid" "$name" "$atype" >> "$_kept"
            continue
        fi
        launchctl enable    "${domain}/${label}" 2>/dev/null \
            || warn "enable ${domain}/${label} failed"
        launchctl kickstart "${domain}/${label}" 2>/dev/null \
            || log_debug "kickstart ${domain}/${label} non-zero (may auto-start)"
        _n=$((_n + 1))
    done < "$_tmp"
    mv "$_kept" "$_sf"
    rm -f "$_tmp"
    printf '%s: restored %s service(s).\n' "$PROG" "$_n"
}

# ----------------------------------------------------------------------------
# TESTS (--run-tests [FILTER]) -- TAP: the plan first, then one line per test.
# Each test builds its own world in a temp dir and checks it in a subshell.
# ----------------------------------------------------------------------------
TESTS="t_site_conf_gives_the_bases_the_search_and_the_offer \
       t_site_conf_there_but_unreadable_is_an_error t_site_conf_refused_by_the_system_is_an_error_whatever_the_mode_bits \
       t_config_offer_names_only_searched_paths t_config_offer_reads_the_search_without_an_early_reader \
       t_config_found_in_the_site_search_dir_under_either_name \
       t_help_shows_the_sites_search_and_offer t_one_name_my_power_for_help_config_and_state \
       t_version_counts_from_the_release \
       t_every_test_is_in_the_run_list"

# _t_site DIR [offer-only]  -- a site file in DIR, every key or the offer only
_t_site() {
    if [ "${2:-}" = offer-only ]; then
        printf '%s\n' "CONFIG_OFFER_DIR=\"$1/global\"" > "$1/site.conf"
    else
        printf '%s\n' 'DATA_BASE_DIR="/srv/data"' 'LOG_BASE_DIR="/srv/log"' \
            "CONFIG_SEARCH_DIR=\"$1/farm\"" "CONFIG_OFFER_DIR=\"$1/global\"" \
            'CONFIG_OFFER_NOTE="linked there by a run"' > "$1/site.conf"
    fi
}

# The bases, the search and the offer come from the site file; without it the
# neutral values hold even when the same names are exported; unreadable is an
# error, never the neutral values.
# shellcheck disable=SC2030,SC2031  # each check runs in a subshell of its own, on purpose
t_site_conf_gives_the_bases_the_search_and_the_offer() {
    _u=$(id -un); _bad=""
    _t_site "$T_DIR"
    _o=$( (SITE_CONF="$T_DIR/site.conf"; read_site; site_defaults
           printf '%s|%s|%s|%s' "$STATE_DIR" "$DEBUG_LOG" "$(config_search_paths | sed -n 1p)" \
                  "$(config_offer_lines | sed -n 1p)") 2>&1)
    _w="/srv/data/$_u/$PROG|/srv/log/$_u/$PROG.log|$T_DIR/farm/$PROG.conf|    $PROG --create-config $T_DIR/global/$PROG.conf   (linked there by a run)"
    [ "$_o" = "$_w" ] || _bad="$_bad
# site:    got '$_o'
#          want '$_w'"
    _o=$( (DATA_BASE_DIR=/elsewhere; CONFIG_SEARCH_DIR=/elsewhere; export DATA_BASE_DIR CONFIG_SEARCH_DIR
           SITE_CONF="$T_DIR/none"; read_site; site_defaults
           printf '%s|%s' "$STATE_DIR" "$(config_search_paths | sed -n 1p)") 2>&1)
    _w="/var/db/$_u/$PROG|$HOME/.$PROG.conf"
    [ "$_o" = "$_w" ] || _bad="$_bad
# no site: got '$_o'
#          want '$_w'"
    # root reads a mode-000 file, so only a user can see the refusal
    if [ "$(id -u)" -ne 0 ]; then
        chmod 000 "$T_DIR/site.conf"
        _o=$( (SITE_CONF="$T_DIR/site.conf"; read_site; printf '%s|%s' "$?" "$DATA_BASE_DIR") 2>&1)
        case "$_o" in
            "1|/var/db") ;;
            *) _bad="$_bad
# unreadable: got '$_o', want '1|/var/db' (an error, not the site's values)" ;;
        esac
        chmod 600 "$T_DIR/site.conf"
    fi
    [ -z "$_bad" ] || { printf '%s\n' "$_bad" | sed '/^$/d'; return 1; }
}

# The site file behind a folder this user cannot search, or a link to
# nothing: an error, never the neutral values -- [ -e ] answers "no" there.
# Absent: the neutral values.
# shellcheck disable=SC2030,SC2031  # each check runs in a subshell of its own, on purpose
t_site_conf_there_but_unreadable_is_an_error() {
    mkdir "$T_DIR/locked"
    printf '%s\n' 'DATA_BASE_DIR="/srv/data"' > "$T_DIR/locked/site.conf"
    ln -s "$T_DIR/nowhere" "$T_DIR/link.conf"
    _w="$T_DIR/link.conf"
    # root searches a mode-000 folder, so only a user can see that refusal
    if [ "$(id -u)" -ne 0 ]; then
        chmod 000 "$T_DIR/locked"; _w="$T_DIR/locked/site.conf $_w"
    fi
    _bad=""
    for _p in $_w; do
        _o=$( (SITE_CONF=$_p; read_site; printf '%s|%s|%s' "$?" "$DATA_BASE_DIR" "$SITE_ERR") 2>&1)
        case "$_o" in
            "1|/var/db|cannot tell whether '$_p' is there"*) ;;
            *) _bad="$_bad
# $_p: got '$_o', want rc 1 and the error, not the neutral values in silence" ;;
        esac
    done
    chmod 700 "$T_DIR/locked"
    _o=$( (SITE_CONF="$T_DIR/absent/site.conf"; read_site; printf '%s|%s|%s' "$?" "$DATA_BASE_DIR" "$SITE_ERR") 2>&1)
    [ "$_o" = "0|/var/db|" ] || _bad="$_bad
# absent: got '$_o', want '0|/var/db|'"
    [ -z "$_bad" ] || { printf '%s\n' "$_bad" | sed '/^$/d'; return 1; }
}
# A look the system refuses although the mode bits allow it (macOS TCC):
# SITE_ERR names the system's answer -- never the neutral values in silence.
# ls stands in for the kernel's answer.
t_site_conf_refused_by_the_system_is_an_error_whatever_the_mode_bits() {
    mkdir "$T_DIR/refused" "$T_DIR/fakebin"
    # shellcheck disable=SC2016  # $3 belongs to the fake ls, expanded when it runs
    printf '#!/bin/dash\necho "ls: $3: Operation not permitted" >&2\nexit 1\n' > "$T_DIR/fakebin/ls" && chmod 755 "$T_DIR/fakebin/ls"
    _o=$( (SITE_CONF="$T_DIR/refused/site.conf"; PATH="$T_DIR/fakebin:/usr/bin:/bin" read_site; printf '%s|%s' "$?" "$SITE_ERR") 2>&1)
    case "$_o" in
        "1|cannot tell whether '$T_DIR/refused/site.conf' is there (the system says: Operation not permitted)"*) ;;
        *) echo "# got '$_o', want rc 1 and the error naming the system's answer"; return 1 ;;
    esac
}

# Prints each offered path the search does not read ("orphan:"), then
# "site-offer" when the site's offer is there, "offers-the-farm" when the
# search directory itself is offered.
_t_offer_report() {
    _s=$(config_search_paths); _offer=$(config_offer_paths)
    printf '%s\n' "$_offer" | while IFS= read -r _p; do
        case "$_p" in
            "") ;;
            # the site's offer reaches the search through the farm
            "$T_DIR/global/$PROG.conf") is_line_of "$T_DIR/farm/$PROG.conf" "$_s" || echo "orphan:$_p" ;;
            *) is_line_of "$_p" "$_s" || echo "orphan:$_p" ;;
        esac
    done
    is_line_of "$T_DIR/global/$PROG.conf" "$_offer" && echo "site-offer"
    case "
$_offer" in *"
$T_DIR/farm/"*) echo "offers-the-farm" ;; esac
    return 0
}

# Every offered place is one the search reads; the site's offer only where
# its search directory is searched.
t_config_offer_names_only_searched_paths() {
    _bad=""
    for _with in site none offer-only; do
        rm -f "$T_DIR/site.conf"
        case "$_with" in
            site)       _t_site "$T_DIR" ;;
            offer-only) _t_site "$T_DIR" offer-only ;;
        esac
        # a function, not inline: bash 3.2 (macOS /bin/sh) cannot parse a
        # case inside $( )
        _o=$( (SITE_CONF="$T_DIR/site.conf"; read_site; _t_offer_report) 2>&1)
        case "$_with:$_o" in
            site:site-offer|none:|offer-only:) ;;
            *) _bad="$_bad
# $_with: got '$(printf '%s' "$_o" | tr '\n' ' ')'" ;;
        esac
    done
    [ -z "$_bad" ] || { printf '%s\n' "$_bad" | sed '/^$/d'; return 1; }
}

# The offer reads the search without a pipe into a reader that may exit
# early. On ada (2026-12-10) `config_search_paths | grep -qxF` let grep exit
# at its match; the next printf died with "printf: write error: Broken pipe"
# and the offer test's output held that line. A grep that answers without
# reading stands in for the early exit, so the check needs no lucky timing.
t_config_offer_reads_the_search_without_an_early_reader() {
    _t_site "$T_DIR"
    _o=$( (SITE_CONF="$T_DIR/site.conf"; read_site
           # shellcheck disable=SC2329  # stands in for grep, called by the code under test if it pipes
           grep() { echo "grep $*"; return 0; }
           config_offer_paths) 2>&1)
    _w="$T_DIR/global/$PROG.conf
/etc/$PROG.conf
$HOME/.$PROG.conf"
    [ "$_o" = "$_w" ] || { printf "# got  '%s'\n# want '%s'\n" "$(printf '%s' "$_o" | tr '\n' ' ')" "$(printf '%s' "$_w" | tr '\n' ' ')"; return 1; }
}

# The site's search directory is read under both names, .conf first.
# shellcheck disable=SC2030  # each check sets its own site in a subshell, on purpose
t_config_found_in_the_site_search_dir_under_either_name() {
    _bad=""
    _t_site "$T_DIR"; mkdir "$T_DIR/farm" "$T_DIR/home"
    : > "$T_DIR/farm/$PROG"
    _o=$( (HOME="$T_DIR/home"; SITE_CONF="$T_DIR/site.conf"; read_site; resolve_config; printf '%s' "$CONFIG_FILE") 2>&1)
    [ "$_o" = "$T_DIR/farm/$PROG" ] || _bad="$_bad
# bare name: got '$_o'"
    : > "$T_DIR/farm/$PROG.conf"
    _o=$( (HOME="$T_DIR/home"; SITE_CONF="$T_DIR/site.conf"; read_site; resolve_config; printf '%s' "$CONFIG_FILE") 2>&1)
    [ "$_o" = "$T_DIR/farm/$PROG.conf" ] || _bad="$_bad
# both names: got '$_o', want the .conf"
    [ -z "$_bad" ] || { printf '%s\n' "$_bad" | sed '/^$/d'; return 1; }
}

# --help names the site's search directory and offer, never a fixed one.
# shellcheck disable=SC2031  # reads the real SITE_CONF on purpose; the checks set theirs in subshells
t_help_shows_the_sites_search_and_offer() {
    _t_site "$T_DIR"
    _real=$(dirname "$SITE_CONF")   # the real site file's directory, before the test's
    _o=$( (SITE_CONF="$T_DIR/site.conf"; read_site; site_defaults; usage) 2>&1)
    _bad=""
    printf '%s\n' "$_o" | grep -qxF "    $T_DIR/farm/$PROG.conf" || _bad="$_bad search"
    printf '%s\n' "$_o" | grep -qF "create-config $T_DIR/global/$PROG.conf" || _bad="$_bad offer"
    printf '%s\n' "$_o" | grep -qF "here: /srv/data/" || _bad="$_bad state-dir"
    # it must not show through the test's site
    printf '%s\n' "$_o" | grep -qF "$_real/$PROG" && _bad="$_bad fixed-path"
    [ -z "$_bad" ] || { echo "# --help lacks or has:$_bad"; return 1; }
}

# One name for one tool (sh/my-power #1, the user 2026-12-10: 'what the help
# prints is what you type'): --help read 'my-power-doctor [GLOBAL OPTS] ...'
# for the command my-power. Help, config and state say my-power; a config under
# the old name is not read -- a rollout step moved it, no fallback. Literal
# names, never PROG: the check is what PROG is.
# shellcheck disable=SC2030,SC2031  # each check sets its own site in a subshell, on purpose
t_one_name_my_power_for_help_config_and_state() {
    _u=$(id -un); _bad=""
    _t_site "$T_DIR"; mkdir "$T_DIR/farm" "$T_DIR/home"
    : > "$T_DIR/farm/my-power-doctor.conf"; : > "$T_DIR/farm/my-power-doctor"
    : > "$T_DIR/home/.my-power-doctor.conf"
    _o=$( (HOME="$T_DIR/home"; SITE_CONF="$T_DIR/site.conf"; read_site; resolve_config; printf '%s' "$CONFIG_FILE") 2>&1)
    [ -z "$_o" ] || _bad="$_bad
# old name: got '$_o', want no config"
    : > "$T_DIR/farm/my-power.conf"
    _o=$( (HOME="$T_DIR/home"; SITE_CONF="$T_DIR/site.conf"; read_site; resolve_config; site_defaults
           printf '%s|%s|%s' "$CONFIG_FILE" "$STATE_DIR" "$DEBUG_LOG") 2>&1)
    _w="$T_DIR/farm/my-power.conf|/srv/data/$_u/my-power|/srv/log/$_u/my-power.log"
    [ "$_o" = "$_w" ] || _bad="$_bad
# new name: got '$_o'
#           want '$_w'"
    _o=$( (SITE_CONF="$T_DIR/site.conf"; read_site; site_defaults; usage) 2>&1)
    is_line_of "    my-power [GLOBAL OPTS] <action> [args...]" "$_o" || _bad="$_bad
# --help: no usage line 'my-power [GLOBAL OPTS] ...'"
    case $_o in *my-power-doctor*) _bad="$_bad
# --help: names my-power-doctor" ;; esac
    [ -z "$_bad" ] || { printf '%s\n' "$_bad" | sed '/^$/d'; return 1; }
}

# _t_git DIR ARGS...  -- git in DIR, quiet, with an identity and no hooks
_t_git() {
    _tg_d=$1; shift
    git -C "$_tg_d" -c user.name=t -c user.email=t@example.invalid \
        -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@" >/dev/null 2>&1
}

# _t_version_is FILE WANT LABEL  -- FILE's --version first line starts with
# WANT, else one "# LABEL" line naming both
_t_version_is() {
    _tv_o=$("$1" --version 2>&1 | sed -n 1p)
    case "$_tv_o" in
        "$2"*) ;;
        *) printf '# %s: got  %s\n#   want %s...\n' "$3" "$_tv_o" "$2"; return 1 ;;
    esac
}

# my-appleRAID on ada, 2026-12-09: after 'my-rollout release' (v8.3, which
# does not tag) and one commit, --version read 'v8.3+27 (v8.2-27-g6f0cfe9: 27
# commit(s) past v8.2, unreleased ...)' -- the number from the release, the
# count from the last tag. A copy with no git read the stale stamp the same way.
# my-power on macado, 2026-12-10: the line opened 'my-power-doctor 1.5.2+10
# (...)', and my-rollout wants the command it deploys first: 'my-power '.
t_version_counts_from_the_release() {
    _r="$T_DIR/repo"; _f=$(basename "$0"); _bad=0
    mkdir "$_r" "$T_DIR/nogit" "$T_DIR/foreign"
    sed -e 's/^VERSION=.*/VERSION="8.2"/' -e 's/^SCRIPT_COMMIT=.*/SCRIPT_COMMIT=""/' "$0" > "$_r/$_f"
    chmod 755 "$_r/$_f"
    _t_git "$_r" init -q
    _t_git "$_r" add -- "$_f"; _t_git "$_r" commit -q -m "release 8.2"; _t_git "$_r" tag v8.2
    echo '# work' >> "$_r/$_f"; _t_git "$_r" commit -q -a -m "work past 8.2"
    _base=$(git -C "$_r" rev-parse --short HEAD)
    # what 'my-rollout release' commits: the number, and the commit it builds on -- no tag
    sed -e 's/^VERSION=.*/VERSION="8.3"/' -e "s/^SCRIPT_COMMIT=.*/SCRIPT_COMMIT=\"$_base\"/" \
        "$_r/$_f" > "$T_DIR/released"
    cat "$T_DIR/released" > "$_r/$_f"
    _t_git "$_r" commit -q -a -m "release 8.3"
    _rel=$(git -C "$_r" rev-parse --short HEAD)
    _t_version_is "$_r/$_f" "my-power 8.3 ($_rel: the 8.3 release commit, build " "at the release" || _bad=1

    # a sibling's commit in a shared repo is not this tool's; one to the tool is
    echo note > "$_r/README"; _t_git "$_r" add README; _t_git "$_r" commit -q -m "a sibling's commit"
    echo '# test' >> "$_r/$_f"; _t_git "$_r" commit -q -a -m "one test commit"
    _head=$(git -C "$_r" rev-parse --short HEAD)
    _t_version_is "$_r/$_f" "my-power 8.3+1 ($_rel..$_head: 1 commit(s) past the 8.3 release, unreleased, build " \
        "one commit past it" || _bad=1
    case $("$_r/$_f" --version 2>&1 | sed -n 1p) in
        *8.2*) echo "# one commit past it: the older tag v8.2 is a base"; _bad=1 ;;
    esac

    # as my-rollout deploys it: the name without .sh
    cp "$_r/$_f" "$T_DIR/nogit/my-power"
    _t_version_is "$T_DIR/nogit/my-power" "my-power 8.3 (commit $_base, build " "a copy with no git" || _bad=1

    # a copy promoted into a foreign repo (/LINKS/global) is not read by it
    cp "$_r/$_f" "$T_DIR/foreign/$_f"
    _t_git "$T_DIR/foreign" init -q; _t_git "$T_DIR/foreign" add -- "$_f"
    _t_git "$T_DIR/foreign" commit -q -m promote; _t_git "$T_DIR/foreign" tag v9.9
    _t_version_is "$T_DIR/foreign/$_f" "my-power 8.3 (commit $_base, build " "a copy in a foreign repo" || _bad=1
    [ "$_bad" = 0 ]
}

t_every_test_is_in_the_run_list() {
    _defined=$(grep -c '^t_[a-z_]*() {' "$0")
    # shellcheck disable=SC2086  # TESTS is a word list
    _listed=$(printf '%s\n' $TESTS | grep -c .)
    [ "$_defined" = "$_listed" ] || { echo "# $_defined test functions, $_listed in TESTS"; return 1; }
}

run_tests() { # [FILTER]
    _rt_sel=""
    for _rt_t in $TESTS; do
        case "$_rt_t" in *"${1:-}"*) _rt_sel="$_rt_sel $_rt_t" ;; esac
    done
    [ -n "$_rt_sel" ] || { echo "$PROG: no test matches '${1:-}'" >&2; return 1; }
    _rt_n=0; for _rt_t in $_rt_sel; do _rt_n=$((_rt_n + 1)); done
    echo "1..$_rt_n"
    _rt_k=0; _rt_fail=0
    for _rt_t in $_rt_sel; do
        _rt_k=$((_rt_k + 1))
        T_DIR=$(mktemp -d "${TMPDIR:-/tmp}/$PROG-tests.XXXXXX") || return 1
        if ( "$_rt_t" ); then
            echo "ok $_rt_k - $_rt_t"
        else
            echo "not ok $_rt_k - $_rt_t"; _rt_fail=$((_rt_fail + 1))
        fi
        rm -rf "$T_DIR"
    done
    [ "$_rt_fail" -eq 0 ]
}

# ----------------------------------------------------------------------------
# ARG PARSING
# ----------------------------------------------------------------------------
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)    usage; exit 0 ;;
            -V|--version) _version_string; exit 0 ;;
            stamp-version) _stamp_version; exit 0 ;;
            --run-tests)  run_tests "${2:-}"; exit $? ;;
            -D|--debug)   DEBUG=1; shift ;;
            -n|--dry-run) DRY_RUN=1; shift ;;
            -f|--force)   FORCE=1; shift ;;
            -y|--yes)     MPD_YES=1; shift ;;
            --config)
                [ $# -ge 2 ] || die "--config requires PATH"
                CONFIG_FILE_ARG="$2"; shift 2 ;;
            --config=*)
                CONFIG_FILE_ARG="${1#--config=}"; shift ;;
            --create-config)
                if [ $# -ge 2 ] && [ -n "$2" ] && [ "${2#-}" = "$2" ]; then
                    _p="$2"; shift 2
                    if [ -e "$_p" ]; then
                        die "$_p exists — refusing to overwrite \
(remove it manually first)"
                    fi
                    _dir=$(dirname "$_p")
                    [ -d "$_dir" ] || mkdir -p "$_dir" \
                        || die "cannot mkdir $_dir"
                    print_default_config > "$_p" \
                        && printf '%s: wrote default config to %s\n' \
                                  "$PROG" "$_p"
                    exit 0
                else
                    print_default_config
                    exit 0
                fi ;;
            --) shift; break ;;
            -*) die "unknown option: $1" ;;
            *)  break ;;
        esac
    done

    if [ $# -eq 0 ]; then
        ACTION="default"
        return 0
    fi
    ACTION="$1"; shift

    # Action-specific arg handling.  `set` needs three positionals + an
    # optional scope flag; `get` takes an optional positional; everything
    # else uses the legacy "one SELECTOR" form.
    case "$ACTION" in
        set)
            [ $# -ge 2 ] || die "set: need <short> <value>  (e.g. set tka 0)"
            SET_KNOB="$1"; SET_VAL="$2"; shift 2
            SET_SCOPE="-a"
            if [ $# -ge 1 ]; then
                case "$1" in
                    -a|--all)              SET_SCOPE="-a"; shift ;;
                    -b|--battery)          SET_SCOPE="-b"; shift ;;
                    -c|--charger|--ac)     SET_SCOPE="-c"; shift ;;
                    -u|--ups)              SET_SCOPE="-u"; shift ;;
                    -*) die "set: unknown scope flag '$1' (use -a/-b/-c/-u)" ;;
                esac
            fi
            [ $# -eq 0 ] || die "set: trailing arguments: $*"
            ;;
        get)
            if [ $# -ge 1 ]; then
                SELECTOR="$1"; shift
            fi
            [ $# -eq 0 ] || die "get: trailing arguments: $*"
            ;;
        *)
            if [ $# -gt 0 ]; then
                SELECTOR="$1"; shift
            fi
            [ $# -eq 0 ] || die "trailing arguments: $*"
            ;;
    esac
}

# ----------------------------------------------------------------------------
# MAIN
# ----------------------------------------------------------------------------
main() {
    # The site first: --help shows the search order and directories it
    # gives, and still works when the site file is broken (it says so).
    read_site || :
    site_defaults
    parse_args "$@"
    [ -z "$SITE_ERR" ] || die "$SITE_ERR"
    need_macos
    resolve_config
    load_config
    if [ "$DEBUG" -eq 1 ]; then
        mkdir -p "$(dirname "$DEBUG_LOG")" 2>/dev/null
        : >> "$DEBUG_LOG" 2>/dev/null || warn "cannot write the debug log $DEBUG_LOG -- set DEBUG_LOG in the config"
    fi

    # If --config was used, announce resolved path.
    if [ -n "$CONFIG_FILE_ARG" ]; then
        printf '%s: using config: %s\n' "$PROG" "$CONFIG_FILE"
    fi

    log_debug "action=$ACTION selector=$SELECTOR config=${CONFIG_FILE:-none} \
debug=$DEBUG dry-run=$DRY_RUN force=$FORCE"

    case "$ACTION" in
        default)       action_default ;;
        status)        action_status ;;
        assertions)    action_assertions ;;
        culprits)      action_culprits ;;
        wake-history)     action_wake_history ;;
        wake-history-raw) action_wake_history_raw ;;
        scheduled)     action_scheduled ;;
        kill)          action_kill ;;
        prevent)       action_prevent ;;
        restore)       action_restore ;;
        state)         action_state ;;
        get)           action_get ;;
        set)           action_set ;;
        *)             usage >&2; die "unknown action: $ACTION" ;;
    esac
}

main "$@"
