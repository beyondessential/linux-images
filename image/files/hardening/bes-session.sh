# shellcheck shell=sh
# Session defaults shipped in the BES image (r[image.hardening.session-defaults]).
# Idle interactive shells are logged out after 15 minutes; a running command is
# never interrupted. New files are not readable by other users.
TMOUT=900
readonly TMOUT
export TMOUT
umask 027
