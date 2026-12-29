import 'dart:async';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:anoya/core/ds.dart';
import 'package:anoya/core/parsers/subscription.dart';
import 'package:anoya/core/platform_support.dart';
import 'package:anoya/core/theme.dart';
import 'package:anoya/features/qr_scan_screen.dart';
import 'package:anoya/features/start_screen.dart';
import 'package:anoya/l10n/l10n.dart';

void main() {
  Future<void> pump(WidgetTester tester, {String? link}) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: buildAppTheme(Brightness.light),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: StartScreen(link: link),
        ),
      ),
    );
    await tester.pump();
  }

  Finder chip(String text) => find.textContaining(text);

  testWidgets('an import link fills the field and waits for Continue', (
    tester,
  ) async {
    await pump(tester, link: 'https://panel.example/api/sub/abc123');
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'https://panel.example/api/sub/abc123',
    );
    expect(chip('panel.example'), findsWidgets);
  });

  testWidgets('a recognised link is confirmed immediately', (tester) async {
    await pump(tester);
    await tester.enterText(
      find.byType(TextField),
      'vless://uuid@1.2.3.4:443?type=tcp#Tokyo',
    );
    await tester.pump();
    expect(chip('server · Tokyo'), findsOneWidget);
    expect(chip('Can’t use this'), findsNothing);
  });

  final large = List.generate(
    300,
    (i) => 'vless://uuid@node.example:443#Server$i',
  ).join('\n');

  test(
    'large imports run off the UI isolate and short links stay local',
    () async {
      final current = Isolate.current.controlPort;
      expect(
        await parseImportInput('https://panel.example', _parserPort),
        current,
      );
      expect(await parseImportInput(large, _parserPort), isNot(current));
    },
  );

  test('large previews use the active language, including refusals', () async {
    final original = L10n.current;
    addTearDown(() => L10n.current = original);
    L10n.current = lookupAppLocalizations(const Locale('ru'));
    final result = await previewInput(large);
    expect(result.detected?.kind, InputKind.subscriptionText);
    expect(
      result.detected?.label,
      L10n.current.importDetectedSubscriptionText(300),
    );
    expect(result.refusal, isNull);
    final bad = 'snell://'.padRight(5000, 'a');
    expect(await QrScanScreen.refuseUnlessConnection(bad), whyUnusable(bad));
  });

  testWidgets('a large preview cannot replace a newer link', (tester) async {
    await pump(tester);
    final field = tester.widget<TextField>(find.byType(TextField));
    final changed = field.onChanged! as Future<void> Function(String);
    await tester.runAsync(() async {
      field.controller!.text = large;
      final first = changed(large);
      const next = 'vless://uuid@node.example:443#Tokyo';
      field.controller!.text = next;
      await changed(next);
      await first;
    });
    await tester.pump();
    expect(chip('server · Tokyo'), findsOneWidget);
    expect(chip('300 servers'), findsNothing);
  });

  testWidgets('returning to the same text ignores the old paste verdict', (
    tester,
  ) async {
    await pump(tester);
    final field = tester.widget<TextField>(find.byType(TextField));
    final changed =
        field.onChanged! as Future<void> Function(String, {bool complete});
    const text = 'snell://a:b@h.example:443';
    field.controller!.text = text;
    final first = changed(text, complete: true);
    field.controller!.clear();
    final cleared = changed('');
    field.controller!.text = text;
    await changed(text);
    await cleared;
    await first;
    await tester.pump();
    expect(chip('Can’t use this'), findsNothing);
    await tester.pump(const Duration(milliseconds: 700));
    expect(chip('Can’t use this'), findsOneWidget);
  });

  testWidgets('a refusal waits for the typing to stop, then says why', (
    tester,
  ) async {
    await pump(tester);
    await tester.enterText(find.byType(TextField), 'snell://a:b@h.example:443');
    await tester.pump();
    expect(
      chip('Can’t use this'),
      findsNothing,
      reason: 'half a paste is not a verdict yet',
    );

    await tester.pump(const Duration(milliseconds: 700));
    expect(chip('Can’t use this · snell:// isn’t supported'), findsOneWidget);
    expect(
      tester
          .widget<DsButton>(find.widgetWithText(DsButton, 'Continue'))
          .onPressed,
      isNull,
    );
  });

  testWidgets(
    'more typing restarts the wait; a recognised link clears the verdict',
    (tester) async {
      await pump(tester);
      await tester.enterText(find.byType(TextField), 'vless://asd');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(find.byType(TextField), 'vless://asdasd');
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        chip('Can’t use this'),
        findsNothing,
        reason: 'the clock restarts on every change',
      );

      await tester.pump(const Duration(milliseconds: 400));
      expect(chip('vless:// link can’t be read'), findsOneWidget);

      await tester.enterText(
        find.byType(TextField),
        'vless://uuid@1.2.3.4:443?type=tcp#Tokyo',
      );
      await tester.pump();
      expect(chip('Can’t use this'), findsNothing);
      expect(chip('server · Tokyo'), findsOneWidget);
    },
  );

  group('the paste button', () {
    void clipboard(WidgetTester tester, String? text) {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => call.method == 'Clipboard.getData'
            ? (text == null ? null : {'text': text})
            : null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
    }

    Finder button() => find.byTooltip('Paste');

    testWidgets('late clipboard data does not replace newer typing', (
      tester,
    ) async {
      final result = Completer<Map<String, String>>();
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') return result.future;
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await pump(tester);
      await tester.tap(button());
      const link = 'vless://uuid@node.example:443#Tokyo';
      await tester.enterText(find.byType(TextField), link);
      result.complete({'text': 'https://old.example/sub'});
      await tester.pump();
      expect(chip('server · Tokyo'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        link,
      );
    });

    testWidgets('replaces what was typed and recognises it at once', (
      tester,
    ) async {
      clipboard(tester, '  vless://uuid@1.2.3.4:443?type=tcp#Tokyo\n');
      await pump(tester);
      await tester.enterText(find.byType(TextField), 'half-typed');

      await tester.tap(button());
      await tester.pump();

      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'vless://uuid@1.2.3.4:443?type=tcp#Tokyo',
        reason: 'one link per field; glued to the old text it would not work',
      );
      expect(chip('server · Tokyo'), findsOneWidget);
    });

    testWidgets('a pasted refusal is said without the typing pause', (
      tester,
    ) async {
      clipboard(tester, 'snell://a:b@h.example:443');
      await pump(tester);

      await tester.tap(button());
      await tester.pump();

      expect(
        chip('Can’t use this · snell:// isn’t supported'),
        findsOneWidget,
        reason: 'a paste arrives whole; there is nothing left to wait for',
      );
    });

    testWidgets('an empty clipboard says so and leaves the field', (
      tester,
    ) async {
      clipboard(tester, null);
      await pump(tester);
      await tester.enterText(find.byType(TextField), 'kept');

      await tester.tap(button());
      await tester.pump();

      expect(find.text('Clipboard is empty'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'kept',
      );
    });
  });

  group('receiving from a phone', () {
    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      isTv = false;
    });

    testWidgets('on a TV it replaces the camera and the file, and has focus', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      isTv = true;
      await pump(tester);
      expect(find.text('Scan a QR code'), findsNothing);
      expect(find.text('Open a config file…'), findsNothing);
      final focused = FocusManager.instance.primaryFocus!.context!;
      expect(
        find.descendant(
          of: find.byElementPredicate((e) => e == focused),
          matching: find.text('Receive from a phone'),
        ),
        findsOneWidget,
        reason: 'OK on the remote opens it; the field would raise a keyboard',
      );
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('is offered on phones and computers too', (tester) async {
      for (final platform in [TargetPlatform.android, TargetPlatform.macOS]) {
        debugDefaultTargetPlatformOverride = platform;
        await pump(tester);
        expect(find.text('Receive from a phone'), findsOneWidget);
      }
      debugDefaultTargetPlatformOverride = null;
    });
  });

  group('scanning a QR code', () {
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    testWidgets('is offered on a phone', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await pump(tester);
      expect(find.text('Scan a QR code'), findsOneWidget);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('is not offered on a desktop', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      await pump(tester);
      expect(
        find.text('Scan a QR code'),
        findsNothing,
        reason: 'a laptop camera against a QR in the next window is a chore',
      );
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('without a camera, a screenshot is still a way in', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(Brightness.light),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const QrScanScreen(),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();

      expect(find.text('No access to the camera'), findsOneWidget);
      expect(find.text('Choose from photos'), findsOneWidget);
      expect(find.byTooltip('Flashlight'), findsNothing);
    });
  });

  testWidgets('clearing the field says nothing', (tester) async {
    await pump(tester);
    await tester.enterText(find.byType(TextField), 'nonsense');
    await tester.pump(const Duration(milliseconds: 700));
    expect(chip('Can’t use this'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '');
    await tester.pump(const Duration(milliseconds: 700));
    expect(chip('Can’t use this'), findsNothing);
  });
}

SendPort _parserPort(String _) => Isolate.current.controlPort;
