#!/system/bin/sh
# SCGKEG — KernelSU action button: show a short diagnostic.
MODDIR=${0%/*}
exec /system/bin/sh "$MODDIR/scripts/doctor.sh"
