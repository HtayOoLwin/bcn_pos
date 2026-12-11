# Server Script: API / bcn_pos_complete_payment / Allow Guest = No
# POST only from the app. Pilot: cash tender, same invoice/profile/company currency.
# Required custom field: POS Invoice.custom_bcn_payment_request_id (Data, Unique, No Copy).
# Use the same request_id for retries. Never call db.commit() here.
user = frappe.session.user
if user == "Guest":
    frappe.throw("Authentication required")

action = frappe.form_dict.get("action")
request_id = frappe.form_dict.get("request_id")
if not isinstance(request_id, str) or len(request_id) != 36 or not request_id.replace("-", "").isalnum():
    frappe.throw("Invalid payment request ID")
if action not in ("complete", "status"):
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
    if not profile.currency or profile.currency != company_currency or profile.currency not in ("USD", "KHR"):
        frappe.throw("Pilot payment requires the POS Profile and Company currencies to match (USD or KHR)")

    customer = frappe.get_doc("Customer", frappe.form_dict.get("customer"))
    customer.check_permission("read")
    if customer.get("default_currency") and customer.default_currency != profile.currency:
        frappe.throw("Customer invoice currency differs from POS Profile. Multi-currency posting and closing must be configured first")

    items = frappe.form_dict.get("items") or "[]"
    tenders = frappe.form_dict.get("tenders") or "{}"
    if isinstance(items, str):
        items = json.loads(items)
    if isinstance(tenders, str):
        tenders = json.loads(tenders)
    if not isinstance(items, list) or not items or len(items) > 500:
        frappe.throw("Invalid cart items")
    if not isinstance(tenders, dict) or not tenders:
        frappe.throw("Enter a payment amount")

    precision = 0 if profile.currency == "KHR" else 2
    expected_total = frappe.utils.flt(frappe.form_dict.get("expected_total"))
    if not (0 < expected_total <= 1000000000000):
        frappe.throw("Invalid confirmed total")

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
    if invoice.currency != profile.currency:
        frappe.throw("Invoice currency changed. Multi-currency posting is not enabled")

    total = frappe.utils.flt(invoice.rounded_total or invoice.grand_total, precision)
    if not (total > 0) or total != frappe.utils.flt(expected_total, precision):
        frappe.throw("Payable amount changed or rounding differs. Refresh totals before payment")

    configured = []
    for row in profile.payments:
        configured.append(row.mode_of_payment)
    total_received = 0
    used_modes = []
    for payment in invoice.payments:
        mode = payment.mode_of_payment
        payment.amount = 0
        if mode in tenders:
            raw = tenders[mode]
            if not isinstance(raw, (int, float)) or isinstance(raw, bool):
                frappe.throw("Invalid tender amount")
            amount = frappe.utils.flt(raw, precision)
            if not (0 < amount <= 1000000000000) or raw != amount:
                frappe.throw("Invalid tender amount or precision")
            if mode not in configured or mode in used_modes:
                frappe.throw("Invalid or duplicate payment method")
            if mode != "Cash " + profile.currency or payment.type != "Cash":
                frappe.throw("Pilot supports same-currency cash only. Multi-currency and non-cash posting require account mapping")
            account = frappe.db.get_value("Account", payment.account, ["company", "account_currency", "is_group", "disabled"], as_dict=True)
            if not account or account.company != profile.company or account.account_currency != profile.currency or account.is_group or account.disabled:
                frappe.throw("Cash account currency or configuration is invalid")
            payment.amount = amount
            total_received = total_received + amount
            used_modes.append(mode)
    if set(used_modes) != set(tenders.keys()) or not used_modes:
        frappe.throw("Unknown payment method")

    total_received = frappe.utils.flt(total_received, precision)
    if total_received < total:
        frappe.throw("Insufficient payment")
    expected_change = frappe.utils.flt(total_received - total, precision)
    if expected_change:
        if len(used_modes) != 1 or not invoice.account_for_change_amount:
            frappe.throw("Configure an account for change or pay the exact amount")
        for payment in invoice.payments:
            if payment.mode_of_payment in used_modes and payment.account != invoice.account_for_change_amount:
                frappe.throw("The change account must match the cash payment account in this pilot")

    # Standard validation/permissions remain enabled. The unique field protects retries.
    invoice.insert()
    if invoice.currency != profile.currency or frappe.utils.flt(invoice.rounded_total or invoice.grand_total, precision) != total or frappe.utils.flt(invoice.paid_amount, precision) != total_received or frappe.utils.flt(invoice.change_amount, precision) != expected_change:
        frappe.throw("Invoice totals changed during validation")
    invoice.submit()
    if invoice.docstatus != 1 or invoice.currency != profile.currency or frappe.utils.flt(invoice.rounded_total or invoice.grand_total, precision) != total or frappe.utils.flt(invoice.paid_amount, precision) != total_received or frappe.utils.flt(invoice.change_amount, precision) != expected_change or frappe.utils.flt(invoice.outstanding_amount, precision) != 0:
        frappe.throw("Invoice payment validation failed")

    frappe.response["message"] = {
        "status": "Submitted",
        "name": invoice.name,
        "currency": invoice.currency,
        "grand_total": invoice.grand_total,
        "print_format": profile.get("print_format") or "Standard",
        "request_id": request_id
    }
