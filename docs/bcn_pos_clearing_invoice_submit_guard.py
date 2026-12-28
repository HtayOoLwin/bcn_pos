# BCN mixed cash v1
# Server Script: DocType Event / POS Invoice / Before Submit
# Name: BCN POS Clearing Invoice Submit Guard
clearing_mode = "BCN POS Clearing"
profile_modes = []
if doc.pos_profile:
    profile = frappe.get_doc("POS Profile", doc.pos_profile)
    profile_modes = [row.mode_of_payment for row in profile.payments]
if doc.is_return and doc.return_against:
    previous = frappe.db.get_value("POS Invoice", doc.return_against, "custom_bcn_tender_details")
    if previous and json.loads(previous).get("strategy") in ("bcn_clearing_v1", "bcn_mixed_currency_v1", "bcn_profile_direct_v2"):
        frappe.throw("Clearing pilot returns require a paired refund workflow; do not submit a standard POS return")
clearing_account = frappe.db.get_value("Company", doc.company, "custom_default_pos_clearing_account") if frappe.get_meta("Company").get_field("custom_default_pos_clearing_account") else None
if doc.get("custom_bcn_tender_details") and json.loads(doc.custom_bcn_tender_details).get("strategy") == "bcn_clearing_v1":
    if doc.is_return:
        frappe.throw("Returns are disabled in the clearing pilot")
    if not doc.get("custom_bcn_tender_details"):
        frappe.throw("Use BCN POS clearing checkout for this profile")
    details = json.loads(doc.custom_bcn_tender_details)
    if details.get("strategy") != "bcn_clearing_v1" or details.get("request_id") != doc.get("custom_bcn_payment_request_id") or details.get("invoice_currency") != doc.currency:
        frappe.throw("Invalid clearing payment details")
    if details.get("accounts", {}).get(clearing_mode) != clearing_account:
        frappe.throw("Clearing account differs from Company default")
    journal = frappe.get_doc("Journal Entry", details.get("journal_entry"))
    if journal.docstatus != 1 or journal.company != doc.company or journal.user_remark != "BCN POS Clearing: " + doc.name + " / " + details["request_id"]:
        frappe.throw("Missing or invalid paired cash journal")
    for payment in doc.payments:
        if payment.amount and (payment.mode_of_payment != clearing_mode or payment.account != details["accounts"][clearing_mode]):
            frappe.throw("Unexpected POS payment account")
    if frappe.utils.flt(doc.base_paid_amount, 2) != frappe.utils.flt(details["base_payable"], 2) or doc.change_amount or doc.outstanding_amount:
        frappe.throw("Invalid paid total on clearing invoice")

# Reject an unpaired standard clearing payment; mixed metadata and cash
# journal must match the actual submitted invoice and native amounts.
details = json.loads(doc.get("custom_bcn_tender_details") or "{}")
# BCN profile split v2
if details.get("profile_split_version") == 2:
    modes = details.get("split_modes") or {}
    received = details.get("split_received") or {}
    net = details.get("split_net") or {}
    cross = details.get("strategy") == "bcn_mixed_currency_v1"
    if (doc.is_return or details.get("strategy") not in ("bcn_mixed_currency_v1", "bcn_profile_direct_v2")
            or details.get("request_id") != doc.get("custom_bcn_payment_request_id")
            or details.get("invoice_currency") != doc.currency or not modes
            or set(modes.keys()) != set(net.keys()) or set(net.keys()) != set(received.keys())):
        frappe.throw("Invalid profile split invoice")
    opening = frappe.get_doc("POS Opening Entry", details.get("opening_entry"))
    if opening.status != "Open" or opening.user != doc.owner or opening.pos_profile != doc.pos_profile or opening.company != doc.company:
        frappe.throw("Split invoice shift mismatch")
    rate = frappe.utils.flt(details.get("usd_to_khr"))
    base = frappe.utils.flt(details.get("base_payable"), 2)
    total = frappe.utils.flt(doc.rounded_total or doc.grand_total)
    change = frappe.utils.flt(details.get("change_amount"))
    change_mode = details.get("change_mode")
    if not rate > 0 or change < 0 or doc.change_amount or doc.outstanding_amount or doc.paid_amount != total or frappe.utils.flt(doc.base_paid_amount, 2) != base:
        frappe.throw("Invalid profile split totals")
    if change and (change_mode not in modes or modes[change_mode]["type"] != "Cash" or modes[change_mode]["currency"] != details.get("change_currency")):
        frappe.throw("Invalid profile split change")
    expected = {}
    computed_base = 0
    computed_native = 0
    for mode in modes:
        info = modes[mode]
        unit = info["currency"]
        digits = 0 if unit == "KHR" else 2
        value = frappe.utils.flt(net[mode], digits)
        account = frappe.db.get_value("Account", info["account"], ["company", "account_currency", "account_type", "root_type", "is_group", "disabled"], as_dict=True)
        mop = frappe.get_doc("Mode of Payment", mode)
        if (mode not in profile_modes or mode == clearing_mode or unit not in ("USD","KHR")
                or info["type"] not in ("Cash","Bank","General") or not account or account.company != doc.company
                or account.account_currency != unit or account.root_type != "Asset" or account.is_group or account.disabled
                or account.account_type != ("Cash" if info["type"] == "Cash" else "Bank")
                or not mop.enabled or mop.type != info["type"]
                or [r.default_account for r in mop.accounts if r.company == doc.company] != [info["account"]]
                or (info["type"] != "Cash" and details.get("manual_confirmed") != 1)
                or not 0 <= value <= frappe.utils.flt(received[mode])
                or value != frappe.utils.flt(frappe.utils.flt(received[mode]) - (change if mode == change_mode else 0), digits)):
            frappe.throw("Invalid profile split tender: " + mode)
        if not cross and doc.currency == "KHR" and abs(frappe.utils.flt(value / rate, 2) * rate - value) > 0.000001:
            frappe.throw("Direct KHR split row does not convert exactly")
        computed_base = computed_base + frappe.utils.flt(value if unit == "USD" else value / rate, 2)
        computed_native = computed_native + (value if unit == doc.currency else (value * rate if doc.currency == "KHR" else value / rate))
        if value:
            expected[mode] = {"account": info["account"], "currency": unit, "amount": value, "type": info["type"]}
    if frappe.utils.flt(computed_base, 2) != base or frappe.utils.flt(computed_native, 0 if doc.currency == "KHR" else 2) != total:
        frappe.throw("Profile split tender totals differ")
    if cross:
        if len(doc.payments) != 1 or doc.payments[0].mode_of_payment != clearing_mode or doc.payments[0].account != clearing_account or doc.payments[0].amount != total:
            frappe.throw("Invalid profile split clearing payment")
        journal = frappe.get_doc("Journal Entry", details.get("journal_entry"))
        if journal.docstatus != 1 or journal.company != doc.company or str(journal.posting_date) != str(doc.posting_date) or journal.user_remark != "BCN POS Mixed Cash: " + doc.name + " / " + details["request_id"]:
            frappe.throw("Missing profile split journal")
        by_account = {}
        for mode in expected:
            info = expected[mode]
            if info["account"] == clearing_account or info["account"] in by_account:
                frappe.throw("Duplicate split journal account")
            by_account[info["account"]] = info
        seen = []
        for row in journal.accounts:
            if row.account in seen:
                frappe.throw("Duplicate split journal row")
            seen.append(row.account)
            if row.account == clearing_account:
                if row.account_currency != "USD" or row.debit or row.debit_in_account_currency or row.credit_in_account_currency != base or frappe.utils.flt(row.credit, 2) != base:
                    frappe.throw("Invalid clearing credit")
            else:
                info = by_account.get(row.account)
                if not info or row.account_currency != info["currency"] or row.credit or row.credit_in_account_currency or row.debit_in_account_currency != info["amount"] or frappe.utils.flt(row.debit, 2) != frappe.utils.flt(info["amount"] if info["currency"] == "USD" else info["amount"] / rate, 2):
                    frappe.throw("Invalid split journal debit")
        if set(seen) != set(list(by_account.keys()) + [clearing_account]):
            frappe.throw("Split journal rows missing")
    else:
        if details.get("journal_entry") or any(modes[m]["currency"] != doc.currency for m in modes):
            frappe.throw("Direct split must use invoice-currency accounts")
        seen = []
        for row in doc.payments:
            info = expected.get(row.mode_of_payment)
            if not info or row.mode_of_payment in seen or row.account != info["account"] or row.type != info["type"] or row.amount != info["amount"]:
                frappe.throw("Invalid direct split payment row")
            seen.append(row.mode_of_payment)
        if set(seen) != set(expected.keys()):
            frappe.throw("Direct split payment rows missing")
elif details.get("strategy") == "bcn_mixed_currency_v1":
    accounts = details.get("accounts") or {}
    if (doc.is_return or details.get("request_id") != doc.get("custom_bcn_payment_request_id")
            or details.get("invoice_currency") != doc.currency or not clearing_account
            or accounts.get(clearing_mode) != clearing_account
            or set(accounts.keys()) != set(("Cash USD", "Cash KHR", clearing_mode))
            or len(set(accounts.values())) != 3):
        frappe.throw("Invalid mixed cash invoice")
    opening = frappe.get_doc("POS Opening Entry", details.get("opening_entry"))
    if opening.status != "Open" or opening.user != doc.owner or opening.pos_profile != doc.pos_profile or opening.company != doc.company:
        frappe.throw("Mixed cash invoice shift mismatch")
    base = frappe.utils.flt(details.get("base_payable"), 2)
    total = frappe.utils.flt(doc.rounded_total or doc.grand_total)
    if (len(doc.payments) != 1 or doc.payments[0].mode_of_payment != clearing_mode
            or doc.payments[0].account != clearing_account or doc.payments[0].amount != total
            or frappe.utils.flt(doc.base_paid_amount, 2) != base
            or frappe.utils.flt(doc.base_rounded_total or doc.base_grand_total, 2) != base
            or doc.paid_amount != total or doc.change_amount or doc.outstanding_amount):
        frappe.throw("Invalid mixed invoice payment")
    journal = frappe.get_doc("Journal Entry", details.get("journal_entry"))
    if (journal.docstatus != 1 or journal.company != doc.company or str(journal.posting_date) != str(doc.posting_date)
            or journal.user_remark != "BCN POS Mixed Cash: " + doc.name + " / " + details["request_id"]):
        frappe.throw("Missing mixed cash journal")
    rate = frappe.utils.flt(details.get("usd_to_khr"))
    if not rate > 0:
        frappe.throw("Invalid mixed cash rate")
    net = details.get("net") or {}
    received = details.get("received") or {}
    change = frappe.utils.flt(details.get("change_amount"))
    change_unit = details.get("change_currency")
    if change < 0 or change_unit not in ("USD", "KHR"):
        frappe.throw("Invalid mixed cash change")
    expected_rows = {clearing_account: ("USD", 0, base)}
    for unit in ("USD", "KHR"):
        digits = 0 if unit == "KHR" else 2
        value = frappe.utils.flt(net.get(unit), digits)
        if value < 0 or value != frappe.utils.flt(frappe.utils.flt(received.get(unit)) - (change if unit == change_unit else 0), digits):
            frappe.throw("Mixed cash native tender does not match")
        if value:
            expected_rows[accounts["Cash " + unit]] = (unit, value, 0)
    seen = []
    for row in journal.accounts:
        expected = expected_rows.get(row.account)
        if (not expected or row.account in seen or row.account_currency != expected[0]
                or row.debit_in_account_currency != expected[1] or row.credit_in_account_currency != expected[2]
                or frappe.utils.flt(row.debit, 2) != frappe.utils.flt(expected[1] / rate if expected[0] == "KHR" else expected[1], 2)
                or frappe.utils.flt(row.credit, 2) != expected[2]):
            frappe.throw("Mixed journal line does not match native cash")
        seen.append(row.account)
    if set(seen) != set(expected_rows.keys()):
        frappe.throw("Mixed journal has missing lines")
elif details.get("strategy") != "bcn_clearing_v1":
    if any(row.mode_of_payment == clearing_mode and row.amount for row in doc.payments):
        frappe.throw("Use BCN POS mixed checkout for clearing payments")

