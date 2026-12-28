# Offline cash pilot — pos-offline

## Deploy on a TEST site before using the app
1. Install/update API Server Script `bcn_pos_sync_offline_sales` from
   `docs/bcn_pos_sync_offline_sales.py` (Allow Guest unchecked).
2. Ensure POS Settings uses POS Invoice, an assigned enabled USD POS Profile
   and USD company, an open POS Opening Entry, valid USD/KHR selling exchange
   rate, and a Cash mode whose payment account currency matches the invoice.
3. Ensure POS Invoice has the unique Data / No Copy field
   `custom_bcn_payment_request_id`, and the existing tender details,
   change currency/amount and payment exchange rate custom fields.
4. Existing item sync, totals preview and online checkout scripts are unchanged.
   Do not replace the site's working versions with historical docs.

## Test
1. Sign in online, open a shift, sync items and customers.
2. Select a customer, scan cart items, wait for **Offline quote ready**.
3. Disconnect the network, wait for **Offline**, press F8.
4. Enter cash in the invoice currency, click Save Offline Cash.
5. Confirm the confirmation and Pending sales (1), cart clears.
6. Try Close Shift: it must be blocked; restart only after verifying the local
   save, reconnect and sign in to the same profile/user/site if necessary.
7. Restore network. Auto sync or Pending sales > Sync Now should submit a
   single POS Invoice, then pending count should become zero.
8. Interrupt sync/retry: same request ID should find the original invoice.
9. Change a price/tax/account before sync: sale must remain pending/failed for
   administrator review, not silently reprice or create a second invoice.

## Scope and restrictions
The first pilot uses a read-only ERPNext quote for the exact customer and
ordered cart (items, UOM, quantities, currency, shift). Quotes are retained
in memory for at most 30 minutes and never across the server's midnight.
Previously prepared identical carts may be recalled by scanning the same
items in the same order. A new unquoted cart, changed quantity, changed
customer, unsupported tax/price condition or stale quote cannot be paid
offline. Arbitrary new-cart offline pricing, offline launch/login, credit,
bank/QR payments, stock reservations, multi-device
shift reconciliation and persisted quote preparation are future work.
Paid queued sales are durable in SQLite; do not delete application data.
Use a single device per user/profile for the pilot. A local receipt can be
printed after the durable offline save; the ERPNext invoice is available after sync.

## Offline Hold / Recall
- F4 saves the unpaid cart locally, even if the exact total is not verified.
  Unknown totals are shown as not verified, not zero.
- F5 recalls eligible unpaid holds on the same device. Older holds or holds
  with attempted online payment require online status verification once.
- For an eligible recalled cart with a valid exact quote, F8 saves offline cash
  with the original hold UUID. A new/unquoted or expired cart remains unpaid
  until ERPNext confirms a fresh quote.
- Pending, failed and synced offline sales all prevent recall of the same UUID.
  Holds continue using the existing persistent secure-storage format; the
  SQLite outbox also protects against a crash before hold cleanup.

### Hold / recall test
1. Scan an online cart and wait for Offline quote ready, disconnect, F4 Hold.
2. F5 Recall, verify items/customer/quantities, F8 save offline cash.
3. Verify the hold disappears, Pending sales increases once, and reconnect
   syncs one invoice. After restart the paid hold must not reappear.
4. Disconnect and create a new unquoted cart, F4 and F5 must work; F8 must
   remain disabled until connected and priced.
5. For an existing legacy hold, reconnect, recall and hold once after server
   shows Missing; it can then be recalled offline.

## General offline price book (new carts)
Install the additional authenticated API Server Script `bcn_pos_offline_price_book`
from `docs/bcn_pos_offline_price_book.py`. Existing online checkout and offline
sync API remain installed. Open a shift online, sync items and customers,
and wait for Offline prices ready. The app prepares the selected customer and
Walk In USD / Walk In KHR automatically. To pre-prepare another customer,
select that customer online and wait for the price book. Tap Sync offline prices
for manual refresh. Books are per customer/shift, in memory for up to eight
hours and only on the server's original posting date.

New eligible carts can be paid offline repeatedly; USD/KHR uses the actual
customer selling price list, not currency-converted item prices. Supports
unconditional single Item Price per stock UOM and exclusive On Net Total tax.
Active selling Pricing Rules, Sales Tax Rules, automatic discounts, batch/serial
items, alternate UOM, ambiguous prices or midpoint rounding need an exact
server quote. Unprepared customers cannot authorize offline payment. A
configuration/price change on reconnect can leave an offline sale pending
review rather than silently changing the received cash or invoice. Offline
login/restart without preparation and noncash payments remain
outside this phase. No stock reservation is made offline.


## Local offline receipt
- No new ERPNext API or server print format is required. The app renders a
  local PDF from the persisted payment snapshot using Flutter text shaping.
  It uses the existing USB/paired Bluetooth queue or direct LAN Wi-Fi printer.
- Select 58/80 mm, printer and Auto Print in Printer Settings. After saving
  offline cash, auto print sends the local receipt if enabled. If disabled,
  press F10. Print failure does not reverse or repeat payment.
- F10 reprints the most recent receipt; after restarting and reopening the
  current shift, the latest local receipt can be restored from SQLite.
  Pending Sales also has a reprint button for each pending sale. F9 History
  lists the latest 100 local receipts in the current shift, including synced
  sales. Reprints use the saved payload, with a linked POS Invoice reference
  when SQLite has a verified sync result. Older sales without saved item names
  continue to show item codes. New receipts also record cashier and shift.
- Receipts use the original snapshot quantities, rates, free-item rows,
  amounts, tax/discount, currency, actual tender and change. They are labeled
  local payment records, not ERPNext invoices, and use the full request UUID.
  Manual reprints are labeled COPY. Sync does not auto-print a duplicate.
- Receipt design is local, not a downloaded ERPNext print format. Khmer and
  other complex-script rendering depends on installed system fonts.
  USB/Bluetooth paper cutting is controlled by the OS driver; direct Wi-Fi
  uses the existing cutter setting. A LAN printer needs local connectivity
  even when the Internet is unavailable.

### Offline receipt test
1. Test the printer in Printer Settings, enable Auto Print, open a shift.
2. Prepare USD and KHR prices. Enable Offline Test mode, scan items and pay
   using cash; verify the printed item rates and currency from Item Price
   and the tender/change. Test a free-item cart if pricing supports it.
3. Repeat with Auto Print off, then use F10. Try with the printer disconnected;
  the sale must stay paid and pending; reconnect and use Reprint.
4. Print an older Pending Sale, including after reconnect, without collecting
   cash again. Sync all sales and verify no second print is sent automatically.
5. Test a long receipt and Khmer item names on the actual thermal printer.


## Receipt configuration sync and PDF archive
1. Install authenticated **API** Server Script `bcn_pos_receipt_config` from
   `docs/bcn_pos_receipt_config.py`, Allow Guest unchecked. Cashier must have
   read access to the assigned POS Profile and its Company. Existing payment
   scripts are unchanged.
2. In Offline Data, select Sync offline data. The Receipt print configuration
   row reports the ERPNext print format name/revision, last sync, logo and
   any errors. PNG/JPEG Company logo files up to 512 KB are fetched only
   from same-site /files or /private/files URLs; unavailable logos use text.
3. The local BCN thermal v1 layout uses cached company branding (company
   name, phone, email, website, tax ID when available). It does not execute
   arbitrary ERPNext Jinja/HTML/CSS or reproduce custom format layouts.
   A missing config/API leaves the existing default local receipt usable.
4. New sales embed the current branding configuration in the durable
   local_receipt snapshot. Sync omits this device-only metadata. A later
   config refresh must not change old sale receipts.
5. Local PDFs are archived in SQLite by site/user/company/profile, request
   ID, paper width and original/copy variant (including verified invoice
   reference for synced copies). Auto Print off still attempts to archive
   the original after the durable payment save. Print failures never repeat
   payment. An archive error can fall back to local snapshot rendering.
6. Test on Shop2: sync receipt config, go offline, save a USD and KHR sale,
   restart/reopen the shift online, use F9/F10. Change company branding and
   resync; the previous local copy must retain the old branding. Confirm
   the archive remains after sync and there is no new invoice on reprint.
   58/80 mm rendering and Khmer logo/text alignment need physical tests.
