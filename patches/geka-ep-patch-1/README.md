# Security fix for `Geka-ep-patch-1` (old repo `Geka-ep/scgkeg`)

Branch `Geka-ep-patch-1` of the old repository ships
`SCGKEG-v4.4.1.0-FINAL-Module.zip`, and that zip contains a `webroot/server.py`
that:

- listens on **`0.0.0.0:8080`**, so anyone on the same Wi-Fi can reach it;
- has **no authentication** of any kind;
- runs `/system/bin/scgkeg` on request, so any caller can change the traffic
  policy;
- answers with `Access-Control-Allow-Origin: *`, so any web page the phone
  visits can drive it too;
- takes `rate`, `minutes` and `ip` straight from the JSON body and passes them
  to the binary as arguments.

This folder is the fix. Nothing else in the module was touched: no other
branch, no other file, and the old `V1` release is untouched.

## What changed

All in `webroot/server.py`, standard library only, no new dependency:

1. **Loopback only.** The server binds `127.0.0.1`. A non-loopback value of
   `SCGKEG_WEBUI_BIND` is refused with a message instead of being honoured.
2. **Authentication.** Serving the page issues a per-run session cookie
   (`HttpOnly`, `SameSite=Strict`). Every `/api/*` call needs that cookie, or an
   `X-SCGKEG-Token` header carrying the token from
   `/data/adb/ksu/scgkeg/webui.token` (created `0600` on first run, or supplied
   in `SCGKEG_WEBUI_TOKEN`). Without it the server answers `401` and does
   nothing.
3. **No cross-site driving.** POSTs whose `Origin` does not match `Host` are
   refused with `403`, and the wildcard CORS headers are gone, so a page in the
   browser cannot reach the API.
4. **Bounded requests.** Request bodies over 64 KiB are refused with `413`.
5. **Validated parameters.** `rate` must be a positive whole number of kbps,
   `minutes` a whole number, `ip` a real IPv4 address (`ipaddress`), and the
   command must be one of the known names. Anything else is refused before the
   binary is called.
6. **`SCGKEG_BIN`** lets the binary path be overridden, which is what makes the
   test below possible.

The UI keeps working unchanged: the page is served by the same server, so the
browser picks the cookie up automatically and same-origin fetches carry it.

## Files

| File | What it is |
|---|---|
| `webroot/server.py` | the fixed server, drop-in replacement |
| `server.py.patch` | unified diff against the original file |
| `SCGKEG-v4.4.1.0-FINAL-Module.zip` | the same module zip, rebuilt with the fixed `server.py` |
| `server_test.py` | the test that was run against the fixed file |

## Applying it

Rebuild-free option, from a checkout of the branch with the zip unpacked:

```sh
patch -p0 < server.py.patch
```

Or drop `webroot/server.py` over the existing file. Or ship
`SCGKEG-v4.4.1.0-FINAL-Module.zip` as the branch's asset.

## Test

```sh
python3 server_test.py
```

25 checks, 0 failures. They cover: the token file is created `0600`; the
listener is on `127.0.0.1` only; an unauthenticated POST gets `401` with no
data; the page sets a session cookie and the cookie works; a forged cookie is
refused; a cross-origin POST gets `403` even with a valid cookie; the header
token works and a wrong one does not; bad `rate`, `minutes` and `ip` values are
refused before reaching the binary; unknown commands are refused; no
`Access-Control-Allow-Origin` header is emitted; an oversized body gets `413`;
and `SCGKEG_WEBUI_BIND=0.0.0.0` is refused.

The test runs off-device against a stub binary. It has not been run on a phone,
same as the rest of that branch.

## Note on the wider project

The current module (`gekainstinct-lab/scgkeg`, v1.2.1) has no network listener
at all: its WebUI runs inside the KernelSU manager's bridge. This patch exists
so the old branch is not left with an unauthenticated root command endpoint.
