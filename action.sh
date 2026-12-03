#!/system/bin/sh
# SCGKEG — KernelSU action button: show a short diagnostic.
case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
exec /system/bin/sh "$MODDIR/scripts/doctor.sh"
