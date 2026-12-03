# bin/

Drop a static `tc` binary here (executable, named `tc`) if the device has no
usable iproute2 `tc`.

Why: the global limit only needs `tc qdisc`, which BusyBox's `tc` applet can do
with a TBF root. Per-device shaping needs `tc class ... htb` and
`tc filter ... u32`, which the BusyBox applet does not implement. When
`bin/tc` exists the engine uses it before `/system/bin/tc`.

Check what the engine resolved:

```sh
sh /data/adb/modules/scgkeg/scripts/qos_engine.sh capabilities
```
