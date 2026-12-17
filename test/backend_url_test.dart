import 'package:flutter_test/flutter_test.dart';

import 'package:blinkpay_flutter_demo/env.dart';

void main() {
  for (final allowHttp in [true, false]) {
    group('allowHttp: $allowHttp', () {
      bool allowed(String url) =>
          Environment.isBackendUrlAllowed(url, allowHttp: allowHttp);

      for (final url in [
        'https://backend.example.com',
        'https://backend.example.com:8443/base',
        'HTTPS://backend.example.com',
      ]) {
        test('accepts $url', () => expect(allowed(url), isTrue));
      }

      for (final url in [
        '',
        'backend.example.com',
        '10.0.2.2:4567',
        'https://',
        'https:backend.example.com',
        'ftp://backend.example.com',
      ]) {
        test('refuses "$url"', () => expect(allowed(url), isFalse));
      }

      for (final url in [
        'http://10.0.2.2:4567',
        'http://localhost:4567',
        'HTTP://backend.example.com',
      ]) {
        test(
          '${allowHttp ? 'accepts' : 'refuses'} $url',
          () => expect(allowed(url), allowHttp),
        );
      }
    });
  }

  test('the default backend URL works in a debug build', () {
    expect(Environment.isBackendUrlAllowed(Environment.backendUrl), isTrue);
  });
}
