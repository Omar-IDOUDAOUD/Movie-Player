// Tests for the browser's visited-pages history.

import 'package:flutter_test/flutter_test.dart';
import 'package:movie_player/browser_history.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() => SharedPreferences.setMockInitialValues({}));

  test('the newest visit comes first and a repeat moves to the top', () async {
    final history = BrowserHistory();
    await history.record('https://a.example.com', title: 'A');
    await history.record('https://b.example.com', title: 'B');
    await history.record('https://a.example.com', title: 'A again');

    expect(history.entries.map((entry) => entry.url), [
      'https://a.example.com',
      'https://b.example.com',
    ]);
    expect(history.entries.first.title, 'A again');
  });

  test('what was visited is still there next run', () async {
    final history = BrowserHistory();
    await history.record('https://example.com/watch', title: 'Watch');

    final nextRun = BrowserHistory();
    await nextRun.load();

    expect(nextRun.entries, hasLength(1));
    expect(nextRun.entries.first.url, 'https://example.com/watch');
    expect(nextRun.entries.first.title, 'Watch');
    expect(nextRun.entries.first.at, isA<DateTime>());
  });

  test('a title that arrives late corrects the entry', () async {
    final history = BrowserHistory();
    await history.record('https://example.com/');
    expect(history.entries.first.title, isEmpty);

    await history.updateTitle('https://example.com/', 'Example');
    expect(history.entries.first.title, 'Example');

    // Addresses nobody visited stay out of it.
    await history.updateTitle('https://other.example.com/', 'Other');
    expect(history.entries, hasLength(1));
  });

  test('an empty address is not worth remembering', () async {
    final history = BrowserHistory();
    await history.record('');
    expect(history.entries, isEmpty);
  });

  test('clearing forgets everything, in this run and the next', () async {
    final history = BrowserHistory();
    await history.record('https://example.com/');
    await history.clear();

    expect(history.entries, isEmpty);

    final nextRun = BrowserHistory();
    await nextRun.load();
    expect(nextRun.entries, isEmpty);
  });

  test('the history stops growing at a hundred pages', () async {
    final history = BrowserHistory();
    for (var i = 0; i < 120; i++) {
      await history.record('https://example.com/$i');
    }

    expect(history.entries, hasLength(100));
    // The newest is still there; the oldest are the ones that went.
    expect(history.entries.first.url, 'https://example.com/119');
    expect(history.entries.last.url, 'https://example.com/20');
  });
}
