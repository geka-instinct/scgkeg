#!/system/bin/sh
# SCGKEG — KernelSU action button: export a full diagnostic bundle.
case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
exec /system/bin/sh "$MODDIR/scripts/diag_export.sh"
