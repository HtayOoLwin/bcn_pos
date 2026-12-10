String grouped(int n) =>
    n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');
String money(int cents, String currency) => currency == 'KHR'
    ? '៛ ${grouped(cents * 41)}'
    : '\$${grouped(cents ~/ 100)}.${(cents % 100).toString().padLeft(2, '0')}';
String otherMoney(int cents, String currency) =>
    money(cents, currency == 'USD' ? 'KHR' : 'USD');
