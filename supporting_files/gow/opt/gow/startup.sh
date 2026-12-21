#!/bin/bash

set -e
source /opt/gow/bash-lib/utils.sh

# Launch the container's startup script
if [ -f "$DISPLAY" ]; then
    gow_log "Waiting for X Server $DISPLAY to be available"
    /opt/gow/wait-x11
fi
# exec /opt/gow/fix-gpu-renderer.sh
# Session setup (eval-time generated): seed Pegasus game_dirs.txt for the
# baked Applications metadata and start the auto-maximize poll loop for new
# X11 windows (the container session has no window manager). Both are
# idempotent and best-effort; the loop backgrounds itself.
source /opt/gow/session-setup.sh

exec /opt/gow/startup-app.sh
