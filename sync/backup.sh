#!/usr/bin/env bash
# Runs the backup in parts inside tmux, so it goes on after you log out.
#
#   backup.sh          start or continue the backup, or return to a running one
#   backup.sh check    show what is still to do; changes nothing
#   backup.sh audit    download everything again and compare it; changes nothing
#   backup.sh stop     stop a running backup; the next start continues from there
#
# Inside tmux, Ctrl+B then D leaves the backup running in the background.
# Set BACKUP_PARTS to run fewer than four parts at once on a small computer.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
session=immich-backup
parts=${BACKUP_PARTS:-4}

part() { pwsh -NoProfile -File "$here/Backup-Part.ps1" "$@"; }
exists() { tmux has-session -t "=$session" 2>/dev/null; }
# Panes stay visible after their program ends, so look for one still at work.
running() { exists && tmux list-panes -t "=$session:" -F '#{pane_index} #{pane_dead}' | grep -q '^[1-9][0-9]* 0$'; }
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
    *) sed -n '2,10s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac

if running; then show; exit; fi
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
for ((i = 1; i <= parts; i++)); do
    tmux split-window -t "=$session:" "sleep $(((i - 1) * 20)); exec pwsh -NoProfile -File '$here/Backup-Part.ps1' -Mode $mode -Part $i -Parts $parts"
    tmux select-layout -t "=$session:" even-vertical >/dev/null
done
tmux select-pane -t "=$session:.0"
show
