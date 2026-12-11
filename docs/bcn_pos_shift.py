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

if action == "open":
    modes = []
    for row in profile.payments:
        if row.mode_of_payment not in modes:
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
                "expected_amount": row["expected_amount"]
            })
        snapshot = json.dumps({"invoices": sorted(refs), "payments": rows, "grand_total": closing.grand_total})
        if action == "summary":
            closing.check_permission("create")
            frappe.response["message"] = {
                "status": "Ready",
                "opening_entry": opening.name,
                "currency": profile.currency,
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
                closing.append("payment_reconciliation", {
                    "mode_of_payment": mode,
                    "opening_amount": row["opening_amount"],
                    "expected_amount": row["expected_amount"],
                    "closing_amount": value,
                    "difference": value - row["expected_amount"]
                })
            closing.insert()
            closing.submit()
            frappe.response["message"] = {
                "name": closing.name,
                "status": closing.status,
                "opening_status": frappe.db.get_value("POS Opening Entry", opening.name, "status")
            }
else:
    frappe.throw("Invalid shift action")
