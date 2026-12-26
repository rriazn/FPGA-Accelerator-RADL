#!/bin/bash
# author: Olimjon Mirzayusupov
# Send one command line to the ZedBoard's serial console and print what the board answers, for a scripted board run
# from Ubuntu (docs/v3-build-and-board-ubuntu.md section 6). Used for the v3 run of 2026-12-26.
# usage: tools/board_send.sh "<command>" <regex to wait for> [timeout s]
#   exit 0 when the regex appears in the new output, 1 on timeout; put "; echo DONE" at the end of the command and
#   wait for DONE, the shell prompt alone also matches the echo of the command
# needs, once per session (PORT is the /dev/serial/by-id/ name, it can move between /dev/ttyACM* numbers):
#   stty -F $PORT 115200 raw -echo -echoe -echok -ixon cs8 -cstopb -parenb
#   cat $PORT >> $LOG &      # the only reader of the port; the log keeps everything the board prints
# env: PORT (default /dev/ttyACM0), LOG (default ./board.log)
# characters are sent 4 ms apart: written at once, long lines lost characters in the board's UART input
# ("mount-t devtmpfs devt mpfs" on 2026-12-26); 4 ms each lost none
PORT=${PORT:-/dev/ttyACM0}
LOG=${LOG:-./board.log}
[ $# -ge 2 ] || { sed -n '4,7p' "$0"; exit 2; }
start=$(( $(stat -c %s "$LOG") + 1 ))
python3 -I -c '
import os, sys, time
fd = os.open(sys.argv[2], os.O_WRONLY | os.O_NOCTTY)
for ch in sys.argv[1] + "\r":
    os.write(fd, ch.encode())
    time.sleep(0.004)
' "$1" "$PORT"
end=$((SECONDS + ${3:-30}))
while [ $SECONDS -lt $end ]; do
    sleep 0.5
    # skip the first line, the board's echo of the command, so a regex that is also in the command does not match it
    if tail -c +$start "$LOG" | tr -d '\r' | tail -n +2 | grep -Eq "$2"; then
        tail -c +$start "$LOG" | tr -d '\r'
        exit 0
    fi
done
tail -c +$start "$LOG" | tr -d '\r'
echo "<<timeout waiting for $2>>"
exit 1
