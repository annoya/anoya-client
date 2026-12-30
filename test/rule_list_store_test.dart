import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:anoya/core/clash_plan.dart';
import 'package:anoya/core/norm_config.dart';
import 'package:anoya/core/profiles/profile.dart';
import 'package:anoya/core/rule_list_store.dart';
import 'package:anoya/core/vpn/vpn_core.dart';
import 'package:anoya/state/profiles/provider_rule_lists.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory container;

  const reject = RuleList(
    name: 'reject',
    url: 'https://lists.example/reject.yaml',
    behavior: 'domain',
  );
  const other = RuleList(
    name: 'ads',
    url: 'https://lists.example/ads.txt',
    behavior: 'classical',
    format: 'text',
  );

  final subscription = Profile(
    id: 'sub',
    type: ProfileType.subscription,
    name: 'Subscription',
    locations: [],
    providerRouting: const Routing(mode: 'proxy', rules: [], lists: [reject]),
    plan: const ClashPlan(groups: [], rules: [], lists: [other]),
    subscriptionRules: true,
    providerRuleListsEnabled: true,
  );

  setUp(() {
    container = Directory.systemTemp.createTempSync('vpn-rulelists');
    messenger.setMockMethodCallHandler(
      const MethodChannel('vpn/control'),
      (call) async => call.method == 'shared_dir' ? container.path : null,
    );
    RuleListStore.debugReset();
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(
      const MethodChannel('vpn/control'),
      null,
    );
    container.deleteSync(recursive: true);
  });

  Future<File> place(RuleList list, String content) async {
    final path = (await RuleListStore.pathFor(list))!;
    final f = File(path);
    await f.writeAsString(content);
    return f;
  }

  test(
    'only the current mode contributes to the active list revision',
    () async {
      final own = subscription.copyWith(subscriptionRules: false);
      expect(own.allRuleLists, [reject, other]);
      expect(own.visibleRuleLists, [reject]);
      expect(subscription.visibleRuleLists, [reject, other]);
      final before = await own.activeRuleListRevision();
      final planBefore = await subscription.activeRuleListRevision();
      await place(other, 'example.org');
      expect(await own.activeRuleListRevision(), before);
      expect(await subscription.activeRuleListRevision(), isNot(planBefore));
      await place(reject, 'payload: [example.org]');
      expect(await own.activeRuleListRevision(), isNot(before));
      expect(
        own.copyWith(providerRoutingEnabled: false).activeRuleLists,
        isEmpty,
      );
      expect(
        subscription.copyWith(providerRuleListsEnabled: false).activeRuleLists,
        isEmpty,
      );
    },
  );

  test('missing plan lists sync only after a successful connection', () async {
    final calls = <String>[];
    Future<void> sync(String id) async => calls.add(id);

    await syncMissingPlanLists(
      subscription,
      _ConnectingCore(VpnStatus.disconnected),
      sync,
    );
    expect(calls, isEmpty);
    await syncMissingPlanLists(
      subscription,
      _ConnectingCore(VpnStatus.connected),
      sync,
    );
    expect(calls, ['sub']);
    await place(other, 'example.org');
    await syncMissingPlanLists(
      subscription,
      _ConnectingCore(VpnStatus.connected),
      sync,
    );
    expect(calls, ['sub']);
  });

  test(
    'a list we do not hold is not available, and says nothing more',
    () async {
      final status = await RuleListStore.status(const [reject]);
      expect(status.single.available, isFalse);
      expect(status.single.bytes, 0);
    },
  );

  test('a list on disk is reported with its size', () async {
    await place(reject, 'payload:\n  - "+.ads.example"\n');
    final status = await RuleListStore.status(const [reject]);
    expect(status.single.available, isTrue);
    expect(status.single.bytes, greaterThan(0));
    expect(status.single.updatedAt, isNotNull);
  });

  test(
    'the file lives inside the engine home dir, under its own name',
    () async {
      final a = (await RuleListStore.pathFor(reject))!;
      final b = (await RuleListStore.pathFor(other))!;
      expect(a, startsWith('${container.path}/${RuleListStore.dirName}/'));
      expect(a, endsWith('.yaml'));
      expect(
        b,
        endsWith('.text'),
        reason:
            'bookkeeping only — the engine reads the format from the config',
      );
      expect(a, isNot(b));
    },
  );

  test('the path for a URL does not move between runs', () async {
    expect(
      await RuleListStore.pathFor(reject),
      await RuleListStore.pathFor(reject),
    );
  });

  test('only lists we hold are offered to the renderer', () async {
    await place(reject, 'payload: []\n');
    final paths = await RuleListStore.availablePaths(const [reject, other]);
    expect(paths.keys, ['reject']);
    expect(paths['reject'], await RuleListStore.pathFor(reject));
  });

  test('pruning keeps what is still referenced and drops the rest', () async {
    await place(reject, 'a');
    await place(other, 'b');
    final stray = File(
      '${container.path}/${RuleListStore.dirName}/leftover.yaml.tmp',
    );
    await stray.writeAsString('half a download');

    await RuleListStore.prune(const [reject]);

    expect(await File((await RuleListStore.pathFor(reject))!).exists(), isTrue);
    expect(await File((await RuleListStore.pathFor(other))!).exists(), isFalse);
    expect(
      await stray.exists(),
      isFalse,
      reason: 'nothing points at a half-written file',
    );
  });

  test(
    'the rule revision follows bytes even at a stable path and size',
    () async {
      final file = await place(reject, 'a');
      final paths = await RuleListStore.availablePaths(const [reject]);
      final before = await RuleListStore.revision(paths);
      await file.writeAsString('a');
      expect(await RuleListStore.revision(paths), before);
      await file.writeAsString('b');
      expect(await RuleListStore.revision(paths), isNot(before));
    },
  );

  test('a file already held is not fetched again', () async {
    await place(reject, 'payload: []\n');
    final before = await File((await RuleListStore.pathFor(reject))!).stat();
    final status = await RuleListStore.sync(const [reject]);
    expect(status.single.available, isTrue);
    expect(
      (await File((await RuleListStore.pathFor(reject))!).stat()).modified,
      before.modified,
    );
  });

  test('a list the app cannot validate is never fetched', () async {
    const insecure = RuleList(
      name: 'x',
      url: 'http://lists.example/l.yaml',
      behavior: 'domain',
    );
    expect(insecure.isValid, isFalse);
    final status = await RuleListStore.sync(const [insecure]);
    expect(status.single.available, isFalse);
  });
}

class _ConnectingCore extends VpnCore {
  _ConnectingCore(this.outcome);
  final VpnStatus outcome;

  @override
  VpnStatus get status => VpnStatus.connecting;

  @override
  Stream<VpnStatus> statusStream() => Stream.value(outcome);

  @override
  Future<void> load(NormConfig config) async {}

  @override
  Future<void> connect(String locationId) async {}

  @override
  Future<void> disconnect() async {}
}
