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
clearing_enabled = bool(frappe.db.get_value("Company", profile.company, "custom_default_pos_clearing_account"))
# Standard opening/closing amounts stay in USD; the snapshot retains native cash.
if clearing_enabled:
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
    if profile.currency != "USD" or frappe.db.get_value("Company", profile.company, "default_currency") != "USD":
        frappe.throw("Clearing shift requires USD company and profile currency")
    if not frappe.get_meta("POS Opening Entry").get_field("custom_bcn_cash_snapshot") or not frappe.get_meta("POS Closing Entry").get_field("custom_bcn_cash_snapshot"):
        frappe.throw("Install cash snapshot fields on POS Opening and Closing Entry")
    if not frappe.db.exists("Server Script", {"name": "BCN POS Clearing Closing Guard", "disabled": 0}):
        frappe.throw("Install clearing closing guard")
    # This first version accepts two physical cash modes only.
    if set(configured) - set((clearing_mode,)) != set(("Cash USD", "Cash KHR")):
        frappe.throw("Clearing shift pilot requires Cash USD and Cash KHR only")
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
    rate = 1
    native = {}
    if clearing_enabled:
        rate = frappe.utils.flt(frappe.call("erpnext.setup.utils.get_exchange_rate",
            from_currency="USD", to_currency="KHR", transaction_date=frappe.utils.today(), args="for_selling"))
        if not (rate > 0):
            frappe.throw("Valid opening exchange rate required")
    for mode in modes:
        if not isinstance(amounts.get(mode), (int, float)) or isinstance(amounts.get(mode), bool):
            frappe.throw("Invalid opening amount")
        value = frappe.utils.flt(amounts.get(mode))
        if not (0 <= value <= 1000000000000) or amounts.get(mode) is None:
            frappe.throw("Invalid opening amount")
        if clearing_enabled:
            digits = 0 if mode == "Cash KHR" else 2
            if value != frappe.utils.flt(value, digits):
                frappe.throw("Invalid opening currency precision")
            native[mode] = value
            value = frappe.utils.flt(value / rate if mode == "Cash KHR" else value, 2)
        opening.append("balance_details", {"mode_of_payment": mode, "opening_amount": value})
    if clearing_enabled:
        opening.custom_bcn_cash_snapshot = json.dumps({"version": 1, "usd_to_khr": rate, "native": native, "accounts": accounts})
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
                    frappe.throw("Consolidated payment rounding mismatch for " + customer + ". Accountant review required.")
            for account in tax_totals:
                closing.append("taxes", {"account_head": account, "amount": tax_totals[account]})
        else:
            balances = {}
            for row in opening.balance_details:
                balances[row.mode_of_payment] = {
                    "opening_amount": frappe.utils.flt(row.opening_amount),
                    "expected_amount": frappe.utils.flt(row.opening_amount)
                }
            for row in data.get("payments"):
                mode = row.get("mode_of_payment")
                if mode not in balances:
                    balances[mode] = {"opening_amount": 0, "expected_amount": 0}
                balances[mode]["expected_amount"] = balances[mode]["expected_amount"] + frappe.utils.flt(row.get("amount"))
            # Include currently configured methods even if unused.
            for row in profile.payments:
                if row.mode_of_payment not in balances:
                    balances[row.mode_of_payment] = {"opening_amount": 0, "expected_amount": 0}
            refs = []
            for row in data.get("invoices"):
                doctype = row.get("doctype")
                if doctype not in ("POS Invoice", "Sales Invoice"):
                    frappe.throw("Unsupported invoice type")
                # Standard payment amounts are invoice-currency amounts. Do not
                # silently combine invoices with different currencies.
                invoice = frappe.get_doc(doctype, row.get("name"))
                invoice.check_permission("read")
                if invoice.currency != profile.currency or invoice.company != profile.company:
                    frappe.throw("Mixed invoice currency or company. Reconcile in ERPNext.")
                field = "pos_invoice" if doctype == "POS Invoice" else "sales_invoice"
                table = "pos_invoices" if doctype == "POS Invoice" else "sales_invoices"
                closing.append(table, {
                    field: row.get("name"),
                    "posting_date": row.get("posting_date"),
                    "grand_total": row.get("grand_total"),
                    "customer": row.get("customer"),
                    "is_return": row.get("is_return"),
                    "return_against": row.get("return_against")
                })
                closing.grand_total = closing.grand_total + frappe.utils.flt(row.get("grand_total"))
                closing.net_total = closing.net_total + frappe.utils.flt(row.get("net_total"))
                closing.total_quantity = closing.total_quantity + frappe.utils.flt(row.get("total_qty"))
                closing.total_taxes_and_charges = closing.total_taxes_and_charges + frappe.utils.flt(row.get("total_taxes_and_charges"))
                refs.append(doctype + ":" + row.get("name"))
            for row in data.get("taxes"):
                closing.append("taxes", {"account_head": row.get("account_head"), "amount": row.get("tax_amount")})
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
