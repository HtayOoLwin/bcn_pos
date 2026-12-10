# BCN POS — Phase 1

Native Flutter UI based on Super Duper POS V2.3. Overlay these files on the existing Flutter Windows project (keep its pubspec.yaml and windows/ folder). No additional packages required for this phase. Run `dart format lib`, `flutter analyze`, `flutter test`, `flutter run -d windows`.

Demo only: 30 items, 20 groups, five customers, barcode/code/name search, tracking selection, quantity, discount, paging, hold/recall, payment preview, receipt preview and keyboard shortcuts. State is in memory; payment details are not persisted. No actual payment processing, printer, ERPNext integration, customer creation, multi-UOM conversion, tax calculation, LAN/customer display or offline sync. UI is a close adaptation, not a pixel-tested clone. Uses BCN branding instead of the reference store logo. Starts with an empty cart.

## Architecture
- models.dart: immutable item, customer, line, basket models.
- catalog.dart: demo catalog behind a replaceable interface.
- controller.dart: cart rules and demo workflow.
- pos_widgets.dart / pos_dialogs.dart: presentation.
- core/: shared formatting and theme.

## ERPNext integration contract (next phase)
Use authenticated Frappe APIs; do not write directly to GL Entry, Stock Ledger Entry, or database tables. Obtain company, warehouse, price list, currency, payment modes, permissions and accounts from POS Profile and standard masters. Map item_code, uom, conversion_factor, qty, warehouse, rate, batch/serial references to the appropriate standard transaction fields. Select Sales Invoice or POS Invoice based on deployed workflow, including POS closing if POS Invoice is used. Server calculates/validates prices, taxes, stock, permissions, payment amounts and submits the document. Keep stable idempotency keys in a dedicated custom integration field, never reuse invoice names as client-generated IDs. Use server-authoritative rates and currency precision; demo fixed USD cents and KHR exchange rate are not production accounting. Implement persistent SQLite repository and sync/print queues separately, test at 250k SKUs. Do not use demo payment on live site.

Flutter SDK was not available in the generation environment; run the checks above on Windows before merging.
