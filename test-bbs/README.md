# Test BBS

A throwaway LinBPQ for recordings and end-to-end tests, using Tom's published image. Not on air: telnet and KISS over TCP. Callsigns use the unallocated Q0 prefix; the passwords are the user names.

```
./run.sh        # starts it on 127.0.0.1, FBB port 18011, telnet 18010, web 18008, KISS TCP 18100
docker rm -f packet-mail-test-bbs
```

Users: `sysop` (Q0SYS, SYSOP), `user` (Q0USR) and `other` (Q0OTH), normal users.

Over AX.25, the BBS answers directly on `Q0TST-1` and at the node prompt on `Q0TST` with `BBS`. The radio tests connect through the KISS TCP port: `PACKET_MAIL_TEST_BBS=1 dart test test/radio_live_test.dart` in `packages/mail_core`, on a fresh BBS, with `RECORD_FIXTURES=1` to refresh the recordings in `test/fixtures/radio/`. LinBPQ's KISS TCP port needs a moment to accept another client after one closes, so that test waits briefly between scenarios.

`./record-all.sh` records the standard scenario (new users, personal and bulletin send, cancel, read, kill, White Pages, telnet port) into `packages/mail_core/test/fixtures/bpq-local/`. Start a fresh BBS first: message numbers depend on it.

`linmail.cfg` is LinBPQ's default with `DontHoldNewUsers = 1` (otherwise a new user's mail is held where nobody can see it) and `SYSOPCall = "Q0SYS"`. It must not contain any `BBSUsers` entries beyond the BBS itself, or state leaks between runs.

The driver's live tests also run against it: `PACKET_MAIL_TEST_BBS=1 dart test test/driver_live_test.dart` in `packages/mail_core`, on a fresh BBS. Add `RECORD_FIXTURES=1` to refresh the recordings the replay test uses; CI runs the live tests on every push.

## XRouter

`xrouter/` holds a test XRouter (G8PZT's node, from `ghcr.io/packethacking/xrouter`) whose built-in mailbox the XRouter driver talks to. Loopback only, no radio ports, telnet on 127.0.0.1:18023.

```
xrouter/run.sh        # starts a fresh one
xrouter/run.sh bbs    # and one set up as a full BBS (PMSTYPE=4), telnet on 127.0.0.1:18024
docker rm -f packet-mail-test-xrouter packet-mail-test-xrouter-bbs
```

Node `Q0XR`, users `Q0USR` (password `user`) and `Q0OTH` (`other`). `xrouter/record-all.sh` records the standard scenario into `packages/mail_core/test/fixtures/xrouter-local/`. The driver's live tests: `PACKET_MAIL_TEST_XROUTER=1 dart test test/xrouter_live_test.dart` in `packages/mail_core`, on a fresh XRouter of each kind, with `RECORD_FIXTURES=1` to refresh the replay recordings. See docs/xrouter-protocol.md.

### Recording over AX.25

The `xrouter-*.jsonl` radio fixtures in `packages/mail_core/test/fixtures/radio/` were recorded against the image's static XRouter binary on a pty bridged to a KISS TCP port, because the container config has no AX.25 listener. Extract the binary and docs once:

```
mkdir -p /tmp/xrouter-host
docker create --name xr-extract ghcr.io/packethacking/xrouter:505p-amd64
docker cp xr-extract:/usr/local/bin/xrouter /tmp/xrouter-host/xrouter
docker cp xr-extract:/opt/xrouter/skel /tmp/xrouter-host/skel
docker rm xr-extract
chmod +x /tmp/xrouter-host/xrouter
```

Then run the bridge:

```
python3 xrouter/radio-bridge.py /tmp/xrouter-host
```

It copies `xrouter/XROUTER.CFG`, `ACCESS.SYS` and `USERPASS.SYS` into a fresh temp data directory, replaces the loopback interface and port with an `ASYNC` KISS interface on a pty, starts XRouter (telnet moved to 18223) and serves raw KISS on `127.0.0.1:18101`. It keeps XRouter's state across sequential clients until interrupted, and prints the temp data directory and log path.

To refresh the fixtures, connect with `connectKissTcp(host: '127.0.0.1', port: 18101, localCallsign: 'Q0USR', bbsCallsign: 'Q0XR-2')`, wrap the returned `Ax25Transport` in `RecordingTransport` as `radio_live_test.dart` does, and run `XRouterDriver.radio` as `Q0USR`: send a personal message to `Q0OTH@Q0XR.#42.GBR.EURO` and a bulletin to `ALL@GBR`, list bulletins and sent mail, disconnect, and save the recording as `xrouter-user-send.jsonl`. On the same bridge, connect as `Q0OTH` and list, read and kill message 1, list and read bulletin 2, disconnect, and save as `xrouter-other-read-kill.jsonl`. Restart the bridge for a fresh message base.

With both running, `PACKET_MAIL_TEST_BBS=1 PACKET_MAIL_TEST_XROUTER=1 dart test test/mismatch_live_test.dart` checks each driver on the other software's ports (the wrong BBS type chosen). It sends nothing, so neither needs to be fresh; `RECORD_FIXTURES=1` refreshes `test/fixtures/mismatch/`.
