# Riverpod migration plan

**Goal:** make Riverpod the app's primary and default state management
engine, and give state that must not be dropped when a view closes —
first and foremost the webview/browser tab — a life outside the widget
tree, so switching tabs (or closing a view) never loses it.

**Inspiration:** the ADIL app (`AppMobile/adil`) — `ProviderScope` at the
root, `Notifier`/`AsyncNotifier` for persistent state, `StateProvider`
for simple values, `ConsumerStatefulWidget` in views, `AsyncNotifier` +
SharedPreferences for history.

## Locked decisions

1. **The browser survives tab switches mounted and hidden.** Riverpod
   owns the browser *model* (tabs, urls, titles, nav flags, active tab,
   ad-block, history); the `WebPageTab` subtree stays in the tree but
   offstage while another tab shows — live pages (scroll, JS, playing
   video) are never torn down. The other four tabs keep the plain
   switch: only the active one is built.
   *Honest caveat:* Riverpod alone cannot keep a platform view alive —
   a WebView only survives while its widget is mounted. Hence the
   two-layer design: provider owns the state, the widget stays mounted.
2. **Manual providers, no codegen.** `Notifier` / `AsyncNotifier` /
   `StateProvider` written by hand (ADIL style). No build_runner, no
   `.g.dart`.
3. **Engines untouched.** `DownloadManager`, player/gesture logic,
   share/link parsing stay as they are — providers only adapt them for
   observation.

## State inventory → target providers

| Current (lives in view State) | Goes to | Pattern |
|---|---|---|
| `_MoviePlayerState._themeMode` (+prefs) | `themeModeProvider` | `Notifier<ThemeMode>`, persists like ADIL's |
| `_HomePageState._tabIndex` | `homeTabProvider` | `StateProvider<int>` (from `flutter_riverpod/legacy.dart`) |
| `WebPageTabState._tabs/_activeId/_nextTabId/_adBlockOn` | `browserProvider` | `Notifier<BrowserState>` — **the core** |
| `BrowserHistory` (persistence class) | `browserHistoryProvider` | `AsyncNotifier` (ADIL searchHistory pattern) |
| `DownloadManager.updates` + manual subscription in DownloadsTab | `downloadsProvider` | `StreamProvider` seeded with `entries` |
| `FolderTab._savedFolders` (+`folder_repo` funcs) | `savedFoldersProvider` | `AsyncNotifier` over existing repo funcs |
| `HistoryTab._history` future | `watchHistoryProvider` | `AsyncNotifier`; player records through it |
| `NetworkTab` text fields *(optional)* | `networkFormProvider` | `StateProvider` — typed url survives a switch |

Stays imperative (not state): shared-link channel, `_prepareDownloads`
bootstrap, the `DownloadManager` engine, all player/gesture logic.

## Phases

Each phase ends green: `dart format lib test` → `flutter analyze
--no-pub` → `flutter test` → `flutter build apk --debug`.

### Phase 0 — scaffolding  ✓ done
- [x] Add `flutter_riverpod` (resolved to 3.5.0)
- [x] `ProviderScope` above the app in `lib/main.dart`
- [x] Test helper `pumpApp(tester, {overrides})` wrapping
      `ProviderScope`; migrate the 17 `pumpWidget(const MoviePlayer())`
      sites in `test/widget_test.dart`
      (3 other sites pump `SelectedFolderVideosPage` directly — untouched)
- [x] `riverpod_lint` + analyzer plugin in `analysis_options.yaml`
      (resolved to 3.0.0-dev.4; `flutter analyze` stays clean —
      note: analyze went ~28s → ~54s with the plugin)
- [x] Verified: format 0 changed → analyze no issues → **94/94 tests**
      → APK built
- *v3 gotcha:* the `Override` type lives in `flutter_riverpod/misc.dart`,
  not the main library — the test file imports it with `show Override`.

### Phase 1 — app-level state  ✓ done
- [x] `lib/state/app_providers.dart`: `themeModeProvider`
      (`Notifier<ThemeMode>` persisting to SharedPreferences),
      `homeTabProvider` (`StateProvider<int>`)
- [x] `MoviePlayer` → `ConsumerStatefulWidget`; `HomePage` →
      `ConsumerStatefulWidget`; drop the `onToggleTheme` callback param
      (tests only assert the `'Toggle theme'` tooltip — untouched)
- [x] Verified: format 1 file → analyze no issues → **94/94 tests**
      → APK built
- *Notes:* theme starts on `ThemeMode.system` and applies the stored
  mode when prefs arrive (first frame never blocks on prefs; prefs
  are best-effort — null on platforms without the plugin). A toggle
  during the initial read wins over the stored value. The back-button
  ladder and the `GlobalKey<WebPageTabState>` routing are unchanged.

### Phase 2 — the browser (core, ~60% of the work)  ✓ done
- [x] New `lib/state/browser_provider.dart`:
      - `BrowserTab` (port of `_BrowserTab`: id, url, title,
        progress, canGoBack, canGoForward, controller, videos,
        offerUrl) — immutable, replaced through `copyWith`
      - `BrowserState` (tabs, activeId, nextTabId, adBlockOn, `live`)
      - `BrowserNotifier` (`Notifier<BrowserState>`; every mutation
        goes through it, so "never an empty tab list / ids never
        reused / history recorded on load-stop" lives in one place)
      - `browserHistoryProvider` (`Notifier<List<BrowserHistoryEntry>>`
        over `BrowserHistory`; explicit `load()` from the browser's
        `initState`, so the sheet opens on the saved list)
- [x] `WebPageTab` → `ConsumerStatefulWidget`: model state moved to
      the notifiers; the widget keeps only view-bound things (address
      controller/focus, `_hideNextToasts`, the user scripts, event
      wiring that writes into the notifiers). All tab reads go through
      `_tabs` / `_activeTab` / `_adBlockOn` getters over `ref.read`.
- [x] `home_page.dart` body → `Stack`: four tabs plain-switch as
      before, plus `WebPageTab` behind an `Offstage` + `IgnorePointer`
      layer that mounts on the first visit to its tab
      (`browserProvider.markLive()`, driven by a `ref.listen` on
      `homeTabProvider`) and never unmounts — so `_webKey` /
      `goBack()` keep working unchanged
- [x] Test `switching landing tabs away and back leaves the browser
      alone`: 2 tabs + typed address + per-tab offer → Downloads →
      back, asserting the hidden browser is still in the tree with
      `skipOffstage: false` and everything is as it was left
- [x] **On-device check:** a hidden webview keeps its page and does not
      detach its surface. Fallback if it misbehaves: keep it built with
      `IgnorePointer` + `Opacity(0)` — *checked on device: works as is,
      no fallback needed.*
- *Notes:* verified format → analyze → **95/95 tests** → APK built.
  `browserHistoryProvider` is a plain `Notifier` with an explicit
  `load()` rather than an `AsyncNotifier`: the sheet needs a
  synchronous list, and the load is kicked off once when the browser
  first opens. The widget also `ref.watch`es it in `build` so a load
  landing after the first frame rebuilds the tab.

### Phase 3 — downloads  ✓ done
- [x] `downloadsProvider` = `StreamProvider` over
      `DownloadManager.instance.updates`, seeded from `entries`
      (`lib/state/downloads_provider.dart`)
- [x] DownloadsTab swaps its `StreamBuilder` for `ref.watch` →
      `ConsumerStatefulWidget`
- *Notes:* verified format → analyze → **95/95 tests** → APK built.
  The seed is `yield entries; yield* updates;` inside the provider's
  `async*`, so the state becomes `AsyncData` after one microtask
  instead of waiting for the first progress tick. The tab still falls
  back to `DownloadManager.instance.entries` for that very first
  frame — the exact job `initialData` did for the `StreamBuilder` —
  so the two tests that pump the Downloads tab once keep passing with
  no flicker. The per-row details set (`_open`) stays widget-local:
  it is view state, not data.

### Phase 4 — folders & history  ✓ done
- [x] `savedFoldersProvider` (`AsyncNotifier` over `folder_repo`'s
      `loadSavedFolders`/`rememberFolder`/`forgetFolder`) —
      `lib/state/saved_folders_provider.dart`
- [x] `watchHistoryProvider` (`AsyncNotifier` over `WatchHistory`);
      `PlayerPage` records through it instead of the static call —
      `lib/state/watch_history_provider.dart`
- [x] `FolderTab` and `HistoryTab` are `ConsumerStatefulWidget`s that
      watch their list instead of loading it in `initState`
- *Notes:* verified format → analyze → **97/97 tests** (2 new) → APK
  built. Three things worth remembering:
  1. **`ref` is unusable in `dispose()`** — Riverpod's own
     `_assertNotDisposed` throws a `StateError` as soon as the element
     is deactivated, which happens before `State.dispose()` runs. The
     player therefore grabs `watchHistoryProvider.notifier` in
     `initState` into a field and records through that, so the
     last-position write on close still works. (Riverpod's error text
     says exactly this: save the provider state in a field.)
  2. **The History tab no longer reloads itself after the player
     route pops** — the player's write updates the provider, so the
     new position appears the moment the write lands rather than when
     the route comes back.
  3. **Three tests pump a bare page** (`SelectedFolderVideosPage`,
     which pushes `PlayerPage`); they now go through the new
     `pumpPage` helper so the player runs inside a `ProviderScope`
     like it does in the app.

### Phase 5 (optional) — network form state  ✓ done
- [x] `networkUrlProvider` + `networkTitleProvider`
      (`StateProvider<String>` each, next to the other app-wide values
      in `lib/state/app_providers.dart`) so a typed url isn't wiped by
      switching tabs — `NetworkTab` is now a
      `ConsumerStatefulWidget` that seeds its two controllers from
      them in `initState` and writes back on every keystroke. The
      prefilled address moved into `defaultNetworkUrl` with them.
- *Notes:* verified format → analyze → **101/101 tests** (4 new) →
  APK built. **Every phase of this plan is now done.**

### Added with Phase 5 — a "New Download" section on the Downloads tab
- [x] `_NewDownload` (in `downloads_tab.dart`): a url field plus a
      Download button above the list, so a file can be started by
      hand instead of only from the browser or the Network tab. It
      runs the same route both of those use — `inspect` → quality
      sheet when the manifest offers variants → `start` (resuming an
      entry that is already queued and paused).
- [x] The field is filled from the **system clipboard** when the tab
      opens: `Clipboard.getData` → `parseSharedLink`, so only
      something that parses as a link is taken (text that is not an
      address would only produce an error), and only while the field
      is still empty, so a slow clipboard read cannot overwrite an
      address typed in the meantime. No clipboard access simply
      leaves the field empty.
- [x] While the address is being probed the button disables itself
      with a small spinner; an address that is not a url shows
      `Enter a valid video url` and queues nothing; a probe that
      fails outright gets a `Could not start that download` snackbar.
- *Tests:* `the new download field starts with the clipboard link`
  (the `flutter/platform` channel is mocked for `Clipboard.getData`),
  `the new download field starts a download from its address`,
  `an address that is not a url is refused, not downloaded`, and
  `a typed url is still there when the network tab comes back`.

## Risks

1. **`Offstage` + Android platform views** — the one thing widget tests
   can't prove. **Checked on device: works**, the hidden webview keeps
   its page and its surface; the `Opacity(0)` fallback was not needed.
2. **Memory** — N hidden live webviews cost RAM; that's the price of
   "never removed from memory". The chip-strip ✕ still frees a page for
   good; sanity-check with ~4 tabs open on device.
3. **Riverpod v3 API** — `StateProvider` lives in
   `flutter_riverpod/legacy.dart`; `Notifier`/`AsyncNotifier` are the
   current API. No codegen.
4. **Test churn** — Phase 0 touches every `pumpWidget` site once;
   afterward each phase is additive. Finders skip offstage nodes by
   default, so landing-page assertions (`TextField` findsNothing, no
   `New tab`/`Back` chrome) keep passing with the hidden browser.

## Verification (every phase)

```
dart format lib test
flutter analyze --no-pub
flutter test
flutter build apk --debug
```
