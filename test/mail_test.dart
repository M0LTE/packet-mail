import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mail_core/mail_core.dart';
import 'package:packetmail/mailboxes.dart';
import 'package:packetmail/message_format.dart';

import 'compose_test.dart' show showBox;
import 'helpers.dart';

/// Puts a message straight into the store, as an earlier sync would have.
Future<int> addMessage(
  TestApp app,
  WidgetTester tester,
  int connectionId, {
  required int number,
  String from = 'G8BPQ',
  String subject = 'Hello',
  String? body,
  bool read = false,
  DateTime? date,
}) async {
  final store = app.store;
  return (await tester.runAsync(
    () => store
        .into(store.messages)
        .insert(
          MessagesCompanion.insert(
            connectionId: connectionId,
            bbsNumber: number,
            type: 'personal',
            fromCall: from,
            toCall: 'M0LTE',
            at: const Value('GB7RDG'),
            subject: subject,
            date: date ?? DateTime(2026, 10, 28, 9, 12),
            body: Value(body),
            routing: Value(body == null ? null : 'R:261028/0912Z $number@GB7BPQ.#23.GBR.EURO LinBPQ6.0.26'),
            read: Value(read),
            lastListedAt: DateTime(2026, 10, 28),
          ),
        ),
  ))!;
}

Future<Message> messageRow(TestApp app, WidgetTester tester, int id) async =>
    (await tester.runAsync(() => (app.store.select(app.store.messages)..where((m) => m.id.equals(id))).getSingle()))!;

/// Waits for database work and any animation to finish.
Future<void> settleAll(TestApp app, WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await app.settle(tester);
    await tester.pump(const Duration(milliseconds: 300));
  }
}

void main() {
  testWidgets('the inbox shows new and earlier mail, and syncs when the app opens', (tester) async {
    final app = TestApp();
    final c = await seedStation(app, tester);
    await addMessage(
      app,
      tester,
      c,
      number: 10,
      from: 'G4XYZ',
      subject: 'QSL and thanks',
      body: 'Thanks.',
      read: true,
      date: DateTime(2026, 10, 25, 18),
    );
    app.bbs.add(11, from: 'M9PSY', subject: 'Saturday net and the new node');
    await app.pump(tester);
    await settleAll(app, tester);

    expect(app.bbs.connects, 1);
    expect(find.text('Inbox'), findsOneWidget);
    expect(find.text('M0LTE via GB7RDG'), findsOneWidget);
    expect(find.text('NEW'), findsOneWidget);
    expect(find.text('EARLIER'), findsOneWidget);
    expect(find.text('Saturday net and the new node'), findsOneWidget);
    expect(find.text('QSL and thanks'), findsOneWidget);
    expect(find.text('Sun'), findsOneWidget);
    expect(find.text('Inbox 1', findRichText: true), findsOneWidget);
    expect(find.textContaining('No new mail.').evaluate().isEmpty, isTrue);
    expect(find.textContaining('1 new message'), findsOneWidget);
    await app.dispose(tester);
  });

  testWidgets('swiping deletes or stars, and the kill happens at the next sync', (tester) async {
    final app = TestApp();
    final c = await seedStation(app, tester);
    app.bbs.add(20, subject: 'Delete me');
    app.bbs.add(21, subject: 'Star me', from: 'M9PSY');
    await app.pump(tester);
    await settleAll(app, tester);

    await tester.drag(find.text('Star me'), const Offset(400, 0));
    await settleAll(app, tester);
    expect(find.text('Star me'), findsOneWidget);
    final starred = (await tester.runAsync(
      () => (app.store.select(app.store.messages)..where((m) => m.bbsNumber.equals(21))).getSingle(),
    ))!;
    expect(starred.starred, isTrue);
    expect(find.byIcon(Icons.star), findsOneWidget);

    await tester.drag(find.text('Delete me'), const Offset(-400, 0));
    await settleAll(app, tester);
    expect(find.text('Delete me'), findsNothing);
    expect(find.text('Deleted. It goes from the BBS at the next sync.'), findsOneWidget);
    final doomed = (await tester.runAsync(
      () => (app.store.select(app.store.messages)..where((m) => m.bbsNumber.equals(20))).getSingle(),
    ))!;
    expect(doomed.pendingKill, isTrue);
    expect(app.bbs.killed, isEmpty);

    // Starred holds the starred one.
    await tester.tap(find.byKey(const ValueKey('mailbox-starred')));
    await settleAll(app, tester);
    expect(find.text('Starred'), findsWidgets);
    expect(find.text('Star me'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('mailbox-inbox')));
    await settleAll(app, tester);

    // Pull to refresh syncs, which kills it on the BBS.
    await tester.fling(find.text('Star me'), const Offset(0, 400), 1000);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await settleAll(app, tester);
    expect(app.bbs.connects, 2);
    expect(app.bbs.killed, [20]);
    expect(c, isPositive);
    await app.dispose(tester);
  });

  testWidgets('a sync that fails says so in the status bar', (tester) async {
    final app = TestApp()..offline = 'No reply from 192.168.1.20.';
    await seedStation(app, tester);
    await app.pump(tester);
    await settleAll(app, tester);
    expect(
      find.text(
        'GB7RDG: Could not connect. No reply from 192.168.1.20. '
        'Check the address and network.',
      ),
      findsOneWidget,
    );
    await app.dispose(tester);
  });

  testWidgets('tapping a failed sync shows the whole problem and tries again', (tester) async {
    final app = TestApp()..offline = 'No reply from 192.168.1.20.';
    final c = await seedStation(app, tester);
    await app.pump(tester);
    await settleAll(app, tester);
    final before = app.bbs.connects;
    await tester.tap(find.byKey(const ValueKey('sync-status')));
    await settleAll(app, tester);
    final full = find.byKey(ValueKey('sync-problem-$c'));
    expect(full, findsOneWidget);
    expect(
      tester.widget<Text>(full).data,
      'Could not connect. No reply from 192.168.1.20. Check the address and network.',
    );
    await tester.tap(find.byKey(ValueKey('sync-problem-retry-$c')));
    await settleAll(app, tester);
    expect(full, findsNothing);
    expect(app.bbs.connects, before + 1);
    await app.dispose(tester);
  });

  testWidgets('a working status bar does not open anything when tapped', (tester) async {
    final app = TestApp();
    await seedStation(app, tester);
    await app.pump(tester);
    await settleAll(app, tester);
    await tester.tap(find.byKey(const ValueKey('sync-status')));
    await settleAll(app, tester);
    expect(find.text('Try again'), findsNothing);
    await app.dispose(tester);
  });

  testWidgets('listed mail shows its day until read, then the time from its header', (tester) async {
    final app = TestApp();
    await seedStation(app, tester);
    final read = DateTime.utc(2026, 10, 28, 9, 45);
    app.bbs
      ..add(11, subject: 'From today', date: DateTime.utc(2026, 10, 28))
      ..add(12, subject: 'From yesterday', date: DateTime.utc(2026, 10, 27))
      ..readDates[11] = read
      ..fromUs = {
        MessageHeader(
          number: 4000,
          type: MessageType.personal,
          status: 'F',
          from: 'M0LTE',
          to: 'G8BPQ',
          at: 'GB7BPQ',
          subject: 'Sent one',
          date: DateTime.utc(2026, 10, 21),
        ): 'Hi.',
      }
      ..readDates[4000] = DateTime.utc(2026, 10, 21, 14, 5);
    await app.pump(tester);
    await settleAll(app, tester);

    expect(find.text('00:00'), findsNothing);
    expect(find.text('Today'), findsOneWidget);
    expect(find.text('Yesterday'), findsOneWidget);

    await tester.tap(find.text('From today'));
    await settleAll(app, tester);
    expect(find.text(fullTime(read.toLocal(), app.now)), findsOneWidget);
    expect((await messageRow(app, tester, 1)).date.toUtc(), read);
    await tester.tap(find.widgetWithText(TextButton, 'Inbox').last);
    await settleAll(app, tester);
    expect(find.text('Today'), findsNothing);
    expect(find.text(listTime(read.toLocal(), app.now)), findsOneWidget);

    await showBox(app, tester, 'sent');
    expect(find.text('21 Oct'), findsOneWidget);
    expect(find.text('00:00'), findsNothing);
    await tester.tap(find.text('Sent one'));
    await settleAll(app, tester);
    expect(find.text(fullTime(DateTime.utc(2026, 10, 21, 14, 5).toLocal(), app.now)), findsOneWidget);
    await app.dispose(tester);
  });

  testWidgets('an all-capitals bulletin reads in sentence case; As sent and the subject stay as sent', (tester) async {
    final app = TestApp();
    final c = await seedStation(app, tester);
    const body = 'THE NET MEETS ON 145.500 MHZ AT 1900 UTC. ALL WELCOME, CALL G4XYZ ON FM.';
    await addMessage(app, tester, c, number: 30, subject: 'NET NEWS THIS WEEK', body: body);
    await app.pump(tester);
    await settleAll(app, tester);
    expect(find.text('NET NEWS THIS WEEK'), findsOneWidget);

    await tester.tap(find.text('NET NEWS THIS WEEK'));
    await settleAll(app, tester);
    expect(find.text('NET NEWS THIS WEEK'), findsOneWidget);
    expect(
      find.text('The net meets on 145.500 MHz at 1900 UTC. All welcome, call G4XYZ on FM.', findRichText: true),
      findsOneWidget,
    );

    await tester.tap(find.text('As sent'));
    await tester.pump();
    expect(find.text(body), findsOneWidget);
    await app.dispose(tester);
  });

  testWidgets('the Readable and As sent choice is remembered across messages', (tester) async {
    final app = TestApp();
    final c = await seedStation(app, tester);
    await addMessage(
      app,
      tester,
      c,
      number: 30,
      subject: 'Re: FBB port behaviour',
      body: '> Does the FBB port still send the callsign prompt?\n\nNo. See https://example.com\n\n73, John G8BPQ',
    );
    await addMessage(app, tester, c, number: 31, subject: 'Second', body: 'Col  A    B\n1    2    3', read: true);
    await app.pump(tester);
    await settleAll(app, tester);

    await tester.tap(find.text('Re: FBB port behaviour'));
    await settleAll(app, tester);
    expect(find.byKey(const ValueKey('readable')), findsOneWidget);
    expect(find.text('Does the FBB port still send the callsign prompt?', findRichText: true), findsOneWidget);
    expect(find.text('G8BPQ at GB7BPQ', findRichText: true), findsOneWidget);
    expect((await messageRow(app, tester, 1)).read, isTrue);

    // The full route on tap.
    expect(find.textContaining('R:261028'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('message-header')));
    await tester.pump();
    expect(find.textContaining('R:261028/0912Z 30@GB7BPQ'), findsOneWidget);
    expect(find.text('BID  ', findRichText: true), findsNothing);

    await tester.tap(find.text('As sent'));
    await tester.pump();
    expect(find.byKey(const ValueKey('as-sent')), findsOneWidget);
    expect(app.prefs.getBool('message.readable'), isFalse);

    await tester.tap(find.text('Inbox').first);
    await settleAll(app, tester);
    await tester.tap(find.text('Second'));
    await settleAll(app, tester);
    expect(find.byKey(const ValueKey('as-sent')), findsOneWidget);

    await tester.tap(find.text('Readable'));
    await tester.pump();
    expect(find.byKey(const ValueKey('readable')), findsOneWidget);
    expect(app.prefs.getBool('message.readable'), isTrue);
    await app.dispose(tester);
  });

  testWidgets('Readable text can be selected and copied, and links still open on a tap', (tester) async {
    final app = TestApp();
    final c = await seedStation(app, tester);
    await addMessage(app, tester, c, number: 30, subject: 'Links', body: 'Look at https://example.com today.\n\n73');
    final opened = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/url_launcher'),
      (call) async {
        opened.add((call.arguments as Map)['url']);
        return true;
      },
    );
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
      return null;
    });
    await app.pump(tester);
    await settleAll(app, tester);
    await tester.tap(find.text('Links'));
    await settleAll(app, tester);

    await tester.tapOnText(find.textRange.ofSubstring('https://example.com'));
    await tester.pump();
    expect(opened, ['https://example.com']);

    final para = find.text('Look at https://example.com today.', findRichText: true);
    await tester.longPressAt(tester.getTopLeft(para) + const Offset(8, 8));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Copy'), findsOneWidget);
    await tester.tap(find.text('Copy'));
    await tester.pump();
    expect(copied, 'Look');
    await app.dispose(tester);
  });

  testWidgets('a link that cannot be opened says so', (tester) async {
    final app = TestApp();
    final c = await seedStation(app, tester);
    await addMessage(app, tester, c, number: 31, subject: 'Bad link', body: 'Look at https://example.com today.\n\n73');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/url_launcher'),
      (call) async => false,
    );
    await app.pump(tester);
    await settleAll(app, tester);
    await tester.tap(find.text('Bad link'));
    await settleAll(app, tester);

    await tester.tapOnText(find.textRange.ofSubstring('https://example.com'));
    await tester.pump();
    expect(find.text("Can't open that link."), findsOneWidget);
    await app.dispose(tester);
  });

  testWidgets('a message that cannot be downloaded says so and can be tried again', (tester) async {
    final app = TestApp();
    await seedStation(app, tester);
    app.bbs.add(40, subject: 'Node outage tonight', body: 'GB7XYZ will be down from 20:00.');
    await app.pump(tester);
    await settleAll(app, tester);

    app
      ..offline = 'No reply.'
      ..gate = Completer();
    await tester.tap(find.text('Node outage tonight'));
    await settleAll(app, tester);
    expect(find.text('Downloading...'), findsOneWidget);
    app.gate!.complete();
    await settleAll(app, tester);
    expect(find.text("Can't reach GB7RDG to download this message. Try again when you're connected."), findsOneWidget);

    app.offline = null;
    await tester.tap(find.text('Try again'));
    await settleAll(app, tester);
    expect(find.text('GB7XYZ will be down from 20:00.', findRichText: true), findsOneWidget);
    await app.dispose(tester);
  });

  testWidgets('Undo after deleting from the message view brings it back', (tester) async {
    final app = TestApp();
    final c = await seedStation(app, tester);
    final id = await addMessage(app, tester, c, number: 50, subject: 'Undo me', body: 'Hi', read: true);
    await app.pump(tester);
    await settleAll(app, tester);
    await tester.tap(find.text('Undo me'));
    await settleAll(app, tester);
    await tester.tap(find.text('Delete'));
    await settleAll(app, tester);
    expect((await messageRow(app, tester, id)).pendingKill, isTrue);
    await tester.tap(find.text('Undo'));
    await settleAll(app, tester);
    expect((await messageRow(app, tester, id)).pendingKill, isFalse);
    await app.dispose(tester);
  });

  testWidgets('the Undo after a delete goes away by itself', (tester) async {
    final app = TestApp();
    final c = await seedStation(app, tester);
    await addMessage(app, tester, c, number: 51, subject: 'Gone soon', body: 'Hi', read: true);
    await app.pump(tester);
    await settleAll(app, tester);
    await tester.tap(find.text('Gone soon'));
    await settleAll(app, tester);
    await tester.tap(find.text('Delete'));
    await settleAll(app, tester);
    expect(find.text('Undo'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text('Undo'), findsNothing);
    await app.dispose(tester);
  });

  testWidgets('leaving the message view while a download is failing is quiet', (tester) async {
    final app = TestApp();
    await seedStation(app, tester);
    app.bbs.add(40, subject: 'Node outage tonight', body: 'x');
    await app.pump(tester);
    await settleAll(app, tester);
    app
      ..offline = 'No reply.'
      ..gate = Completer();
    await tester.tap(find.text('Node outage tonight'));
    await settleAll(app, tester);
    await tester.tap(find.text('Inbox').first);
    await settleAll(app, tester);
    app.gate!.complete();
    await settleAll(app, tester);
    expect(tester.takeException(), isNull);
    await app.dispose(tester);
  });

  testWidgets('a message is no longer watched once its view closes', (tester) async {
    final app = TestApp();
    final c = await seedStation(app, tester);
    final id = await addMessage(app, tester, c, number: 51, subject: 'Watch me', body: 'Hi', read: true);
    await app.pump(tester);
    await settleAll(app, tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
    await tester.tap(find.text('Watch me'));
    await settleAll(app, tester);
    expect(container.exists(messageProvider(id)), isTrue);
    await tester.tap(find.text('Inbox').first);
    await settleAll(app, tester);
    expect(container.exists(messageProvider(id)), isFalse);
    await app.dispose(tester);
  });

  testWidgets('a callsign or address in a message can be written to, added to contacts or copied', (tester) async {
    final app = TestApp();
    final c = await seedStation(app, tester);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    await addMessage(
      app,
      tester,
      c,
      number: 30,
      subject: 'Club net',
      body: 'Ask M9TWM@GB7LOX.#19.GBR.EURO or G4XYZ. Good for all.\n\n73 John',
    );
    await app.pump(tester);
    await settleAll(app, tester);
    await tester.tap(find.text('Club net'));
    await settleAll(app, tester);

    Future<void> tapOn(String s) async {
      await tester.tapOnText(find.textRange.ofSubstring(s));
      await settleAll(app, tester);
    }

    // Write to: compose with the full address in To.
    await tapOn('M9TWM@GB7LOX.#19.GBR.EURO');
    expect(find.text('Write to M9TWM'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('address-write')));
    await settleAll(app, tester);
    expect(find.text('New message'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'M9TWM@GB7LOX.#19.GBR.EURO'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settleAll(app, tester);

    // Add to contacts: callsign and home BBS filled in.
    await tapOn('M9TWM@GB7LOX.#19.GBR.EURO');
    expect(find.text('Add to contacts'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('address-contact')));
    await settleAll(app, tester);
    expect(find.text('New contact'), findsOneWidget);
    expect(find.widgetWithText(TextFormField, 'M9TWM'), findsOneWidget);
    expect(find.widgetWithText(TextFormField, 'GB7LOX.#19.GBR.EURO'), findsOneWidget);
    await tester.pageBack();
    await settleAll(app, tester);

    // Copy: a bare callsign copies as it is.
    await tapOn('G4XYZ');
    await tester.tap(find.byKey(const ValueKey('address-copy')));
    await settleAll(app, tester);
    expect(copied, 'G4XYZ');
    expect(find.text('Copied G4XYZ.'), findsOneWidget);
    await app.dispose(tester);
  });
  testWidgets('internet mail shows who sent it, with the T: lines folded away', (tester) async {
    final app = TestApp();
    final c = await seedStation(app, tester);
    await addMessage(
      app,
      tester,
      c,
      number: 31,
      subject: 'From the internet',
      body: 'T:From: Jo Bloggs <jo@example.org>\nT:To: m0lte%gb7rdg@example.org\n\nHello Tom.',
    );
    await app.pump(tester);
    await settleAll(app, tester);
    await tester.tap(find.text('From the internet'));
    await settleAll(app, tester);
    expect(find.text('Via internet: Jo Bloggs <jo@example.org>'), findsOneWidget);
    expect(find.textContaining('T:From:'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('gateway-headers')));
    await settleAll(app, tester);
    expect(find.textContaining('T:From: Jo Bloggs'), findsOneWidget);

    // As sent: the body unchanged, and no line in the header.
    await tester.tap(find.text('As sent'));
    await settleAll(app, tester);
    expect(find.text('Via internet: Jo Bloggs <jo@example.org>'), findsNothing);
    expect(find.textContaining('T:From: Jo Bloggs <jo@example.org>\nT:To:'), findsOneWidget);
    await app.dispose(tester);
  });

  testWidgets('a route can be copied, and callsigns in a table can be tapped', (tester) async {
    final app = TestApp();
    final c = await seedStation(app, tester);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    await addMessage(
      app,
      tester,
      c,
      number: 32,
      subject: 'Forwarding',
      body:
          'Mail for Italy goes via IW2OHX.ILOM.ITA.EU now.\n\n'
          'BBS       Route\n'
          'IW2OHX    IW2OHX.ILOM.ITA.EU\n'
          'GB7RDG    GB7RDG.#42.GBR.EURO\n',
    );
    await app.pump(tester);
    await settleAll(app, tester);
    await tester.tap(find.text('Forwarding'));
    await settleAll(app, tester);

    Future<void> tapOn(String s) async {
      await tester.tapOnText(find.textRange.ofSubstring(s).first);
      await settleAll(app, tester);
    }

    // A route alone: Copy only.
    await tapOn('IW2OHX.ILOM.ITA.EU now');
    expect(find.byKey(const ValueKey('address-write')), findsNothing);
    expect(find.byKey(const ValueKey('address-contact')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('address-copy')));
    await settleAll(app, tester);
    expect(copied, 'IW2OHX.ILOM.ITA.EU');

    // A callsign in the laid-out table.
    await tapOn('GB7RDG    ');
    expect(find.text('Write to GB7RDG'), findsOneWidget);
    await app.dispose(tester);
  });
}
