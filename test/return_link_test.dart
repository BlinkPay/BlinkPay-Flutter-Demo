import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:blinkpay_flutter_demo/handlers/deep_link_handler.dart';

void main() {
  test('only the registered scheme, host and path are the return link', () {
    bool matches(String uri) => DeepLinkHandler.isReturnLink(Uri.parse(uri));

    expect(matches('blinkpaydemo://callback?cid=1&status=x'), isTrue);
    expect(matches('blinkpaydemo://callback/?cid=1'), isTrue);
    expect(matches('blinkpaydemo://callback.evil?cid=1'), isFalse);
    expect(matches('blinkpaydemo://callback/other?cid=1'), isFalse);
    expect(matches('https://callback?cid=1'), isFalse);
  });

  // Flutter would otherwise push the return link as a route: an error for
  // "?cid=…", or a second payment screen over the one in progress.
  test("Flutter's own deep linking is off on both platforms", () {
    expect(
      File('android/app/src/main/AndroidManifest.xml').readAsStringSync(),
      matches(RegExp(r'flutter_deeplinking_enabled"\s+android:value="false"')),
    );
    expect(
      File('ios/Runner/Info.plist').readAsStringSync(),
      matches(RegExp(r'FlutterDeepLinkingEnabled</key>\s+<false/>')),
    );
  });
}
