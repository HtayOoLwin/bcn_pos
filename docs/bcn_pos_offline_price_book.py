# API Server Script: bcn_pos_offline_price_book / Allow Guest = No
# Read-only, paginated ERPNext price book for a particular customer and shift.
# Deliberately supports only unconditional stock-UOM rates and simple
# exclusive On Net Total taxes. Complex transactions still need exact quotes.
user = frappe.session.user
if user == "Guest":
    frappe.throw("Authentication required")

request_id = frappe.form_dict.get("request_id")
if not isinstance(request_id, str) or len(request_id) != 36 or not request_id.replace("-", "").isalnum():
    frappe.throw("Invalid payment request ID")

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
posting_date = str(frappe.utils.today())
posting_time = str(frappe.utils.nowtime()).split(".")[0]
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

# A strictly item-local, same-item product promotion cannot affect carts
# containing none of its trigger items. Exclude ALL UOMs of those items,
# even at qty 1. Cross-item/cart-wide/conditional rules still fail closed.
# Do not disable Pricing Rules in ERPNext or on the invoice.
excluded_promotion_items = []
promotion_rules = []
for entry in frappe.get_all("Pricing Rule", filters={"disable": 0, "selling": 1},
        fields=["name"], order_by="name asc", limit_page_length=0):
    rule = frappe.get_doc("Pricing Rule", entry.name)
    if (rule.apply_on != "Item Code" or rule.price_or_product_discount != "Product"
        or not rule.same_item or rule.get("free_item")
        or rule.get("mixed_conditions") or rule.get("is_cumulative")
        or rule.get("apply_rule_on_other") or rule.get("condition")
        or rule.get("other_item_code") or rule.get("other_item_group") or rule.get("other_brand")
        or rule.get("min_amt") or rule.get("max_amt") or not rule.get("items")):
        frappe.throw("Offline price book cannot isolate Pricing Rule " + rule.name
            + "; use exact online quotes for this setup")
    for target in rule.get("items"):
        if not target.item_code:
            frappe.throw("Offline price book cannot isolate empty Item Code in " + rule.name)
        if target.item_code not in excluded_promotion_items:
            excluded_promotion_items.append(target.item_code)
    promotion_rules.append({"name": rule.name, "modified": str(rule.modified)})
excluded_promotion_items = sorted(excluded_promotion_items)
if frappe.db.exists("Tax Rule", {"tax_type": "Sales"}):
    frappe.throw("Offline price book requires no Sales Tax Rules; use exact online quotes for this setup")
if profile.hide_unavailable_items:
    frappe.throw("Offline price book does not support Hide Unavailable Items")

price_list = customer.get("default_price_list")
if not price_list and customer.customer_group:
    price_list = frappe.db.get_value("Customer Group", customer.customer_group, "default_price_list")
price_list = price_list or profile.selling_price_list
price_doc = frappe.get_doc("Price List", price_list)
price_doc.check_permission("read")
if not price_doc.selling or not price_doc.enabled:
    frappe.throw("Offline price list must be enabled for selling")
expected_currency = customer.default_currency or profile.currency
if expected_currency not in ("USD", "KHR") or price_doc.currency != expected_currency:
    frappe.throw("Configure a selling Price List in the customer's invoice currency")

# V2 exports simple Item Price candidates in bulk. It does not evaluate
# custom/conditional pricing rules, complex taxes, bundles or alternate UOMs.
# Legacy clients remain on the exhaustive invoice-line verification path.
bulk_mode = frappe.form_dict.get("price_sync_mode") == "bulk_simple_v2"
item_tax_table = frappe.get_meta("Item").get_field("taxes")
group_tax_table = frappe.get_meta("Item Group").get_field("taxes")
if bulk_mode:
    # Group templates can be inherited by an item even if Item.taxes is empty.
    # Fall back to the strict legacy path when this setup has any group tax.
    if not item_tax_table or not item_tax_table.options or not group_tax_table or not group_tax_table.options:
        bulk_mode = False
    elif frappe.db.exists(group_tax_table.options, {"parenttype": "Item Group", "parentfield": "taxes"}):
        bulk_mode = False
sync_mode = "bulk_simple_v2" if bulk_mode else "verified_v1"
after = frappe.form_dict.get("after") or ""
page_size = min(2000 if bulk_mode else 500, max(1, frappe.utils.cint(frappe.form_dict.get("page_size") or 50)))
filters = {"disabled": 0, "is_sales_item": 1, "has_variants": 0,
    "is_fixed_asset": 0, "has_serial_no": 0, "has_batch_no": 0, "name": [">", after]}
groups = []
for row in profile.item_groups:
    bounds = frappe.db.get_value("Item Group", row.item_group, ["lft", "rgt"], as_dict=True)
    if not bounds:
        frappe.throw("Invalid POS Item Group")
    for group in frappe.get_list("Item Group", filters={"lft": [">=", bounds.lft], "rgt": ["<=", bounds.rgt]}, fields=["name"], limit_page_length=0):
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

# A conservative modification watermark allows resuming only when ordinary
# ERPNext document revisions agree. Compute it at start, resume, and EOF.
# Unavailable metadata disables durable resume, not pricing verification.
def price_data_revision(posting_date, profile_name, opening_name, customer_name, price_list, expected_currency, rate, promotion_rules, sync_mode, tax_tables):
    revisions = []
    for doctype in ("Item", "Item Price", "Pricing Rule", "Tax Rule",
            "Customer", "Customer Group", "POS Profile", "Price List",
            "Sales Taxes and Charges Template", "Item Tax Template",
            "Company", "Currency Exchange", "Currency", "Mode of Payment",
            "Account", "Item Group", "UOM", "Territory", "Product Bundle") + tuple(tax_tables):
        counts = frappe.get_all(doctype, fields=[
            {"COUNT": "name", "as": "row_count"},
            {"MAX": "modified", "as": "last_modified"}], limit_page_length=1)
        if not counts or counts[0].get("row_count") is None:
            return None
        count = frappe.utils.cint(counts[0].get("row_count"))
        modified = str(counts[0].get("last_modified") or "")
        if count > 0 and not modified:
            return None
        revisions.append([doctype, count, modified])
    return json.dumps([posting_date, profile_name, opening_name, customer_name,
        price_list, expected_currency, rate, promotion_rules, sync_mode, revisions])

tax_tables = []
for table in (item_tax_table, group_tax_table):
    if table and table.options and table.options not in tax_tables:
        tax_tables.append(table.options)
data_revision = None
if not after or frappe.utils.cint(frappe.form_dict.get("check_revision")):
    try:
        data_revision = price_data_revision(posting_date, profile.name, opening.name, customer.name,
            price_list, expected_currency, rate, promotion_rules, sync_mode, tax_tables)
    except Exception:
        data_revision = None

page = frappe.get_list("Item", filters=filters, fields=["name", "stock_uom", "sales_uom"],
    order_by="name asc", limit_page_length=page_size)
if not page and data_revision is None:
    try:
        data_revision = price_data_revision(posting_date, profile.name, opening.name, customer.name,
            price_list, expected_currency, rate, promotion_rules, sync_mode, tax_tables)
    except Exception:
        data_revision = None
codes = []
for row in page:
    codes.append(row.name)
candidates = {}
if codes:
    price_fields = ["item_code", "uom", "currency", "price_list_rate", "valid_from", "valid_upto", "customer", "batch_no"]
    for field in ("packing_unit", "min_qty"):
        if frappe.get_meta("Item Price").get_field(field):
            price_fields.append(field)
    for price in frappe.get_list("Item Price", filters={"item_code": ["in", codes],
            "price_list": price_list, "selling": 1}, fields=price_fields, limit_page_length=0):
        if (not price.valid_from or str(price.valid_from) <= posting_date) and (not price.valid_upto or str(price.valid_upto) >= posting_date):
            if price.item_code not in candidates:
                candidates[price.item_code] = []
            candidates[price.item_code].append(price)
# V2 filters item-specific taxes and bundle parents in bulk, without loading
# an Item document for every catalog row. get_list above already scopes all
# candidates to permitted items; the tax and bundle checks only exclude them.
bulk_excluded = {}
if bulk_mode and codes:
    for tax in frappe.get_all(item_tax_table.options, filters={
            "parenttype": "Item", "parentfield": "taxes", "parent": ["in", codes]},
            fields=["parent"], limit_page_length=0):
        bulk_excluded[tax.parent] = True
    for bundle in frappe.get_all("Product Bundle", filters={
            "new_item_code": ["in", codes]}, fields=["new_item_code"], limit_page_length=0):
        bulk_excluded[bundle.new_item_code] = True
items = []
expected_rates = {}
for row in page:
    if row.name in excluded_promotion_items or row.name in bulk_excluded:
        continue
    prices = candidates.get(row.name) or []
    if len(prices) == 1 and (not row.sales_uom or row.sales_uom == row.stock_uom):
        price = prices[0]
        if (price.uom == row.stock_uom and not price.customer and not price.batch_no
            and price.currency == expected_currency and price.price_list_rate > 0
            and frappe.utils.flt(price.get("packing_unit")) <= 1 and frappe.utils.flt(price.get("min_qty")) <= 1):
            raw_rate = frappe.utils.flt(price.price_list_rate)
            if bulk_mode and frappe.utils.flt(raw_rate, 0 if expected_currency == "KHR" else 2) != raw_rate:
                continue
            items.append({"item_code": row.name, "uom": row.stock_uom, "qty": 1})
            expected_rates[row.name] = raw_rate
result = {"status": "Ready", "request_id": request_id, "customer": customer.name,
    "pos_profile": profile.name, "opening_entry": opening.name, "currency": expected_currency,
    "posting_date": posting_date, "posting_time": posting_time, "price_list": price_list,
    # A short page is not proof of exhaustion (a lower server cap is possible).
    "next_after": page[-1].name if page else after, "done": not page,
    "rows": [], "policy": None,
    "total_items": total_items, "scanned_items": len(page), "page_size": page_size,
    "data_revision": data_revision, "price_sync_mode": sync_mode,
    "excluded_promotion_items": excluded_promotion_items, "promotion_rules": promotion_rules}
if items:
    # Only the supported simple-price V2 path uses a bounded sample invoice.
    # Policy and representative rates are compared against ERPNext; actual
    # offline sale sync still re-calculates and compares the full snapshot.
    invoice_items = items
    if bulk_mode and len(items) > 3:
        invoice_items = [items[0], items[len(items) // 2], items[-1]]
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

    # Reuse each permission-checked Item document for the post-calculation
    # tax/eligibility checks instead of loading every Item a second time.
    validated_items = {}
    for row in invoice_items:
        qty = frappe.utils.flt(row.get("qty"))
        if not (0 < qty <= 1000000):
            frappe.throw("Invalid quantity")
        item = frappe.get_doc("Item", row.get("item_code"))
        item.check_permission("read")
        validated_items[item.name] = item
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
    conversion = frappe.utils.flt(invoice.conversion_rate)
    if not (conversion > 0) or (currency == "USD" and conversion != 1) or (currency == "KHR" and abs(conversion * rate - 1) > 0.00001):
        frappe.throw("Invoice conversion rate differs from the selling exchange rate")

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

    # Verify the same standard invoice configuration used by offline sync.
    if currency != expected_currency or invoice.selling_price_list != price_list:
        frappe.throw("ERPNext customer currency or price list differs from offline price list")
    if frappe.utils.flt(invoice.discount_amount) or frappe.utils.flt(invoice.additional_discount_percentage):
        frappe.throw("Offline price book does not support automatic invoice discounts")
    if len(invoice.items) != len(invoice_items):
        frappe.throw("Offline price book does not support auto-added items")
    eligible = []
    for line in invoice.items:
        item = validated_items.get(line.item_code)
        if (item and line.item_code in expected_rates and not item.get("taxes")
            and not line.get("item_tax_template") and frappe.utils.flt(line.qty) == 1
            and frappe.utils.flt(line.conversion_factor) == 1
            and not frappe.utils.flt(line.discount_amount) and not frappe.utils.flt(line.discount_percentage)
            and frappe.utils.flt(line.rate) == expected_rates[line.item_code]
            and frappe.utils.flt(line.rate, precision) == frappe.utils.flt(line.rate)
            and frappe.utils.flt(line.amount) == frappe.utils.flt(line.rate)
            and frappe.utils.flt(line.net_amount) == frappe.utils.flt(line.rate)):
            eligible.append({"item_code": line.item_code, "uom": line.uom, "rate": frappe.utils.flt(line.rate)})
    taxes = []
    for tax in invoice.taxes:
        if tax.charge_type != "On Net Total" or tax.included_in_print_rate or tax.rate < 0:
            frappe.throw("Offline price book supports exclusive On Net Total taxes only")
        taxes.append({"account_head": tax.account_head, "charge_type": tax.charge_type,
            "rate": frappe.utils.flt(tax.rate), "included_in_print_rate": 0,
            "precision": frappe.utils.cint(tax.precision("tax_amount"))})
    cash_modes = []
    for mode in modes:
        if mode_details[mode]["enabled"] and mode_details[mode]["type"] == "Cash":
            cash_modes.append(mode)
    if not cash_modes:
        frappe.throw("No same-currency Cash mode available")
    fraction = 0
    if not invoice.get("disable_rounded_total"):
        fraction = frappe.utils.flt(frappe.db.get_value("Currency", currency, "smallest_currency_fraction_value")) or 1
    if bulk_mode:
        verified_codes = {}
        for row in eligible:
            verified_codes[row["item_code"]] = True
        if len(verified_codes) != len(invoice_items):
            result["status"] = "BulkUnsupported"
            result["rows"] = []
        else:
            # Export only the simple candidates vetted by the preceding metadata
            # filters; the local engine calculates each purchased quantity later.
            result["rows"] = [{"item_code": row["item_code"], "uom": row["uom"],
                "rate": expected_rates[row["item_code"]]} for row in items]
    else:
        result["rows"] = eligible
    result["policy"] = {"currency": currency, "usd_to_khr": rate, "conversion_rate": conversion,
        "price_sync_mode": sync_mode,
        "rounding_increment": fraction, "modes": cash_modes,
        "mode_details": {mode: mode_details[mode] for mode in cash_modes}, "taxes": taxes,
        "excluded_promotion_items": excluded_promotion_items}
frappe.response["message"] = result
