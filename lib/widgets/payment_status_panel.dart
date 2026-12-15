import 'package:flutter/material.dart';

import '../managers/payment_manager.dart';

/// Shows where the payment is. A payment without a final outcome offers "Check
/// again" rather than OK, so the customer cannot dismiss it and pay twice.
class PaymentStatusPanel extends StatelessWidget {
  final PaymentState state;
  final String? message;
  final bool canCheck;
  final bool canCancel;
  final VoidCallback onCheck;
  final VoidCallback onCancel;
  final VoidCallback onDismiss;

  const PaymentStatusPanel({
    super.key,
    required this.state,
    required this.message,
    required this.canCheck,
    required this.canCancel,
    required this.onCheck,
    required this.onCancel,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    final text = message;
    if (state == PaymentState.idle ||
        state == PaymentState.starting ||
        text == null) {
      return const SizedBox.shrink();
    }
    final waiting =
        state == PaymentState.awaitingAuthorisation ||
        state == PaymentState.paymentProcessing;
    final unresolved = state == PaymentState.unresolved;

    return Card(
      color: _colour(state),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            if (waiting) ...[
              const CircularProgressIndicator(),
              const SizedBox(height: 12),
            ],
            Text(text, textAlign: TextAlign.center),
            if (canCheck)
              TextButton(
                onPressed: onCheck,
                child: Text(unresolved ? 'Check again' : 'Check now'),
              ),
            if (canCancel)
              TextButton(
                onPressed: onCancel,
                child: const Text('Cancel payment'),
              ),
            if (!waiting && !unresolved)
              TextButton(onPressed: onDismiss, child: const Text('OK')),
          ],
        ),
      ),
    );
  }

  Color _colour(PaymentState state) {
    switch (state) {
      case PaymentState.succeeded:
        return Colors.green.shade800;
      case PaymentState.failed:
        return Colors.red.shade900;
      default:
        return const Color(0xFF233994);
    }
  }
}
