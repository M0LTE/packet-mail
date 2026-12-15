import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:mail_core/mail_core.dart';
import 'package:test/test.dart';

final fixedNow = DateTime.utc(2026, 12, 15, 12);

Transport replay(String scenario) =>
    ReplayTransport(Recording.parse(File('test/fixtures/radio/$scenario.jsonl').readAsStringSync()));

XRouterDriver radioDriver(Transport t) =>
    XRouterDriver.radio(t, timeout: const Duration(seconds: 10), clock: () => fixedNow);

void main() {
  test('radio: XRouter logs in by callsign and sends mail', () async {
    final d = radioDriver(replay('xrouter-user-send'));
    expect(d.overRadio, isTrue);
    await d.logIn(user: 'Q0USR', password: '', name: 'Radio User');
    expect(d.sentAs, 'Q0USR');

    final p = await d.sendPersonal(
      to: MailAddress.parse('Q0OTH@Q0XR.#42.GBR.EURO').address!,
      subject: 'Hello over radio',
      body: 'Line one\nLine two',
      bid: 'IGNORED1',
    );
    expect(p.number, 1);
    expect(p.notes, isEmpty);

    final b = await d.sendBulletin(
      to: BulletinAddress.parse('ALL@GBR').address!,
      subject: 'Radio bulletin',
      body: 'Radio bulletin body.',
    );
    expect(b.number, 2);
    expect((await d.listBulletins()).map((h) => (h.number, h.subject)), [(2, 'Radio bulletin')]);
    expect((await d.listSent('Q0USR')).map((h) => (h.number, h.subject)), [
      (1, 'Hello over radio'),
      (2, 'Radio bulletin'),
    ]);
    await d.disconnect();
  });

  test('radio: XRouter recipient lists, reads and kills over AX.25', () async {
    final d = radioDriver(replay('xrouter-other-read-kill'));
    await d.logIn(user: 'Q0OTH', password: '', name: 'Radio Other');
    final inbox = await d.listPersonal();
    expect(inbox.map((h) => (h.number, h.status, h.from, h.subject)), [(1, 'N', 'Q0USR', 'Hello over radio')]);
    expect(inbox.single.isUnread, isTrue);

    final m = await d.read(1);
    expect(m.subject, 'Hello over radio');
    expect(m.from, 'Q0USR');
    expect(m.statusBeforeRead, 'N');
    expect(m.body, 'Line one\nLine two');
    await d.kill(1);

    final bulls = await d.listBulletins();
    expect(bulls.map((h) => (h.number, h.subject)), [(2, 'Radio bulletin')]);
    expect((await d.read(2)).body, 'Radio bulletin body.');
    await d.disconnect();
  });

  test('radio disconnect sends one B and stops at Logged off even if a node banner follows', () async {
    final t = _LogoutScript();
    final d = radioDriver(t);
    await d.logIn(user: 'Q0USR', password: '', name: 'Radio User');
    await d.disconnect();
    expect(t.writes, ['NP 0\r', 'LC\r', 'B\r']);
    expect(t.bWrites, 1);
  });
}

/// Answers a login and logout on the radio path. After `B` it sends both
/// `Logged off` and a node welcome banner; a TCP-style second `B` would be
/// recorded and fail the assertion.
class _LogoutScript implements Transport {
  static const _prompt = '[0] B,H,I,J,K,KM,L,LM,LN,M,N,R,SB,SP,SR,U,? >\r';
  final _rx = StreamController<List<int>>();
  final writes = <String>[];
  var bWrites = 0;

  _LogoutScript() {
    _rx.add(latin1.encode('[XR-505p-BFHM\$]\rWelcome to Q0XR\'s PMS\r\r$_prompt'));
  }

  @override
  Stream<List<int>> get incoming => _rx.stream;

  @override
  Future<void> write(List<int> bytes, {bool secret = false}) async {
    final line = latin1.decode(bytes);
    writes.add(line);
    switch (line) {
      case 'NP 0\r':
        _rx.add(latin1.encode('Pagination is OFF\r\r$_prompt'));
      case 'LC\r':
        _rx.add(latin1.encode("Bulletin Categories matching '*':\r\r$_prompt"));
      case 'B\r':
        bWrites++;
        if (bWrites == 1) {
          _rx.add(latin1.encode('  - Logged off\r\rQ0XR:XRTEST} Welcome back\r'));
        } else {
          _rx.add(latin1.encode('Goodbye\r'));
        }
    }
  }

  @override
  Future<void> close() async {
    if (!_rx.isClosed) await _rx.close();
  }
}
