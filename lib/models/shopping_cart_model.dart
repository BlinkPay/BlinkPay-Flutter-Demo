import 'package:flutter/material.dart';
import '../env.dart'; // Corrected import path for env.dart

/// Manages the state and logic for the shopping cart.
class ShoppingCartModel extends ChangeNotifier {
  /// The most the backend accepts in one order (`OrderStore.maxQuantity`).
  static const int maxQuantity = 99;

  int _quantity = 1;
  bool _imageLoaded = false;
  final double _unitPrice = double.tryParse(Environment.unitPrice) ?? 1.00;
  final TextEditingController _quantityController =
      TextEditingController(text: '1');

  int get quantity => _quantity;
  bool get imageLoaded => _imageLoaded;
  double get unitPrice => _unitPrice;
  TextEditingController get quantityController => _quantityController;
  double get total => _calculateTotal();

  ShoppingCartModel();

  @override
  void dispose() {
    _quantityController.dispose();
    super.dispose();
  }

  void setImageLoaded(bool loaded) {
    if (_imageLoaded != loaded) {
      _imageLoaded = loaded;
      notifyListeners();
    }
  }

  /// Calculates total cost
  double _calculateTotal() {
    return _unitPrice * _quantity;
  }

  /// Changes the quantity, keeping it from 1 to [maxQuantity]
  void changeQuantity(int change) {
    int currentVal = int.tryParse(_quantityController.text) ?? _quantity;
    _quantity = (currentVal + change).clamp(1, maxQuantity);
    _quantityController.text = _quantity.toString();
    // Move cursor to end after setting text programmatically
    _quantityController.selection = TextSelection.fromPosition(
        TextPosition(offset: _quantityController.text.length));
    notifyListeners(); // Notify UI about the change
  }

  /// Updates quantity based on text field input
  void updateQuantityFromTextField() {
    int? parsedValue = int.tryParse(_quantityController.text);
    if (parsedValue != null && parsedValue >= 1 && parsedValue <= maxQuantity) {
      if (_quantity != parsedValue) {
        _quantity = parsedValue;
        notifyListeners();
      }
    } else {
      // Revert text field to last valid quantity to keep UI and state in sync
      _quantityController.text = _quantity.toString();
      _quantityController.selection = TextSelection.fromPosition(
          TextPosition(offset: _quantityController.text.length));
    }
  }

  /// Resets the quantity to 1
  void reset() {
    _quantity = 1;
    _quantityController.text = '1';
    notifyListeners();
  }
}
