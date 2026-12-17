import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../blinkpay_service.dart';
import '../models/payment_models.dart';
import '../models/shopping_cart_model.dart';
import '../utils/log.dart';
import '../utils/payment_error_helper.dart';

/// Where the payment flow is.
enum PaymentState {
  idle,
  starting,

  /// Waiting for the customer to approve the consent at the gateway or their
  /// bank. It is checked only once they are back in the app.
  awaitingAuthorisation,

  /// A payment exists; checking it until the bank settles it.
  paymentProcessing,

  /// The payment reached `AcceptedSettlementCompleted`.
  succeeded,

  /// Definitely not paid: rejected, expired, or never created.
  failed,

  /// The customer cancelled before approving and the consent was revoked.
  cancelled,

  /// We stopped checking without a final answer. Not a failure: the outcome
  /// is still to come, and the backend must keep tracking it.
  unresolved,
}

/// How often and how long the app checks. From the Blink Payments docs: not
/// while the customer is at their bank, then every second once they are back,
/// and a payment for a minute or two at most.
class PaymentTimings {
  final Duration pollInterval;

  /// How long to keep checking each time the customer comes back, and again
  /// once a payment exists. After that the state is [PaymentState.unresolved]
  /// and the outcome is left to the backend, or to the next return. A customer
  /// can take longer than this to approve, so a consent that is still waiting
  /// is never treated as failed.
  final Duration checkWindow;

  const PaymentTimings({
    this.pollInterval = const Duration(seconds: 1),
    this.checkWindow = const Duration(minutes: 2),
  });
}

class _Flow {
  final String orderId;
  final String consentId;
  final String total;
  final ConsentType type;

  /// One key per payment attempt, reused on every retry of the create call,
  /// including retries after the customer comes back to the app later.
  final String paymentIdempotencyKey;

  /// When the current check window ends.
  DateTime deadline;
  bool approved = false;
  String? paymentId;

  /// A payment may exist from the first create request on, even if no answer
  /// to it arrived.
  bool paymentRequested = false;
  bool requestedThisWindow = false;

  /// The payment request was refused. It is final once a read of the consent
  /// shows no payment.
  BlinkPayApiException? refusal;

  /// Once the customer has asked to cancel, the app never asks for a payment,
  /// even if the revoke fails.
  bool cancelRequested = false;
  bool cancelRefused = false;

  /// False while a cancel is being sent and once it has been answered.
  bool offerCancel = true;

  _Flow({
    required this.orderId,
    required this.consentId,
    required this.total,
    required this.type,
    required this.paymentIdempotencyKey,
    required this.deadline,
  });
}

/// Runs a payment from consent creation to a final outcome.
///
/// It never revokes a consent or reports a failure on its own while the
/// customer may still approve it or the payment is still in flight: only a
/// terminal status from Blink Payments ends the flow. When the app stops
/// checking first, the state is [PaymentState.unresolved].
class PaymentManager extends ChangeNotifier {
  final BlinkPayService _service;
  final ShoppingCartModel _cart;
  final Sleep _sleep;
  final DateTime Function() _now;
  final String Function() _newIdempotencyKey;
  final PaymentTimings timings;

  PaymentState _state = PaymentState.idle;
  String? _message;
  _Flow? _flow;

  /// Bumped whenever a flow starts or ends, so a check loop from an earlier
  /// flow stops at its next step.
  int _generation = 0;
  int? _trackingGeneration;
  bool _inBackground = false;

  PaymentManager({
    required BlinkPayService blinkPayService,
    required ShoppingCartModel cartModel,
    Sleep? sleep,
    DateTime Function()? clock,
    String Function()? newIdempotencyKey,
    this.timings = const PaymentTimings(),
  }) : _service = blinkPayService,
       _cart = cartModel,
       _sleep = sleep ?? Future<void>.delayed,
       _now = clock ?? DateTime.now,
       _newIdempotencyKey = newIdempotencyKey ?? (() => const Uuid().v4());

  PaymentState get state => _state;

  /// Customer-facing text for the current state.
  String? get message => _message;

  String? get consentId => _flow?.consentId;

  bool get isBusy =>
      _state == PaymentState.starting ||
      _state == PaymentState.awaitingAuthorisation ||
      _state == PaymentState.paymentProcessing;

  /// The customer can cancel only before the app asks for a payment: after
  /// that a payment may exist, and revoking the consent would not undo it.
  bool get canCancel {
    final flow = _flow;
    return flow != null &&
        flow.paymentId == null &&
        !flow.paymentRequested &&
        flow.offerCancel;
  }

  /// There is a payment without a final outcome and nothing is checking it.
  bool get canCheck => _flow != null && _trackingGeneration != _generation;

  /// Creates an order and consent, and returns the URL to open in the in-app
  /// browser, or null if it could not be created.
  ///
  /// Does nothing while an earlier payment has no final outcome, because that
  /// one may still complete and the customer would pay twice.
  Future<String?> start(ConsentType type) async {
    if (isBusy || _flow != null) return null;
    final generation = ++_generation;
    _flow = null;
    _setState(PaymentState.starting, null);

    try {
      final order = await _service.createOrder(_cart.quantity);
      final consent = await _service.createConsent(
        order.orderId,
        type,
        idempotencyKey: _newIdempotencyKey(),
      );
      if (generation != _generation) return null;

      _flow = _Flow(
        orderId: order.orderId,
        consentId: consent.consentId,
        total: order.total,
        type: type,
        paymentIdempotencyKey: _newIdempotencyKey(),
        deadline: _now(),
      );
      Log.info(
        'Consent ${consent.consentId} created for order ${order.orderId}',
      );
      _setState(PaymentState.awaitingAuthorisation, _waitingMessage(_flow!));
      return consent.redirectUri;
    } catch (e) {
      Log.error('Could not start payment', e);
      if (generation == _generation) {
        _setState(PaymentState.failed, PaymentErrorHelper.forError(e));
      }
      return null;
    }
  }

  /// The in-app browser could not be opened, so the customer never saw the
  /// consent. Nobody can approve it, and it expires on its own.
  void onBrowserFailed(Object error) {
    Log.error('Could not open the payment page', error);
    _endFlow(
      PaymentState.failed,
      'Could not open the payment page. No money has been taken.',
    );
  }

  /// The bank or gateway sent the customer back to the app. The return URL
  /// says nothing reliable about the outcome, even when it carries an
  /// `error`, so the status is read rather than assumed.
  void onReturnFromBank({String? consentId}) {
    if (consentId != null && consentId != _flow?.consentId) {
      Log.info('Ignoring return for another consent: $consentId');
      return;
    }
    checkNow();
  }

  /// The app came back to the foreground, perhaps from the banking app.
  void onAppResumed() => checkNow();

  /// The app went to the background, usually because the customer went to
  /// their bank. Checking stops until they come back.
  void onAppBackgrounded() => _inBackground = true;

  /// Checks the payment for another [PaymentTimings.checkWindow]. Also offered
  /// as a button, because closing the in-app browser does not always tell the
  /// app that the customer is back.
  void checkNow() {
    _inBackground = false;
    _startCheckWindow();
  }

  void _startCheckWindow() {
    final flow = _flow;
    if (flow == null) return;
    flow.deadline = _now().add(timings.checkWindow);
    // The return link and the resume usually arrive together: the second one
    // only extends the window.
    if (canCheck) flow.requestedThisWindow = false;
    if (_state == PaymentState.unresolved) {
      flow.paymentId == null
          ? _setState(PaymentState.awaitingAuthorisation, _waitingMessage(flow))
          : _setState(PaymentState.paymentProcessing, _processingMessage);
    }
    _ensureTracking();
  }

  /// The customer asked to cancel before approving. Revokes the consent so it
  /// cannot be approved later, then reads it to see how it ended: a payment
  /// may have been made with it first.
  Future<void> cancel() async {
    final flow = _flow;
    if (!canCancel || flow == null) return;
    _inBackground = false;
    flow.cancelRequested = true;
    flow.offerCancel = false;
    _setState(PaymentState.awaitingAuthorisation, _waitingMessage(flow));

    try {
      final result = await _service.revokeConsent(flow.orderId);
      flow.cancelRefused = result == RevokeResult.outcomeExists;
    } catch (e) {
      Log.error('Could not revoke consent ${flow.consentId}', e);
      flow.offerCancel = true;
    }
    if (flow != _flow || flow.paymentId != null) return;

    _setState(PaymentState.awaitingAuthorisation, _waitingMessage(flow));
    _startCheckWindow();
  }

  /// Clears a finished or cancelled payment. One without a final outcome stays
  /// on screen, so that the customer cannot pay for the same cart again.
  void dismiss() {
    if (isBusy || _flow != null) return;
    _endFlow(PaymentState.idle, null);
  }

  @override
  void dispose() {
    _generation++;
    _flow = null;
    super.dispose();
  }

  Future<void> _ensureTracking() async {
    if (_flow == null || _trackingGeneration == _generation) return;
    final generation = _generation;
    _trackingGeneration = generation;
    notifyListeners();
    try {
      await _track(generation);
    } finally {
      if (_trackingGeneration == generation) _trackingGeneration = null;
      if (!_isStale(generation)) notifyListeners();
    }
  }

  bool _isStale(int generation) => generation != _generation;

  Future<void> _track(int generation) async {
    final flow = _flow!;

    while (flow.paymentId == null) {
      var (:body, :error) = await _read(
        () => _service.getConsent(flow.orderId),
      );
      if (_isStale(generation)) return;
      if (error != null && !error.isTransient) {
        // Only this app asks for the payment, so if it has not, an order the
        // backend no longer knows cannot have been paid.
        return error.code == 'order_not_found' && !flow.paymentRequested
            ? _endFlow(PaymentState.failed, PaymentErrorHelper.forError(error))
            : _setState(PaymentState.unresolved, _unreadableMessage);
      }

      // First, whatever the consent's status: an approved consent can be
      // revoked after a payment was made with it.
      flow.paymentId = body?['payment_id'] as String?;
      if (flow.paymentId != null) break;

      final status = body?['status'] as String?;
      if (ConsentStatus.isFailed(status)) {
        final cancelled =
            flow.cancelRequested && status == ConsentStatus.revoked;
        return _endFlow(
          cancelled ? PaymentState.cancelled : PaymentState.failed,
          PaymentErrorHelper.forConsentStatus(status),
        );
      }
      final refusal = flow.refusal;
      if (body != null && refusal != null) {
        return _endFlow(
          PaymentState.failed,
          PaymentErrorHelper.forError(refusal),
        );
      }
      if (status == ConsentStatus.authorised ||
          status == ConsentStatus.consumed) {
        flow.approved = true;
        if (!flow.cancelRequested && !flow.requestedThisWindow) {
          error = await _createPayment(flow);
          if (_isStale(generation)) return;
          if (flow.paymentId != null) break;
          // The request may have used up the window, and the consent has to be
          // read after it to find the payment.
          flow.deadline = _now().add(timings.checkWindow);
        }
      }

      if (!await _waitForNextCheck(flow, generation, error?.retryAfter)) return;
    }

    _setState(PaymentState.paymentProcessing, _processingMessage);
    flow.deadline = _now().add(timings.checkWindow);

    while (!_inBackground) {
      final (:body, :error) = await _read(
        () => _service.getPayment(flow.orderId, flow.paymentId!),
      );
      if (_isStale(generation)) return;
      if (error != null && !error.isTransient) {
        return _setState(PaymentState.unresolved, _unreadableMessage);
      }

      final status = body?['status'] as String?;
      if (status == PaymentStatus.completed) {
        _cart.reset();
        return _endFlow(
          PaymentState.succeeded,
          'Payment of \$${flow.total} completed.',
        );
      }
      if (status == PaymentStatus.rejected) {
        return _endFlow(PaymentState.failed, PaymentErrorHelper.bankDeclined);
      }
      if (!await _waitForNextCheck(flow, generation, error?.retryAfter)) return;
    }
  }

  /// Waits until the next check is due. Returns false if checking must stop:
  /// the window is over (shown as unresolved), the flow has ended or the app
  /// is in the background.
  Future<bool> _waitForNextCheck(
    _Flow flow,
    int generation,
    Duration? retryAfter,
  ) async {
    final wait = retryAfter != null && retryAfter > timings.pollInterval
        ? retryAfter
        : timings.pollInterval;
    if (_now().add(wait).isAfter(flow.deadline)) {
      _setState(PaymentState.unresolved, _unresolvedMessage(flow));
      return false;
    }
    await _sleep(wait);
    return !_isStale(generation) && !_inBackground;
  }

  /// Creates the payment, reusing the flow's idempotency key. Leaves
  /// [_Flow.paymentId] null when the outcome is not known yet, and returns the
  /// error if there was one. The consent checks then look for the payment, and
  /// the request is sent again, with the same key, only in the next check
  /// window: the service has already retried it, so more attempts now would
  /// only add load.
  Future<BlinkPayApiException?> _createPayment(_Flow flow) async {
    flow.paymentRequested = true;
    flow.requestedThisWindow = true;
    notifyListeners();
    try {
      flow.paymentId = await _service.createPayment(
        flow.orderId,
        idempotencyKey: flow.paymentIdempotencyKey,
      );
      Log.info('Payment ${flow.paymentId} created');
    } on BlinkPayNetworkException catch (e) {
      Log.info('Payment create outcome unknown, will re-check: $e');
    } on BlinkPayApiException catch (e) {
      Log.info('Payment create not confirmed, will re-check: $e');
      // Not even a refusal proves that there is no payment: an earlier attempt
      // whose answer was lost may have made one. The next read of the consent
      // decides. 409 (an earlier request made or is making the payment) and
      // BP002 (the consent is used up, maybe by that payment) are not refusals.
      if (!e.isTransient && e.statusCode != 409 && e.code != 'BP002') {
        flow.refusal = e;
      }
      return e;
    }
    return null;
  }

  /// Reads a status. [body] is null when there was no usable answer.
  Future<({Map<String, dynamic>? body, BlinkPayApiException? error})> _read(
    Future<Map<String, dynamic>> Function() read,
  ) async {
    try {
      return (body: await read(), error: null);
    } on BlinkPayApiException catch (e) {
      Log.info('Status read failed: $e');
      return (body: null, error: e);
    } on BlinkPayNetworkException catch (e) {
      Log.info('Status read failed: $e');
      return (body: null, error: null);
    }
  }

  String _waitingMessage(_Flow flow) {
    if (flow.cancelRefused) {
      return 'This payment can no longer be cancelled. Checking its status.';
    }
    if (flow.cancelRequested) {
      return flow.offerCancel
          ? _notCancelledMessage
          : 'Cancelling the payment.';
    }
    if (flow.approved) {
      return 'Your bank has approved the payment. Checking that it went '
          'through.';
    }
    // The 28 days are the backend's AutoPay consent expiry.
    final ask = flow.type == ConsentType.enduring
        ? 'Approve AutoPay with your bank: up to \$${flow.total} each '
              'fortnight for 28 days, starting with a payment of '
              '\$${flow.total} now.'
        : 'Approve the payment of \$${flow.total} with your bank.';
    return '$ask You can switch to your banking app and come back here.';
  }

  String _unresolvedMessage(_Flow flow) {
    if (flow.paymentId != null) return _stillProcessingMessage;
    if (flow.cancelRequested && !flow.cancelRefused) {
      return flow.offerCancel
          ? _notCancelledMessage
          : _cancelUnconfirmedMessage;
    }
    return flow.approved ? _unconfirmedMessage : _noAnswerMessage;
  }

  static const String _noAnswerMessage =
      "We haven't heard back from your bank yet. If you have approved the "
      'payment, check again in a moment.';

  static const String _unconfirmedMessage =
      "Your bank has approved the payment, but we couldn't confirm it yet. "
      'Please check again before paying another way.';

  static const String _stillProcessingMessage =
      'Your bank is still processing the payment. You do not need to pay '
      'again: the merchant will confirm it once it completes.';

  static const String _cancelUnconfirmedMessage =
      "We've asked to cancel this payment, but couldn't confirm it yet. "
      'Please check again in a moment.';

  static const String _notCancelledMessage =
      "We couldn't cancel this payment yet. Please try cancelling it again.";

  static const String _processingMessage =
      'Payment submitted. Waiting for your bank to confirm it.';

  static const String _unreadableMessage =
      "We couldn't check this payment. Please check with the merchant "
      'before paying again.';

  void _endFlow(PaymentState state, String? message) {
    _generation++;
    _flow = null;
    _setState(state, message);
  }

  void _setState(PaymentState state, String? message) {
    if (_state == state && _message == message) return;
    _state = state;
    _message = message;
    Log.info('Payment state: $state');
    notifyListeners();
  }
}
