import 'package:flutter_test/flutter_test.dart';

import 'package:blinkpay_flutter_demo/models/shopping_cart_model.dart';

void main() {
  test('the quantity stays from 1 to the most the backend accepts', () {
    final cart = ShoppingCartModel();

    cart.changeQuantity(200);
    expect(cart.quantity, 99);
    cart.changeQuantity(-200);
    expect(cart.quantity, 1);

    cart.quantityController.text = '100';
    cart.updateQuantityFromTextField();
    expect(cart.quantity, 1);
    expect(cart.quantityController.text, '1');
  });
}
