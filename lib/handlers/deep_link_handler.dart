import 'dart:async';
import 'package:app_links/app_links.dart';
import '../env.dart';
import '../utils/log.dart';

/// Handles incoming deep links for payment redirection.
class DeepLinkHandler {
  final AppLinks _appLinks;
  StreamSubscription<Uri>? _linkSub;

  // Callbacks to notify the main application
  final Function(String? consentId, String? error, String? errorDescription)
      onLinkReceived;
  final Function(String error) onErrorOccurred;

  /// Initialises the handler and starts listening for links.
  DeepLinkHandler({
    required this.onLinkReceived,
    required this.onErrorOccurred,
  }) : _appLinks = AppLinks() {
    _initListener();
  }

  /// Whether [uri] is the return link: the same scheme, host and path as the
  /// registered redirect URI, whatever its query.
  static bool isReturnLink(Uri uri) {
    final expected = Uri.parse(Environment.redirectUri);
    String path(Uri u) => u.path == '/' ? '' : u.path;
    return uri.scheme == expected.scheme &&
        uri.host == expected.host &&
        path(uri) == path(expected);
  }

  /// Initialises the deep link listener stream.
  void _initListener() {
    Log.info('Initialising deep link listener...');
    _linkSub = _appLinks.uriLinkStream.listen(
      (Uri? uri) {
        if (uri == null) {
          Log.debug('Received null URI from deep link stream');
          return;
        }
        Log.info('Received deep link: $uri');

        // Check if it's our expected redirect URI
        if (isReturnLink(uri)) {
          final error = uri.queryParameters['error'];
          final consentIdFromUri = uri.queryParameters['cid'];
          final errorDescription = uri.queryParameters['error_description'];
          Log.info(
              'Redirect URI received. ConsentId: $consentIdFromUri, Error: $error, Description: $errorDescription');
          onLinkReceived(consentIdFromUri, error, errorDescription);
        } else {
          Log.info('Ignoring deep link from unexpected source: $uri');
        }
      },
      onError: (err, stacktrace) {
        final errorMessage = 'Deep link listener error: $err';
        Log.error(errorMessage, err, stacktrace);
        onErrorOccurred(errorMessage);
      },
    );
  }

  /// Disposes the stream subscription.
  void dispose() {
    _linkSub?.cancel();
    Log.info('DeepLinkHandler Disposed');
  }
}
