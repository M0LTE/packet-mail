// LinBPQ scenarios over AX.25, shared by the live KISS TCP test and the
// replay test. Each needs a fresh test BBS and they run in this order:
// message numbers depend on it.
import 'package:mail_core/mail_core.dart';
import 'package:test/test.dart';

typedef RadioConnect = Future<Transport> Function(String scenario, {required String callsign, bool nodeCommand});

DateTime Function() radioClock = () => DateTime.now().toUtc();

BpqDriver radioDriver(Transport t) => BpqDriver.radio(t, timeout: const Duration(seconds: 10), clock: radioClock);

const radioTricky =
    'Line one\n'
    '\n'
    'Invalid Command is a phrase that would drop the session\n'
    '/ex\n'
    '\tTabbed line\n'
    'Last line';

void defineRadioScenarios(RadioConnect connect) {
  test('radio: new user logs in by callsign, sends personal mail and a bulletin', () async {
    final d = radioDriver(await connect('user-send', callsign: 'Q0RAD'));
    expect(d.overRadio, isTrue);
    expect(d.bbsCall, isNull);
    await d.logIn(user: 'Q0RAD', password: '', name: 'Radio User');
    expect(d.bbsCall, 'Q0TST');

    final p = await d.sendPersonal(
      to: MailAddress.parse('Q0RX2@Q0TST.#42.GBR.EURO').address!,
      subject: 'Hello over radio',
      body: radioTricky,
    );
    expect(p.bid, '${p.number}_Q0TST');

    final b = await d.sendBulletin(
      to: BulletinAddress.parse('ALL@GBR').address!,
      subject: 'Radio bulletin',
      body: 'Radio bulletin body.',
    );
    expect(b.number, greaterThan(p.number));
    expect(b.notes.join(' '), contains('no forwarding info'));

    final bulls = await d.listBulletins();
    expect(bulls.map((h) => h.subject), contains('Radio bulletin'));
    expect(await d.listPersonal(), isEmpty);
    await d.disconnect();
  });

  test('radio: the recipient lists, reads and kills over AX.25', () async {
    final d = radioDriver(await connect('other-read-kill', callsign: 'Q0RX2'));
    await d.logIn(user: 'Q0RX2', password: '', name: 'Radio Other');

    final inbox = await d.listPersonal();
    expect(inbox, hasLength(1));
    final n = inbox.single.number;
    expect(inbox.single.from, 'Q0RAD');
    expect(inbox.single.subject, 'Hello over radio');
    expect(inbox.single.isUnread, isTrue);

    final m = await d.read(n);
    expect(m.subject, 'Hello over radio');
    expect(m.from, 'Q0RAD');
    expect(m.statusBeforeRead, 'N');
    expect(m.routing, isEmpty);
    expect(m.body.split('\n'), [
      'Line one',
      '',
      ' Invalid Command is a phrase that would drop the session',
      ' /ex',
      '    Tabbed line',
      'Last line',
    ]);
    expect((await d.listPersonal()).single.isUnread, isFalse);
    await d.kill(n);
    await d.kill(n);
    await expectLater(d.read(n), throwsA(isA<BbsError>().having((e) => e.kind, 'kind', BbsErrorKind.notAllowed)));
    await expectLater(d.read(99), throwsA(isA<BbsError>().having((e) => e.kind, 'kind', BbsErrorKind.notFound)));

    final bull = (await d.listBulletins()).singleWhere((h) => h.subject == 'Radio bulletin');
    expect(bull.type, MessageType.bulletin);
    expect(bull.to, 'ALL');
    expect(bull.at, 'GBR');
    expect((await d.read(bull.number)).body, 'Radio bulletin body.');
    await expectLater(
      d.kill(bull.number),
      throwsA(isA<BbsError>().having((e) => e.kind, 'kind', BbsErrorKind.notAllowed)),
    );
    await d.disconnect();
  });

  test('radio: a BBS behind a node prompt is reached with the optional command', () async {
    final d = radioDriver(await connect('node-command', callsign: 'Q0RAD', nodeCommand: true));
    await d.logIn(user: 'Q0RAD', password: '', name: 'Radio User');
    expect(d.bbsCall, 'Q0TST');
    expect((await d.listBulletins()).map((h) => h.subject), contains('Radio bulletin'));
    expect(await d.listPersonal(), isEmpty);
    await d.disconnect();
  });
}
