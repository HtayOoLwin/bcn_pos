# Server Script: API / bcn_pos_complete_payment / Allow Guest = No
# POST only from the app. Clearing-account pilot for USD/KHR physical cash.
# Required custom field: POS Invoice.custom_bcn_payment_request_id (Data, Unique, No Copy).
# Use the same request_id for retries. Never call db.commit() here.
user = frappe.session.user
if user == "Guest":
    frappe.throw("Authentication required")

action = frappe.form_dict.get("action")
request_id = frappe.form_dict.get("request_id")
if not isinstance(request_id, str) or len(request_id) != 36 or not request_id.replace("-", "").isalnum():
    frappe.throw("Invalid payment request ID")
if action not in ("quote", "complete", "status"):
    frappe.throw("Invalid payment action")

profile = frappe.get_doc("POS Profile", frappe.form_dict.get("pos_profile"))
profile.check_permission("read")
assigned = False
for row in profile.applicable_for_users:
    if row.user == user:
        assigned = True
if not assigned or profile.disabled:
    frappe.throw("POS Profile access denied")

request_field = frappe.get_meta("POS Invoice").get_field("custom_bcn_payment_request_id")
if not request_field or not request_field.unique or request_field.fieldtype != "Data":
    frappe.throw("Configure unique Data field custom_bcn_payment_request_id on POS Invoice first")

existing = frappe.db.get_value("POS Invoice", {"custom_bcn_payment_request_id": request_id}, "name")
if existing:
    saved = frappe.get_doc("POS Invoice", existing)
    saved.check_permission("read")
    if saved.owner != user or saved.pos_profile != profile.name or saved.company != profile.company:
        frappe.throw("Payment request access denied")
    frappe.response["message"] = {
        "status": "Submitted" if saved.docstatus == 1 else "Review",
        "name": saved.name,
        "currency": saved.currency,
        "grand_total": saved.grand_total,
        "print_format": profile.get("print_format") or "Standard",
        "request_id": request_id
    }
elif action == "status":
    frappe.response["message"] = {"status": "Missing", "request_id": request_id}
else:
    opening = frappe.get_doc("POS Opening Entry", frappe.form_dict.get("opening_entry"))
    opening.check_permission("read")
    if opening.docstatus != 1 or opening.status != "Open" or opening.user != user or opening.pos_profile != profile.name or opening.company != profile.company:
        frappe.throw("Open shift required")
    if frappe.db.exists("POS Closing Entry", {"pos_opening_entry": opening.name, "docstatus": ["<", 2]}):
        frappe.throw("Shift closing has already started")

    if frappe.db.get_single_value("POS Settings", "invoice_type") == "Sales Invoice":
        frappe.throw("This payment API requires POS Invoice mode in POS Settings")

    company_currency = frappe.db.get_value("Company", profile.company, "default_currency")
    if profile.currency != "USD" or company_currency != "USD":
        frappe.throw("Clearing pilot requires USD company and POS Profile currency")

    # Fail closed unless deployment prerequisites are installed.
    for guard in ("BCN POS Clearing Invoice Submit Guard", "BCN POS Clearing Invoice Cancel Guard", "BCN POS Clearing Journal Cancel Guard", "BCN POS Clearing Closing Guard"):
        if not frappe.db.exists("Server Script", {"name": guard, "disabled": 0}):
            frappe.throw("Install enabled Server Script: " + guard)
    for fieldname in ("custom_bcn_tender_details", "custom_bcn_change_currency", "custom_bcn_change_amount", "custom_bcn_payment_exchange_rate"):
        if not frappe.get_meta("POS Invoice").get_field(fieldname):
            frappe.throw("Missing POS Invoice field: " + fieldname)
    if not opening.get("custom_bcn_cash_snapshot"):
        frappe.throw("Close the old shift and open a new multi-currency shift first")
    opening_data = json.loads(opening.custom_bcn_cash_snapshot)
    rate = frappe.utils.flt(opening_data.get("usd_to_khr"))
    current_rate = frappe.utils.flt(frappe.call("erpnext.setup.utils.get_exchange_rate",
        from_currency="USD", to_currency="KHR", transaction_date=frappe.utils.today(), args="for_selling"))
    if opening_data.get("version") != 1 or not (rate > 0) or rate != current_rate:
        frappe.throw("Exchange rate changed or opening snapshot invalid. Close and reopen shift.")
    clearing_mode = "BCN POS Clearing"
    clearing_account = frappe.db.get_value("Company", profile.company, "custom_default_pos_clearing_account")
    if not clearing_account:
        frappe.throw("Set Default POS Clearing Account in Company")
    clearing_mop = frappe.get_doc("Mode of Payment", clearing_mode)
    if not clearing_mop.enabled or clearing_mop.type != "General":
        frappe.throw("BCN POS Clearing must be an enabled General Mode of Payment")
    mapped = [row.default_account for row in clearing_mop.accounts if row.company == profile.company]
    if mapped != [clearing_account]:
        frappe.throw("BCN POS Clearing company mapping must match Company Default POS Clearing Account")
    clearing_info = frappe.db.get_value("Account", clearing_account, ["company", "account_currency", "root_type", "account_type", "is_group", "disabled"], as_dict=True)
    if not clearing_info or clearing_info.company != profile.company or clearing_info.account_currency != "USD" or clearing_info.root_type != "Asset" or clearing_info.account_type not in ("", None, "Current Asset") or clearing_info.is_group or clearing_info.disabled:
        frappe.throw("Invalid Company Default POS Clearing Account")

    customer = frappe.get_doc("Customer", frappe.form_dict.get("customer"))
    customer.check_permission("read")
    items = frappe.form_dict.get("items") or "[]"
    if isinstance(items, str):
        items = json.loads(items)
    if not isinstance(items, list) or not items or len(items) > 500:
        frappe.throw("Invalid cart items")
    invoice = frappe.get_doc({
        "doctype": "POS Invoice",
        "is_pos": 1,
        "company": profile.company,
        "pos_profile": profile.name,
        "customer": customer.name,
        "posting_date": frappe.utils.today(),
        "posting_time": frappe.utils.nowtime(),
        "currency": profile.currency,
        "selling_price_list": profile.selling_price_list,
        "set_warehouse": profile.warehouse,
        "custom_bcn_payment_request_id": request_id
    })
    invoice.check_permission("create")
    invoice.check_permission("submit")

    for row in items:
        qty = frappe.utils.flt(row.get("qty"))
        if not (0 < qty <= 1000000):
            frappe.throw("Invalid quantity")
        item = frappe.get_doc("Item", row.get("item_code"))
        item.check_permission("read")
        if item.disabled or not item.is_sales_item or item.has_variants or item.is_fixed_asset:
            frappe.throw("Invalid sales item")
        if item.has_serial_no or item.has_batch_no:
            frappe.throw("Serial and batch selection is not supported by this payment pilot")
        uom = row.get("uom")
        valid_uom = uom == item.stock_uom
        for conversion in item.uoms:
            if conversion.uom == uom:
                valid_uom = True
        if not valid_uom:
            frappe.throw("Invalid UOM")
        invoice.append("items", {
            "item_code": item.name, "qty": qty, "uom": uom,
            "warehouse": profile.warehouse
        })

    invoice.set_missing_values()
    invoice.calculate_taxes_and_totals()
    currency = invoice.currency
    if currency not in ("USD", "KHR"):
        frappe.throw("Only USD/KHR invoice currencies are supported")
    precision = 0 if currency == "KHR" else 2
    actual_total = frappe.utils.flt(invoice.rounded_total or invoice.grand_total)
    total = frappe.utils.flt(actual_total, precision)
    if not (0 < total <= 1000000000000) or total != actual_total:
        frappe.throw("Invoice payable amount has unsupported currency precision")
    conversion = frappe.utils.flt(invoice.conversion_rate)
    if not (conversion > 0) or (currency == "USD" and conversion != 1) or (currency == "KHR" and abs(conversion * rate - 1) > 0.00001):
        frappe.throw("Invoice conversion rate differs from the shift rate")
    base_total = frappe.utils.flt(invoice.base_rounded_total or invoice.base_grand_total, 2)
    if base_total != frappe.utils.flt(total * conversion, 2) or base_total != frappe.utils.flt(total if currency == "USD" else total / rate, 2):
        frappe.throw("Invoice base total differs from cash exchange calculation")

    # Native clearing mode belongs to the standard invoice; physical cash is a JE.
    accounts = {clearing_mode: clearing_account}
    for payment in invoice.payments:
        mode = payment.mode_of_payment
        payment.amount = 0
        if mode in ("Cash USD", "Cash KHR"):
            account = frappe.db.get_value("Account", payment.account, ["company", "account_currency", "root_type", "account_type", "is_group", "disabled"], as_dict=True)
            expected_currency = "USD" if mode == clearing_mode else mode[-3:]
            if not account or account.company != profile.company or account.root_type != "Asset" or account.account_currency != expected_currency or account.is_group or account.disabled:
                frappe.throw("Invalid account for " + mode)
            if mode == clearing_mode and (payment.type != "General" or account.account_type not in ("", None, "Current Asset")):
                frappe.throw("Clearing requires General mode and a non-party USD asset account")
            if mode != clearing_mode and (payment.type != "Cash" or account.account_type != "Cash"):
                frappe.throw("Cash mode must use a Cash account: " + mode)
            accounts[mode] = payment.account
    if set(accounts.keys()) != set(("Cash USD", "Cash KHR", clearing_mode)) or len(set(accounts.values())) != 3:
        frappe.throw("Configure distinct Cash USD, Cash KHR and BCN POS Clearing accounts")
    if opening_data.get("accounts") != accounts:
        frappe.throw("Payment accounts changed during shift. Close and reopen shift.")

    if action == "quote":
        frappe.response["message"] = {"status": "Ready", "request_id": request_id, "currency": currency,
            "payable": total, "base_payable": base_total, "usd_to_khr": rate,
            "modes": ["Cash USD", "Cash KHR"]}
    else:
        expected_total = frappe.utils.flt(frappe.form_dict.get("expected_total"))
        if expected_total != total or frappe.form_dict.get("expected_currency") != currency or frappe.utils.flt(frappe.form_dict.get("expected_rate")) != rate:
            frappe.throw("Invoice amount, currency or exchange rate changed. Reopen Payment.")
        tenders = frappe.form_dict.get("tenders") or "{}"
        if isinstance(tenders, str):
            tenders = json.loads(tenders)
        if not isinstance(tenders, dict) or not tenders or not set(tenders.keys()).issubset(set(("Cash USD", "Cash KHR"))):
            frappe.throw("Choose a supported cash payment method")
        cash = {"USD": 0, "KHR": 0}
        for mode in tenders:
            native = tenders[mode]
            digits = 0 if mode == "Cash KHR" else 2
            if not isinstance(native, (int, float)) or isinstance(native, bool) or not (0 < native <= 1000000000000) or native != frappe.utils.flt(native, digits):
                frappe.throw("Invalid native tender amount")
            cash[mode[-3:]] = native
        received = cash["USD"] + cash["KHR"] / rate if currency == "USD" else cash["USD"] * rate + cash["KHR"]
        # Allow floating-point noise only, not an actual short payment.
        if received + 0.00000001 < total:
            frappe.throw("Insufficient payment")
        change_currency = frappe.form_dict.get("change_currency")
        if change_currency not in ("USD", "KHR"):
            frappe.throw("Choose USD or KHR change currency")
        excess = max(0, received - total)
        if currency != change_currency:
            excess = excess * rate if change_currency == "KHR" else excess / rate
        change = frappe.utils.flt(excess, 0 if change_currency == "KHR" else 2)
        if change != frappe.utils.flt(frappe.form_dict.get("change_amount")):
            frappe.throw("Change calculation differs. Reopen Payment.")
        net = {"USD": cash["USD"] - (change if change_currency == "USD" else 0),
            "KHR": cash["KHR"] - (change if change_currency == "KHR" else 0)}
        if frappe.utils.flt(frappe.utils.flt(net["USD"], 2) + frappe.utils.flt(net["KHR"] / rate, 2), 2) != base_total:
            frappe.throw("Change rounding does not balance in USD. Use exact payment or another change currency.")

        # Standard consolidation groups by customer, not exchange rate. Reject
        # a different rate/currency for the same customer's unconsolidated sales.
        prior_filters = {"owner": user, "pos_profile": profile.name, "docstatus": 1,
            "consolidated_invoice": ["is", "not set"], "customer": customer.name}
        for old in frappe.get_list("POS Invoice", filters=prior_filters,
                fields=["name", "currency", "conversion_rate", "base_paid_amount", "paid_amount", "custom_bcn_tender_details"], limit_page_length=0):
            if old.currency != currency or frappe.utils.flt(old.conversion_rate) != conversion or not old.custom_bcn_tender_details:
                frappe.throw("Close/reconcile existing customer POS invoices before changing currency or rate")
            old_details = json.loads(old.custom_bcn_tender_details)
            if old_details.get("strategy") != "bcn_clearing_v1" or old_details.get("accounts") != accounts:
                frappe.throw("Earlier invoice uses another clearing configuration")
        # Check native cash availability when paying change in another currency.
        if net["USD"] < 0 or net["KHR"] < 0:
            available = dict(opening_data.get("native", {}))
            for old in frappe.get_list("POS Invoice", filters={"owner": user, "pos_profile": profile.name,
                    "docstatus": 1, "consolidated_invoice": ["is", "not set"]},
                    fields=["custom_bcn_tender_details"], limit_page_length=0):
                if not old.custom_bcn_tender_details:
                    frappe.throw("Cannot verify available native cash; legacy invoice in shift")
                old_details = json.loads(old.custom_bcn_tender_details)
                if old_details.get("opening_entry") != opening.name:
                    frappe.throw("Cannot verify native cash from another shift")
                for unit in ("USD", "KHR"):
                    mode = "Cash " + unit
                    available[mode] = frappe.utils.flt(available.get(mode)) + frappe.utils.flt(old_details["net"][unit])
            for unit in ("USD", "KHR"):
                if frappe.utils.flt(available.get("Cash " + unit) + net[unit], 0 if unit == "KHR" else 2) < 0:
                    frappe.throw("Not enough " + unit + " cash in drawer for change")

        # Pay the standard invoice in its own currency through a USD clearing
        # account. Actual gross tender and change remain in native amounts.
        invoice.set("payments", [])
        invoice.append("payments", {"mode_of_payment": clearing_mode, "account": clearing_account, "type": "General", "amount": total})
        details = {"strategy": "bcn_clearing_v1", "request_id": request_id,
            "opening_entry": opening.name, "accounts": accounts, "usd_to_khr": rate,
            "invoice_currency": currency, "invoice_payable": total, "base_payable": base_total,
            "received": cash, "change_currency": change_currency, "change_amount": change, "net": net}
        invoice.custom_bcn_tender_details = json.dumps(details)
        invoice.custom_bcn_change_currency = change_currency
        invoice.custom_bcn_change_amount = change
        invoice.custom_bcn_payment_exchange_rate = rate
        invoice.insert()
        if invoice.currency != currency or frappe.utils.flt(invoice.conversion_rate) != conversion or frappe.utils.flt(invoice.rounded_total or invoice.grand_total) != total or frappe.utils.flt(invoice.paid_amount, precision) != total or frappe.utils.flt(invoice.base_paid_amount, 2) != base_total or invoice.change_amount:
            frappe.throw("Invoice changed during validation")

        journal = frappe.get_doc({"doctype": "Journal Entry", "voucher_type": "Journal Entry",
            "company": profile.company, "posting_date": invoice.posting_date, "multi_currency": 1,
            "custom_remark": 1, "user_remark": "BCN POS Clearing: " + invoice.name + " / " + request_id})
        journal.check_permission("create")
        journal.check_permission("submit")
        for unit in ("USD", "KHR"):
            value = frappe.utils.flt(net[unit], 0 if unit == "KHR" else 2)
            if value:
                journal.append("accounts", {"account": accounts["Cash " + unit], "account_currency": unit,
                    "exchange_rate": 1 if unit == "USD" else 1 / rate,
                    "debit_in_account_currency": max(value, 0), "credit_in_account_currency": max(-value, 0),
                    "cost_center": invoice.cost_center, "project": invoice.project})
        journal.append("accounts", {"account": accounts[clearing_mode], "account_currency": "USD",
            "exchange_rate": 1, "credit_in_account_currency": base_total,
            "cost_center": invoice.cost_center, "project": invoice.project})
        journal.insert()
        journal.validate_total_debit_and_credit()
        # Verify native values and exact base-currency amounts after validation.
        for line in journal.accounts:
            if line.account == accounts[clearing_mode]:
                if line.credit_in_account_currency != base_total or line.credit != base_total or line.debit:
                    frappe.throw("Clearing journal credit mismatch")
            else:
                unit = line.account_currency
                if unit not in net or line.account != accounts["Cash " + unit] or frappe.utils.flt(line.debit_in_account_currency - line.credit_in_account_currency, 0 if unit == "KHR" else 2) != frappe.utils.flt(net[unit], 0 if unit == "KHR" else 2):
                    frappe.throw("Journal native amount changed")
                if frappe.utils.flt(line.debit - line.credit, 2) != frappe.utils.flt(net[unit] if unit == "USD" else net[unit] / rate, 2):
                    frappe.throw("Journal company currency amount changed")
        journal.submit()
        details["journal_entry"] = journal.name
        invoice.custom_bcn_tender_details = json.dumps(details)
        invoice.save()
        invoice.submit()
        if invoice.docstatus != 1 or journal.docstatus != 1 or invoice.currency != currency or frappe.utils.flt(invoice.rounded_total or invoice.grand_total) != total or frappe.utils.flt(invoice.paid_amount, precision) != total or frappe.utils.flt(invoice.base_paid_amount, 2) != base_total or invoice.change_amount or invoice.outstanding_amount:
            frappe.throw("Clearing payment validation failed")
        frappe.response["message"] = {"status": "Submitted", "name": invoice.name,
            "currency": currency, "grand_total": invoice.grand_total,
            "journal_entry": journal.name, "print_format": profile.get("print_format") or "Standard",
            "request_id": request_id}
