# BCN profile rounded change policy v1
# BCN base-neutral rounded change v1
# BCN drawer change v1
# API Server Script: bcn_pos_offline_price_book / Allow Guest = No
# Read-only, paginated ERPNext price book for a particular customer and shift.
# Same-item recursive rules are verified at EOF, once per book.
# Deliberately supports only unconditional stock-UOM rates and simple
# exclusive On Net Total taxes. Complex transactions still need exact quotes.
# Mixed cash feature is opt-in for updated clients and independently guarded.
def mixed_cash_unavailable(mode_details, reason):
    for mode in ("Cash USD", "Cash KHR"):
        if mode in mode_details and not mode_details[mode].get("enabled"):
            mode_details[mode]["reason"] = "Mixed cash unavailable: " + reason
    return None

# BCN profile split v2: keep v1 requests compatible.
def profile_split_config(profile, opening, invoice, mode_details, allow_cross):
    if frappe.utils.cint(frappe.form_dict.get("profile_split_version")) != 2:
        return {}
    # Only advertise dynamic settlement once matching checkout/closing guards
    # and sync have been deployed together.
    for method in ("bcn_pos_shift", "bcn_pos_complete_payment", "bcn_pos_sync_offline_sales", "bcn_pos_offline_price_book"):
        source = frappe.db.get_value("Server Script", {"api_method": method, "disabled": 0}, "script")
        if not source or "BCN profile split v2" not in source:
            return {}
    for name in ("BCN POS Clearing Invoice Submit Guard", "BCN POS Clearing Invoice Cancel Guard", "BCN POS Clearing Journal Cancel Guard", "BCN POS Clearing Closing Guard"):
        guard = frappe.db.get_value("Server Script", name, ["disabled", "script"], as_dict=True)
        if not guard or guard.disabled or "BCN profile split v2" not in (guard.script or ""):
            return {}
    if not frappe.get_meta("POS Closing Entry").get_field("custom_bcn_cash_snapshot"):
        return {}
    if not frappe.get_meta("POS Opening Entry").get_field("custom_bcn_native_cash_snapshot"):
        return {}
    clearing = frappe.db.get_value("Company", profile.company, "custom_default_pos_clearing_account") if frappe.get_meta("Company").get_field("custom_default_pos_clearing_account") else ""
    rows = [p for p in invoice.payments if p.mode_of_payment == "BCN POS Clearing"]
    clearing_ok = False
    if allow_cross and clearing and len(rows) == 1 and rows[0].account == clearing and rows[0].type == "General":
        a = frappe.db.get_value("Account", clearing, ["company", "root_type", "account_type", "account_currency", "disabled", "is_group"], as_dict=True)
        mop = frappe.get_doc("Mode of Payment", "BCN POS Clearing")
        clearing_ok = bool(a and a.company == profile.company and a.root_type == "Asset" and a.account_type == "Bank" and a.account_currency == "USD" and not a.disabled and not a.is_group and mop.enabled and mop.type == "General" and [r.default_account for r in mop.accounts if r.company == profile.company] == [clearing])
        if clearing_ok:
            try:
                probe = frappe.get_doc({"doctype": "Journal Entry", "company": profile.company})
                probe.check_permission("create")
                probe.check_permission("submit")
            except Exception:
                clearing_ok = False
    drawer_change = clearing_ok and not opening.get("custom_bcn_cash_snapshot")
    if drawer_change:
        for method in ("bcn_pos_complete_payment", "bcn_pos_sync_offline_sales", "bcn_pos_shift", "bcn_pos_offline_price_book"):
            source = frappe.db.get_value("Server Script", {"api_method": method, "disabled": 0}, "script")
            if not source or "BCN drawer change v1" not in source:
                drawer_change = False
        for name in ("BCN POS Clearing Invoice Submit Guard", "BCN POS Clearing Closing Guard"):
            guard = frappe.db.get_value("Server Script", name, ["disabled", "script"], as_dict=True)
            if not guard or guard.disabled or "BCN drawer change v1" not in (guard.script or ""):
                drawer_change = False
    rounded_change = drawer_change
    if rounded_change:
        for method in ("bcn_pos_complete_payment", "bcn_pos_sync_offline_sales", "bcn_pos_shift", "bcn_pos_offline_price_book"):
            source = frappe.db.get_value("Server Script", {"api_method": method, "disabled": 0}, "script")
            if not source or "BCN profile rounded change policy v1" not in source:
                rounded_change = False
        for name in ("BCN POS Clearing Invoice Submit Guard", "BCN POS Clearing Closing Guard"):
            guard = frappe.db.get_value("Server Script", name, ["disabled", "script"], as_dict=True)
            if not guard or guard.disabled or "BCN profile rounded change policy v1" not in (guard.script or ""):
                rounded_change = False
    # Rounded change is online-only; keep offline quotes and replay exact.
    rounded_change = False
    rounding_limit = 0
    result = {}
    for mode in mode_details:
        matches = [p for p in invoice.payments if p.mode_of_payment == mode]
        if len(matches) != 1:
            continue
        p = matches[0]
        a = frappe.db.get_value("Account", p.account, ["company", "root_type", "account_type", "account_currency", "disabled", "is_group"], as_dict=True) if p.account else None
        mop = frappe.get_doc("Mode of Payment", mode)
        if a and mop.type in ("Cash", "Bank", "General") and a.account_type != ("Cash" if mop.type == "Cash" else "Bank"):
            mode_details[mode]["enabled"] = False
            mode_details[mode]["reason"] = "Payment type does not match ledger account type (" + mop.type + " / " + (a.account_type or "Unset") + ")"
            continue
        if (not a or a.company != profile.company or a.root_type != "Asset" or a.disabled or a.is_group or a.account_currency not in ("USD", "KHR")
                or not mop.enabled or mop.type not in ("Cash", "Bank", "General") or p.type != mop.type
                or a.account_type != ("Cash" if mop.type == "Cash" else "Bank")
                or [r.default_account for r in mop.accounts if r.company == profile.company] != [p.account]
                or p.account == clearing):
            continue
        openings = [r for r in opening.balance_details if r.mode_of_payment == mode]
        if len(openings) != 1:
            mode_details[mode]["enabled"] = False
            mode_details[mode]["reason"] = "Payment method missing from shift opening; close and reopen shift"
            continue
        if a.account_currency == "KHR":
            if mode == "Cash KHR":
                native = json.loads(opening.get("custom_bcn_native_cash_snapshot") or "{}")
                if (openings[0].opening_amount and not native) or (native and (native.get("account") != p.account or native.get("version") != 1)):
                    continue
            elif openings[0].opening_amount:
                # Additional foreign methods must start at zero until a
                # generalized opening snapshot is introduced.
                continue
        if a.account_currency != invoice.currency and not clearing_ok:
            continue
        # KHR split requires proven consolidation-compatible invoice rows.
        if invoice.currency == "KHR" and not allow_cross:
            continue
        result[mode] = {"account": p.account, "currency": a.account_currency, "type": mop.type}
        mode_details[mode].update({"enabled": True, "reason": "", "profile_split": True,
            "currency": a.account_currency, "type": mop.type, "account": p.account,
            "profile_clearing": clearing if clearing_ok else "", "drawer_change": bool(drawer_change), "rounded_change": bool(rounded_change), "change_rounding_max_khr": rounding_limit})
    return result


def mixed_cash_config(profile, opening, invoice, mode_details, unavailable):
    if frappe.utils.cint(frappe.form_dict.get("mixed_cash_version")) != 1:
        return unavailable(mode_details, "Update the POS app (mixed cash version 1 required)")
    closing_script = frappe.db.get_value("Server Script", {"api_method": "bcn_pos_shift", "disabled": 0}, "script")
    if not closing_script or "BCN mixed cash v1" not in closing_script:
        return unavailable(mode_details, "Update and enable the bcn_pos_shift API")
    if not frappe.get_meta("Company").get_field("custom_default_pos_clearing_account"):
        return unavailable(mode_details, "Missing Company.custom_default_pos_clearing_account")
    if not frappe.get_meta("POS Closing Entry").get_field("custom_bcn_cash_snapshot"):
        return unavailable(mode_details, "Missing POS Closing Entry.custom_bcn_cash_snapshot")
    for guard in ("BCN POS Clearing Invoice Submit Guard", "BCN POS Clearing Invoice Cancel Guard", "BCN POS Clearing Journal Cancel Guard", "BCN POS Clearing Closing Guard"):
        script = frappe.db.get_value("Server Script", guard, ["disabled", "script"], as_dict=True)
        if not script or script.disabled or "BCN mixed cash v1" not in (script.script or ""):
            return unavailable(mode_details, "Update and enable Server Script: " + guard)
    if not frappe.get_meta("POS Opening Entry").get_field("custom_bcn_native_cash_snapshot"):
        return unavailable(mode_details, "Missing POS Opening Entry.custom_bcn_native_cash_snapshot")
    if not frappe.get_meta("POS Closing Entry").get_field("custom_bcn_native_cash_snapshot"):
        return unavailable(mode_details, "Missing POS Closing Entry.custom_bcn_native_cash_snapshot")
    clearing = frappe.db.get_value("Company", profile.company, "custom_default_pos_clearing_account")
    accounts = {"BCN POS Clearing": clearing}
    if not clearing:
        return unavailable(mode_details, "Set the Company Default POS Clearing Account")
    configured = [row.mode_of_payment for row in profile.payments]
    for mode in ("Cash USD", "Cash KHR", "BCN POS Clearing"):
        if mode not in configured:
            return unavailable(mode_details, "Add " + mode + " to the POS Profile payment methods")
        rows = [p for p in invoice.payments if p.mode_of_payment == mode]
        if len(rows) != 1:
            return unavailable(mode_details, "Expected one invoice payment row for " + mode)
        payment = rows[0]
        account = frappe.db.get_value("Account", payment.account, ["company", "account_currency", "root_type", "account_type", "is_group", "disabled"], as_dict=True)
        mop = frappe.get_doc("Mode of Payment", mode)
        mappings = [row.default_account for row in mop.accounts if row.company == profile.company]
        expected_currency = "USD" if mode != "Cash KHR" else "KHR"
        expected_type = "General" if mode == "BCN POS Clearing" else "Cash"
        if (not account or account.company != profile.company or account.account_currency != expected_currency
                or account.root_type != "Asset" or account.disabled or account.is_group or not mop.enabled
                or mop.type != expected_type or payment.type != expected_type or mappings != [payment.account]):
            return unavailable(mode_details, "Check " + mode + ": enabled Mode of Payment, company account, " + expected_currency + " currency, " + expected_type + " type and account mapping")
        if mode == "BCN POS Clearing":
            if payment.account != clearing or account.account_type != "Bank":
                return unavailable(mode_details, "BCN POS Clearing must map to a dedicated Company USD Bank-type clearing ledger")
        else:
            if account.account_type != "Cash":
                return unavailable(mode_details, "Set Account Type to Cash for " + mode)
            accounts[mode] = payment.account
    if len(set(accounts.values())) != 3:
        return unavailable(mode_details, "Cash USD, Cash KHR and BCN POS Clearing must use distinct accounts")
    native_rows = [row for row in opening.balance_details if row.mode_of_payment == "Cash KHR"]
    if len(native_rows) != 1 or (native_rows[0].opening_amount and not opening.get("custom_bcn_native_cash_snapshot")):
        return unavailable(mode_details, "Close the old shift and open a new shift with a native KHR opening balance row/snapshot")
    if opening.get("custom_bcn_native_cash_snapshot"):
        native = json.loads(opening.custom_bcn_native_cash_snapshot)
        if native.get("account") != accounts["Cash KHR"] or native.get("version") != 1:
            return unavailable(mode_details, "Open a new shift with the current Cash KHR account and native cash snapshot version 1")
    try:
        probe = frappe.get_doc({"doctype": "Journal Entry", "company": profile.company})
        probe.check_permission("create")
        probe.check_permission("submit")
    except Exception:
        return unavailable(mode_details, "Cashier needs Journal Entry Create and Submit permission")
    for mode in ("Cash USD", "Cash KHR"):
        mode_details[mode].update({"enabled": True, "reason": "", "mixed_cash": True,
            "clearing_account": clearing, "account": accounts[mode], "type": "Cash",
            "currency": mode[-3:]})
    return accounts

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
promotion_candidates = {}
promotion_target_counts = {}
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
        promotion_target_counts[target.item_code] = promotion_target_counts.get(target.item_code, 0) + 1
        if (rule.get("is_recursive") and rule.get("round_free_qty")
            and not rule.get("dont_enforce_free_item_qty") and not rule.get("coupon_code_based")
            and frappe.utils.flt(rule.get("free_item_rate")) == 0
            and frappe.utils.flt(rule.get("free_qty")) > 0
            and frappe.utils.flt(rule.get("recurse_for")) > 0
            and len(rule.get("items")) == 1):
            promotion_candidates[target.item_code] = {
                "uom": target.get("uom") or "",
                "recurse_for": frappe.utils.flt(rule.get("recurse_for")),
                "free_qty": frappe.utils.flt(rule.get("free_qty")),
                "min_qty": frappe.utils.flt(rule.get("min_qty")),
                "max_qty": frappe.utils.flt(rule.get("max_qty")),
                "recursion_over": frappe.utils.flt(rule.get("apply_recursion_over")),
                "free_uom": rule.get("free_item_uom") or "",
                "rule": rule.name
            }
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
promotion_only = frappe.utils.cint(frappe.form_dict.get("promotion_only")) == 1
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
if not after and not promotion_only:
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
if not promotion_only and (not after or frappe.utils.cint(frappe.form_dict.get("check_revision"))):
    try:
        data_revision = price_data_revision(posting_date, profile.name, opening.name, customer.name,
            price_list, expected_currency, rate, promotion_rules, sync_mode, tax_tables)
    except Exception:
        data_revision = None

page = []
if not promotion_only:
    page = frappe.get_list("Item", filters=filters, fields=["name", "stock_uom", "sales_uom"],
        order_by="name asc", limit_page_length=page_size)
if not promotion_only and not page and data_revision is None:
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
    "excluded_promotion_items": excluded_promotion_items, "promotion_rules": promotion_rules,
    "promotion_only": promotion_only, "usd_to_khr": rate}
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
    mixed_cash_config(profile, opening, invoice, mode_details, mixed_cash_unavailable)
    profile_modes = profile_split_config(profile, opening, invoice, mode_details, True)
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
        if mode_details[mode]["enabled"] and (mode_details[mode]["type"] == "Cash" or mode in profile_modes):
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
# An opt-in bounded ladder uses actual ERPNext calculations, not a guessed
# formula (currency, qty thresholds, dates and rounding can change eligibility).
# No documents are inserted. Each supported quantity is separately verified.
# Limit work at EOF; unprepared codes/quantities continue to require exact quotes.
if not page and (promotion_only or frappe.utils.cint(frappe.form_dict.get("include_promotion_quotes"))):
    promotion_quotes = {}
    promotion_diagnostics = {}
    prepared_codes = 0
    for code in excluded_promotion_items:
        if prepared_codes >= 3:
            promotion_diagnostics[code] = "Promotion preparation limit reached"
            continue
        if code not in promotion_candidates or promotion_target_counts.get(code) != 1:
            promotion_diagnostics[code] = "Not a supported single recursive same-item rule"
            continue
        candidate = promotion_candidates[code]
        eligible_filter = dict(filters)
        eligible_filter["name"] = code
        eligible_item = frappe.get_list("Item", filters=eligible_filter,
            fields=["name", "stock_uom", "sales_uom"], limit_page_length=1)
        if not eligible_item:
            promotion_diagnostics[code] = "Item not eligible in profile"
            continue
        uom = eligible_item[0].stock_uom
        if (candidate["uom"] and candidate["uom"] != uom
            or candidate["free_uom"] and candidate["free_uom"] != uom
            or eligible_item[0].sales_uom and eligible_item[0].sales_uom != uom):
            promotion_diagnostics[code] = "Unsupported promotion UOM"
            continue
        item = frappe.get_doc("Item", code)
        item.check_permission("read")
        if item.get("taxes") or frappe.db.exists("Product Bundle", {"new_item_code": code}):
            promotion_diagnostics[code] = "Item tax or product bundle"
            continue
        # A formula is allowed only if the rate cannot change at a higher
        # quantity: one active, unconditional Item Price in this currency.
        price_fields = ["uom", "currency", "price_list_rate", "valid_from", "valid_upto", "customer", "batch_no"]
        for field in ("packing_unit", "min_qty"):
            if frappe.get_meta("Item Price").get_field(field):
                price_fields.append(field)
        active_prices = []
        for price in frappe.get_list("Item Price", filters={"item_code": code,
                "price_list": price_list, "selling": 1}, fields=price_fields, limit_page_length=0):
            if (not price.valid_from or str(price.valid_from) <= posting_date) and (not price.valid_upto or str(price.valid_upto) >= posting_date):
                active_prices.append(price)
        stable_rate = None
        if len(active_prices) == 1:
            price = active_prices[0]
            if (price.uom == uom and price.currency == expected_currency
                and not price.customer and not price.batch_no
                and frappe.utils.flt(price.get("packing_unit")) <= 1
                and frappe.utils.flt(price.get("min_qty")) <= 1
                and frappe.utils.flt(price.price_list_rate) > 0):
                stable_rate = frappe.utils.flt(price.price_list_rate)
        # Bound the number of attempted probes, even when a rule is unsupported.
        prepared_codes += 1
        quantities = {}
        probe_failures = {}
        for qty in range(1, 13):
            try:
                probe = frappe.get_doc({
                    "doctype": "POS Invoice", "is_pos": 1, "company": profile.company,
                    "pos_profile": profile.name, "customer": customer.name,
                    "posting_date": posting_date, "posting_time": posting_time,
                    "set_posting_time": 1, "currency": profile.currency,
                    "selling_price_list": profile.selling_price_list,
                    "set_warehouse": profile.warehouse,
                    "custom_bcn_payment_request_id": request_id
                })
                probe.check_permission("create")
                probe.check_permission("submit")
                probe.append("items", {"item_code": code, "uom": uom,
                    "qty": qty, "warehouse": profile.warehouse})
                probe.set_missing_values()
                probe.calculate_taxes_and_totals()
                if (probe.currency != expected_currency or probe.selling_price_list != price_list
                    or probe.taxes or frappe.utils.flt(probe.discount_amount)
                    or frappe.utils.flt(probe.additional_discount_percentage)
                    or len(probe.items) not in (1, 2)):
                    probe_failures[str(qty)] = "invoice configuration or row count"
                    continue
                paid = probe.items[0]
                unit = frappe.utils.flt(paid.rate)
                amount = frappe.utils.flt(paid.amount)
                precision = 0 if expected_currency == "KHR" else 2
                if (paid.item_code != code or paid.uom != uom or frappe.utils.flt(paid.qty) != qty
                    or paid.get("is_free_item") or unit <= 0
                    or frappe.utils.flt(unit, precision) != unit
                    or amount != frappe.utils.flt(unit * qty, precision)
                    or frappe.utils.flt(paid.net_amount) != amount
                    or frappe.utils.flt(paid.conversion_factor) != 1
                    or frappe.utils.flt(paid.discount_percentage) or frappe.utils.flt(paid.discount_amount)
                    or paid.get("item_tax_template")
                    or frappe.utils.flt(probe.total) != amount
                    or frappe.utils.flt(probe.grand_total) != amount):
                    probe_failures[str(qty)] = "paid row pricing"
                    continue
                probe_conversion = frappe.utils.flt(probe.conversion_rate)
                payable = frappe.utils.flt(probe.rounded_total or probe.grand_total)
                probe_base = frappe.utils.flt(probe.base_rounded_total or probe.base_grand_total, 2)
                if (payable != amount or probe_conversion <= 0
                    or (expected_currency == "USD" and probe_conversion != 1)
                    or (expected_currency == "KHR" and abs(probe_conversion * rate - 1) > 0.00001)
                    or probe_base != frappe.utils.flt(payable * probe_conversion, 2)
                    or probe_base != frappe.utils.flt(payable if expected_currency == "USD" else payable / rate, 2)):
                    probe_failures[str(qty)] = "payable or base currency rounding"
                    continue
                free_rows = []
                if len(probe.items) == 2:
                    free = probe.items[1]
                    free_qty = frappe.utils.flt(free.qty)
                    if (free.item_code != code or free.uom != uom or not free.get("is_free_item")
                        or free_qty <= 0 or free_qty != frappe.utils.cint(free_qty)
                        or frappe.utils.flt(free.rate) or frappe.utils.flt(free.amount)
                        or frappe.utils.flt(free.net_amount) or free.get("item_tax_template")
                        or frappe.utils.flt(free.conversion_factor) != 1):
                        probe_failures[str(qty)] = "free row pricing or UOM"
                        continue
                    free_rows.append({"item_code": code, "uom": uom,
                        "qty": frappe.utils.cint(free_qty), "rate": 0, "amount": 0,
                        "net_amount": 0, "conversion_factor": 1,
                        "discount_percentage": frappe.utils.flt(free.discount_percentage),
                        "discount_amount": frappe.utils.flt(free.discount_amount)})
                quantities[str(qty)] = {"rate": unit, "free_rows": free_rows, "conversion_rate": probe_conversion}
            except Exception as error:
                # Preserve the reason without returning an internal stack trace.
                probe_failures[str(qty)] = str(error)[:180]
                continue
        if quantities:
            prepared = {"uom": uom, "quantities": quantities}
            # ERPNext's rounded same-item recursion, with no recursion offset
            # and no upper/later threshold, is floor(purchased / every) * free.
            # Prove its shape against all sampled invoices before exporting it.
            every = frappe.utils.cint(candidate["recurse_for"])
            free_per = frappe.utils.cint(candidate["free_qty"])
            formula_ok = (stable_rate is not None and 1 <= every <= 6
                and every == candidate["recurse_for"]
                and free_per > 0 and free_per == candidate["free_qty"]
                and 0 <= candidate["min_qty"] <= every and not candidate["max_qty"]
                and not candidate["recursion_over"] and len(quantities) == 12)
            free_template = None
            if formula_ok:
                for qty in range(1, 13):
                    sample = quantities[str(qty)]
                    expected_free = (qty // every) * free_per
                    free_rows = sample["free_rows"]
                    if (sample["rate"] != stable_rate
                        or len(free_rows) != (1 if expected_free else 0)):
                        formula_ok = False
                    elif expected_free:
                        row = free_rows[0]
                        template = dict(row)
                        template.pop("qty")
                        if row["qty"] != expected_free or (free_template is not None and free_template != template):
                            formula_ok = False
                        free_template = template
            if formula_ok and free_template is not None:
                prepared["recursive"] = {"every": every, "free_qty": free_per,
                    "rate": stable_rate, "conversion_rate": quantities["1"]["conversion_rate"],
                    "free_row": free_template}
                promotion_diagnostics[code] = "Verified recursive rule"
            else:
                promotion_diagnostics[code] = "Exact prepared quantities: " + ", ".join(sorted(quantities.keys(), key=int))
            promotion_quotes[code] = prepared
        else:
            promotion_diagnostics[code] = "No verified standard invoice probes"
        if probe_failures:
            # A compact diagnostic avoids silently treating an incomplete ladder
            # as a successfully synced recursive promotion.
            failure_summary = []
            for failed_qty in probe_failures:
                failure_summary.append(failed_qty + ": " + probe_failures[failed_qty])
            promotion_diagnostics[code] = promotion_diagnostics[code] + "; failed " + "; ".join(failure_summary)
    result["promotion_quotes"] = promotion_quotes
    result["promotion_diagnostics"] = promotion_diagnostics
frappe.response["message"] = result


