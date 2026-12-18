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
