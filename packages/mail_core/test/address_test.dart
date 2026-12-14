import 'package:mail_core/mail_core.dart';
import 'package:test/test.dart';

void main() {
  group('personal addresses seen on GB7RDG', () {
    for (final (text, call, at) in [
      ('M9TWM@GB7LOX.#19.GBR.EURO', 'M9TWM', 'GB7LOX.#19.GBR.EURO'),
      ('G8BPQ@GB7BPQ.#76.GBR.EU', 'G8BPQ', 'GB7BPQ.#76.GBR.EU'),
      ('m0lte@gb7rdg', 'M0LTE', 'GB7RDG'),
      ('NC8Q@NC8Q.#DAY.OH.USA.NOAM', 'NC8Q', 'NC8Q.#DAY.OH.USA.NOAM'),
      ('X@PY2BIL.SP.BRA.SOAM', null, null),
    ]) {
      test(text, () {
        final r = MailAddress.parse(text);
        if (call == null) {
          expect(r.problems.where((p) => p.blocking), isNotEmpty);
        } else {
          expect(r.problems.where((p) => p.blocking), isEmpty);
          expect(r.address!.call, call);
          expect(r.address!.at.toString(), at);
        }
      });
    }
  });

  test('a bare callsign needs a lookup', () {
    final r = MailAddress.parse('G4APL');
    expect(r.problems, isEmpty);
    expect(r.address!.isBare, isTrue);
  });

  test('a bare SYSOP is the sysop of the BBS it goes through, not a bulletin', () {
    final r = MailAddress.parse('sysop');
    expect(r.problems, isEmpty);
    expect(r.address!.isSysop, isTrue);
    expect(bulletinLookalike('SYSOP'), isNull);
    expect(MailAddress.parse('G4APL').address!.isSysop, isFalse);
    expect(MailAddress.parse('SYSOP@GB7RDG').problems.where((p) => p.blocking), isNotEmpty);
  });

  test('a route without a continent is a warning, not an error', () {
    final r = MailAddress.parse('G4APL@GB7CIP.#32.GBR');
    expect(r.address, isNotNull);
    expect(r.problems.single.blocking, isFalse);
  });

  test('empty parts are refused', () {
    expect(MailAddress.parse('G4APL@GB7CIP..GBR').address, isNull);
    expect(MailAddress.parse('G4APL@').address, isNull);
  });

  test('a letter that only looks Latin is named as such', () {
    // The M in RN1M is Cyrillic.
    expect(MailAddress.parse('Q0AAA@RN1\u041c.SPB.RUS.EU').problems.single.message,
        'RN1\u041c has a letter outside A to Z. Type it with a Latin keyboard.');
    expect(MailAddress.parse('Q0AAA@RN1M.SPB.RUS.EU').problems, isEmpty);
  });

  test('a region first is refused', () {
    expect(MailAddress.parse('G4APL@#32.GBR').problems.where((p) => p.blocking), isNotEmpty);
  });

  test('not a callsign', () {
    expect(MailAddress.parse('HELLO').problems, isNotEmpty);
    expect(MailAddress.parse('').problems, isNotEmpty);
  });

  test('a name at a BBS, such as a ping service, is a warning, not an error', () {
    final ping = MailAddress.parse('PING@GB7CIP.#32.GBR.EURO');
    expect(ping.address.toString(), 'PING@GB7CIP.#32.GBR.EURO');
    expect(ping.problems.where((p) => p.blocking), isEmpty);
    expect(ping.problems.single.message, 'Not a callsign; it arrives only if GB7CIP knows it.');
    expect(ping.address!.sendable, isTrue);
    expect(bulletinLookalike('PING@GB7CIP.#32.GBR.EURO'), isNull);
    // Alone it has no BBS to go to; too long or odd characters are no name.
    for (final a in ['PING', 'NOTACALL@GB7RDG', 'P-NG@GB7RDG', 'X@GB7RDG', 'ALL@GB7RDG', 'WX@GB7RDG.#42.GBR.EURO']) {
      expect(MailAddress.parse(a).problems.where((p) => p.blocking), isNotEmpty, reason: a);
    }
    expect(MailAddress('PING').sendable, isFalse);
  });

  group('bulletins', () {
    test('category at area', () {
      final r = BulletinAddress.parse('wx@gbr');
      expect(r.problems, isEmpty);
      expect(r.address.toString(), 'WX@GBR');
    });
    test('needs an area', () {
      expect(BulletinAddress.parse('ALL').address, isNull);
    });
    test('category too long', () {
      expect(BulletinAddress.parse('TOOLONGCAT@WW').problems, isNotEmpty);
    });
  });

  group('bulletinLookalike', () {
    test('ALL@OARC is a bulletin to ALL at OARC', () {
      expect(bulletinLookalike('all@oarc'), (category: 'ALL', area: 'OARC'));
      final r = MailAddress.parse('ALL@OARC');
      expect(r.problems.where((p) => p.blocking), isNotEmpty);
    });
    test('ALL@WW and WX@GBR are bulletins', () {
      expect(bulletinLookalike('ALL@WW'), (category: 'ALL', area: 'WW'));
      expect(bulletinLookalike('WX@GBR'), (category: 'WX', area: 'GBR'));
    });
    test('a known category alone is a bulletin with no area yet', () {
      expect(bulletinLookalike('NEWS'), (category: 'NEWS', area: null));
    });
    test('a word at a BBS is not taken for a bulletin', () {
      expect(bulletinLookalike('FRED@GB7RDG'), isNull);
      expect(bulletinLookalike('FRED'), isNull);
    });
    test('callsigns are never bulletins', () {
      for (final a in ['M0LTE', 'G8BPQ@GB7BPQ.#23.GBR.EURO', 'M0LTE@GB7RDG', '2E0ABC']) {
        expect(bulletinLookalike(a), isNull, reason: a);
        expect(MailAddress.parse(a).problems.where((p) => p.blocking), isEmpty, reason: a);
      }
    });
  });
}
