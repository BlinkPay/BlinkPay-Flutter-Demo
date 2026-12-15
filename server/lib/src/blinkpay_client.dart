import 'dart:convert';

import 'package:http/http.dart' as http;

import 'config.dart';

/// HTTP client for the Blink Payments API with automatic OAuth2 token management.
///
/// This client holds the BlinkPay client_id and client_secret server-side,
/// acquires access tokens via the client_credentials grant, and forwards
/// the order routes' requests with the appropriate Bearer token attached.
class BlinkPayClient {
  final ServerConfig config;
  final http.Client _httpClient;

  static const Duration _tokenRequestTimeout = Duration(seconds: 10);
  static const Duration _apiRequestTimeout = Duration(seconds: 30);

  /// Renews a token this long before it expires, so that it cannot expire on
  /// the way to the API.
  static const Duration _tokenExpiryMargin = Duration(seconds: 60);

  // Token state — same caching + mutex pattern as the original Flutter
  // BlinkPayService to handle concurrent requests safely.
  String? _accessToken;
  DateTime? _tokenExpiry;
  Future<String>? _tokenRefreshFuture;

  BlinkPayClient({required this.config, http.Client? httpClient})
    : _httpClient = httpClient ?? http.Client();

  /// Returns a valid access token, refreshing if expired.
  Future<String> _getToken() async {
    // Use cached token if still valid
    if (_accessToken != null &&
        _tokenExpiry != null &&
        DateTime.now().isBefore(_tokenExpiry!)) {
      return _accessToken!;
    }

    // Reuse in-flight refresh to prevent race conditions
    if (_tokenRefreshFuture != null) {
      return await _tokenRefreshFuture!;
    }

    // Start a new refresh
    _tokenRefreshFuture = _refreshToken();
    try {
      return await _tokenRefreshFuture!;
    } finally {
      _tokenRefreshFuture = null;
    }
  }

  /// Performs the OAuth2 client_credentials token exchange with BlinkPay.
  Future<String> _refreshToken() async {
    // Clear stale token so a failed refresh doesn't leave an expired token
    // that could pass the time check in _getToken() on the next call.
    _accessToken = null;
    _tokenExpiry = null;

    final tokenUri = Uri.https(config.blinkPayApiUrl, '/oauth2/token');

    final response = await _httpClient
        .post(
          tokenUri,
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'client_id': config.clientId,
            'client_secret': config.clientSecret,
            'grant_type': 'client_credentials',
          }),
        )
        .timeout(_tokenRequestTimeout);

    if (response.statusCode == 200) {
      final String token;
      final int expiresIn;
      try {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        token = data['access_token'] as String;
        expiresIn = data['expires_in'] as int;
      } catch (_) {
        // The original error can quote the response, and so the token.
        throw Exception('Failed to read the BlinkPay token response');
      }
      _accessToken = token;
      _tokenExpiry = DateTime.now()
          .add(Duration(seconds: expiresIn))
          .subtract(_tokenExpiryMargin);
      print('[BlinkPayClient] Access token refreshed successfully');
      return token;
    }

    throw Exception('Failed to get BlinkPay token: ${response.statusCode}');
  }

  /// Sends a request to the Blink Payments API with a valid Bearer token.
  ///
  /// A 401 means the token was not accepted and nothing was done, so the
  /// request is sent once more with a new token.
  ///
  /// Returns the raw [http.Response] so route handlers can relay the status
  /// code, body and `Retry-After` back to the app.
  Future<http.Response> forward({
    required String method,
    required String path,
    String? body,
    String? idempotencyKey,
  }) async {
    final token = await _getToken();
    final response = await _request(method, path, token, body, idempotencyKey);
    if (response.statusCode != 401) return response;

    if (_accessToken == token) _accessToken = null;
    final newToken = await _getToken();
    return _request(method, path, newToken, body, idempotencyKey);
  }

  Future<http.Response> _request(
    String method,
    String path,
    String token,
    String? body,
    String? idempotencyKey,
  ) async {
    final url = Uri.https(config.blinkPayApiUrl, path);

    final headers = <String, String>{
      'Authorization': 'Bearer $token',
      if (body != null) 'Content-Type': 'application/json',
      'idempotency-key': ?idempotencyKey,
    };

    final http.Response response;

    switch (method.toUpperCase()) {
      case 'GET':
        response = await _httpClient
            .get(url, headers: headers)
            .timeout(_apiRequestTimeout);
      case 'POST':
        response = await _httpClient
            .post(url, headers: headers, body: body)
            .timeout(_apiRequestTimeout);
      case 'DELETE':
        response = await _httpClient
            .delete(url, headers: headers)
            .timeout(_apiRequestTimeout);
      default:
        throw ArgumentError('Unsupported HTTP method: $method');
    }

    return response;
  }
}
