/// Putting messages in order, newest first.
library;

import 'package:mail_core/mail_core.dart' show Message;

import 'message_format.dart';

/// [items] newest first, by the best known moment of each.
///
/// A BBS listing may give only the day, stored as midnight UTC until reading
/// the message fills in its time (see [hasTime]). A BBS numbers messages as
/// they arrive, so one with only a day goes just above the newest timed
/// message that day from the same connection with a lower number, or at the
/// start of its day if there is none. Ties go to the higher number, then the
/// higher [id].
List<T> newestFirst<T>(
  Iterable<T> items, {
  required DateTime Function(T) date,
  required int Function(T) id,
  int? Function(T)? connection,
  int? Function(T)? number,
}) {
  // Instants as milliseconds, and each day's start worked out once, as a
  // mailbox can hold thousands of messages over a few hundred days.
  final midnights = _Midnights();
  final entries = [
    for (final item in items) _Entry(item, date(item), connection?.call(item), number?.call(item), midnights),
  ];
  // The timed messages of each connection that has untimed ones, oldest first.
  final timedOf = <int, List<_Entry<T>>>{
    for (final e in entries)
      if (!e.timed && e.connection != null && e.number != null) e.connection!: [],
  };
  for (final e in entries) {
    if (e.timed && e.number != null) timedOf[e.connection]?.add(e);
  }
  for (final l in timedOf.values) {
    l.sort((a, b) => a.when.compareTo(b.when));
  }
  // Each connection's timed messages on each day, by number.
  final days = <(int, int), _LatestByNumber>{};
  for (final e in entries) {
    if (e.timed || e.connection == null || e.number == null) continue;
    final day = days.putIfAbsent((e.connection!, e.utcDay), () {
      final timed = timedOf[e.connection!]!;
      final start = _firstFrom(timed, e.when), end = _firstFrom(timed, midnights.startOf(e.utcDay + 1));
      return _LatestByNumber(timed.sublist(start, end));
    });
    final latest = day.before(e.number!);
    if (latest != null && latest > e.when) e.when = latest;
  }
  int compare(_Entry<T> a, _Entry<T> b) {
    final w = b.when.compareTo(a.when);
    if (w != 0) return w;
    final n = (b.number ?? -1).compareTo(a.number ?? -1);
    return n != 0 ? n : id(b.item).compareTo(id(a.item));
  }

  return [for (final e in entries..sort(compare)) e.item];
}

/// [newestFirst] for stored messages.
List<Message> newestMessagesFirst(Iterable<Message> messages) => newestFirst(
  messages,
  date: (m) => m.date,
  id: (m) => m.id,
  connection: (m) => m.connectionId,
  number: (m) => m.bbsNumber,
);

/// The index of the first in [timed] (oldest first) at or after [ms].
int _firstFrom(List<_Entry<Object?>> timed, int ms) {
  var lo = 0, hi = timed.length;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (timed[mid].when < ms) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

class _Entry<T> {
  _Entry(this.item, DateTime stored, this.connection, this.number, _Midnights midnights)
    : timed = hasTime(stored),
      utcDay = stored.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay {
    // A day alone is the BBS's day; it starts at the phone's midnight.
    when = timed ? stored.millisecondsSinceEpoch : midnights.startOf(utcDay);
  }
  final T item;
  final bool timed;

  /// Days since the epoch of the stored date, in UTC.
  final int utcDay;
  final int? connection;
  final int? number;

  /// Milliseconds since the epoch.
  late int when;
}

/// Timed messages in number order, to find the latest time among those
/// numbered below some number.
class _LatestByNumber {
  _LatestByNumber(List<_Entry<Object?>> timed) {
    timed.sort((a, b) => a.number!.compareTo(b.number!));
    numbers = [for (final t in timed) t.number!];
    var latest = 0;
    upTo = [for (final t in timed) latest = t.when > latest ? t.when : latest];
  }

  late final List<int> numbers;

  /// The latest time among the first i + 1.
  late final List<int> upTo;

  /// The latest time among those numbered below [number], or null if none are.
  int? before(int number) {
    var lo = 0, hi = numbers.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (numbers[mid] < number) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo == 0 ? null : upTo[lo - 1];
  }
}

/// Local midnights, remembered: building a local date is slow next to the
/// rest of the ordering.
class _Midnights {
  final _byUtcDay = <int, int>{};

  /// The phone's midnight at the start of the date [utcDay] days after the epoch.
  int startOf(int utcDay) => _byUtcDay.putIfAbsent(utcDay, () {
    final u = DateTime.fromMillisecondsSinceEpoch(utcDay * Duration.millisecondsPerDay, isUtc: true);
    return DateTime(u.year, u.month, u.day).millisecondsSinceEpoch;
  });
}
