# Server Script: API / bcn_pos_complete_payment / Allow Guest = No
# Same-currency cash checkout. Change is informational; net invoice payment only.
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
        frappe.throw("This version requires USD company and POS Profile currency")

    if opening.get("custom_bcn_cash_snapshot"):
        snapshot = json.loads(opening.custom_bcn_cash_snapshot)
        if snapshot.get("version") == 1:
            frappe.throw("Close legacy clearing shift before using same-currency checkout")
    rate = frappe.utils.flt(frappe.call("erpnext.setup.utils.get_exchange_rate",
        from_currency="USD", to_currency="KHR", transaction_date=frappe.utils.today(), args="for_selling"))
    if not (rate > 0):
        frappe.throw("Valid USD/KHR exchange rate required")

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
        frappe.throw("Invoice conversion rate differs from the selling exchange rate")
    # Selling prices and invoice amounts stay in the selected price-list currency.
    # Only company-currency accounting uses the exchange rate.
    invoice_base_total = frappe.utils.flt(invoice.base_rounded_total or invoice.base_grand_total, 2)
    base_by_conversion = frappe.utils.flt(total * conversion, 2)
    base_by_cash_rate = frappe.utils.flt(total if currency == "USD" else total / rate, 2)
    base_total = base_by_conversion
    base_rounding_difference = frappe.utils.flt(invoice_base_total - base_total, 2)
    round_off_account = ""
    round_off_cost_center = ""
    proven_line_rounding = False
    if (currency == "KHR" and abs(base_rounding_difference) == 0.01
            and base_by_conversion == base_by_cash_rate and invoice.items and not invoice.taxes
            and not frappe.utils.flt(invoice.discount_amount)
            and not frappe.utils.flt(invoice.get("additional_discount_percentage"))
            and not frappe.utils.flt(invoice.rounding_adjustment)
            and not frappe.utils.flt(invoice.get("base_rounding_adjustment"))
            and not frappe.utils.flt(invoice.get("write_off_amount"))
            and not frappe.utils.flt(invoice.get("base_write_off_amount"))
            and frappe.utils.flt(invoice.total) == total
            and frappe.utils.flt(invoice.net_total) == total
            and frappe.utils.flt(invoice.grand_total) == total
            and frappe.utils.flt(invoice.base_net_total, 2) == invoice_base_total
            and frappe.utils.flt(invoice.base_grand_total, 2) == invoice_base_total):
        sum_net = 0
        sum_base = 0
        proven_line_rounding = True
        for line in invoice.items:
            net = frappe.utils.flt(line.net_amount)
            line_base = frappe.utils.flt(line.base_net_amount, 2)
            if (frappe.utils.flt(line.amount) != net
                    or frappe.utils.flt(line.discount_percentage)
                    or frappe.utils.flt(line.discount_amount)
                    or line_base != frappe.utils.flt(net * conversion, 2)
                    or frappe.utils.flt(line.base_amount, 2) != line_base):
                proven_line_rounding = False
            sum_net = sum_net + net
            sum_base = sum_base + line_base
        if (frappe.utils.flt(sum_net, precision) != total
                or frappe.utils.flt(sum_base, 2) != invoice_base_total):
            proven_line_rounding = False

    if proven_line_rounding:
        # Keep the legacy snapshot base_payable as the cash conversion.
        # ERPNext must retain its own row-rounded base total; never overwrite it,
        # reduce the KHR receipt, or silently write off an outstanding balance.
        round_off = frappe.db.get_value("Company", profile.company,
            ["round_off_account", "round_off_cost_center"], as_dict=True)
        if round_off:
            round_off_account = round_off.round_off_account or ""
            round_off_cost_center = round_off.round_off_cost_center or ""
        round_account = frappe.db.get_value("Account", round_off_account,
            ["company", "account_currency", "root_type", "is_group", "disabled"], as_dict=True) if round_off_account else None
        round_center = frappe.db.get_value("Cost Center", round_off_cost_center,
            ["company", "is_group"], as_dict=True) if round_off_cost_center else None
        if (not round_account or round_account.company != profile.company
                or round_account.account_currency != "USD" or round_account.root_type not in ("Income", "Expense")
                or round_account.is_group or round_account.disabled
                or not round_center or round_center.company != profile.company or round_center.is_group):
            frappe.throw("Configure a valid USD Round Off Account and Round Off Cost Center on the Company before syncing a row-rounded KHR sale")

    if base_by_conversion != base_by_cash_rate or (invoice_base_total != base_total and not proven_line_rounding):
        frappe.throw("Invoice base total differs from cash exchange calculation")

    modes = []
    mode_details = {}
    for row in profile.payments:
        mode_name = row.mode_of_payment
        if mode_name == "BCN POS Clearing" or mode_name in modes:
            continue
        modes.append(mode_name)
        mode_details[mode_name] = {"enabled": False, "currency": currency, "type": "", "reason": "Missing valid payment account"}
    for payment in invoice.payments:
        mode_name = payment.mode_of_payment
        if mode_name not in mode_details:
            continue
        account = frappe.db.get_value("Account", payment.account, ["company", "account_currency", "root_type", "is_group", "disabled"], as_dict=True) if payment.account else None
        info = mode_details[mode_name]
        info["type"] = payment.type or ""
        info["account"] = payment.account
        if account:
            info["currency"] = account.account_currency
        if not account or account.company != profile.company or account.root_type != "Asset" or account.is_group or account.disabled:
            continue
        if base_rounding_difference and payment.type != "Cash":
            info["reason"] = "Row-rounded KHR invoices require cash payment"
            continue
        if payment.type == "Phone":
            info["reason"] = "Requires payment provider confirmation"
            continue
        if account.account_currency != currency:
            info["reason"] = "Payment account currency differs from invoice currency"
            continue
        info["enabled"] = True
        info["reason"] = ""
    if not modes:
        frappe.throw("No payment methods configured in POS Profile")

    if action == "quote":
        frappe.response["message"] = {"status": "Ready", "request_id": request_id, "currency": currency,
            "payable": total, "base_payable": base_total, "usd_to_khr": rate, "modes": modes, "mode_details": mode_details}
    else:
        if frappe.utils.flt(frappe.form_dict.get("expected_total")) != total or frappe.form_dict.get("expected_currency") != currency or frappe.utils.flt(frappe.form_dict.get("expected_rate")) != rate:
            frappe.throw("Invoice amount, currency or exchange rate changed. Reopen Payment.")
        tenders = frappe.form_dict.get("tenders") or "{}"
        if isinstance(tenders, str):
            tenders = json.loads(tenders)
        if not isinstance(tenders, dict) or len(tenders) != 1:
            frappe.throw("Select exactly one payment method")
        mode = list(tenders.keys())[0]
        info = mode_details.get(mode)
        if not info or not info["enabled"]:
            frappe.throw(info["reason"] if info else "Payment method not configured in POS Profile")
        account_name = info["account"]
        payment_type = info["type"]
        received = tenders[mode]
        if not isinstance(received, (int, float)) or isinstance(received, bool) or not (total <= received <= 1000000000000) or received != frappe.utils.flt(received, precision):
            frappe.throw("Invalid or insufficient tender")
        excess = frappe.utils.flt(received - total, precision)
        if payment_type != "Cash" and excess:
            frappe.throw("Non-cash payments must equal the invoice total")
        change_currency = frappe.form_dict.get("change_currency") or currency
        if change_currency not in ("USD", "KHR"):
            frappe.throw("Invalid change currency")
        if base_rounding_difference and (payment_type != "Cash" or change_currency != currency):
            frappe.throw("Row-rounded KHR invoices require same-currency cash payment")
        change = excess
        if currency != change_currency:
            change = excess * rate if change_currency == "KHR" else excess / rate
        change = frappe.utils.flt(change, 0 if change_currency == "KHR" else 2)
        if change != frappe.utils.flt(frappe.form_dict.get("change_amount")):
            frappe.throw("Change calculation differs. Reopen Payment.")
        remark = frappe.form_dict.get("remark") or ""
        if not isinstance(remark, str) or len(remark) > 500:
            frappe.throw("Remark must be 500 characters or fewer")
        if excess and change_currency != currency and not remark.strip():
            frappe.throw("Enter a remark for change returned in another currency")
        for fieldname in ("custom_bcn_tender_details", "custom_bcn_change_currency", "custom_bcn_change_amount", "custom_bcn_payment_exchange_rate"):
            if not frappe.get_meta("POS Invoice").get_field(fieldname):
                frappe.throw("Missing POS Invoice field: " + fieldname)
        for old in frappe.get_list("POS Invoice", filters={"owner": user, "pos_profile": profile.name, "docstatus": 1,
                "consolidated_invoice": ["is", "not set"], "customer": customer.name},
                fields=["currency", "conversion_rate", "custom_bcn_tender_details"], limit_page_length=0):
            if old.currency != currency or frappe.utils.flt(old.conversion_rate) != conversion:
                frappe.throw("Close shift before changing customer currency or exchange rate")
            if old.custom_bcn_tender_details and json.loads(old.custom_bcn_tender_details).get("strategy") == "bcn_clearing_v1":
                frappe.throw("Close legacy clearing shift first")
        # Post only net sale value to same-currency cash account.
        # Actual received and change are audit details, not automatic FX GL.
        invoice.set("payments", [])
        invoice.append("payments", {"mode_of_payment": mode, "account": account_name, "type": payment_type, "amount": total})
        details = {"strategy": "bcn_same_currency_v1", "request_id": request_id,
            "opening_entry": opening.name, "invoice_currency": currency, "invoice_payable": total,
            "base_payable": base_total, "invoice_base_payable": invoice_base_total,
            "base_rounding_difference": base_rounding_difference, "round_off_account": round_off_account,
            "round_off_cost_center": round_off_cost_center, "received": received, "mode_of_payment": mode, "account": account_name,
            "usd_to_khr": rate, "change_currency": change_currency, "change_amount": change,
            "remark": remark.strip()}
        invoice.custom_bcn_tender_details = json.dumps(details)
        invoice.custom_bcn_change_currency = change_currency
        invoice.custom_bcn_change_amount = change
        invoice.custom_bcn_payment_exchange_rate = rate
        note = "Received " + currency + " " + str(received) + "; Change " + change_currency + " " + str(change)
        if remark.strip():
            note = note + "; " + remark.strip()
        if frappe.get_meta("POS Invoice").get_field("remarks"):
            invoice.remarks = note
        invoice.insert()
        if (frappe.utils.flt(invoice.base_rounded_total or invoice.base_grand_total, 2) != invoice_base_total
                or (base_rounding_difference and (frappe.utils.flt(invoice.get("write_off_amount"))
                    or frappe.utils.flt(invoice.get("base_write_off_amount"))
                    or frappe.utils.flt(invoice.get("base_change_amount"))))):
            frappe.throw("Invoice base rounding changed during validation")
        if invoice.currency != currency or frappe.utils.flt(invoice.conversion_rate) != conversion or frappe.utils.flt(invoice.rounded_total or invoice.grand_total) != total or frappe.utils.flt(invoice.paid_amount, precision) != total or frappe.utils.flt(invoice.base_paid_amount, 2) != base_total or invoice.change_amount:
            frappe.throw("Invoice changed during validation")
        if len(invoice.payments) != 1 or invoice.payments[0].mode_of_payment != mode or invoice.payments[0].account != account_name:
            frappe.throw("Payment account changed during validation")
        invoice.submit()
        if (frappe.utils.flt(invoice.base_rounded_total or invoice.base_grand_total, 2) != invoice_base_total
                or (base_rounding_difference and (frappe.utils.flt(invoice.get("write_off_amount"))
                    or frappe.utils.flt(invoice.get("base_write_off_amount"))
                    or frappe.utils.flt(invoice.get("base_change_amount"))))):
            frappe.throw("Invoice base rounding changed during validation")
        if len(invoice.payments) != 1 or invoice.payments[0].mode_of_payment != mode or invoice.payments[0].account != account_name:
            frappe.throw("Payment account changed during submit")
        if invoice.docstatus != 1 or invoice.currency != currency or frappe.utils.flt(invoice.paid_amount, precision) != total or frappe.utils.flt(invoice.base_paid_amount, 2) != base_total or invoice.change_amount or invoice.outstanding_amount:
            frappe.throw("Invoice payment validation failed")
        frappe.response["message"] = {"status": "Submitted", "name": invoice.name,
            "currency": currency, "grand_total": invoice.grand_total,
            "print_format": profile.get("print_format") or "Standard", "request_id": request_id}
