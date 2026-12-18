# Server Script: API / bcn_pos_sync_offline_sales / Allow Guest = No
# Offline pilot: same-currency cash only. Recalculate at the original sale
# date, then reject mismatched snapshots; never silently reprice a paid sale.
# Deploy separately from the existing online checkout API.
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
    details = json.loads(saved.custom_bcn_tender_details or "{}")
    if not details.get("offline") or details.get("opening_entry") != frappe.form_dict.get("opening_entry"):
        frappe.throw("Existing request is not this offline sale")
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
    posting_date = str(frappe.utils.today()) if action == "quote" else frappe.form_dict.get("posting_date")
    posting_time = str(frappe.utils.nowtime()).split(".")[0] if action == "quote" else frappe.form_dict.get("posting_time")
    if not isinstance(posting_date, str) or not isinstance(posting_time, str):
        frappe.throw("Original posting date and time required")
    if len(posting_date) != 10 or str(frappe.utils.getdate(posting_date)) != posting_date:
        frappe.throw("Invalid original posting date")
    if len(posting_time) != 8 or posting_time[2] != ":" or posting_time[5] != ":":
        frappe.throw("Invalid original posting time")
    if not posting_time.replace(":", "").isdigit():
        frappe.throw("Invalid original posting time")
    if int(posting_time[:2]) > 23 or int(posting_time[3:5]) > 59 or int(posting_time[6:]) > 59:
        frappe.throw("Invalid original posting time")
    if frappe.utils.getdate(posting_date) > frappe.utils.getdate(frappe.utils.today()):
        frappe.throw("Future offline posting date is not allowed")
    if opening.get("period_start_date") and frappe.utils.getdate(posting_date) < frappe.utils.getdate(opening.period_start_date):
        frappe.throw("Offline sale predates the opening shift")
    rate = frappe.utils.flt(frappe.call("erpnext.setup.utils.get_exchange_rate",
        from_currency="USD", to_currency="KHR", transaction_date=posting_date, args="for_selling"))
    if not (rate > 0):
        frappe.throw("Valid USD/KHR exchange rate required")

    customer = frappe.get_doc("Customer", frappe.form_dict.get("customer"))
    customer.check_permission("read")
    if customer.disabled:
        frappe.throw("Offline customer is disabled")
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
        "posting_date": posting_date,
        "posting_time": posting_time,
        "set_posting_time": 1,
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
        # Do not silently reprice a paid sale or weaken the accounting guard.
        # Return diagnostic values so the original stored snapshot can be
        # reconciled with ERPNext's line/base rounding before retrying.
        diagnostic = {
            "request_id": request_id, "currency": currency, "payable": total,
            "usd_to_khr": rate, "invoice_conversion_rate": conversion,
            "invoice_base_payable": invoice_base_total,
            "base_by_conversion": base_by_conversion,
            "base_by_cash_rate": base_by_cash_rate,
            "invoice_total": frappe.utils.flt(invoice.total),
            "grand_total": frappe.utils.flt(invoice.grand_total),
            "rounded_total": frappe.utils.flt(invoice.rounded_total),
            "base_net_total": frappe.utils.flt(invoice.base_net_total),
            "base_grand_total": frappe.utils.flt(invoice.base_grand_total),
            "base_rounded_total": frappe.utils.flt(invoice.base_rounded_total),
            "rounding_adjustment": frappe.utils.flt(invoice.rounding_adjustment),
            "base_rounding_adjustment": frappe.utils.flt(invoice.get("base_rounding_adjustment")),
            "disable_rounded_total": frappe.utils.cint(invoice.get("disable_rounded_total")),
            "line_count": len(invoice.items), "lines": [],
        }
        for line in invoice.items[:20]:
            diagnostic["lines"].append({
                "item_code": line.item_code, "qty": frappe.utils.flt(line.qty),
                "amount": frappe.utils.flt(line.amount),
                "base_amount": frappe.utils.flt(line.base_amount),
                "base_net_amount": frappe.utils.flt(line.base_net_amount),
            })
        frappe.throw("Invoice base total differs from cash exchange calculation. "
            + json.dumps(diagnostic))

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

    # Require a full snapshot, not merely a matching grand total.
    expected_snapshot = frappe.form_dict.get("expected_snapshot")
    if isinstance(expected_snapshot, str):
        expected_snapshot = json.loads(expected_snapshot)
    if action == "complete" and not isinstance(expected_snapshot, dict):
        frappe.throw("Original offline pricing snapshot required")
    snapshot = {
        "subtotal": frappe.utils.flt(invoice.total),
        "discount": frappe.utils.flt(invoice.discount_amount),
        "grand_total": frappe.utils.flt(invoice.grand_total),
        "payable": total,
        "base_payable": base_total,
        "conversion_rate": conversion,
        "items": [],
        "taxes": []
    }
    for line in invoice.items:
        snapshot["items"].append({
            "item_code": line.item_code, "uom": line.uom,
            "qty": frappe.utils.flt(line.qty),
            "rate": frappe.utils.flt(line.rate),
            "amount": frappe.utils.flt(line.amount),
            "net_amount": frappe.utils.flt(line.net_amount),
            "discount_percentage": frappe.utils.flt(line.discount_percentage),
            "discount_amount": frappe.utils.flt(line.discount_amount),
            "conversion_factor": frappe.utils.flt(line.conversion_factor)
        })
    for tax in invoice.taxes:
        snapshot["taxes"].append({
            "account_head": tax.account_head, "charge_type": tax.charge_type,
            "rate": frappe.utils.flt(tax.rate),
            "tax_amount": frappe.utils.flt(tax.tax_amount),
            "included_in_print_rate": frappe.utils.cint(tax.included_in_print_rate)
        })
    if action == "quote":
        cash_modes = []
        for mode in modes:
            if mode_details[mode]["enabled"] and mode_details[mode]["type"] == "Cash":
                cash_modes.append(mode)
        if not cash_modes:
            frappe.throw("No same-currency cash payment method available for offline checkout")
        frappe.response["message"] = {"status": "Ready", "request_id": request_id,
            "currency": currency, "payable": total, "usd_to_khr": rate,
            "posting_date": posting_date, "posting_time": posting_time,
            "snapshot": snapshot, "modes": cash_modes, "mode_details": mode_details}
    elif snapshot != expected_snapshot:
        frappe.throw("Offline sale pricing or tax snapshot changed. Administrator review required.")
    if action == "complete":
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
        if account_name != frappe.form_dict.get("expected_account"):
            frappe.throw("Offline payment account changed. Administrator review required.")
        if payment_type != "Cash":
            frappe.throw("Offline sync supports cash only")
        received = tenders[mode]
        if not isinstance(received, (int, float)) or isinstance(received, bool) or not (total <= received <= 1000000000000) or received != frappe.utils.flt(received, precision):
            frappe.throw("Invalid or insufficient tender")
        excess = frappe.utils.flt(received - total, precision)
        if payment_type != "Cash" and excess:
            frappe.throw("Non-cash payments must equal the invoice total")
        change_currency = frappe.form_dict.get("change_currency") or currency
        if change_currency != currency:
            frappe.throw("Offline checkout requires change in the invoice currency")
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
        details = {"strategy": "bcn_same_currency_v1", "offline": 1, "offline_posting_date": posting_date,
            "offline_posting_time": posting_time, "offline_snapshot": snapshot, "request_id": request_id,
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
        if str(invoice.posting_date) != posting_date or str(invoice.posting_time).split(".")[0] != posting_time:
            frappe.throw("Original offline posting date or time changed")
        if frappe.utils.flt(invoice.total) != snapshot["subtotal"] or frappe.utils.flt(invoice.discount_amount) != snapshot["discount"] or frappe.utils.flt(invoice.grand_total) != snapshot["grand_total"] or frappe.utils.flt(invoice.rounded_total or invoice.grand_total) != total or frappe.utils.flt(invoice.conversion_rate) != conversion:
            frappe.throw("Offline sale totals changed during submit")
        if len(invoice.items) != len(snapshot["items"]) or len(invoice.taxes) != len(snapshot["taxes"]):
            frappe.throw("Offline sale lines changed during submit")
        for line in invoice.items:
            original = snapshot["items"][line.idx - 1]
            if {"item_code": line.item_code, "uom": line.uom,
                "qty": frappe.utils.flt(line.qty), "rate": frappe.utils.flt(line.rate),
                "amount": frappe.utils.flt(line.amount), "net_amount": frappe.utils.flt(line.net_amount),
                "discount_percentage": frappe.utils.flt(line.discount_percentage),
                "discount_amount": frappe.utils.flt(line.discount_amount),
                "conversion_factor": frappe.utils.flt(line.conversion_factor)} != original:
                frappe.throw("Offline item changed during submit")
        for tax in invoice.taxes:
            original = snapshot["taxes"][tax.idx - 1]
            if {"account_head": tax.account_head, "charge_type": tax.charge_type,
                "rate": frappe.utils.flt(tax.rate), "tax_amount": frappe.utils.flt(tax.tax_amount),
                "included_in_print_rate": frappe.utils.cint(tax.included_in_print_rate)} != original:
                frappe.throw("Offline tax changed during submit")
        if len(invoice.payments) != 1 or invoice.payments[0].mode_of_payment != mode or invoice.payments[0].account != account_name:
            frappe.throw("Payment account changed during submit")
        if invoice.docstatus != 1 or invoice.currency != currency or frappe.utils.flt(invoice.paid_amount, precision) != total or frappe.utils.flt(invoice.base_paid_amount, 2) != base_total or invoice.change_amount or invoice.outstanding_amount:
            frappe.throw("Invoice payment validation failed")
        frappe.response["message"] = {"status": "Submitted", "name": invoice.name,
            "currency": currency, "grand_total": invoice.grand_total,
            "print_format": profile.get("print_format") or "Standard", "request_id": request_id}
