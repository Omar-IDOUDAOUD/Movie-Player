import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
// In riverpod v3 StateProvider lives in the legacy library; it is
// still the right tool for a plain value like "which tab is showing".
import 'package:flutter_riverpod/legacy.dart' show StateProvider;
import 'package:shared_preferences/shared_preferences.dart';

/// Which of the five tabs the landing page shows:
/// 0 Folder, 1 Network, 2 Web page, 3 Downloads, 4 History.
///
/// The index lives outside the page, so a rebuild never resets it and
/// anything in the app can move to a tab — the system back button
/// lands on Folder through it.
final homeTabProvider = StateProvider<int>((ref) => 0);

/// The address the Network tab's url field starts with: the stream
/// the app is normally pointed at.
const defaultNetworkUrl =
    'https://vroba-store4-ikj.cdnz.quest/hls2/02/00107/afc36qbhk8yg_,l,n,.urlset/'
    'master.m3u8?t=CDv57UXPDWeLn5X4ewZZ-fLm8vP-Hsj6AEHjfWwA5YI&s=1795439800'
    '&e=43200&v=207120&i=0.3&sp=0';

/// What the Network tab's url field holds.
///
/// The tab is torn down and rebuilt every time it is shown, so a
/// typed address would otherwise be gone the moment the user looks
/// at another tab. The field reads this on the way in and writes it
/// on every keystroke.
final networkUrlProvider = StateProvider<String>((ref) => defaultNetworkUrl);

/// What the Network tab's optional title field holds, for the same
/// reason as [networkUrlProvider].
final networkTitleProvider = StateProvider<String>((ref) => '');

/// The theme the app shows: starts at [ThemeMode.system] and switches
/// to what the last run saved as soon as that has been read.
final themeModeProvider =
    NotifierProvider<ThemeModeNotifier, ThemeMode>(ThemeModeNotifier.new);

class ThemeModeNotifier extends Notifier<ThemeMode> {
  static const _key = 'theme_mode';

  /// Set as soon as the user has chosen, so a slow read of the saved
  /// mode cannot undo a toggle made while it was in flight.
  var _touched = false;

  @override
  ThemeMode build() {
    _restore();
    return ThemeMode.system;
  }

  /// The cycle the landing page has always used: system and light
  /// both go dark, dark goes back to light.
  Future<void> toggle() async {
    _touched = true;
    state = switch (state) {
      ThemeMode.system || ThemeMode.light => ThemeMode.dark,
      ThemeMode.dark => ThemeMode.light,
    };
    final prefs = await _prefs();
    await prefs?.setString(_key, state.name);
  }

  /// Applies what the last run saved, without holding up the first
  /// frame — the app starts on system and follows prefs when they
  /// arrive.
  Future<void> _restore() async {
    final prefs = await _prefs();
    if (prefs == null) return;
    final mode = switch (prefs.getString(_key)) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    if (_touched || mode == state) return;
    state = mode;
  }

  /// The prefs store, or null where there is none (widget tests,
  /// desktop): the theme then simply does not persist.
  Future<SharedPreferences?> _prefs() async {
    try {
      return await SharedPreferences.getInstance();
    } catch (_) {
      return null;
    }
  }
}
