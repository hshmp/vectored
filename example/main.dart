import 'package:vectored/vectored.dart';

void main() {
  final product = Column.strings('product');
  final price = Column.doubles('price');
  final qty = Column.ints('qty');

  // a table with typed columns
  final sales = DataFrame.of([
    product.of(['tea', 'coffee', 'cake']),
    price.of([3.5, 4.0, 5.25]),
    qty.of([10, 7, 3]),
  ]);

  // totals stay current as rows change, without recounting
  print(sales.sum(qty)); // 20
  sales.add((row) => row
    ..set(product, 'juice')
    ..set(price, 2.75)
    ..set(qty, 12));
  sales.deleteRow(0);
  print(sales.sum(qty)); // 22

  // column maths and filters
  final revenue = price * qty;
  print(sales.sum(revenue)); // 76.75
  print(sales.filter(price.gt(3.0)).values(product)); // [coffee, cake]

  // a live sorted index answers top-n at any time
  final byPrice = sales.index(price);
  print(byPrice.highest(1)); // the most expensive row
}
