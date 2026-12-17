import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:blinkpay_flutter_demo/blinkpay_service.dart';
import 'package:blinkpay_flutter_demo/managers/payment_manager.dart';
import 'package:blinkpay_flutter_demo/models/payment_models.dart';
import 'package:blinkpay_flutter_demo/models/shopping_cart_model.dart';
import 'package:blinkpay_flutter_demo/utils/payment_error_helper.dart';

/// A scripted backend. Statuses are functions of the fake clock, so a test
/// can say "awaiting authorisation for 5 minutes, then authorised".
class FakeBackend {
  final DateTime start = DateTime(2026, 1, 1, 12);
  late DateTime now = start;

  String Function(Duration elapsed) consentStatus = (_) =>
      'AwaitingAuthorisation';
  String? consentPaymentId;
  http.Response? Function()? consentRead;
  String Function(Duration sincePayment) paymentStatus = (_) =>
      'AcceptedSettlementCompleted';
  List<http.Response Function()> paymentCreates = [];
  http.Response Function() revoke = () => http.Response('', 204);
  Future<void>? holdRevoke;

  final List<http.Request> requests = [];
  final List<Duration> sleeps = [];
  DateTime? paymentCreatedAt;
  http.Response? paymentRead;
  int consentCount = 0;

  Duration get elapsed => now.difference(start);

  Iterable<http.Request> where(String method, String pathEnd) =>
      requests.where((r) => r.method == method && r.url.path.endsWith(pathEnd));

  Future<void> sleep(Duration d) async {
    sleeps.add(d);
    now = now.add(d);
  }

  http.Response _json(int status, Map<String, dynamic> body) =>
      http.Response(jsonEncode(body), status);

  Future<http.Response> handle(http.Request r) async {
    requests.add(r);
    final path = r.url.path;
    if (r.method == 'POST' && path == '/api/orders') {
      consentCount++;
      return _json(201, {
        'order_id': 'o$consentCount',
        'amount': {'total': '2.00', 'currency': 'NZD'},
      });
    }
    if (path.endsWith('/consent')) {
      switch (r.method) {
        case 'POST':
          return _json(201, {
            'consent_id': 'c$consentCount',
            'redirect_uri': 'https://gateway/pay?id=c$consentCount',
          });
        case 'GET':
          final scripted = consentRead?.call();
          if (scripted != null) return scripted;
          return _json(200, {
            'status': consentStatus(elapsed),
            'payment_id': consentPaymentId,
          });
        case 'DELETE':
          await holdRevoke;
          final response = revoke();
          if (response.statusCode == 204) {
            consentStatus = (_) => ConsentStatus.revoked;
          }
          return response;
      }
    }
    if (r.method == 'POST' && path.endsWith('/payments')) {
      final response = paymentCreates.isEmpty
          ? _json(201, {'payment_id': 'p1'})
          : paymentCreates.removeAt(0)();
      if (response.statusCode == 201) paymentCreatedAt ??= now;
      return response;
    }
    if (r.method == 'GET' && path.contains('/payments/')) {
      if (paymentRead != null) return paymentRead!;
      return _json(200, {
        'status': paymentStatus(now.difference(paymentCreatedAt ?? now)),
      });
    }
    return http.Response('not scripted: ${r.method} $path', 500);
  }
}

void main() {
  late FakeBackend backend;
  late PaymentManager manager;
  late List<PaymentState> states;
  var keys = 0;

  setUp(() {
    backend = FakeBackend();
    keys = 0;
    manager = PaymentManager(
      blinkPayService: BlinkPayService(
        baseUrl: 'http://backend',
        apiKey: 'key',
        client: MockClient(backend.handle),
        sleep: backend.sleep,
      ),
      cartModel: ShoppingCartModel(),
      sleep: backend.sleep,
      clock: () => backend.now,
      newIdempotencyKey: () => 'key-${++keys}',
    );
    states = [];
    manager.addListener(() {
      if (states.isEmpty || states.last != manager.state) {
        states.add(manager.state);
      }
    });
  });

  Future<void> pump([int times = 20]) async {
    for (var i = 0; i < times; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> settle() async {
    for (var i = 0; i < 100000 && manager.isBusy; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    await pump();
  }

  /// Starts a payment and comes back from the bank straight away.
  Future<void> run(ConsentType type) async {
    expect(await manager.start(type), startsWith('https://gateway/'));
    manager.onReturnFromBank(consentId: manager.consentId);
    await settle();
  }

  group('waiting for the customer', () {
    test('nothing is checked while the customer is at their bank', () async {
      backend.consentStatus = (_) => ConsentStatus.authorised;
      expect(await manager.start(ConsentType.single), isNotNull);
      manager.onAppBackgrounded();
      await pump();

      expect(backend.where('GET', '/consent'), isEmpty);
      expect(manager.state, PaymentState.awaitingAuthorisation);
      expect(manager.canCheck, isTrue);

      manager.onAppResumed();
      await settle();
      expect(manager.state, PaymentState.succeeded);
    });

    test(
      'a consent awaiting authorisation on return is never revoked or failed',
      () async {
        backend.consentStatus = (t) => t < const Duration(seconds: 90)
            ? ConsentStatus.awaitingAuthorisation
            : ConsentStatus.authorised;

        expect(await manager.start(ConsentType.single), isNotNull);
        manager.onReturnFromBank(consentId: 'c1');
        manager.onAppResumed();
        await settle();

        expect(backend.where('DELETE', '/consent'), isEmpty);
        expect(states, isNot(contains(PaymentState.failed)));
        expect(manager.state, PaymentState.succeeded);
        expect(backend.where('POST', '/payments'), hasLength(1));
        // Read at once, then every second, by one loop.
        expect(backend.where('GET', '/consent'), hasLength(91));
        expect(backend.sleeps.toSet(), {const Duration(seconds: 1)});
      },
    );

    test('no answer within 2 minutes is unresolved, not failed', () async {
      backend.consentStatus = (_) => ConsentStatus.awaitingAuthorisation;

      await run(ConsentType.single);

      expect(manager.state, PaymentState.unresolved);
      expect(manager.message, contains("haven't heard back"));
      expect(manager.canCheck, isTrue);
      expect(manager.canCancel, isTrue);
      expect(backend.where('DELETE', '/consent'), isEmpty);
      expect(backend.where('POST', '/payments'), isEmpty);
      expect(backend.elapsed, const Duration(minutes: 2));
    });

    for (final (name, comeBack) in [
      ('coming back', (PaymentManager m) => m.onAppResumed()),
      ('checking again', (PaymentManager m) => m.checkNow()),
    ]) {
      test('$name after giving up can still complete', () async {
        var approved = false;
        backend.consentStatus = (_) => approved
            ? ConsentStatus.authorised
            : ConsentStatus.awaitingAuthorisation;
        await run(ConsentType.single);
        expect(manager.state, PaymentState.unresolved);

        approved = true;
        comeBack(manager);
        await settle();

        expect(manager.state, PaymentState.succeeded);
        expect(backend.where('DELETE', '/consent'), isEmpty);
      });
    }

    test('checking stops when the app goes to the background', () async {
      backend.consentStatus = (t) {
        if (t == const Duration(seconds: 5)) manager.onAppBackgrounded();
        return ConsentStatus.awaitingAuthorisation;
      };
      expect(await manager.start(ConsentType.single), isNotNull);

      manager.onAppResumed();
      await pump(2000);

      // Read at 0 to 5 s, then not again.
      expect(backend.where('GET', '/consent'), hasLength(6));
      expect(manager.state, PaymentState.awaitingAuthorisation);
      expect(manager.canCheck, isTrue);
    });

    test('waits for a long Retry-After before checking again', () async {
      var limited = true;
      backend.consentRead = () {
        if (!limited) return null;
        limited = false;
        return http.Response('{}', 429, headers: {'retry-after': '30'});
      };
      backend.consentStatus = (_) => ConsentStatus.authorised;

      await run(ConsentType.single);

      expect(backend.sleeps.first, const Duration(seconds: 30));
      expect(manager.state, PaymentState.succeeded);
    });

    test('an answer that is not JSON does not stop the checks', () async {
      var garbled = true;
      backend.consentRead = () {
        if (!garbled) return null;
        garbled = false;
        return http.Response('<html>', 200);
      };
      backend.consentStatus = (_) => ConsentStatus.authorised;

      await run(ConsentType.single);

      expect(manager.state, PaymentState.succeeded);
    });

    test(
      'an order the backend forgot before any payment can be restarted',
      () async {
        backend.consentRead = () =>
            http.Response(jsonEncode({'code': 'order_not_found'}), 404);

        await run(ConsentType.single);

        expect(manager.state, PaymentState.failed);
        expect(manager.message, PaymentErrorHelper.expired);
        expect(await manager.start(ConsentType.single), isNotNull);
      },
    );

    test('one failed read does not stop the checks', () async {
      final failures = [
        () => http.Response('{}', 503),
        () => http.Response('{}', 503),
        () => http.Response('{}', 503),
        () => throw http.ClientException('reset'),
        () => throw http.ClientException('reset'),
        () => throw http.ClientException('reset'),
      ];
      backend.consentRead = () =>
          failures.isEmpty ? null : failures.removeAt(0)();
      backend.consentStatus = (_) => ConsentStatus.authorised;

      await run(ConsentType.single);

      expect(states, isNot(contains(PaymentState.unresolved)));
      expect(manager.state, PaymentState.succeeded);
    });

    test('a consent the app may not read is unresolved', () async {
      backend.consentRead = () =>
          http.Response(jsonEncode({'code': 'invalid_api_key'}), 403);

      await run(ConsentType.single);

      expect(manager.state, PaymentState.unresolved);
      expect(manager.message, contains("couldn't check"));
    });

    test('AutoPay says what the customer is agreeing to', () async {
      expect(await manager.start(ConsentType.enduring), isNotNull);

      expect(
        manager.message,
        contains(r'up to $2.00 each fortnight for 28 days'),
      );
    });

    test('disposing stops the checks', () async {
      backend.consentStatus = (t) {
        if (t == const Duration(seconds: 5)) manager.dispose();
        return ConsentStatus.awaitingAuthorisation;
      };
      expect(await manager.start(ConsentType.single), isNotNull);

      manager.onAppResumed();
      await pump(2000);

      expect(backend.where('GET', '/consent'), hasLength(6));
    });

    test('a return link for another consent is ignored', () async {
      backend.consentStatus = (_) => ConsentStatus.rejected;
      expect(await manager.start(ConsentType.single), isNotNull);

      manager.onReturnFromBank(consentId: 'someone-else');
      await pump();

      expect(backend.where('GET', '/consent'), isEmpty);
      expect(manager.state, PaymentState.awaitingAuthorisation);
    });
  });

  group('terminal consent statuses', () {
    for (final status in [
      ConsentStatus.rejected,
      ConsentStatus.gatewayTimeout,
      ConsentStatus.revoked,
    ]) {
      test(
        '$status fails with its own message and creates no payment',
        () async {
          backend.consentStatus = (_) => status;

          await run(ConsentType.single);

          expect(manager.state, PaymentState.failed);
          expect(manager.message, PaymentErrorHelper.forConsentStatus(status));
          expect(backend.where('POST', '/payments'), isEmpty);
          expect(backend.where('DELETE', '/consent'), isEmpty);
        },
      );
    }
  });

  group('payment outcome', () {
    setUp(() => backend.consentStatus = (_) => ConsentStatus.authorised);

    test('reads the payment at once, then every second', () async {
      backend.paymentStatus = (t) => t < const Duration(seconds: 5)
          ? PaymentStatus.inProcess
          : PaymentStatus.completed;

      await run(ConsentType.single);

      expect(manager.state, PaymentState.succeeded);
      expect(manager.message, 'Payment of \$2.00 completed.');
      expect(backend.where('GET', '/payments/p1'), hasLength(6));
      expect(backend.sleeps, everyElement(const Duration(seconds: 1)));
    });

    test(
      'a payment still in flight after 2 minutes is unresolved, not failed',
      () async {
        backend.paymentStatus = (t) => t < const Duration(seconds: 15)
            ? PaymentStatus.pending
            : PaymentStatus.inProcess;

        await run(ConsentType.single);

        expect(manager.state, PaymentState.unresolved);
        expect(manager.message, contains('still processing'));
        expect(manager.canCancel, isFalse);
        expect(backend.elapsed, const Duration(minutes: 2));
        expect(backend.where('DELETE', '/consent'), isEmpty);
        expect(states, isNot(contains(PaymentState.failed)));
      },
    );

    test('the payment gets its own 2 minutes after a long wait', () async {
      backend.consentStatus = (t) => t < const Duration(seconds: 110)
          ? ConsentStatus.awaitingAuthorisation
          : ConsentStatus.authorised;
      backend.paymentStatus = (t) => t < const Duration(seconds: 60)
          ? PaymentStatus.pending
          : PaymentStatus.completed;

      await run(ConsentType.single);

      expect(manager.state, PaymentState.succeeded);
    });

    test('an unresolved payment cannot be dismissed or paid again', () async {
      backend.paymentStatus = (_) => PaymentStatus.inProcess;
      await run(ConsentType.single);

      manager.dismiss();
      expect(manager.state, PaymentState.unresolved);
      expect(await manager.start(ConsentType.single), isNull);
      expect(backend.consentCount, 1);

      backend.paymentStatus = (_) => PaymentStatus.completed;
      manager.checkNow();
      await settle();
      expect(manager.state, PaymentState.succeeded);
      expect(backend.where('POST', '/payments'), hasLength(1));
    });

    test('a rejected payment fails', () async {
      backend.paymentStatus = (_) => PaymentStatus.rejected;

      await run(ConsentType.single);

      expect(manager.state, PaymentState.failed);
      expect(manager.message, PaymentErrorHelper.bankDeclined);
    });

    test('a payment the app may not read is unresolved, not failed', () async {
      backend.paymentRead = http.Response('{}', 403);

      await run(ConsentType.single);

      expect(manager.state, PaymentState.unresolved);
      expect(manager.message, contains("couldn't check"));
    });

    test('only AcceptedSettlementCompleted counts as paid', () async {
      backend.paymentStatus = (_) => PaymentStatus.inProcess;

      await run(ConsentType.single);

      expect(states, isNot(contains(PaymentState.succeeded)));
    });
  });

  group('payment idempotency', () {
    setUp(() => backend.consentStatus = (_) => ConsentStatus.authorised);

    test(
      'an unanswered create is sent again only on a later check, same key',
      () async {
        http.Response reset() => throw http.ClientException('connection reset');
        backend.paymentCreates = [reset, reset, reset];

        await run(ConsentType.single);

        // One request with its two retries, then only checks.
        expect(backend.where('POST', '/payments'), hasLength(3));
        expect(manager.state, PaymentState.unresolved);
        expect(manager.message, contains("couldn't confirm it yet"));
        expect(manager.canCancel, isFalse);

        manager.checkNow();
        await settle();

        final creates = backend.where('POST', '/payments').toList();
        expect(creates, hasLength(4));
        expect(creates.map((r) => r.headers['idempotency-key']).toSet(), {
          'key-2',
        });
        expect(manager.state, PaymentState.succeeded);
      },
    );

    test('the return link and the resume together send one request', () async {
      backend.paymentCreates = [
        for (var i = 0; i < 6; i++)
          () {
            manager.onAppResumed();
            return http.Response('{}', 503);
          },
      ];

      await run(ConsentType.single);

      // One request with its two retries.
      expect(backend.where('POST', '/payments'), hasLength(3));
    });

    test('looks for the payment even after slow payment requests', () async {
      backend.paymentCreates = [
        for (var i = 0; i < 3; i++)
          () {
            backend.now = backend.now.add(const Duration(seconds: 45));
            backend.consentPaymentId = 'p1';
            throw http.ClientException('timed out');
          },
      ];

      await run(ConsentType.single);

      expect(manager.state, PaymentState.succeeded);
    });

    test('waits for the Retry-After of a refused payment request', () async {
      backend.paymentCreates = [
        () => http.Response('{}', 429, headers: {'retry-after': '30'}),
      ];

      await run(ConsentType.single);

      expect(backend.sleeps.first, const Duration(seconds: 30));
    });

    for (final (status, code) in [
      (401, null),
      (404, 'order_not_found'),
      (409, 'BP712'),
      (422, 'BP002'),
      (422, 'BP044'),
      (503, 'BP601'),
    ]) {
      test(
        '$status $code after a lost answer still finds the payment',
        () async {
          backend.paymentCreates = [
            () {
              backend.consentPaymentId = 'p1';
              throw http.ClientException('connection reset');
            },
            for (var i = 0; i < 2; i++)
              () => http.Response(jsonEncode({'code': code}), status),
          ];

          await run(ConsentType.single);

          expect(states, isNot(contains(PaymentState.failed)));
          expect(manager.state, PaymentState.succeeded);
        },
      );
    }

    test(
      'an order forgotten after a payment request stays unresolved',
      () async {
        backend.paymentCreates = [
          () {
            backend.consentRead = () =>
                http.Response(jsonEncode({'code': 'order_not_found'}), 404);
            return http.Response(jsonEncode({'code': 'order_not_found'}), 404);
          },
        ];

        await run(ConsentType.single);

        expect(manager.state, PaymentState.unresolved);
        expect(await manager.start(ConsentType.single), isNull);
      },
    );

    for (final (status, code) in [
      (409, 'BP712'),
      (422, 'BP002'),
      (503, 'BP601'),
    ]) {
      test('$code waits for a payment that shows up later', () async {
        backend.paymentCreates = [
          for (var i = 0; i < 3; i++)
            () => http.Response(jsonEncode({'code': code}), status),
        ];
        backend.consentStatus = (t) {
          if (t >= const Duration(seconds: 5)) backend.consentPaymentId = 'p1';
          return ConsentStatus.consumed;
        };

        await run(ConsentType.single);

        expect(states, isNot(contains(PaymentState.failed)));
        expect(manager.state, PaymentState.succeeded);
      });
    }

    test('a refusal is not final until the consent could be read', () async {
      backend.paymentCreates = [
        () {
          backend.consentRead = () => http.Response('{}', 503);
          return http.Response(jsonEncode({'code': 'forbidden'}), 403);
        },
      ];
      await run(ConsentType.single);
      expect(manager.state, PaymentState.unresolved);

      backend.consentRead = null;
      manager.checkNow();
      await settle();

      expect(manager.state, PaymentState.failed);
      expect(backend.where('POST', '/payments'), hasLength(1));
    });

    test('a payment counts even if its consent was revoked since', () async {
      backend.consentStatus = (_) => ConsentStatus.revoked;
      backend.consentPaymentId = 'p1';

      await run(ConsentType.enduring);

      expect(states, isNot(contains(PaymentState.failed)));
      expect(manager.state, PaymentState.succeeded);
    });

    test('each payment attempt gets its own key', () async {
      await run(ConsentType.single);
      manager.dismiss();
      await run(ConsentType.single);

      final keysSent = backend
          .where('POST', '/payments')
          .map((r) => r.headers['idempotency-key'])
          .toList();
      expect(keysSent, hasLength(2));
      expect(keysSent.toSet(), hasLength(2));
    });

    test(
      'an enduring consent that stays Authorised yields its existing payment',
      () async {
        backend.paymentCreates = [
          () => http.Response(jsonEncode({'code': 'BP703'}), 409),
        ];
        var gets = 0;
        backend.consentStatus = (_) {
          if (++gets > 1) {
            backend.consentPaymentId = 'p1';
            backend.paymentCreatedAt ??= backend.now;
          }
          return ConsentStatus.authorised;
        };

        await run(ConsentType.enduring);

        expect(backend.where('POST', '/payments'), hasLength(1));
        expect(manager.state, PaymentState.succeeded);
      },
    );

    test('a definite 4xx on create fails with the coded message', () async {
      backend.paymentCreates = [
        () => http.Response(jsonEncode({'code': 'BP036'}), 422),
      ];

      await run(ConsentType.single);

      expect(manager.state, PaymentState.failed);
      expect(manager.message, PaymentErrorHelper.bankDeclined);
      expect(backend.where('POST', '/payments'), hasLength(1));
    });
  });

  group('customer cancel', () {
    test('revokes the consent and ends cancelled', () async {
      expect(await manager.start(ConsentType.single), isNotNull);
      expect(manager.canCancel, isTrue);

      await manager.cancel();
      await settle();

      expect(backend.where('DELETE', '/consent'), hasLength(1));
      expect(manager.state, PaymentState.cancelled);
      expect(states, isNot(contains(PaymentState.failed)));
    });

    test('says so and keeps tracking when a payment already exists', () async {
      backend.revoke = () => http.Response(jsonEncode({'code': 'BP703'}), 409);
      backend.consentStatus = (_) => ConsentStatus.consumed;
      backend.consentPaymentId = 'p1';
      backend.paymentCreatedAt = backend.now;
      final cancelOffered = <bool>[];
      manager.addListener(() {
        if (manager.message?.contains('can no longer be cancelled') ?? false) {
          cancelOffered.add(manager.canCancel);
        }
      });
      expect(await manager.start(ConsentType.single), isNotNull);

      await manager.cancel();
      await settle();

      expect(cancelOffered, isNotEmpty);
      expect(cancelOffered, everyElement(isFalse));
      expect(manager.state, PaymentState.succeeded);
      expect(backend.where('POST', '/payments'), isEmpty);
    });

    test(
      'after a failed cancel no payment is taken, even if approved',
      () async {
        backend.revoke = () => http.Response('{}', 500);
        backend.consentStatus = (_) => ConsentStatus.authorised;
        expect(await manager.start(ConsentType.single), isNotNull);

        await manager.cancel();
        await settle();

        expect(backend.where('POST', '/payments'), isEmpty);
        expect(manager.state, PaymentState.unresolved);
        expect(manager.message, contains("couldn't cancel"));

        backend.revoke = () => http.Response('', 204);
        expect(manager.canCancel, isTrue);
        await manager.cancel();
        await settle();
        expect(manager.state, PaymentState.cancelled);
      },
    );

    test('no payment is taken while a cancel is being sent', () async {
      final revoked = Completer<void>();
      backend.holdRevoke = revoked.future;
      backend.consentStatus = (_) => ConsentStatus.authorised;
      expect(await manager.start(ConsentType.single), isNotNull);

      final cancelling = manager.cancel();
      manager.onReturnFromBank(consentId: 'c1');
      await pump();
      expect(backend.where('GET', '/consent'), isNotEmpty);
      expect(manager.canCancel, isFalse);
      revoked.complete();
      await cancelling;
      await settle();

      expect(backend.where('POST', '/payments'), isEmpty);
      expect(manager.state, PaymentState.cancelled);
    });

    test('a consent that ended while cancelling is not reopened', () async {
      final revoked = Completer<void>();
      backend.holdRevoke = revoked.future;
      backend.revoke = () => http.Response('{}', 422);
      backend.consentStatus = (_) => ConsentStatus.rejected;
      expect(await manager.start(ConsentType.single), isNotNull);

      final cancelling = manager.cancel();
      manager.onReturnFromBank(consentId: 'c1');
      await settle();
      expect(manager.state, PaymentState.failed);
      revoked.complete();
      await cancelling;
      await pump();

      // Rejected by the bank, so not shown as cancelled either.
      expect(manager.state, PaymentState.failed);
    });

    test('a cancel that cannot be confirmed says so', () async {
      expect(await manager.start(ConsentType.single), isNotNull);
      backend.consentRead = () => http.Response('{}', 503);
      manager.onAppBackgrounded();

      await manager.cancel();
      await settle();

      expect(manager.state, PaymentState.unresolved);
      expect(manager.message, contains("We've asked to cancel this payment"));
      expect(manager.canCancel, isFalse);
    });

    test('a payment found after a successful cancel is followed', () async {
      backend.consentPaymentId = 'p1';
      expect(await manager.start(ConsentType.enduring), isNotNull);

      await manager.cancel();
      await settle();

      expect(manager.state, PaymentState.succeeded);
    });

    test(
      'an unresolved payment that was not approved can be cancelled',
      () async {
        await run(ConsentType.single);
        expect(manager.state, PaymentState.unresolved);

        await manager.cancel();
        await settle();

        expect(manager.state, PaymentState.cancelled);
        manager.dismiss();
        expect(await manager.start(ConsentType.single), isNotNull);
      },
    );

    test('is not offered once the app starts creating the payment', () async {
      backend.consentStatus = (_) => ConsentStatus.authorised;
      final offered = <bool>[];
      manager.addListener(() {
        if (backend.where('POST', '/payments').isNotEmpty) {
          offered.add(manager.canCancel);
        }
      });

      await run(ConsentType.single);

      expect(offered, isNotEmpty);
      expect(offered, everyElement(isFalse));
    });
  });
}
