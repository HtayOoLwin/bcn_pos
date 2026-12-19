# Server Script: API / bcn_pos_shift / Allow Guest = No
# Call using POST. Uses standard ERPNext v16 opening and closing documents.
user = frappe.session.user
if user == "Guest":
    frappe.throw("Authentication required")

action = frappe.form_dict.get("action")
profile = frappe.get_doc("POS Profile", frappe.form_dict.get("pos_profile"))
profile.check_permission("read")
assigned = False
for row in profile.applicable_for_users:
    if row.user == user:
        assigned = True
if not assigned or profile.disabled:
    frappe.throw("POS Profile access denied")

amounts = frappe.form_dict.get("amounts") or "{}"
if isinstance(amounts, str):
    amounts = json.loads(amounts)
if not isinstance(amounts, dict):
    frappe.throw("Invalid amounts")

clearing_mode = "BCN POS Clearing"
configured = [row.mode_of_payment for row in profile.payments]
# New shifts never require clearing configuration. Preserve the old workflow
# only for an existing opening that actually carries a legacy snapshot.
clearing_enabled = False
legacy_snapshot = None
if action in ("summary", "close"):
    legacy_opening = frappe.get_doc("POS Opening Entry", frappe.form_dict.get("opening_entry"))
    legacy_opening.check_permission("read")
    if legacy_opening.user != user or legacy_opening.pos_profile != profile.name or legacy_opening.company != profile.company:
        frappe.throw("Opening Entry access denied")
    if legacy_opening.get("custom_bcn_cash_snapshot"):
        legacy_snapshot = json.loads(legacy_opening.custom_bcn_cash_snapshot)
        if legacy_snapshot.get("version") != 1:
            frappe.throw("Unsupported opening snapshot")
        clearing_enabled = True
if legacy_snapshot:
    clearing_account = legacy_snapshot.get("accounts", {}).get(clearing_mode)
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
    if profile.currency != "USD" or frappe.db.get_value("Company", profile.company, "default_currency") != "USD":
        frappe.throw("Clearing shift requires USD company and profile currency")
    if not frappe.get_meta("POS Opening Entry").get_field("custom_bcn_cash_snapshot") or not frappe.get_meta("POS Closing Entry").get_field("custom_bcn_cash_snapshot"):
        frappe.throw("Install cash snapshot fields on POS Opening and Closing Entry")
    if not frappe.db.exists("Server Script", {"name": "BCN POS Clearing Closing Guard", "disabled": 0}):
        frappe.throw("Install clearing closing guard")
    # This first version accepts two physical cash modes only.
    accounts = {clearing_mode: clearing_account}
    for mode in ("Cash USD", "Cash KHR"):
        mop = frappe.get_doc("Mode of Payment", mode)
        for mapping in mop.accounts:
            if mapping.company == profile.company:
                accounts[mode] = mapping.default_account
    if set(accounts.keys()) != set(("Cash USD", "Cash KHR", clearing_mode)) or len(set(accounts.values())) != 3:
        frappe.throw("Configure all three distinct payment accounts")
    for mode in accounts:
        acc = frappe.db.get_value("Account", accounts[mode], ["company", "account_currency", "root_type", "account_type", "is_group", "disabled"], as_dict=True)
        currency = "USD" if mode == clearing_mode else mode[-3:]
        if not acc or acc.company != profile.company or acc.account_currency != currency or acc.root_type != "Asset" or acc.disabled or acc.is_group:
            frappe.throw("Invalid payment account: " + mode)

if action == "open":
    modes = []
    for row in profile.payments:
        if row.mode_of_payment != clearing_mode and row.mode_of_payment not in modes:
            modes.append(row.mode_of_payment)
    if not modes or set(amounts.keys()) != set(modes):
        frappe.throw("Enter opening amounts for all configured payment methods")
    if frappe.db.exists("POS Opening Entry", {"user": user, "status": "Open", "docstatus": 1}):
        frappe.throw("An open shift already exists. Sign in again.")
    if frappe.db.exists("POS Opening Entry", {"pos_profile": profile.name, "status": "Open", "docstatus": 1}):
        frappe.throw("This POS Profile is already open")
    opening = frappe.get_doc({
        "doctype": "POS Opening Entry",
        "company": profile.company,
        "pos_profile": profile.name,
        "user": user,
        "posting_date": frappe.utils.today(),
        "period_start_date": frappe.utils.now_datetime()
    })
    for mode in modes:
        if not isinstance(amounts.get(mode), (int, float)) or isinstance(amounts.get(mode), bool):
            frappe.throw("Invalid opening amount")
        value = frappe.utils.flt(amounts.get(mode))
        if not (0 <= value <= 1000000000000) or amounts.get(mode) is None:
            frappe.throw("Invalid opening amount")
        opening.append("balance_details", {"mode_of_payment": mode, "opening_amount": value})
    opening.insert()
    opening.submit()
    frappe.response["message"] = {"name": opening.name, "status": opening.status}

elif action in ("summary", "close", "status"):
    opening = frappe.get_doc("POS Opening Entry", frappe.form_dict.get("opening_entry"))
    opening.check_permission("read")
    if opening.user != user or opening.pos_profile != profile.name or opening.company != profile.company:
        frappe.throw("Opening Entry access denied")
    existing = frappe.get_list(
        "POS Closing Entry",
        filters={"pos_opening_entry": opening.name, "docstatus": ["<", 2]},
        fields=["name", "status", "docstatus"],
        limit_page_length=2
    )
    if existing:
        frappe.response["message"] = {
            "name": existing[0].name,
            "status": existing[0].status,
            "opening_status": opening.status
        }
    elif action == "status":
        frappe.response["message"] = {"status": "None", "opening_status": opening.status}
    else:
        if opening.docstatus != 1 or opening.status != "Open":
            frappe.throw("Opening Entry is not open")
        end = frappe.utils.now_datetime()
        data = frappe.call(
            "erpnext.accounts.doctype.pos_closing_entry.pos_closing_entry.get_invoices",
            start=opening.period_start_date,
            end=end,
            pos_profile=profile.name,
            user=user
        )
        closing = frappe.get_doc({
            "doctype": "POS Closing Entry",
            "pos_opening_entry": opening.name,
            "company": opening.company,
            "pos_profile": opening.pos_profile,
            "user": user,
            "period_start_date": opening.period_start_date,
            "period_end_date": end,
            "posting_date": frappe.utils.today(),
            "grand_total": 0,
            "net_total": 0,
            "total_quantity": 0,
            "total_taxes_and_charges": 0
        })
        if opening.get("custom_bcn_cash_snapshot"):
            if not clearing_enabled:
                frappe.throw("Restore the Company clearing account to close this shift")
            opened = json.loads(opening.custom_bcn_cash_snapshot)
            if opened.get("version") != 1 or opened.get("accounts") != accounts:
                frappe.throw("Opening payment mapping changed")
            rate = frappe.utils.flt(opened.get("usd_to_khr"))
            if not (rate > 0):
                frappe.throw("Invalid shift rate")
            balances = {}
            for mode in ("Cash USD", "Cash KHR"):
                amount = frappe.utils.flt(opened["native"][mode])
                balances[mode] = {"opening_amount": amount, "expected_amount": amount}
            refs = []
            tax_totals = {}
            groups = {}
            for row in data.get("invoices"):
                if row.get("doctype") != "POS Invoice":
                    frappe.throw("Unexpected Sales Invoice in clearing shift")
                invoice = frappe.get_doc("POS Invoice", row.get("name"))
                invoice.check_permission("read")
                if invoice.company != profile.company or invoice.is_return or not invoice.get("custom_bcn_tender_details"):
                    frappe.throw("Legacy or return invoice in clearing shift; accountant review required")
                details = json.loads(invoice.custom_bcn_tender_details)
                if details.get("strategy") != "bcn_clearing_v1" or details.get("opening_entry") != opening.name or details.get("accounts") != accounts or frappe.utils.flt(details.get("usd_to_khr")) != rate:
                    frappe.throw("Invalid clearing invoice metadata: " + invoice.name)
                if not frappe.db.exists("Journal Entry", {"name": details.get("journal_entry"), "company": profile.company, "docstatus": 1}):
                    frappe.throw("Missing submitted cash journal: " + invoice.name)
                for unit in ("USD", "KHR"):
                    mode = "Cash " + unit
                    balances[mode]["expected_amount"] = frappe.utils.flt(balances[mode]["expected_amount"] + frappe.utils.flt(details["net"][unit]), 0 if unit == "KHR" else 2)
                if len(invoice.payments) != 1 or invoice.payments[0].mode_of_payment != clearing_mode or invoice.payments[0].account != accounts[clearing_mode] or frappe.utils.flt(invoice.base_paid_amount, 2) != frappe.utils.flt(details.get("base_payable"), 2):
                    frappe.throw("Invalid invoice clearing payment")
                customer = invoice.customer
                conversion = frappe.utils.flt(invoice.conversion_rate)
                if customer not in groups:
                    groups[customer] = {"currency": invoice.currency, "conversion": conversion, "native": 0, "base": 0}
                group = groups[customer]
                if group["currency"] != invoice.currency or group["conversion"] != conversion:
                    frappe.throw("Standard consolidation cannot mix rates for one customer")
                group["native"] = group["native"] + frappe.utils.flt(invoice.paid_amount)
                group["base"] = group["base"] + frappe.utils.flt(invoice.base_paid_amount)
                closing.append("pos_invoices", {"pos_invoice": invoice.name, "posting_date": invoice.posting_date,
                    "grand_total": frappe.utils.flt(invoice.base_grand_total), "customer": customer,
                    "is_return": 0})
                closing.grand_total = closing.grand_total + frappe.utils.flt(invoice.base_grand_total)
                closing.net_total = closing.net_total + frappe.utils.flt(invoice.base_net_total)
                closing.total_quantity = closing.total_quantity + frappe.utils.flt(invoice.total_qty)
                closing.total_taxes_and_charges = closing.total_taxes_and_charges + frappe.utils.flt(invoice.base_total_taxes_and_charges)
                for tax in invoice.taxes:
                    tax_totals[tax.account_head] = frappe.utils.flt(tax_totals.get(tax.account_head)) + frappe.utils.flt(tax.base_tax_amount_after_discount_amount)
                refs.append("POS Invoice:" + invoice.name)
            for customer in groups:
                group = groups[customer]
                if frappe.utils.flt(group["native"] * group["conversion"], 2) != frappe.utils.flt(group["base"], 2):
                    merged_base = frappe.utils.flt(group["native"] * group["conversion"], 2)
                    recorded_base = frappe.utils.flt(group["base"], 2)
                    frappe.throw("Consolidated payment rounding mismatch for " + customer + ". Accountant review required. " + json.dumps({"opening_entry": opening.name, "currency": group["currency"], "conversion_rate": group["conversion"], "payment_mode": clearing_mode, "native_payment_total": group["native"], "recorded_base_total": recorded_base, "consolidated_base_total": merged_base, "difference_base": frappe.utils.flt(merged_base - recorded_base, 2)}))
            for account in tax_totals:
                closing.append("taxes", {"account_head": account, "amount": tax_totals[account]})
        else:
            # Normal shifts store opening/counts and closing reconciliation in
            # company currency. Use historical invoice base amounts, not today's
            # exchange rate, and never sum raw USD and KHR invoice amounts.
            company_currency = frappe.db.get_value("Company", profile.company, "default_currency")
            if company_currency != profile.currency:
                frappe.throw("Closing requires POS Profile currency to match Company currency")
            balances = {}
            for row in opening.balance_details:
                balances[row.mode_of_payment] = {
                    "opening_amount": frappe.utils.flt(row.opening_amount),
                    "expected_amount": frappe.utils.flt(row.opening_amount)
                }
            for row in profile.payments:
                if row.mode_of_payment != clearing_mode and row.mode_of_payment not in balances:
                    balances[row.mode_of_payment] = {"opening_amount": 0, "expected_amount": 0}
            refs = []
            tax_totals = {}
            groups = {}
            for row in data.get("invoices"):
                doctype = row.get("doctype")
                if doctype not in ("POS Invoice", "Sales Invoice"):
                    frappe.throw("Unsupported invoice type")
                invoice = frappe.get_doc(doctype, row.get("name"))
                invoice.check_permission("read")
                if invoice.company != profile.company:
                    frappe.throw("Invoice company differs: " + invoice.name)
                if invoice.currency not in ("USD", "KHR") and invoice.currency != company_currency:
                    frappe.throw("Unsupported invoice currency: " + invoice.name)
                conversion = frappe.utils.flt(invoice.conversion_rate)
                if not conversion > 0:
                    frappe.throw("Invalid invoice conversion rate: " + invoice.name)
                if doctype == "POS Invoice":
                    customer = invoice.customer
                    if customer not in groups:
                        groups[customer] = {"currency": invoice.currency, "rate": conversion, "payments": {}}
                    group = groups[customer]
                    if group["currency"] != invoice.currency or group["rate"] != conversion:
                        frappe.throw("Standard consolidation cannot mix currency or exchange rates for customer " + customer)
                # Standard ERPNext change is separate from payment rows. BCN
                # same-currency checkout already records net payment and zero
                # standard change, so its custom change is not deducted again.
                change = frappe.utils.flt(invoice.change_amount)
                change_index = None
                if change:
                    matching_cash = []
                    matching = []
                    cash = []
                    for payment in invoice.payments:
                        if payment.account == invoice.account_for_change_amount:
                            matching.append(payment.idx)
                            if payment.type == "Cash":
                                matching_cash.append(payment.idx)
                        if payment.type == "Cash":
                            cash.append(payment.idx)
                    candidates = matching_cash or matching or cash
                    if not candidates:
                        frappe.throw("Cannot identify change payment row: " + invoice.name)
                    change_index = candidates[0]
                for payment in invoice.payments:
                    mode = payment.mode_of_payment
                    if mode == clearing_mode and frappe.utils.flt(payment.amount):
                        frappe.throw("Legacy clearing payment needs its original shift workflow")
                    if mode == clearing_mode:
                        continue
                    if mode not in balances:
                        balances[mode] = {"opening_amount": 0, "expected_amount": 0}
                    native_amount = frappe.utils.flt(payment.amount)
                    base_amount = frappe.utils.flt(payment.base_amount)
                    if native_amount:
                        account = frappe.db.get_value("Account", payment.account, ["company", "account_currency"], as_dict=True)
                        if not account or account.company != profile.company or account.account_currency not in (invoice.currency, company_currency):
                            frappe.throw("Incompatible payment account: " + invoice.name + " / " + mode)
                        if frappe.utils.flt(native_amount * conversion, 2) != frappe.utils.flt(base_amount, 2):
                            frappe.throw("Payment exchange amount mismatch: " + invoice.name)
                    if payment.idx == change_index:
                        native_amount = native_amount - change
                        base_amount = base_amount - frappe.utils.flt(invoice.base_change_amount)
                    balances[mode]["expected_amount"] = balances[mode]["expected_amount"] + base_amount
                    if doctype == "POS Invoice":
                        key = mode + "|" + (payment.account or "")
                        if key not in group["payments"]:
                            group["payments"][key] = {"native": 0, "base": 0}
                        amounts_by_account = group["payments"][key]
                        amounts_by_account["native"] = amounts_by_account["native"] + frappe.utils.flt(payment.amount)
                        amounts_by_account["base"] = amounts_by_account["base"] + frappe.utils.flt(payment.base_amount)
                field = "pos_invoice" if doctype == "POS Invoice" else "sales_invoice"
                table = "pos_invoices" if doctype == "POS Invoice" else "sales_invoices"
                closing.append(table, {
                    field: invoice.name,
                    "posting_date": invoice.posting_date,
                    "grand_total": frappe.utils.flt(invoice.base_grand_total),
                    "customer": invoice.customer,
                    "is_return": invoice.is_return,
                    "return_against": invoice.return_against
                })
                closing.grand_total = closing.grand_total + frappe.utils.flt(invoice.base_grand_total)
                closing.net_total = closing.net_total + frappe.utils.flt(invoice.base_net_total)
                closing.total_quantity = closing.total_quantity + frappe.utils.flt(invoice.total_qty)
                closing.total_taxes_and_charges = closing.total_taxes_and_charges + frappe.utils.flt(invoice.base_total_taxes_and_charges)
                for tax in invoice.taxes:
                    tax_totals[tax.account_head] = frappe.utils.flt(tax_totals.get(tax.account_head)) + frappe.utils.flt(tax.base_tax_amount_after_discount_amount)
                refs.append(doctype + ":" + invoice.name)
            for customer in groups:
                group = groups[customer]
                for key in group["payments"]:
                    values = group["payments"][key]
                    if frappe.utils.flt(values["native"] * group["rate"], 2) != frappe.utils.flt(values["base"], 2):
                        merged_base = frappe.utils.flt(values["native"] * group["rate"], 2)
                        recorded_base = frappe.utils.flt(values["base"], 2)
                        frappe.throw("Consolidated payment rounding mismatch for " + customer + ". Accountant review required. " + json.dumps({"opening_entry": opening.name, "currency": group["currency"], "conversion_rate": group["rate"], "payment_account": key, "native_payment_total": values["native"], "recorded_base_total": recorded_base, "consolidated_base_total": merged_base, "difference_base": frappe.utils.flt(merged_base - recorded_base, 2)}))
            for account in tax_totals:
                closing.append("taxes", {"account_head": account, "amount": tax_totals[account]})
            for mode in balances:
                balances[mode]["expected_amount"] = frappe.utils.flt(balances[mode]["expected_amount"], 2)
            closing.grand_total = frappe.utils.flt(closing.grand_total, 2)
            closing.net_total = frappe.utils.flt(closing.net_total, 2)
            closing.total_taxes_and_charges = frappe.utils.flt(closing.total_taxes_and_charges, 2)
        rows = []
        for mode in sorted(balances.keys()):
            row = balances[mode]
            rows.append({
                "mode_of_payment": mode,
                "opening_amount": row["opening_amount"],
                "expected_amount": row["expected_amount"],
                "currency": mode[-3:] if opening.get("custom_bcn_cash_snapshot") else profile.currency
            })
        snapshot = json.dumps({"invoices": sorted(refs), "payments": rows, "grand_total": closing.grand_total})
        if action == "summary":
            closing.check_permission("create")
            frappe.response["message"] = {
                "status": "Ready",
                "opening_entry": opening.name,
                "currency": profile.currency,
                "native_cash": bool(opening.get("custom_bcn_cash_snapshot")),
                "invoice_count": len(refs),
                "grand_total": closing.grand_total,
                "payments": rows,
                "snapshot": snapshot
            }
        else:
            if frappe.form_dict.get("snapshot") != snapshot:
                frappe.throw("Shift totals changed. Reload closing summary and recount.")
            if set(amounts.keys()) != set(balances.keys()):
                frappe.throw("Enter closing amounts for every payment method")
            for row in rows:
                mode = row["mode_of_payment"]
                if not isinstance(amounts.get(mode), (int, float)) or isinstance(amounts.get(mode), bool):
                    frappe.throw("Invalid closing amount")
                value = frappe.utils.flt(amounts.get(mode))
                if not (0 <= value <= 1000000000000) or amounts.get(mode) is None:
                    frappe.throw("Invalid closing amount")
                opening_amount = row["opening_amount"]
                expected_amount = row["expected_amount"]
                digits = 0 if row["currency"] == "KHR" else 2
                if value != frappe.utils.flt(value, digits):
                    frappe.throw("Invalid counted currency precision: " + mode)
                if frappe.utils.flt(value - expected_amount, digits) != 0:
                    frappe.throw("Closing amount must match expected amount for " + mode)
                if opening.get("custom_bcn_cash_snapshot"):
                    digits = 0 if mode == "Cash KHR" else 2
                    if value != frappe.utils.flt(value, digits):
                        frappe.throw("Invalid counted currency precision")
                    divisor = rate if mode == "Cash KHR" else 1
                    opening_amount = frappe.utils.flt(opening_amount / divisor, 2)
                    expected_amount = frappe.utils.flt(expected_amount / divisor, 2)
                    value = frappe.utils.flt(value / divisor, 2)
                closing.append("payment_reconciliation", {
                    "mode_of_payment": mode,
                    "opening_amount": opening_amount,
                    "expected_amount": expected_amount,
                    "closing_amount": value,
                    "difference": frappe.utils.flt(value - expected_amount, 2)
                })
            if opening.get("custom_bcn_cash_snapshot"):
                closing.custom_bcn_cash_snapshot = json.dumps({"version": 1, "opening_entry": opening.name,
                    "usd_to_khr": rate, "accounts": accounts, "rows": rows, "counted_native": amounts,
                    "invoice_refs": sorted(refs)})
            closing.insert()
            closing.submit()
            frappe.response["message"] = {
                "name": closing.name,
                "status": closing.status,
                "opening_status": frappe.db.get_value("POS Opening Entry", opening.name, "status")
            }
else:
    frappe.throw("Invalid shift action")
