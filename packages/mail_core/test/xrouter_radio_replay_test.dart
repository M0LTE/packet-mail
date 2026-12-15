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
}
