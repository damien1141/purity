#!/bin/sh
# newservice -- make runit services braindead easy.
#
#   newservice <name> <command> [args...]
#   newservice --user <name> <command> [args...]     per-user (runsvdir/user)
#   newservice --oneshot <name> <command> [args...]  run once, then idle
#   newservice --no-log <name> <command> [args...]   no svlogd log service
#   newservice --force <name> ...                    overwrite existing
#   newservice --remove <name>                       disable + delete
#   newservice --list                                show all services
#   newservice --at 13:00 <name> <cmd> [args...]     run once a day at HH:MM
#   newservice --every 3600 <name> <cmd> [args...]   run every N seconds
#
# The run script execs the command in the foreground (runit requires this),
# stdout/stderr go to svlogd under /var/log/<name> unless --no-log.
#
# --at / --every imply --oneshot: the command runs, then the service parks.
set -eu

SV_DIR=/etc/runit/sv
RUNSV_DIR=/etc/runit/runsvdir/default
USER_SV_DIR=/etc/runit/user/sv
USER_RUNSV_DIR=/etc/runit/runsvdir/user

die(){ echo "newservice: $*" >&2; exit 1; }

mode=system; oneshot=0; log=1; force=0; name=""; cmd=""; at=""; every=""

# --list / --remove / --help take no service name, so they are handled before
# the option loop (which would reject them) and before the name check below.
for a in "$@"; do
    case "$a" in
        --help|-h) sed -n '2,20p' "$0"; exit 0 ;;
    esac
done
while [ $# -gt 0 ]; do
    case "$1" in
        --user)    mode=user ;;
        --oneshot) oneshot=1 ;;
        --no-log)  log=0 ;;
        --force)   force=1 ;;
        --list)    mode=list ;;
        --remove)  mode=remove ;;
        --at)      shift; [ $# -ge 1 ] || die "--at needs HH:MM"; at="$1" ;;
        --every)   shift; [ $# -ge 1 ] || die "--every needs seconds"; every="$1" ;;
        --)        shift; break ;;
        -*)        die "unknown option $1" ;;
        *)         break ;;
    esac
    shift
done

# --at / --every are schedules, which are inherently run-once-then-idle.
if [ -n "$at" ] || [ -n "$every" ]; then
    oneshot=1
    if [ -n "$at" ]; then
        case "$at" in
            [0-2][0-9]:[0-5][0-9]) : ;;
            *) die "--at must be 24-hour HH:MM in range 00:00-23:59, e.g. 13:00" ;;
        esac
    fi
    if [ -n "$every" ]; then
        case "$every" in
            ''|*[!0-9]*) die "--every must be a positive number of seconds" ;;
        esac
        [ "$every" -gt 0 ] 2>/dev/null || die "--every must be > 0"
    fi
fi

case "$mode" in
    list)
        echo "system services ($RUNSV_DIR):"
        ls -1 "$RUNSV_DIR" 2>/dev/null || echo "  (none)"
        echo "per-user services ($USER_RUNSV_DIR):"
        ls -1 "$USER_RUNSV_DIR" 2>/dev/null || echo "  (none)"
        exit 0 ;;
esac

[ $# -ge 1 ] || die "no service name given (try --help)"
name="$1"; shift
[ -n "$name" ] || die "empty service name"
case "$name" in
    */*|\ *|.*) die "bad service name: $name" ;;
esac

if [ "$mode" = remove ]; then
    [ -d "$SV_DIR/$name" ] || [ -d "$USER_SV_DIR/$name" ] || die "no such service: $name"
    rm -f "$RUNSV_DIR/$name" "$USER_RUNSV_DIR/$name"
    rm -rf "$SV_DIR/$name" "$USER_SV_DIR/$name"
    echo "removed $name"
    exit 0
fi

[ $# -ge 1 ] || die "no command given for $name"
cmd="$1"; shift

if [ "$mode" = user ]; then
    sv_dir="$USER_SV_DIR/$name"; runsv_dir="$USER_RUNSV_DIR"
else
    sv_dir="$SV_DIR/$name"; runsv_dir="$RUNSV_DIR"
fi

if [ -e "$sv_dir" ] && [ "$force" -ne 1 ]; then
    die "$sv_dir already exists (use --force to overwrite)"
fi

mkdir -p "$sv_dir"

CMDLINE=$cmd
for a in "$@"; do CMDLINE="$CMDLINE $a"; done

# Schedule mode: emit CMDLINE as the payload, then the loop that runs it.
emit_cmd(){ echo "run_payload(){ $CMDLINE || true; }"; }

{
    echo '#!/bin/sh'
    echo 'exec 2>&1'
    if [ -n "$at" ]; then
        # Daily at HH:MM (24-hour). Sleeps until the next occurrence, runs,
        # repeats. A machine that was off at that time fires on the next boot
        # (the wait is recomputed from the current clock every iteration).
        h=$(echo "$at" | cut -d: -f1); m=$(echo "$at" | cut -d: -f2)
        h=$((10#$h)); m=$((10#$m))
        echo "at_secs=$(( h * 3600 + m * 60 ))"
        emit_cmd
        cat <<'LOOP'
prev=""
while :; do
    now_s=$(( 10#$(date +%H) * 3600 + 10#$(date +%M) * 60 ))
    if [ "$now_s" -eq "$at_secs" ] && [ "$now_s" != "$prev" ]; then
        run_payload || true
    fi
    prev="$now_s"
    sleep 30
done
LOOP
    elif [ -n "$every" ]; then
        echo "every=$every"
        emit_cmd
        cat <<'LOOP'
while :; do
    sleep "$every"
    run_payload || true
done
LOOP
    elif [ "$oneshot" -eq 1 ]; then
        # oneshot: run once, then park forever so runsv keeps the service up.
        emit_cmd
        echo 'exec sleep infinity'
    else
        echo "exec $CMDLINE"
    fi
} > "$sv_dir/run"
chmod +x "$sv_dir/run"

if [ "$log" -eq 1 ]; then
    mkdir -p "$sv_dir/log"
    cat > "$sv_dir/log/run" <<LOG
#!/bin/sh
exec 2>&1
mkdir -p /var/log/$name
exec svlogd -tt /var/log/$name
LOG
    chmod +x "$sv_dir/log/run"
fi

mkdir -p "$runsv_dir"
ln -sfn "$sv_dir" "$runsv_dir/$name"

echo "created $name -> $runsv_dir/$name"
# Best-effort status only: sv talks to the live runsvdir, which does not exist
# while installing into a target root. Never fail the helper over it.
if command -v sv >/dev/null 2>&1; then
    sv status "$name" 2>/dev/null || true
fi
