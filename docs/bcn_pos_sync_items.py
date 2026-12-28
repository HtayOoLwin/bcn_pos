user = frappe.session.user
if user == "Guest":
    frappe.throw("Authentication required")

profile_name = frappe.form_dict.get("pos_profile")
after = frappe.form_dict.get("after") or ""
page_size = min(500, max(1, frappe.utils.cint(frappe.form_dict.get("page_size") or 500)))
profile = frappe.get_doc("POS Profile", profile_name)
profile.check_permission("read")

assigned = False
for row in profile.applicable_for_users:
    if row.user == user:
        assigned = True
if not assigned or profile.disabled:
    frappe.throw("POS Profile access denied")

if profile.hide_unavailable_items:
    frappe.throw("Local catalog is not supported for Hide Unavailable Items. Use online search.")

today = frappe.utils.today()
filters = {
    "disabled": 0,
    "is_sales_item": 1,
    "has_variants": 0,
    "is_fixed_asset": 0,
    "name": [">", after]
}

groups = []
for row in profile.item_groups:
    bounds = frappe.db.get_value("Item Group", row.item_group, ["lft", "rgt"], as_dict=True)
    if not bounds:
        frappe.throw("Invalid POS Item Group")
    descendants = frappe.get_list(
        "Item Group",
        filters={"lft": [">=", bounds.lft], "rgt": ["<=", bounds.rgt]},
        fields=["name"],
        limit_page_length=0
    )
    for group in descendants:
        if group.name not in groups:
            groups.append(group.name)

if profile.item_groups:
    if not groups:
        frappe.throw("No permitted Item Groups")
    filters["item_group"] = ["in", groups]

# Count once at the beginning, with the same permission-aware Item filters.
# Progress is informational: an unavailable total must not prevent sync.
total_items = None
if not after:
    try:
        counts = frappe.get_list("Item", filters=filters,
            fields=[{"COUNT": "name", "as": "total"}], limit_page_length=1)
        if counts:
            total_items = frappe.utils.cint(counts[0].get("total"))
    except Exception:
        total_items = None

items = frappe.get_list(
    "Item",
    filters=filters,
    fields=["name", "item_name", "stock_uom", "sales_uom", "has_batch_no", "has_serial_no"],
    order_by="name asc",
    limit_page_length=page_size
)

codes = []
for item in items:
    codes.append(item.name)

prices_by_item = {}
barcodes_by_item = {}

if codes:
    prices = frappe.get_list(
        "Item Price",
        filters={
            "item_code": ["in", codes],
            "price_list": profile.selling_price_list,
            "selling": 1
        },
        fields=["item_code", "uom", "currency", "price_list_rate", "valid_from", "valid_upto", "customer", "batch_no"],
        limit_page_length=0
    )
    for price in prices:
        if (not price.valid_from or str(price.valid_from) <= today) and (not price.valid_upto or str(price.valid_upto) >= today):
            if price.item_code not in prices_by_item:
                prices_by_item[price.item_code] = []
            prices_by_item[price.item_code].append(price)

    barcodes = frappe.get_all(
        "Item Barcode",
        filters={"parent": ["in", codes], "parenttype": "Item", "parentfield": "barcodes"},
        fields=["parent", "barcode", "uom"],
        limit_page_length=0
    )
    for barcode in barcodes:
        if barcode.parent not in barcodes_by_item:
            barcodes_by_item[barcode.parent] = []
        barcodes_by_item[barcode.parent].append(barcode)

rows = []
for item in items:
    candidates = prices_by_item.get(item.name) or []
    barcode_rows = barcodes_by_item.get(item.name) or []
    rate = None
    currency = profile.currency
    simple = not item.has_batch_no and not item.has_serial_no
    if item.sales_uom and item.sales_uom != item.stock_uom:
        simple = False
    for barcode in barcode_rows:
        if barcode.uom and barcode.uom != item.stock_uom:
            simple = False
    if simple and len(candidates) == 1:
        price = candidates[0]
        if price.uom == item.stock_uom and not price.customer and not price.batch_no and price.currency == profile.currency and price.price_list_rate >= 0:
            rate = price.price_list_rate

    item_barcodes = []
    for barcode in barcode_rows:
        if barcode.barcode:
            item_barcodes.append(barcode.barcode)

    rows.append({
        "item_code": item.name,
        "item_name": item.item_name,
        # Same translation function/language as the configured Khmer Jinja slip.
        "item_name_km": _(item.item_name or item.name, lang="km") if profile.get("print_format") == "POS Slip - KHR Khmer and USD" else "",
        "uom": item.stock_uom,
        "currency": currency,
        "price_list_rate": rate,
        "barcodes": item_barcodes
    })

next_after = items[-1].name if items else after
frappe.response["message"] = {
    "pos_profile": profile.name,
    "price_list": profile.selling_price_list,
    "warehouse": profile.warehouse,
    "currency": profile.currency,
    "rows": rows,
    "total_items": total_items,
    "next_after": next_after,
    "done": len(items) < page_size
}
