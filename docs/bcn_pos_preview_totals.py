# Server Script: API / bcn_pos_preview_totals / Allow Guest = No
# Read-only estimate. No insert, save or submit.
user = frappe.session.user
if user == "Guest":
    frappe.throw("Authentication required")

profile = frappe.get_doc("POS Profile", frappe.form_dict.get("pos_profile"))
profile.check_permission("read")
assigned = False
for row in profile.applicable_for_users:
    if row.user == user:
        assigned = True
if not assigned or profile.disabled:
    frappe.throw("POS Profile access denied")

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
    "currency": profile.currency,
    "selling_price_list": profile.selling_price_list,
    "set_warehouse": profile.warehouse
})
invoice.check_permission("create")

for row in items:
    qty = frappe.utils.flt(row.get("qty"))
    if qty <= 0 or qty > 1000000:
        frappe.throw("Invalid quantity")
    item = frappe.get_doc("Item", row.get("item_code"))
    item.check_permission("read")
    if item.disabled or not item.is_sales_item or item.has_variants or item.is_fixed_asset:
        frappe.throw("Invalid sales item")
    uom = row.get("uom")
    valid_uom = uom == item.stock_uom
    for conversion in item.uoms:
        if conversion.uom == uom:
            valid_uom = True
    if not valid_uom:
        frappe.throw("Invalid UOM")
    invoice.append("items", {
        "item_code": item.name,
        "qty": qty,
        "uom": uom,
        "warehouse": profile.warehouse
    })

invoice.set_missing_values()
invoice.calculate_taxes_and_totals()

# ERPNext POS Invoice intentionally uses the customer's default currency.
# Keep standard invoice calculation intact; normalize the response only.
company_currency = frappe.db.get_value("Company", profile.company, "default_currency")
invoice_currency = invoice.currency
if not invoice_currency or not profile.currency or not company_currency:
    frappe.throw("Missing currency configuration")

factor = 1
if invoice_currency != profile.currency:
    invoice_to_company = frappe.utils.flt(invoice.conversion_rate)
    if invoice_currency == company_currency:
        invoice_to_company = 1
    if profile.currency == company_currency:
        profile_to_company = 1
    elif invoice.price_list_currency == profile.currency:
        profile_to_company = frappe.utils.flt(invoice.plc_conversion_rate)
    else:
        profile_to_company = frappe.utils.flt(frappe.call(
            "erpnext.setup.utils.get_exchange_rate",
            from_currency=profile.currency,
            to_currency=company_currency,
            transaction_date=invoice.posting_date,
            args="for_selling"
        ))
    if not (invoice_to_company > 0 and profile_to_company > 0):
        frappe.throw("Valid exchange rate required for POS preview")
    factor = invoice_to_company / profile_to_company

subtotal = frappe.utils.flt(invoice.total)
discount = frappe.utils.flt(invoice.discount_amount)
grand_total = frappe.utils.flt(invoice.grand_total)
# Extra tax/charges above the item total (inclusive taxes are not added twice).
additional_tax = grand_total - subtotal + discount
frappe.response["message"] = {
    "currency": profile.currency,
    "subtotal": subtotal * factor,
    "discount": discount * factor,
    "additional_tax": additional_tax * factor,
    "grand_total": grand_total * factor,
    "invoice_currency": invoice_currency,
    "invoice_to_profile_rate": factor,
    "invoice_totals": {
        "subtotal": subtotal,
        "discount": discount,
        "additional_tax": additional_tax,
        "grand_total": grand_total
    }
}
