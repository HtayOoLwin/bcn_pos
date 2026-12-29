# BCN POS mixed cash v1 — test-site rollout

USD and KHR cash may settle one USD or KHR bill without changing customer currency, invoice prices, item quantities or stock. Same-currency checkout continues to post directly to the selected account. Cross-currency or USD+KHR split creates a standard POS Invoice paid by BCN POS Clearing and a paired native-currency Journal Entry in the same request/transaction. No explicit database commit. Offline payment persists the exact original price/tax, tender, rate and account mapping; sync uses the same UUID and historical posting date.

## Prerequisites (USD company and USD POS Profile)

- Company field `custom_default_pos_clearing_account` (Link to Account): enabled, non-group USD dedicated **Bank-type** clearing ledger under Current Assets; not a real bank balance, Cash or Receivable account. ERPNext v16 Mode of Payment filters and validates ledger types Bank/Cash/Receivable even for General modes. Keep Mode of Payment type General. Do not repurpose any live bank account.
- Mode of Payment: `BCN POS Clearing` (General, mapped to the Company clearing account), `Cash USD` and `Cash KHR` (Cash, distinct native-currency Cash accounts). Assign all three to the POS Profile. The clearing mode is hidden from cashiers and opening cash.
- Existing POS Invoice custom payment UUID (unique), tender details, exchange rate, change currency and amount fields; POS Opening Entry and POS Closing Entry native cash snapshot fields (Long Text); POS Closing Entry `custom_bcn_cash_snapshot` (Long Text). Preserve legacy data. A nonzero KHR opening must have its native snapshot.
- Cashier needs standard permission to create/submit POS Invoice and Journal Entry; no ignore_permissions. Verify account dimensions and journal permissions on the test site.
- Complete existing pending/failed sales and close any legacy clearing shift before deploying. Back up scripts and test in a separate site.

## Deployment order

1. Update/enable the four DocType Event scripts (names and events in files): `bcn_pos_clearing_invoice_submit_guard.py`, `bcn_pos_clearing_invoice_cancel_guard.py`, `bcn_pos_clearing_journal_cancel_guard.py`, `bcn_pos_clearing_closing_guard.py`. Do not enable duplicate scripts. Preserve the old legacy branch.
2. Update API `bcn_pos_shift`, then `bcn_pos_complete_payment`, `bcn_pos_sync_offline_sales`, `bcn_pos_offline_price_book`. All four guards and the shift API must be enabled with the mixed v1 marker before the checkout scripts advertise mixed cash. Merge any site-specific variations. Deploy all four API scripts together before testing the Bank-type clearing ledger, including offline sync. If changing the type of a clearing account, use an unused ledger; do not change a ledger with historical transactions without accounting review.
3. Update Flutter app, open a new shift, use Offline Data > Full price refresh for both currencies. Old cached books continue same-currency only until refreshed.

## Test examples (1 USD = 4100 KHR)

- USD bill $10: Cash USD $5 plus Cash KHR 20,500; zero change. POS Invoice paid $10 via clearing. JE Dr Cash USD 5; Dr Cash KHR 20,500 (USD 5); Cr USD Clearing 10. At consolidation, SI debits clearing $10; verify clearing net zero.
- KHR bill 41,000: same split, invoice stays KHR; check stock, income, clearing and currency amounts.
- Opposite currency only: USD bill $10 paid KHR 41,000; KHR bill 41,000 paid USD $10.
- Change: $10 bill paid $5 and KHR 25,000, return KHR 4,500. Physical net KHR 20,500.
- Normal same-currency sales before and after mixed sale, multiple sales per customer, USD and KHR customer profiles, promotion free rows, printer failure/reprint, retry after timeout and offline restart. Confirm exactly one invoice and one paired journal per mixed request.
- Close shift: physical USD/KHR counts include journal net cash; standard reconciliation remains tied to POS Invoice payment rows and auto-adds clearing. Verify both native and company currency GL, consolidated invoice, and zero clearing balance. The v2 closing cash snapshot stores physical counted rows separately from standard ERPNext payment reconciliation. Do not use the standard closing screen to bypass the guard.
- Offline: sync price books, test disconnect, accept split, print local receipt, reconnect, sync, compare journal and original saved tender. Change account mapping before sync: fail closed and retain outbox for administrator review.

## Intentional pilot limits

- Mixed cash supports the two named physical cash modes only; card/bank/QR mixtures and paired cancellation/returns are not supported. The standard same-currency flow remains.
- Change is only returned up to cash received in that denomination for this transaction. No drawer payout in an unreceived currency. Insufficient payment, midpoint rounding, unbalanced conversion are rejected.
- KHR mixed sales must be untaxed, with no extra discount/rounding and each net row exactly representable in USD cents, including existing same-customer unconsolidated sales. This avoids a stranded clearing balance during ERPNext merge. Other KHR bills continue same-currency checkout. Offline quotes can fail sync if the server configuration, stock, prior invoices or eligibility changes; retain the saved request, do not collect cash twice.
- Existing ERPNext print formats are not overwritten. Online invoice remarks record native gross tender and change. To display the two currencies in a custom invoice print, read the `custom_bcn_tender_details` mixed strategy's `received`, `change_currency`, `change_amount`, and `usd_to_khr` fields. For `SD POS Closing - 80mm Thermal`, use the version 2 `custom_bcn_cash_snapshot` rows and counted_native for the physical drawer report (not the standard clearing row). Verify the print format before production.
- No production deployment or live ledger verification is implied by the source changes.

## Troubleshooting disabled cash buttons

On the updated payment dialog, a disabled Cash USD/KHR button displays the first failed mixed cash prerequisite. On earlier clients, hover over the disabled button. Update `bcn_pos_complete_payment` and `bcn_pos_offline_price_book`; refresh offline price books. No eligibility checks have been relaxed. Check the exact Server Script document names (not merely API methods), marker, Company clearing account, the three POS Profile modes, account type/currency/mappings, fresh shift snapshot and cashier Journal Entry permission. KHR consolidation/rounding ineligibility is shown separately. If a previous app/API returns only "Payment account currency differs from invoice currency", verify that the modified scripts and current client are actually deployed.


## Profile split v2 (test rollout)

The new client advertises profile_split_version=2. The current v1 cash flow
and previously saved v1 outbox payloads continue to work. The new dynamic
split is advertised only after all four API scripts and all four guards
contain the v2 marker. Close old shifts and sync pending sales before updating.

- Configure only enabled Mode of Payment records assigned to the POS Profile.
  Cash must map to a native Cash ledger; Bank and General manual modes need a
  native Bank ledger. Only USD/KHR are supported; provider-dependent Phone
  modes remain unavailable. Use a distinct dedicated USD Bank-type ledger
  for the internal General clearing mode, never a cashier tender.
- Cashier confirms externally received bank/card/QR payment; offline confirmation
  is an attestation, not payment gateway verification. No automatic gateway
  charge or approval is attempted.
- Same-currency split makes POS Invoice payment rows directly. Cross-currency
  split uses a dedicated clearing payment and paired native Journal Entry;
  selected cross-currency methods must map to distinct ledgers. Change can
  only be deducted from one received cash method. No zero/negative tenders.
- USD and KHR amount precision and existing exact KHR consolidation requirements
  remain. Additional KHR methods other than Cash KHR require zero opening
  amounts for this pilot. Use the new closing screen for all mixed shifts;
  the physical per-mode count and historical base reconciliation are separate.
  Do not use standard cancel/return for new split transactions.
- Deploy the four guard scripts, then all four APIs, update Flutter and refresh
  offline data. Verify actual ERPNext posting, closing GL and consolidated
  clearing zeros, offline duplicate protection and receipt formats before
  production. No live deployment is implied.
- New mixed tender metadata is split_modes, split_received, split_net and
  change_mode; update custom print formats if they rely on v1-only cash keys.

## KHR rounded profile split (online checkout)
Deploy the updated bcn_pos_complete_payment, bcn_pos_sync_offline_sales,
bcn_pos_shift and BCN POS Clearing Invoice Submit Guard together. The updated
bcn_pos_offline_price_book adds better configuration diagnostics. A non-exact
KHR invoice such as 4,700 at 4,100 KHR/USD may use 0.50 USD + 2,650 KHR
or split eligible KHR modes, if native and base amounts both reconcile.
Each payment account's projected consolidated base and aggregate invoice base
must still reconcile. For example, two 4,700 KHR bills each posted as USD 1.15
may total USD 2.30 individually but USD 2.29 on consolidation; the second
payment is rejected before posting. Do not change the invoice amount or force
a write-off. Close the shift or use another compatible tender. Cached offline
quotes retain the stricter existing exact-cent eligibility until an offline
consolidation reservation strategy is implemented. Test actual ERPNext GL
and shift closing on a demo site before rollout.

For KHQR connected to a KHR Bank account, use Mode of Payment Type Bank
(or General), assign it in POS Profile, sync pending sales, and open a fresh
shift with a KHQR opening amount of zero. No payment provider is invoked.

## Online drawer change v1
Deploy the updated complete payment, sync offline sales, offline price book and
shift APIs, plus Clearing Invoice Submit Guard and Clearing Closing Guard.
The feature is offered only after all six scripts contain the release marker.
Use an ordinary BCN shift with native KHR counting and configured cash
accounts (not a legacy clearing opening); ensure the change drawer has actual
opening cash or prior recorded receipts. For cash tenders, a return in a
different drawer may produce a negative native net for that cash method.
Record the negative net as a Journal Entry credit, not a negative tender,
and keep the full invoice payable in the clearing POS payment. The submit
guard checks the opening and prior submitted sales, the signed journal lines,
the native equivalent and ledger base balance. No non-cash overpayment payout,
no automatic rounding write-off, no artificial tender. KHR 3100 / USD 1
returns KHR 1000; USD 0.75 / KHR 4100 returns USD 0.25; USD 0.75 / USD 1
can return KHR 1025 at 4100. Incompatible rounding or insufficient drawer
cash is rejected. Existing KHR consolidation guards still apply.
Online only: cached offline quotes do not offer the new drawer payout
until offline reservation and reconciliation are implemented. Test actual
ERPNext journal posting and close-shift GL before enabling in production.


## POS Profile rounded change policy (optional, online only)

Add the following Custom Fields to **POS Profile**:

| Label | Fieldname | Type | Default |
| --- | --- | --- | --- |
| Allow Rounded Currency Change | custom_bcn_allow_rounded_change | Check | 0 |
| Max Change Rounding (KHR) | custom_bcn_max_change_rounding_khr | Int | 20 |

Exact change is the default. Enable the checkbox and set a maximum of 1–100
KHR extra change per transaction. Invalid or absent configuration disables
rounded change. Deploy the four updated APIs and the Clearing Invoice Submit
and Closing Guards, all containing the BCN profile rounded change policy v1
marker, then restart the updated Flutter app. Offline checkout remains exact.

Rounded change is cash-only, nearest denomination, customer-favouring, and
base-neutral: never return less and do not introduce a write-off.
At 4100 KHR/USD, 45,100 KHR due and USD 10 + 4,500 KHR received:
return 400 KHR exactly, or USD 0.10 (410 KHR, 10 KHR extra) if the setting
allows it and all ledger/shift checks pass. The invoice records the actual
native amount and the signed KHR rounding difference in tender metadata;
closing reconciles the actual signed split_net. Test both currencies and
the closing GL in a test site before rollout.

## Mixed KHR consolidation fallback v2.2

Install the matching versions of the following five Server Scripts together:
- `bcn_pos_complete_payment`
- `bcn_pos_sync_offline_sales`
- `bcn_pos_shift`
- BCN POS Clearing Invoice Submit Guard (POS Invoice / Before Submit)
- BCN KHR Consolidated Rounding (Sales Invoice / Before Submit)

The fifth script includes the existing native-cash v1 logic and v2.2 mixed
cash/clearing handling. Do not downgrade it. The v2.2 proof must be deployed
on all five scripts. It is separate from the customer-facing rounded-change policy.

A single fully paid native KHR cash sale may follow already-submitted
clearing sales for the same customer, user, company, opening, currency,
exchange rate, receivable and accounting dimensions. The standard projection
is tried first. If it fails, v2.2 proves the cumulative base difference
from each source invoice's independently checked half-cent conversion error
and the final aggregate conversion error. The final Cash KHR base row may
still differ from its normal aggregate conversion by no more than one cent.
The original invoices, native cash, customer amount, clearing base and
submitted clearing journals do not change. The closing summary uses the
same proof and the Sales Invoice hook independently verifies source rows
before applying the base-only rounding. The linked Company USD Round Off
Account and Cost Center must be valid. Other unsupported cases remain blocked.
The pure-native-cash v1 rounding lane is not changed by v2.2.

Regression case: three KHR 3100 cash invoices, clearing invoices of KHR
21900 and 4700, followed by another KHR 3100 cash invoice.
Native cash 12400 KHR, clearing native 26600 KHR, original base 9.53 USD,
merged base 9.51 USD. Clearing remains 6.49 USD and final cash base is
3.02 USD, with a verified -0.02 USD cumulative adjustment. Do not increase
the customer-facing rounded change limit to address this separate issue.

Never delete a failed offline sale or alter its UUID, tender, historical
date, or opening reference. After script deployment retry the original
outbox entry. Actual ERPNext posting/GL and closing must be checked on
the test site; mock tests do not verify ERPNext consolidation internals.


## KHR row settlement v1 (online profile methods)

Deploy the same five checkout/shift/guard/rounding scripts with the
BCN KHR row settlement v1 marker. A verified untaxed one-cent row-rounded
KHR bill may use configured Cash USD, Cash KHR, KHQR or split methods.
Source item base amounts are preserved. The payable is the converted native
total. For a source group containing row-rounded invoices, every merged
payment-account base must equal its recorded source base, and the combined
payment base must equal the aggregate converted payable. Clearing journals
and bank payment balances are never adjusted. The source line rounding errors
prove the base-only revenue-to-payable difference. The Sales Invoice hook
checks all merged source rows before updating base_rounded_total and
base_rounding_adjustment; native invoice amounts remain unchanged.

Example: KHR 4800 + 12400 = 17200 at 4100 KHR/USD; item base 1.17 + 3.02
= 4.19 USD, payable 4.20 USD, base rounding +0.01 USD. Exact KHR KHQR,
cross-currency clearing, and compatible split tender are eligible. A split
whose independently converted payment bases total 4.19 instead of 4.20
is still rejected. Multiple clearing sales whose aggregated base differs
from the recorded clearing journals are also still rejected. These are
intentional safety constraints, not a blanket unrestricted mixed-payment
solution. Cached offline prices do not gain new eligibility; sync validates
the original tender and current group. Actual ERPNext posting and GL
reconciliation must be tested on the test site.
