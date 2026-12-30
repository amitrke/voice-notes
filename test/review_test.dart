import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:voice_notes/data/app_state.dart';
import 'package:voice_notes/data/notes_db.dart';
import 'package:voice_notes/data/review_rule.dart';
import 'package:voice_notes/data/settings_store.dart';
import 'package:voice_notes/providers/ai_provider.dart';

class _Provider implements AiProvider {
  bool fail = false;

  @override
  ProviderId get id => ProviderId.gemini;
  @override
  RecordingFormat get recordingFormat => RecordingFormat.m4a;

  @override
  Future<Transcription> transcribe(File audio,
      {required bool translate,
      List<String> vocabulary = const [],
      bool speakers = false}) async {
    if (fail) throw ProviderException('No credit left.');
    return const Transcription(text: 'hello there', languageCode: 'en');
  }

  @override
  Future<NoteSummary> summarize(String text,
          {List<String> tags = const []}) async =>
      NoteSummary('Title', 'Summary');

  @override
  Future<String> completeJson(String prompt) async => '{}';
}

class _Settings extends SettingsStore {
  final AiProvider provider;
  _Settings(this.provider);

  @override
  AiProvider? build(ProviderId id) => provider;
}

/// A history that is due for a prompt on [now].
ReviewHistory _due(DateTime now) {
  var h = const ReviewHistory();
  for (var i = 0; i < ReviewHistory.minSuccesses; i++) {
    h = h.succeeded(now.subtract(Duration(days: i)));
  }
  return h;
}

void main() {
  final now = DateTime(2026, 3, 10, 12);

  group('rule', () {
    test('needs enough successful notes', () {
      var h = const ReviewHistory();
      for (var i = 0; i < 4; i++) {
        h = h.succeeded(DateTime(2026, 3, i + 1));
      }
      expect(h.mayAsk(now), isFalse);
      expect(h.succeeded(DateTime(2026, 3, 5)).mayAsk(now), isTrue);
    });

    test('needs them on different days', () {
      var h = const ReviewHistory();
      for (var i = 0; i < 20; i++) {
        h = h.succeeded(DateTime(2026, 3, 1 + i % 2, i));
      }
      expect(h.successDays, greaterThanOrEqualTo(2));
      var sameDay = const ReviewHistory();
      for (var i = 0; i < 20; i++) {
        sameDay = sameDay.succeeded(DateTime(2026, 3, 1, i));
      }
      expect(sameDay.successDays, 1);
      expect(sameDay.mayAsk(now), isFalse);
      var twoDays = sameDay.succeeded(DateTime(2026, 3, 2));
      expect(twoDays.mayAsk(now), isFalse);
      expect(twoDays.succeeded(DateTime(2026, 3, 3)).mayAsk(now), isTrue);
    });

    test('stays quiet for a day after an error', () {
      final h = _due(now).failed(now);
      expect(h.mayAsk(now.add(const Duration(hours: 23))), isFalse);
      expect(h.mayAsk(now.add(const Duration(hours: 25))), isTrue);
    });

    test('waits months between asks', () {
      final h = _due(now).asked(now);
      expect(h.mayAsk(now.add(const Duration(days: 119))), isFalse);
      expect(h.mayAsk(now.add(const Duration(days: 121))), isTrue);
    });

    test('gives up after a few asks', () {
      var h = _due(now);
      for (var i = 0; i < ReviewHistory.maxAsks; i++) {
        h = h.asked(now);
      }
      expect(h.mayAsk(now.add(const Duration(days: 2000))), isFalse);
    });

    test('survives being stored', () {
      final h = _due(now).failed(now).asked(now);
      expect(ReviewHistory.fromJson(h.toJson()).toJson(), h.toJson());
    });
  });

  group('in the app', () {
    late Directory tmp;
    late NotesDb db;
    late _Provider provider;
    late _Settings settings;
    late AppState state;
    var asks = 0;
    var available = true;

    setUp(() async {
      sqfliteFfiInit();
      tmp = await Directory.systemTemp.createTemp('review');
      db = await NotesDb.open(
          path: p.join(tmp.path, 'r.db'), factory: databaseFactoryFfi);
      provider = _Provider();
      settings = _Settings(provider);
      asks = 0;
      available = true;
      state = AppState(settings, db, requestReview: () async {
        asks++;
        return available;
      });
    });
    tearDown(() async {
      await db.close();
      await tmp.delete(recursive: true);
    });

    Future<int> record() async {
      final f = File(p.join(tmp.path, 'a.m4a'));
      await f.writeAsBytes([0, 1, 2]);
      final note = await state.addAudio(f.path);
      await state.settled();
      return note.id!;
    }

    test('counts a note once, however many parts it has', () async {
      final id = await record();
      await state.addSegment(id, p.join(tmp.path, 'a.m4a'));
      await state.settled();
      expect(settings.reviews.successes, 1);
    });

    test('remembers a failed transcription', () async {
      provider.fail = true;
      await record();
      expect(settings.reviews.successes, 0);
      expect(settings.reviews.lastError, isNotNull);
    });

    test('asks once when due', () async {
      final id = await record();
      settings.reviews = _due(DateTime.now());
      await state.maybeAskForReview(id);
      await state.maybeAskForReview(id);
      expect(asks, 1);
      expect(settings.reviews.timesAsked, 1);
    });

    test('does not count an ask the store could not show', () async {
      final id = await record();
      settings.reviews = _due(DateTime.now());
      available = false;
      await state.maybeAskForReview(id);
      expect(settings.reviews.timesAsked, 0);
    });

    test('does not ask during a recording', () async {
      final id = await record();
      settings.reviews = _due(DateTime.now());
      state.beginLive(id);
      await state.maybeAskForReview(id);
      expect(asks, 0);
    });

    test('does not ask over a failed note', () async {
      provider.fail = true;
      final id = await record();
      settings.reviews = _due(DateTime.now());
      await state.maybeAskForReview(id);
      expect(asks, 0);
    });

    test('keeps the history across launches', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final first = SettingsStore();
      await first.load();
      await first.setReviews(_due(now));
      final next = SettingsStore();
      await next.load();
      expect(next.reviews.toJson(), _due(now).toJson());
    });
  });
}
