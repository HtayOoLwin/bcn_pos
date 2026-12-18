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
bank/QR payments, local receipt printing, stock reservations, multi-device
shift reconciliation and persisted quote preparation are future work.
Paid queued sales are durable in SQLite; do not delete application data.
Use a single device per user/profile for the pilot. No receipt is printed
by the offline save; the ERPNext invoice is available after sync.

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
login/restart without preparation, local printing and noncash payments remain
outside this phase. No stock reservation is made offline.
