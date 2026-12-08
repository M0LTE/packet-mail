import 'package:drift/drift.dart' show Value;
import 'package:mail_core/mail_core.dart';

import 'message_format.dart';

/// What the compose screen starts with: empty, a reply or a forward.
class ComposeDraft {
  const ComposeDraft({
    this.to = '',
    this.subject = '',
    this.body = '',
    this.connectionId,
    this.startAtTop = false,
    this.quote,
    this.replyTo,
  });

  /// On a reply, the mail being answered. The compose screen adds it to
  /// [body] as much as the user wants quoted, above or below their writing.
  final ReplyQuote? quote;

  final String to;
  final String subject;
  final String body;

  /// The connection to send through, such as the one a reply came in on.
  final int? connectionId;

  /// Puts the cursor at the start of the body rather than the end.
  final bool startAtTop;

  /// On a reply, the id of the message answered, kept with what is sent.
  final int? replyTo;

  /// To the sender, with their route if the message says where they are.
  /// The original is quoted under a line saying who wrote it.
  factory ComposeDraft.reply(Message m) {
    final call = bareCall(m.fromCall);
    final origin = routeOrigin(m.routing);
    final from = m.fromCall.trim().toUpperCase();
    final to = origin != null
        ? '$call@$origin'
        : from.contains('@')
        ? from
        : call;
    return ComposeDraft(
      to: to,
      subject: replySubject(m.subject),
      quote: ReplyQuote(by: call, original: stripAnsi(m.body ?? '')),
      connectionId: m.connectionId,
      replyTo: m.id,
    );
  }

  /// The original quoted under a line saying who it came from; To left empty.
  factory ComposeDraft.forward(Message m) => ComposeDraft(
    subject: forwardSubject(m.subject),
    body: '\n\nForwarded message from ${bareCall(m.fromCall)}, ${_day(m)}:\n${quoteForReply(stripAnsi(m.body ?? ''))}\n',
    connectionId: m.connectionId,
  );

  /// A report of [m] to the sysop of [bbs], the BBS that holds it, sent
  /// through the same connection. It names the message and quotes it, with
  /// an empty line at the top for the user's reason.
  factory ComposeDraft.report(Message m, {required String bbs}) {
    final at = m.at?.trim() ?? '';
    final details = [
      'Reporting message ${m.bbsNumber} on $bbs:',
      'From: ${m.fromCall.trim().toUpperCase()}',
      'To: ${at.isEmpty ? m.toCall : '${m.toCall}@$at'}',
      'Date: ${_day(m)}',
      if (m.bid case final bid? when bid.trim().isNotEmpty) 'BID: ${bid.trim()}',
      'Subject: ${m.subject}',
    ];
    final quoted = m.body == null ? '' : '\n${quoteForReply(stripAnsi(m.body!))}\n';
    return ComposeDraft(
      to: sysopCall,
      subject: reportSubject(m.subject),
      body: '\n\n${details.join('\n')}\n$quoted',
      connectionId: m.connectionId,
      startAtTop: true,
    );
  }

  /// The day a message was written, with its time when known.
  static String _day(Message m) {
    final timed = hasTime(m.date);
    final when = timed ? m.date.toLocal() : m.date.toUtc();
    return '${when.year}-${_two(when.month)}-${_two(when.day)}'
        '${timed ? ' ${_two(when.hour)}:${_two(when.minute)}' : ''}';
  }

  static String _two(int n) => n.toString().padLeft(2, '0');
}

/// How much of the original a reply quotes.
enum QuoteAmount {
  all('All'),
  start('First $quoteStartLines'),
  end('Last $quoteEndLines'),
  none('None');

  const QuoteAmount(this.label);
  final String label;
}

/// How many lines of the original [QuoteAmount.start] keeps.
const quoteStartLines = 5;

/// How many lines of the original [QuoteAmount.end] keeps.
const quoteEndLines = 5;

/// The mail a reply answers: who wrote it and what it said.
class ReplyQuote {
  const ReplyQuote({required this.by, required this.original});

  final String by;
  final String original;

  /// The quoted lines under "CALL wrote:", or nothing for [QuoteAmount.none].
  String _block(QuoteAmount amount) => switch (amount) {
    QuoteAmount.none => '',
    QuoteAmount.all => '$by wrote:\n${quoteForReply(original)}',
    QuoteAmount.start => '$by wrote:\n${quoteForReply(original, maxLines: quoteStartLines)}',
    QuoteAmount.end => '$by wrote:\n${quoteForReply(original, maxLines: quoteEndLines, fromEnd: true)}',
  };

  /// The quote with the gap between it and the writing: it goes before the
  /// writing, or after it when the reply is written [above].
  String part(QuoteAmount amount, {required bool above}) {
    final block = _block(amount);
    if (block.isEmpty) return '';
    return above ? '\n\n$block\n' : '$block\n\n';
  }

  /// [body] with its quote changed [from] one amount [to] another, leaving
  /// the writing alone. Null if the quote has been edited, so it can't be
  /// told apart from the writing any more.
  String? swap(String body, {required QuoteAmount from, required QuoteAmount to, required bool above}) {
    final old = part(from, above: above);
    final next = part(to, above: above);
    if (above) {
      return body.endsWith(old) ? body.substring(0, body.length - old.length) + next : null;
    }
    return body.startsWith(old) ? next + body.substring(old.length) : null;
  }
}

/// `Report: ` before [subject], cut to the BBS's limit.
String reportSubject(String subject) {
  final s = subject.trim();
  final out = 'Report: ${s.isEmpty ? '(no subject)' : s}';
  return out.length > maxTitleLength ? out.substring(0, maxTitleLength).trimRight() : out;
}

/// `Fwd: ` before [subject], once, cut to the BBS's limit.
String forwardSubject(String subject) {
  var s = subject.trim();
  final fwd = RegExp(r'^(?:fwd?|fw)\s*:\s*', caseSensitive: false);
  while (fwd.hasMatch(s)) {
    s = s.replaceFirst(fwd, '');
  }
  final out = 'Fwd: $s'.trim();
  return out.length > maxTitleLength ? out.substring(0, maxTitleLength).trimRight() : out;
}

/// One address typed in To, with what is wrong with it.
class Recipient {
  Recipient(this.text, this.address, this.problems);

  final String text;
  final MailAddress? address;
  final List<AddressProblem> problems;

  bool get ok => address != null && !problems.any((p) => p.blocking);
}

/// Splits To at commas and spaces and checks each address. The same
/// address twice counts once.
List<Recipient> parseRecipients(String text) {
  final seen = <String>{};
  final out = <Recipient>[];
  for (final part in text.split(RegExp(r'[,;\s]+'))) {
    if (part.isEmpty) continue;
    final parsed = MailAddress.parse(part);
    final key = parsed.address?.toString() ?? part.toUpperCase();
    if (!seen.add(key)) continue;
    out.add(Recipient(part, parsed.address, parsed.problems));
  }
  return out;
}

/// The first thing that stops sending to [text], or null if it can go.
String? recipientsError(String text) {
  final list = parseRecipients(text);
  if (list.isEmpty) return 'Add who it is to, such as G8BPQ or G8BPQ@GB7BPQ.#23.GBR.EURO.';
  for (final r in list) {
    final blocking = r.problems.where((p) => p.blocking);
    if (blocking.isEmpty) continue;
    if (bulletinLookalike(r.text) != null) {
      return '${r.text.toUpperCase()} is a bulletin address. Personal mail goes to a callsign.';
    }
    return blocking.first.message;
  }
  return null;
}

/// The bulletin To was meant to be, when it holds one bulletin address and
/// nothing else, such as ALL@GBR. Null otherwise.
({String category, String? area})? bulletinInstead(String text) {
  final list = parseRecipients(text);
  return list.length == 1 ? bulletinLookalike(list.single.text) : null;
}

/// Warnings that don't stop sending, such as a route with no continent.
List<String> recipientsWarnings(String text) => [
  for (final r in parseRecipients(text))
    if (r.ok)
      for (final p in r.problems)
        if (!p.blocking) '${r.address!.call}: ${p.message}',
];

/// What sending would change in what the user typed, in plain words. Empty
/// when the text goes exactly as typed.
List<String> visibleChanges(String subject, String body, OutgoingText out) {
  final changes = <String>[];
  final plainSubject = toPlainAscii(subject).text;
  final plainBody = toPlainAscii(body).text;
  final typed = _tidy('$subject\n$body');
  final plain = _tidy('$plainSubject\n$plainBody');
  if (typed != plain && out.unsendable.isEmpty) {
    changes.add('Some characters become plain ones, such as curly quotes into straight ones.');
  }
  if (wrapBody(plainBody) != _tidy(plainBody)) {
    changes.add('Long lines are wrapped at $bodyWidth characters, to suit an 80-column screen.');
  }
  return changes;
}

/// Line ends as `\n`, no trailing spaces, no trailing blank lines.
String _tidy(String s) {
  final lines = s.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n').map((l) => l.trimRight()).toList();
  while (lines.isNotEmpty && lines.last.isEmpty) {
    lines.removeLast();
  }
  return lines.join('\n');
}

/// Puts a personal message in the outbox, one copy per recipient, linked to
/// the message it answers if it is a reply. Returns the outgoing id.
Future<int> queuePersonal(
  MailStore store, {
  required int connectionId,
  required List<MailAddress> to,
  required OutgoingText text,
  required DateTime now,
  int? replyTo,
}) => store.transaction(() async {
  final id = await store
      .into(store.outgoing)
      .insert(
        OutgoingCompanion.insert(
          connectionId: connectionId,
          type: 'personal',
          subject: text.subject,
          body: text.body,
          createdAt: now,
          replyTo: Value(replyTo),
        ),
      );
  for (final a in to) {
    await store
        .into(store.outgoingRecipients)
        .insert(OutgoingRecipientsCompanion.insert(outgoingId: id, address: a.toString()));
  }
  return id;
});

/// True while nothing has been tried yet, so it can still be taken back.
bool canCancel(List<OutgoingRecipient> recipients) =>
    recipients.isNotEmpty && recipients.every((r) => r.state == 'queued' || r.state == 'held');

/// Takes an unsent message out of the outbox.
Future<void> cancelOutgoing(MailStore store, int outgoingId) =>
    (store.delete(store.outgoing)..where((o) => o.id.equals(outgoingId))).go();

/// Address book entries matching [typed]: callsign start or name.
List<Contact> suggestContacts(List<Contact> contacts, String typed) {
  final t = typed.trim().toUpperCase();
  if (t.isEmpty || t.contains('@')) return const [];
  return [
    for (final c in contacts)
      if (c.callsign.toUpperCase().startsWith(t) || (c.name?.toUpperCase().contains(t) ?? false)) c,
  ].take(6).toList();
}

/// A contact as an address: with their home BBS when known.
String contactAddress(Contact c) {
  final home = c.homeBbs?.trim() ?? '';
  return home.isEmpty ? c.callsign.toUpperCase() : '${c.callsign.toUpperCase()}@${home.toUpperCase()}';
}

/// What the BBS's status letter says about mail we sent, in plain words, or
/// null when it says nothing useful. [homeBbs] tells a local addressee from
/// one on another BBS.
String? bbsSentState(SentListing l, {String? homeBbs}) {
  final at = l.at?.trim().toUpperCase() ?? '';
  final home = homeBbs?.split('.').first.trim().toUpperCase() ?? '';
  final local = at.isEmpty || at == home;
  if (l.type == 'bulletin') {
    return switch (l.status) {
      r'$' => 'Forwarding',
      'F' => 'Forwarded',
      _ => null,
    };
  }
  return switch (l.status) {
    'N' => local ? 'Not read yet' : 'Waiting to forward',
    'Y' => 'Read',
    'F' => 'Forwarded',
    'D' => 'Delivered',
    _ => null,
  };
}

/// Said once in Sent, quietly.
const forwardedMeaning = 'Forwarded means passed to the next BBS, which may not be over the air.';

/// One recipient's state, in plain words.
String recipientState(OutgoingRecipient r) {
  final note = r.note?.trim();
  return switch (r.state) {
    'queued' => 'Waiting to send',
    'sending' => note == null || note.isEmpty ? 'Sending' : note,
    'sent' => [
      r.bbsNumber == null ? 'Sent' : 'Sent as number ${r.bbsNumber}',
      if (note != null && note.isNotEmpty) note,
    ].join('. '),
    'held' => 'Held: ${note ?? 'waiting for an address'}',
    'failed' => 'Not sent: ${note ?? 'the BBS did not accept it'}',
    _ => r.state,
  };
}
