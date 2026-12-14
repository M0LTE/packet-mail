// The ordering as first written, one local date per message: slow with
// thousands, but plain. The fast one must agree with it.
import 'package:mail_core/mail_core.dart';

import 'order_cases.dart';

List<int> referenceOrder(List<Message> messages) {
  final entries = [for (final m in messages) _Entry(m)];
  final timedByDay = <(int, DateTime), List<_Entry>>{};
  for (final e in entries) {
    if (e.timed) {
      final l = e.when.toLocal();
      timedByDay.putIfAbsent((e.m.connectionId, DateTime(l.year, l.month, l.day)), () => []).add(e);
    }
  }
  for (final e in entries) {
    if (e.timed) continue;
    for (final t in timedByDay[(e.m.connectionId, e.when)] ?? <_Entry>[]) {
      if (t.m.bbsNumber < e.m.bbsNumber && t.when.isAfter(e.when)) e.when = t.when;
    }
  }
  entries.sort((a, b) {
    final w = b.when.compareTo(a.when);
    if (w != 0) return w;
    final n = b.m.bbsNumber.compareTo(a.m.bbsNumber);
    return n != 0 ? n : b.m.id.compareTo(a.m.id);
  });
  return [for (final e in entries) e.m.id];
}

class _Entry {
  _Entry(this.m) : timed = hasTime(m.date) {
    final u = m.date.toUtc();
    when = timed ? u : DateTime(u.year, u.month, u.day);
  }
  final Message m;
  final bool timed;
  late DateTime when;
}

/// Mail on two connections around both clock changes, about half of it with
/// only the listed day, and numbers in no particular order.
List<Message> mixedMail() {
  final out = <Message>[];
  for (final start in [DateTime.utc(2026, 3, 26), DateTime.utc(2026, 10, 21)]) {
    for (var i = 0; i < 600; i++) {
      final when = start.add(Duration(minutes: i * 23 + (i * 7919) % 17));
      final connection = 1 + i ~/ 2 % 2;
      final n = 1000 + out.length * 7919 % 1201;
      out.add(
        i % 2 == 0
            ? dayOnly(out.length + 1, n, DateTime.utc(when.year, when.month, when.day), connection: connection)
            : timed(out.length + 1, n, when, connection: connection),
      );
    }
  }
  return out;
}
