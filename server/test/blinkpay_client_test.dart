import 'dart:convert';

import 'package:blinkpay_proxy_server/src/blinkpay_client.dart';
import 'package:blinkpay_proxy_server/src/config.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  late List<http.Request> tokenRequests;
  late List<http.Request> apiRequests;
  late http.Response Function(int n) token;
  late http.Response Function(http.Request request) api;

  setUp(() {
    tokenRequests = [];
    apiRequests = [];
    token = (n) => http.Response(
      jsonEncode({'access_token': 't$n', 'expires_in': 3600}),
      200,
    );
    api = (_) => http.Response('{}', 200);
  });

  BlinkPayClient client() => BlinkPayClient(
    config: ServerConfig(
      blinkPayApiUrl: 'blinkpay.test',
      clientId: 'id',
      clientSecret: 'secret',
      appApiKey: 'key',
    ),
    httpClient: MockClient((request) async {
      if (request.url.path == '/oauth2/token') {
        tokenRequests.add(request);
        return token(tokenRequests.length);
      }
      apiRequests.add(request);
      return api(request);
    }),
  );

  Future<http.Response> pay(BlinkPayClient c) => c.forward(
    method: 'POST',
    path: '/payments/v1/payments',
    body: '{}',
    idempotencyKey: 'k',
  );

  test('a 401 is sent once more with a new token and the same key', () async {
    api = (r) => http.Response(
      '{}',
      r.headers['Authorization'] == 'Bearer t1' ? 401 : 201,
    );

    expect((await pay(client())).statusCode, 201);
    expect(apiRequests.map((r) => r.headers['Authorization']), [
      'Bearer t1',
      'Bearer t2',
    ]);
    expect(apiRequests.map((r) => r.headers['idempotency-key']).toSet(), {'k'});
  });

  test('a repeated 401 is returned, not retried for ever', () async {
    api = (_) => http.Response('{}', 401);

    expect((await pay(client())).statusCode, 401);
    expect(apiRequests, hasLength(2));
  });

  test('a token is reused, but not in its last minute', () async {
    final c = client();
    await pay(c);
    await pay(c);
    expect(tokenRequests, hasLength(1));

    token = (n) => http.Response(
      jsonEncode({'access_token': 't$n', 'expires_in': 59}),
      200,
    );
    final shortLived = client();
    await pay(shortLived);
    await pay(shortLived);
    expect(tokenRequests, hasLength(3));
  });

  test('an unreadable token response is not quoted in the error', () async {
    token = (_) => http.Response('{"access_token": "SECRET", oops', 200);

    await expectLater(
      pay(client()),
      throwsA(
        isA<Exception>().having((e) => '$e', 'text', isNot(contains('SECRET'))),
      ),
    );
  });
}
