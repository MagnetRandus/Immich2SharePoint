#!/usr/bin/env bash
# Runs the backup in parts inside tmux, so it goes on after you log out.
#
#   backup.sh          start or continue the backup, or return to a running one
#   backup.sh check    show what is still to do; changes nothing
#   backup.sh audit    download everything again and compare it; changes nothing
#   backup.sh stop     stop a running backup; the next start continues from there
#   backup.sh schedule [03:00]   back up by itself every day at this time
#   backup.sh status   show the last daily run and when the next one is
#
# Inside tmux, press Ctrl+B, let go, then a small d to leave it running.
# Set BACKUP_PARTS to run fewer than four parts at once on a small computer.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
session=immich-backup
parts=${BACKUP_PARTS:-4}

state=$HOME/.local/state/immich-backup
units=$HOME/.config/systemd/user

part() { pwsh -NoProfile -File "$here/Backup-Part.ps1" "$@"; }
exists() { tmux has-session -t "=$session" 2>/dev/null; }
# Panes stay visible after their program ends, so look for one still at work.
running() { exists && tmux list-panes -t "=$session:" -F '#{pane_index} #{pane_dead}' | grep -q '^[1-9][0-9]* 0$'; }
# The daily run holds this lock, so that two backups never run at once.
daily_running() { [[ -e $state/lock ]] && ! flock -n "$state/lock" true; }
show() {
    if [[ ! -t 1 ]]; then echo "Started. Watch it with: tmux attach -t $session"
    elif [[ -n ${TMUX:-} ]]; then tmux switch-client -t "=$session"
    else tmux attach-session -t "=$session"; fi
}

case ${1:-start} in
    start) mode=Run ;;
    audit) mode=Audit ;;
    check) part -Mode Check; exit ;;
    stop)
        running || { echo 'No backup is running.'; exit; }
        echo 'Stopping...'
        for ((i = 1; i <= parts; i++)); do tmux send-keys -t "=$session:.$i" C-c 2>/dev/null || true; done
        for ((i = 0; i < 60; i++)); do running || break; sleep 1; done
        if running; then echo "Still busy. Look with: tmux attach -t $session"; exit 1; fi
        tmux kill-session -t "=$session"
        echo 'Stopped. Run backup.sh to continue.'
        exit ;;
    daily)
        # One part, without tmux: a normal day brings few photos.
        mkdir -p "$state"
        exec 9>>"$state/lock"
        flock -n 9 || exit 0
        if running; then echo 'A backup is already running.'; exit; fi
        code=0
        part -Mode Run || code=$?
        # New years and busy months need their own views, so refresh those weekly.
        if ((code == 0)) && [[ $(date +%u) == 1 ]]; then part -Mode Views || code=$?; fi
        if ((code)); then
            result="FAILED. Run $here/backup.sh to see why."
            notify-send -u critical 'Photo backup failed' "Run $here/backup.sh" 2>/dev/null || true
        else result=OK; fi
        echo "$(date '+%a %d %b %Y %H:%M') $result" | tee "$state/last"
        exit $code ;;
    schedule)
        time=${2:-03:00}
        [[ $time =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { echo 'Give the time as HH:MM.'; exit 2; }
        mkdir -p "$units"
        cat > "$units/immich-backup.service" <<UNIT
[Unit]
Description=Back up new Immich photos to SharePoint

[Service]
Type=oneshot
Environment="PATH=$PATH"
ExecStart="$here/backup.sh" daily
UNIT
        cat > "$units/immich-backup.timer" <<UNIT
[Unit]
Description=Back up new Immich photos to SharePoint every day

[Timer]
OnCalendar=*-*-* $time
Persistent=true

[Install]
WantedBy=timers.target
UNIT
        systemctl --user daemon-reload
        systemctl --user enable immich-backup.timer
        systemctl --user restart immich-backup.timer
        echo "The backup will run every day at $time."
        exit ;;
    status)
        echo "Last daily run: $(cat "$state/last" 2>/dev/null || echo 'none yet')"
        if daily_running; then echo 'The daily run is busy now.'; fi
        if running; then echo 'A backup is running in tmux.'; fi
        systemctl --user list-timers immich-backup.timer --no-pager 2>/dev/null | head -2
        exit ;;
    *) sed -n '2,12s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac

if running; then show; exit; fi
if daily_running; then echo 'The daily backup is busy. Try again when it is done.'; exit 1; fi
echo 'Checking the SharePoint sign-in...'
part -Mode Prepare

# Pane 0 shows the total, the others one part each. Starting them apart keeps
# their sign-ins from getting in each other's way.
#
# Closing the last session ends tmux itself, and a new session created at that
# moment fails. So the new one is made first and then takes the old one's place.
new="$session-new"
tmux kill-session -t "=$new" 2>/dev/null || true
create() { tmux new-session -d -s "$new" -x 200 -y 50 "sleep 1; exec pwsh -NoProfile -File '$here/Show-Backup.ps1' -Parts $parts"; }
create 2>/dev/null || { sleep 2; create; }
if exists; then tmux kill-session -t "=$session"; fi
tmux rename-session -t "=$new" "$session"
tmux set-option -t "=$session:" pane-base-index 0
tmux set-option -t "=$session:" remain-on-exit on
tmux set-option -t "=$session:" mouse on
prefix=$(tmux show-options -gv prefix)
tmux set-option -t "=$session:" status-right-length 60
tmux set-option -t "=$session:" status-right " Leave it running: ${prefix/C-/Ctrl+}, let go, then small d "
for ((i = 1; i <= parts; i++)); do
    tmux split-window -t "=$session:" "sleep $(((i - 1) * 20)); exec pwsh -NoProfile -File '$here/Backup-Part.ps1' -Mode $mode -Part $i -Parts $parts"
    tmux select-layout -t "=$session:" even-vertical >/dev/null
done
tmux select-pane -t "=$session:.0"
show
