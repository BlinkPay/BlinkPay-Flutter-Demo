import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:blinkpay_flutter_demo/managers/payment_manager.dart';
import 'package:blinkpay_flutter_demo/widgets/payment_status_panel.dart';

void main() {
  Future<void> pumpPanel(
    WidgetTester tester, {
    required PaymentState state,
    String? message = 'message',
    bool canCheck = false,
    bool canCancel = false,
    VoidCallback? onCheck,
    VoidCallback? onCancel,
    VoidCallback? onDismiss,
  }) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: PaymentStatusPanel(
          state: state,
          message: message,
          canCheck: canCheck,
          canCancel: canCancel,
          onCheck: onCheck ?? () {},
          onCancel: onCancel ?? () {},
          onDismiss: onDismiss ?? () {},
        ),
      ),
    ),
  );

  testWidgets('shows nothing when idle', (tester) async {
    await pumpPanel(tester, state: PaymentState.idle);

    expect(find.text('message'), findsNothing);
  });

  testWidgets('offers Cancel while waiting for the bank', (tester) async {
    var cancelled = false;
    await pumpPanel(
      tester,
      state: PaymentState.awaitingAuthorisation,
      canCancel: true,
      onCancel: () => cancelled = true,
    );

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('OK'), findsNothing);
    await tester.tap(find.text('Cancel payment'));
    expect(cancelled, isTrue);
  });

  testWidgets('an unresolved payment offers Check again, never OK', (
    tester,
  ) async {
    var checked = false;
    await pumpPanel(
      tester,
      state: PaymentState.unresolved,
      canCheck: true,
      onCheck: () => checked = true,
    );

    expect(find.text('OK'), findsNothing);
    await tester.tap(find.text('Check again'));
    expect(checked, isTrue);
  });

  testWidgets('a finished payment can be dismissed', (tester) async {
    var dismissed = false;
    await pumpPanel(
      tester,
      state: PaymentState.succeeded,
      onDismiss: () => dismissed = true,
    );

    expect(find.text('Check again'), findsNothing);
    await tester.tap(find.text('OK'));
    expect(dismissed, isTrue);
  });
}
