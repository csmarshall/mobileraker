/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/machine.dart';
import 'package:common/service/oidc/oidc_credential_store.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/service/oidc/oidc_login_service.dart';
import 'package:common/service/oidc/protected_resource_discovery.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:mobileraker/ui/screens/printers/add/printers_add_controller.dart';
import 'package:mobileraker/ui/screens/printers/add/printers_add_oidc_controller.dart';

final _typed = Uri.parse('https://printer.example.com/');
Uri _typedUri = _typed;

class _FakeAdd extends PrinterAddViewController {
  @override
  PrinterAddState build() => PrinterAddState(machineToAdd: Machine(uuid: 'uuid-1', name: 'p', httpUri: _typedUri), step: 2);

  void setStep(int step) => state = state.copyWith(step: step);

  void markAdded() => state = state.copyWith(addedMachine: true);
}

class _FakeDiscovery extends Fake implements ProtectedResourceDiscovery {
  _FakeDiscovery(this.result, this.calls);
  final ProtectedResourceResult result;
  final List<String> calls;

  @override
  Future<ProtectedResourceResult> discover(Uri typedUrl, {required int statusCode, required Map<String, List<String>> headers}) async {
    calls.add('discover:$statusCode');
    return result;
  }
}

class _FakeLogin extends Fake implements OidcLoginService {
  _FakeLogin(this.result, this.calls);
  final OidcLoginResult result;
  final List<String> calls;

  @override
  Future<OidcLoginResult> signIn(String machineUuid, config) async {
    calls.add('signIn:$machineUuid:${config.clientId}:${config.issuer.host}');
    return result;
  }
}

class _FakeStore extends Fake implements OidcCredentialStore {
  _FakeStore(this.calls);
  final List<String> calls;

  @override
  Future<void> clearAll(String machineUuid) async => calls.add('clearAll:$machineUuid');
}

final _found = ProtectedResourceFound(
  issuer: Uri.parse('https://auth.example.com/o/mobileraker/'),
  scopes: const ['openid', 'profile', 'offline_access'],
  clientId: 'mobileraker',
  resourceName: '3D printer',
);

ProviderContainer _container(ProtectedResourceResult discovery, OidcLoginResult login, List<String> calls, {Uri? typed, bool listenOidc = true}) {
  _typedUri = typed ?? _typed;
  final c = ProviderContainer(
    overrides: [
      printerAddViewControllerProvider.overrideWith(_FakeAdd.new),
      protectedResourceDiscoveryProvider.overrideWithValue(_FakeDiscovery(discovery, calls)),
      oidcLoginServiceProvider.overrideWithValue(_FakeLogin(login, calls)),
      oidcCredentialStoreProvider.overrideWithValue(_FakeStore(calls)),
    ],
  );
  addTearDown(c.dispose);
  // keep both alive like the wizard page does
  c.listen(printerAddViewControllerProvider, (_, _) {});
  if (listenOidc) c.listen(printerAddOidcControllerProvider, (_, _) {});
  return c;
}

const _hdr = <String, List<String>>{};

void main() {
  test('401 -> discovery -> confirm -> signIn -> machine carries OIDC on its own URL (retest trigger)', () async {
    final calls = <String>[];
    final c = _container(_found, const OidcLoginSuccess(), calls);
    final oidc = c.read(printerAddOidcControllerProvider.notifier);

    await oidc.onProbeResult(statusCode: 401, headers: _hdr);
    var s = c.read(printerAddOidcControllerProvider);
    expect(s.phase, PrinterAddOidcPhase.confirm);
    expect(s.issuerHost, 'auth.example.com');
    expect(s.resourceName, '3D printer');
    expect(calls, ['discover:401'], reason: 'no sign-in before the user confirms');
    expect(c.read(printerAddViewControllerProvider).machineToAdd!.remoteInterface, isNull);

    await oidc.signIn();
    expect(calls, ['discover:401', 'signIn:uuid-1:mobileraker:auth.example.com']);
    s = c.read(printerAddOidcControllerProvider);
    expect(s.phase, PrinterAddOidcPhase.signedIn, reason: 'same uuid must not reset the state');

    final m = c.read(printerAddViewControllerProvider).machineToAdd!;
    expect(m.httpUri, _typed);
    expect(m.remoteInterface!.remoteUri, _typed);
    expect(m.remoteInterface!.oidc!.clientId, 'mobileraker');
    expect(m.remoteInterface!.oidc!.issuer.host, 'auth.example.com');
    expect(c.read(printerAddViewControllerProvider).step, 2, reason: 'wizard does not advance');

    // A still-rejected retest must not prompt again.
    await oidc.onProbeResult(statusCode: 401, headers: _hdr);
    expect(calls.where((e) => e.startsWith('discover')).length, 1);
  });

  test('Cancel leaves no stored config and no sign-in, and does not prompt again', () async {
    final calls = <String>[];
    final c = _container(_found, const OidcLoginSuccess(), calls);
    final oidc = c.read(printerAddOidcControllerProvider.notifier);

    await oidc.onProbeResult(statusCode: 401, headers: _hdr);
    oidc.cancel();

    expect(c.read(printerAddOidcControllerProvider).phase, PrinterAddOidcPhase.idle);
    expect(c.read(printerAddViewControllerProvider).machineToAdd!.remoteInterface, isNull);
    expect(calls.any((e) => e.startsWith('signIn')), isFalse);

    await oidc.onProbeResult(statusCode: 401, headers: _hdr);
    expect(calls, ['discover:401']);
    await oidc.signIn();
    expect(calls.any((e) => e.startsWith('signIn')), isFalse, reason: 'signIn outside confirm/manual is ignored');
  });

  test('user closing the browser returns to the card with nothing attached', () async {
    final calls = <String>[];
    final c = _container(_found, const OidcLoginCancelled(), calls);
    final oidc = c.read(printerAddOidcControllerProvider.notifier);
    await oidc.onProbeResult(statusCode: 401, headers: _hdr);
    await oidc.signIn();
    expect(c.read(printerAddOidcControllerProvider).phase, PrinterAddOidcPhase.confirm);
    expect(c.read(printerAddViewControllerProvider).machineToAdd!.remoteInterface, isNull);
    expect(calls.last, 'clearAll:uuid-1', reason: 'whatever the attempt wrote is removed');
  });

  test('failed sign-in shows an error key and attaches nothing', () async {
    final calls = <String>[];
    final c = _container(_found, const OidcLoginFailure(OidcNetworkException('x')), calls);
    final oidc = c.read(printerAddOidcControllerProvider.notifier);
    await oidc.onProbeResult(statusCode: 401, headers: _hdr);
    await oidc.signIn();
    final s = c.read(printerAddOidcControllerProvider);
    expect(s.phase, PrinterAddOidcPhase.confirm);
    expect(s.errorKey, 'oidc.error.network');
    expect(calls.last, 'clearAll:uuid-1');
    expect(c.read(printerAddViewControllerProvider).machineToAdd!.remoteInterface, isNull);
  });

  test('missing client id hint -> manual phase with issuer prefilled; typed client id signs in', () async {
    final calls = <String>[];
    final noHint = ProtectedResourceFound(issuer: _found.issuer, scopes: _found.scopes);
    final c = _container(noHint, const OidcLoginSuccess(), calls);
    final oidc = c.read(printerAddOidcControllerProvider.notifier);
    await oidc.onProbeResult(statusCode: 401, headers: _hdr);
    expect(c.read(printerAddOidcControllerProvider).phase, PrinterAddOidcPhase.manual);
    expect(c.read(printerAddOidcControllerProvider).issuerHost, 'auth.example.com');

    await oidc.signIn(issuer: _found.issuer.toString(), clientId: '', scopes: 'openid');
    expect(c.read(printerAddOidcControllerProvider).errorKey, 'pages.printer_add.oidc.invalid_input');
    expect(calls, ['discover:401']);

    await oidc.signIn(issuer: _found.issuer.toString(), clientId: 'typed', scopes: 'openid');
    expect(calls.last, 'signIn:uuid-1:typed:auth.example.com');
    expect(c.read(printerAddViewControllerProvider).machineToAdd!.remoteInterface!.oidc!.clientId, 'typed');
  });

  test('protected but no metadata -> manual phase without issuer', () async {
    final c = _container(const ProtectedResourceNoMetadata(), const OidcLoginSuccess(), []);
    await c.read(printerAddOidcControllerProvider.notifier).onProbeResult(statusCode: 401, headers: _hdr);
    final s = c.read(printerAddOidcControllerProvider);
    expect(s.phase, PrinterAddOidcPhase.manual);
    expect(s.issuer, isNull);
  });

  test('discovery error -> manual phase with a message, not a crash', () async {
    final c = _container(const ProtectedResourceError(ProtectedResourceErrorType.resourceMismatch), const OidcLoginSuccess(), []);
    await c.read(printerAddOidcControllerProvider.notifier).onProbeResult(statusCode: 401, headers: _hdr);
    expect(c.read(printerAddOidcControllerProvider).errorKey, 'pages.printer_add.oidc.discovery_failed');
  });

  test('not protected -> stays idle', () async {
    final c = _container(const ProtectedResourceNotProtected(), const OidcLoginSuccess(), []);
    await c.read(printerAddOidcControllerProvider.notifier).onProbeResult(statusCode: 302, headers: _hdr);
    expect(c.read(printerAddOidcControllerProvider).phase, PrinterAddOidcPhase.idle);
  });

  test('cross-host redirect without metadata is an ordinary redirect: no prompt, caller keeps following', () async {
    final c = _container(const ProtectedResourceNoMetadata(), const OidcLoginSuccess(), []);
    final oidc = c.read(printerAddOidcControllerProvider.notifier);
    final prompted = await oidc.onProbeResult(statusCode: 301, headers: _hdr, isRedirect: true);
    expect(prompted, isFalse);
    expect(c.read(printerAddOidcControllerProvider).phase, PrinterAddOidcPhase.idle);
    // discovery errors and "not protected" on a redirect are equally silent
    final c2 = _container(const ProtectedResourceError(ProtectedResourceErrorType.network), const OidcLoginSuccess(), []);
    expect(await c2.read(printerAddOidcControllerProvider.notifier).onProbeResult(statusCode: 302, headers: _hdr, isRedirect: true), isFalse);
    expect(c2.read(printerAddOidcControllerProvider).errorKey, isNull);
  });

  test('cross-host redirect to a login with metadata prompts', () async {
    final c = _container(_found, const OidcLoginSuccess(), []);
    final prompted = await c.read(printerAddOidcControllerProvider.notifier).onProbeResult(statusCode: 302, headers: _hdr, isRedirect: true);
    expect(prompted, isTrue);
    expect(c.read(printerAddOidcControllerProvider).phase, PrinterAddOidcPhase.confirm);
  });

  test('wizard left after sign-in without adding the machine: credentials are cleared', () async {
    final calls = <String>[];
    final c = _container(_found, const OidcLoginSuccess(), calls);
    final oidc = c.read(printerAddOidcControllerProvider.notifier);
    await oidc.onProbeResult(statusCode: 401, headers: _hdr);
    await oidc.signIn();
    expect(calls.where((e) => e.startsWith('clearAll')), isEmpty);
    c.invalidate(printerAddOidcControllerProvider); // what leaving the wizard does
    await Future<void>.delayed(Duration.zero);
    expect(calls.last, 'clearAll:uuid-1');
  });

  test('machine added: credentials are kept on disposal', () async {
    final calls = <String>[];
    final c = _container(_found, const OidcLoginSuccess(), calls);
    final oidc = c.read(printerAddOidcControllerProvider.notifier);
    await oidc.onProbeResult(statusCode: 401, headers: _hdr);
    await oidc.signIn();
    (c.read(printerAddViewControllerProvider.notifier) as _FakeAdd).markAdded();
    await Future<void>.delayed(Duration.zero);
    c.invalidate(printerAddOidcControllerProvider);
    await Future<void>.delayed(Duration.zero);
    expect(calls.where((e) => e.startsWith('clearAll')), isEmpty);
  });

  group('http -> https upgrade', () {
    Uri u(String v) => Uri.parse(v);
    test('same host, 80 -> 443, is adopted', () {
      expect(httpsUpgradeOf(u('http://d.example.com'), u('https://d.example.com/'))!.toString(), 'https://d.example.com');
    });
    test('same explicit port is kept', () {
      expect(httpsUpgradeOf(u('http://d.example.com:8443'), u('https://d.example.com:8443/'))!.toString(), 'https://d.example.com:8443');
    });
    test('downgrade, other host, other port are not adopted', () {
      expect(httpsUpgradeOf(u('https://d.example.com'), u('http://d.example.com/')), isNull);
      expect(httpsUpgradeOf(u('http://d.example.com'), u('https://other.example.com/')), isNull);
      expect(httpsUpgradeOf(u('http://d.example.com:8080'), u('https://d.example.com/')), isNull);
    });

    test('http typed + redirect + 401 with metadata -> discovery card, machine saved with https', () async {
      final calls = <String>[];
      final c = _container(_found, const OidcLoginSuccess(), calls, typed: u('http://printer.example.com'));
      final add = c.read(printerAddViewControllerProvider.notifier);
      expect(add.adoptHttpsUpgrade(u('https://printer.example.com')), isTrue);
      expect(c.read(printerAddViewControllerProvider).upgradedToHttps, isTrue);
      expect(c.read(printerAddViewControllerProvider).machineToAdd!.httpUri.scheme, 'https');

      final oidc = c.read(printerAddOidcControllerProvider.notifier);
      await oidc.onProbeResult(statusCode: 401, headers: _hdr);
      expect(c.read(printerAddOidcControllerProvider).phase, PrinterAddOidcPhase.confirm);
      await oidc.signIn();
      final m = c.read(printerAddViewControllerProvider).machineToAdd!;
      expect(m.httpUri.scheme, 'https');
      expect(m.remoteInterface!.remoteUri.scheme, 'https');
    });

    test('downgrade and host change are refused by the controller', () {
      final c = _container(_found, const OidcLoginSuccess(), [], typed: u('https://printer.example.com'));
      final add = c.read(printerAddViewControllerProvider.notifier);
      expect(add.adoptHttpsUpgrade(u('http://printer.example.com')), isFalse);
      final c2 = _container(_found, const OidcLoginSuccess(), [], typed: u('http://printer.example.com'));
      expect(c2.read(printerAddViewControllerProvider.notifier).adoptHttpsUpgrade(u('https://evil.example.net')), isFalse);
      expect(c2.read(printerAddViewControllerProvider).machineToAdd!.httpUri.scheme, 'http');
    });
  });

  group('orphan cleanup vs submit (real order: sign in -> step change unmounts the card -> insert -> added)', () {
    // Mimics the wizard: the card (the only widget watching the OIDC controller) exists on step 2 only.
    Future<(ProviderContainer, List<String>)> pumpWizard(WidgetTester t, {required bool keepAlive}) async {
      final calls = <String>[];
      final c = _container(_found, const OidcLoginSuccess(), calls, listenOidc: false);
      await t.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Consumer(builder: (ctx, ref, _) {
            if (keepAlive) keepPrinterAddOidcAlive(ref);
            final step = ref.watch(printerAddViewControllerProvider.select((s) => s.step));
            return step < 3 ? Consumer(builder: (_, r, _) { r.watch(printerAddOidcControllerProvider); return const Text('card'); }) : const Text('done');
          }),
        ),
      ));
      final oidc = c.read(printerAddOidcControllerProvider.notifier);
      await oidc.onProbeResult(statusCode: 401, headers: _hdr);
      await oidc.signIn();
      return (c, calls);
    }

    testWidgets('control: without the keep-alive the step change wipes the tokens (the bug)', (t) async {
      final (c, calls) = await pumpWizard(t, keepAlive: false);
      (c.read(printerAddViewControllerProvider.notifier) as _FakeAdd).setStep(3);
      await t.pumpAndSettle();
      expect(calls.last, 'clearAll:uuid-1');
    });

    testWidgets('submit: tokens survive the step change and the insert', (t) async {
      final (c, calls) = await pumpWizard(t, keepAlive: true);
      final add = c.read(printerAddViewControllerProvider.notifier) as _FakeAdd;
      add.setStep(3);
      await t.pumpAndSettle();
      add.markAdded();
      await t.pumpAndSettle();
      await t.pumpWidget(const SizedBox()); // wizard left after success
      await t.pump();
      c.dispose();
      expect(calls.where((e) => e.startsWith('clearAll')), isEmpty);
    });

    testWidgets('wizard abandoned after sign-in: cleared', (t) async {
      final (c, calls) = await pumpWizard(t, keepAlive: true);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
      c.dispose(); // the wizard is gone for good
      expect(calls.last, 'clearAll:uuid-1');
    });

    testWidgets('insert failed (never added), wizard left: cleared', (t) async {
      final (c, calls) = await pumpWizard(t, keepAlive: true);
      (c.read(printerAddViewControllerProvider.notifier) as _FakeAdd).setStep(3);
      await t.pumpAndSettle();
      expect(calls.where((e) => e.startsWith('clearAll')), isEmpty);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
      c.dispose();
      expect(calls.last, 'clearAll:uuid-1');
    });
  });
}
