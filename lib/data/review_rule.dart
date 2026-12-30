/// When to ask for a store rating. Only counts and dates, kept on the phone.
class ReviewHistory {
  /// Notes transcribed successfully, and on how many different days.
  final int successes;
  final int successDays;

  /// The day of the latest success, as [_day] writes it.
  final String? lastSuccessDay;

  final DateTime? lastError;
  final DateTime? lastAsked;
  final int timesAsked;

  const ReviewHistory({
    this.successes = 0,
    this.successDays = 0,
    this.lastSuccessDay,
    this.lastError,
    this.lastAsked,
    this.timesAsked = 0,
  });

  static const minSuccesses = 5;
  static const minSuccessDays = 3;

  /// No asking this soon after something went wrong.
  static const afterError = Duration(days: 1);

  static const betweenAsks = Duration(days: 120);
  static const maxAsks = 3;

  bool mayAsk(DateTime now) {
    bool within(DateTime? t, Duration d) => t != null && now.difference(t) < d;
    return successes >= minSuccesses &&
        successDays >= minSuccessDays &&
        timesAsked < maxAsks &&
        !within(lastError, afterError) &&
        !within(lastAsked, betweenAsks);
  }

  ReviewHistory succeeded(DateTime now) {
    final day = _day(now);
    return _copy(
      successes: successes + 1,
      successDays: day == lastSuccessDay ? successDays : successDays + 1,
      lastSuccessDay: day,
    );
  }

  ReviewHistory failed(DateTime now) => _copy(lastError: now);

  ReviewHistory asked(DateTime now) =>
      _copy(lastAsked: now, timesAsked: timesAsked + 1);

  /// The calendar day in the phone's time zone.
  static String _day(DateTime t) => '${t.year}-${t.month}-${t.day}';

  ReviewHistory _copy({
    int? successes,
    int? successDays,
    String? lastSuccessDay,
    DateTime? lastError,
    DateTime? lastAsked,
    int? timesAsked,
  }) =>
      ReviewHistory(
        successes: successes ?? this.successes,
        successDays: successDays ?? this.successDays,
        lastSuccessDay: lastSuccessDay ?? this.lastSuccessDay,
        lastError: lastError ?? this.lastError,
        lastAsked: lastAsked ?? this.lastAsked,
        timesAsked: timesAsked ?? this.timesAsked,
      );

  Map<String, Object?> toJson() => {
        'successes': successes,
        'successDays': successDays,
        'lastSuccessDay': lastSuccessDay,
        'lastError': lastError?.toIso8601String(),
        'lastAsked': lastAsked?.toIso8601String(),
        'timesAsked': timesAsked,
      };

  factory ReviewHistory.fromJson(Map<String, dynamic> j) => ReviewHistory(
        successes: j['successes'] as int? ?? 0,
        successDays: j['successDays'] as int? ?? 0,
        lastSuccessDay: j['lastSuccessDay'] as String?,
        lastError: DateTime.tryParse(j['lastError'] as String? ?? ''),
        lastAsked: DateTime.tryParse(j['lastAsked'] as String? ?? ''),
        timesAsked: j['timesAsked'] as int? ?? 0,
      );
}
