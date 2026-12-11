# Server Script: API / bcn_pos_clearing_test / Allow Guest = No
# Read-only accounting UAT. Builds a draft Journal Entry in memory; never saves or submits.
user = frappe.session.user
profile = frappe.get_doc("POS Profile", frappe.form_dict.get("pos_profile"))
profile.check_permission("read")
assigned = False
for row in profile.applicable_for_users:
    if row.user == user:
        assigned = True
if user == "Guest" or not assigned or profile.disabled:
    frappe.throw("POS Profile access denied")
company_currency = frappe.db.get_value("Company", profile.company, "default_currency")
if company_currency != "USD" or profile.currency != "USD":
    frappe.throw("This test requires USD company and profile currency")
clearing_mode = "BCN POS Clearing"
modes = {}
for row in profile.payments:
    mode = frappe.get_doc("Mode of Payment", row.mode_of_payment)
    mode.check_permission("read")
    for mapping in mode.accounts:
        if mapping.company == profile.company:
            account = frappe.get_doc("Account", mapping.default_account)
            account.check_permission("read")
            if account.company != profile.company or account.is_group or account.disabled:
                frappe.throw("Invalid payment account: " + mode.name)
            modes[mode.name] = {"account": account.name, "currency": account.account_currency, "type": mode.type, "account_type": account.account_type}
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
clearing = {"account": clearing_account, "currency": "USD", "type": "General"}
for cash in ("Cash USD", "Cash KHR"):
    if cash not in modes or modes[cash]["type"] != "Cash" or modes[cash]["currency"] != cash[-3:] or modes[cash]["account"] == clearing["account"]:
        frappe.throw("Invalid cash account: " + cash)
rate = frappe.utils.flt(frappe.call("erpnext.setup.utils.get_exchange_rate", from_currency="USD", to_currency="KHR", transaction_date=frappe.utils.today(), args="for_selling"))
if not (rate > 0):
    frappe.throw("Missing exchange rate")
# Test a representative $32 / KHR 131200 sale at the site's current rate.
total = 32
tests = [
    {"case": "USD exact", "usd": 32, "khr": 0, "change_currency": "USD"},
    {"case": "KHR exact", "usd": 0, "khr": frappe.utils.flt(total * rate, 0), "change_currency": "KHR"},
    {"case": "Split", "usd": 20, "khr": frappe.utils.flt(12 * rate, 0), "change_currency": "KHR"},
    {"case": "USD change", "usd": 40, "khr": 0, "change_currency": "USD"},
    {"case": "KHR change", "usd": 0, "khr": frappe.utils.flt(40 * rate, 0), "change_currency": "KHR"},
    {"case": "Cross currency change", "usd": 40, "khr": 0, "change_currency": "KHR"}
]
results = []
for case in tests:
    received = case["usd"] + case["khr"] / rate
    change_usd = received - total
    change_currency = case["change_currency"]
    change = frappe.utils.flt(change_usd * rate, 0) if change_currency == "KHR" else frappe.utils.flt(change_usd, 2)
    if change < 0:
        frappe.throw("Test tender insufficient at configured rate")
    net_usd = case["usd"] - (change if change_currency == "USD" else 0)
    net_khr = case["khr"] - (change if change_currency == "KHR" else 0)
    journal = frappe.get_doc({"doctype": "Journal Entry", "voucher_type": "Journal Entry", "company": profile.company, "posting_date": frappe.utils.today(), "multi_currency": 1})
    journal.check_permission("create")
    for currency, net in [("USD", net_usd), ("KHR", net_khr)]:
        if net:
            journal.append("accounts", {
                "account": modes["Cash " + currency]["account"],
                "account_currency": currency,
                "exchange_rate": 1 if currency == "USD" else 1 / rate,
                "debit_in_account_currency": net if net > 0 else 0,
                "credit_in_account_currency": -net if net < 0 else 0,
                "cost_center": profile.cost_center
            })
    journal.append("accounts", {
        "account": clearing["account"], "account_currency": "USD",
        "exchange_rate": 1, "credit_in_account_currency": total,
        "cost_center": profile.cost_center
    })
    journal.validate_multi_currency()
    journal.set_amounts_in_company_currency()
    journal.set_total_debit_credit()
    journal.validate_total_debit_and_credit()
    lines = []
    for row in journal.accounts:
        lines.append({"account": row.account, "currency": row.account_currency,
            "exchange_rate": row.exchange_rate, "debit_native": row.debit_in_account_currency,
            "credit_native": row.credit_in_account_currency, "debit_usd": row.debit, "credit_usd": row.credit})
    results.append({"case": case["case"], "received_usd": case["usd"], "received_khr": case["khr"],
        "change_currency": change_currency, "change_amount": change,
        "invoice_clearing_debit_usd_expected": total,
        "journal_debit_usd": journal.total_debit, "journal_credit_usd": journal.total_credit,
        "journal_difference": journal.difference, "lines": lines})
frappe.response["message"] = {"status": "Draft calculations passed", "usd_to_khr": rate,
    "clearing_account": clearing["account"], "tests": results, "saved_documents": 0}
