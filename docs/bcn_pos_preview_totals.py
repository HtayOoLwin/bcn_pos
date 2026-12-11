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

if invoice.currency != profile.currency:
    frappe.throw("Preview currency differs from POS Profile")

subtotal = frappe.utils.flt(invoice.total)
discount = frappe.utils.flt(invoice.discount_amount)
grand_total = frappe.utils.flt(invoice.grand_total)
# Extra tax/charges above the item total (inclusive taxes are not added twice).
additional_tax = grand_total - subtotal + discount
frappe.response["message"] = {
    "currency": invoice.currency,
    "subtotal": subtotal,
    "discount": discount,
    "additional_tax": additional_tax,
    "grand_total": grand_total
}
