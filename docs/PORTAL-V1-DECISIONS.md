# Portal v1: what was decided when it landed

Date: 2026-12-10
Branch: `theodorus/captive-portal`, fast-forwarded onto `main`.

## The instruction

GEKA, group message 657: add a captive portal before any release and before any
PR — a client connects to the hotspot, a page appears, it registers, and the
module keeps recognising it after its address changes. Research the published
projects first, then design, then implement and merge. Group message 687:
"ابداوء شغل" (start work).

## Three decisions taken under that instruction

He was asked five questions in 663 and has not answered them. Three of them could
not wait for the merge, so they were taken the way we recommended, under his
instruction to proceed. **They are not choices he made.** Each one is a word
away from changing.

1. **Registration collects nothing.** One button, no name, no number, no code.
   If he wants a name and a number, or a code, the page and the store change and
   nothing else does.
2. **The portal is off by default.** It does nothing to the hotspot until it is
   switched on from the WebUI Portal tab (`portal.switchOn`, which writes
   `portal=1` into `config/settings.conf`; the supervisor's next cycle arms it
   in preview: the page is served and nothing is intercepted, because the
   interception path has not been proven on a device yet (see the trial below).
   A preview build never installs a forwarding or redirect rule.
   gate). This is what makes landing it safe: on `main` the module behaves
   exactly as it did before until someone turns it on.
3. **Registrations do not expire in this version.** No timer, no duration, no
   automatic revocation. A duration is added after the device pass if he wants
   one.

## Not decided, and not decided by us

- When his phone is free for the device pass.
- Whether `1.5.1` waits for the portal. The bump stays frozen until he says
  otherwise.

## What this version does not claim

Nothing here has run on a phone. No build has been installed on his device, no
IPv6 client has met the gate, and the redirect path has only ever been asserted
as a rule and a bind argument, never as a packet landing on the socket. The
device pass is what turns any of this into evidence.

Suites green at the merge: portal 109, portal_teardown 36, ipv6 106 assertions,
supervisor 47, hotspot 61, honesty 62, lint 17, probe 147, webui_status 25,
webui_i18n 19, webui_bridge 17 and 214, webui_startup 36, qos 282, quotas 95,
rate 36, rollback 59, timebase 14, timers 105, and the rest of the shell set.
