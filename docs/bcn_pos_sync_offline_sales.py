# BCN profile rounded change policy v1
# BCN base-neutral rounded change v1
# BCN drawer change v1
# Server Script: API / bcn_pos_sync_offline_sales / Allow Guest = No
# Offline pilot: same-currency cash only. Recalculate at the original sale
# date, then reject mismatched snapshots; never silently reprice a paid sale.
# Deploy separately from the existing online checkout API.
# Required custom field: POS Invoice.custom_bcn_payment_request_id (Data, Unique, No Copy).
# Use the same request_id for retries. Never call db.commit() here.
# Mixed cash feature is opt-in for updated clients and independently guarded.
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


def profile_split_values(tenders, modes, currency, total, rate, change_mode, supplied_change, base_total, allow_drawer_change=False, allow_rounded_change=False, max_rounding_khr=20):
    if not tenders or not set(tenders.keys()).issubset(set(modes.keys())):
        frappe.throw("Invalid configured split payment modes")
    received = {}
    native_equivalent = 0
    for mode in tenders:
        info = modes[mode]
        amount = tenders[mode]
        unit = info["currency"]
        if not isinstance(amount, (int, float)) or isinstance(amount, bool) or not (0 < amount <= 1000000000000) or amount != frappe.utils.flt(amount, 0 if unit == "KHR" else 2):
            frappe.throw("Invalid tender amount: " + mode)
        received[mode] = amount
        native_equivalent = native_equivalent + (amount * rate if unit == "USD" else amount)
    due = total * rate if currency == "USD" else total
    excess = native_equivalent - due
    if excess < -0.000001:
        frappe.throw("Insufficient split payment")
    net = dict(received)
    change = 0
    rounding_khr = 0
    if excess > 0.000001:
        if change_mode not in modes or modes[change_mode]["type"] != "Cash" or (change_mode not in received and not allow_drawer_change):
            frappe.throw("Select a received cash method for change")
        unit = modes[change_mode]["currency"]
        raw = excess / rate if unit == "USD" else excess
        digits = 2 if unit == "USD" else 0
        scaled = raw * (100 if unit == "USD" else 1)
        if abs(scaled - int(scaled) - 0.5) < 0.0000001:
            frappe.throw("Use exact payment to avoid midpoint rounding")
        change = frappe.utils.flt(raw, digits)
        difference = excess - (change * rate if unit == "USD" else change)
        if abs(difference) > 0.000001 and change and allow_drawer_change and allow_rounded_change and all(modes[m]["type"] == "Cash" for m in received):
            if -max_rounding_khr <= difference < 0 and abs(difference) < (rate / 200 if unit == "USD" else 0.5):
                rounding_khr = frappe.utils.flt(difference, 8)
        if change > received.get(change_mode, 0):
            if not allow_drawer_change or not all(modes[m]["type"] == "Cash" for m in received):
                frappe.throw("Drawer change requires cash tenders and enabled drawer settlement")
        if allow_drawer_change and abs(difference) > 0.000001 and not rounding_khr:
            frappe.throw("Change denomination cannot return the exact amount; choose another cash currency")
        net[change_mode] = frappe.utils.flt(received.get(change_mode, 0) - change, digits)
    if change != frappe.utils.flt(supplied_change):
        frappe.throw("Change calculation differs")
    base = 0
    actual = 0
    cross = any(modes[m]["currency"] != currency or net[m] < 0 for m in net)
    for mode in net:
        unit = modes[mode]["currency"]
        value = net[mode]
        converted = value if unit == "USD" else value / rate
        if abs(abs(converted * 100) - int(abs(converted * 100)) - 0.5) < 0.0000001:
            frappe.throw("Tender conversion is at a rounding midpoint")
        base = base + frappe.utils.flt(converted, 2)
        actual = actual + (value if unit == currency else (value * rate if currency == "KHR" else value / rate))
    if frappe.utils.flt(base, 2) != base_total or (frappe.utils.flt(actual, 0 if currency == "KHR" else 2) != total and not (cross and rounding_khr)):
        frappe.throw("Split does not balance in invoice and company currencies")
    if rounding_khr and not cross:
        frappe.throw("Split does not balance in invoice and company currencies")
    return {"received": received, "net": net, "change": change, "cross": cross, "rounding_khr": rounding_khr}


def profile_split_journal(invoice, details):
    modes = details["split_modes"]
    net = details["split_net"]
    rate = details["usd_to_khr"]
    base = details["base_payable"]
    clearing = details["account"]
    journal = frappe.get_doc({"doctype": "Journal Entry", "voucher_type": "Journal Entry",
        "company": invoice.company, "posting_date": invoice.posting_date, "multi_currency": 1,
        "custom_remark": 1, "user_remark": "BCN POS Mixed Cash: " + invoice.name + " / " + details["request_id"]})
    journal.check_permission("create")
    journal.check_permission("submit")
    # Use one line per method. Distinct ledger mappings are required for
    # cross currency so guard verification is unambiguous.
    used = []
    for mode in net:
        if not net[mode]:
            continue
        info = modes[mode]
        if info["account"] in used or info["account"] == clearing:
            frappe.throw("Cross-currency split requires distinct payment accounts")
        used.append(info["account"])
        journal.append("accounts", {"account": info["account"], "account_currency": info["currency"],
            "exchange_rate": 1 if info["currency"] == "USD" else 1 / rate,
            "debit_in_account_currency": max(net[mode], 0), "credit_in_account_currency": max(-net[mode], 0),
            "cost_center": invoice.cost_center, "project": invoice.project})
    journal.append("accounts", {"account": clearing, "account_currency": "USD",
        "exchange_rate": 1, "credit_in_account_currency": base, "cost_center": invoice.cost_center, "project": invoice.project})
    journal.insert()
    journal.submit()
    if journal.docstatus != 1:
        frappe.throw("Split journal was not submitted")
    return journal.name


def verify_profile_payment(invoice, expected):
    rows = [p for p in invoice.payments if p.amount]
    if len(rows) != len(expected):
        frappe.throw("Payment rows changed during validation")
    seen = []
    for row in rows:
        info = expected.get(row.mode_of_payment)
        if not info or row.mode_of_payment in seen or row.account != info["account"] or row.type != info["type"] or row.amount != info["amount"]:
            frappe.throw("Payment row changed during validation")
        seen.append(row.mode_of_payment)

def mixed_cash_config(profile, opening, invoice, mode_details):
    if frappe.utils.cint(frappe.form_dict.get("mixed_cash_version")) != 1:
        return None
    closing_script = frappe.db.get_value("Server Script", {"api_method": "bcn_pos_shift", "disabled": 0}, "script")
    if not closing_script or "BCN mixed cash v1" not in closing_script:
        return None
    if not frappe.get_meta("Company").get_field("custom_default_pos_clearing_account"):
        return None
    if not frappe.get_meta("POS Closing Entry").get_field("custom_bcn_cash_snapshot"):
        return None
    for guard in ("BCN POS Clearing Invoice Submit Guard", "BCN POS Clearing Invoice Cancel Guard", "BCN POS Clearing Journal Cancel Guard", "BCN POS Clearing Closing Guard"):
        script = frappe.db.get_value("Server Script", guard, ["disabled", "script"], as_dict=True)
        if not script or script.disabled or "BCN mixed cash v1" not in (script.script or ""):
            return None
    if not frappe.get_meta("POS Opening Entry").get_field("custom_bcn_native_cash_snapshot"):
        return None
    if not frappe.get_meta("POS Closing Entry").get_field("custom_bcn_native_cash_snapshot"):
        return None
    clearing = frappe.db.get_value("Company", profile.company, "custom_default_pos_clearing_account")
    accounts = {"BCN POS Clearing": clearing}
    if not clearing:
        return None
    configured = [row.mode_of_payment for row in profile.payments]
    for mode in ("Cash USD", "Cash KHR", "BCN POS Clearing"):
        if mode not in configured:
            return None
        rows = [p for p in invoice.payments if p.mode_of_payment == mode]
        if len(rows) != 1:
            return None
        payment = rows[0]
        account = frappe.db.get_value("Account", payment.account, ["company", "account_currency", "root_type", "account_type", "is_group", "disabled"], as_dict=True)
        mop = frappe.get_doc("Mode of Payment", mode)
        mappings = [row.default_account for row in mop.accounts if row.company == profile.company]
        expected_currency = "USD" if mode != "Cash KHR" else "KHR"
        expected_type = "General" if mode == "BCN POS Clearing" else "Cash"
        if (not account or account.company != profile.company or account.account_currency != expected_currency
                or account.root_type != "Asset" or account.disabled or account.is_group or not mop.enabled
                or mop.type != expected_type or payment.type != expected_type or mappings != [payment.account]):
            return None
        if mode == "BCN POS Clearing":
            if payment.account != clearing or account.account_type != "Bank":
                return None
        else:
            if account.account_type != "Cash":
                return None
            accounts[mode] = payment.account
    if len(set(accounts.values())) != 3:
        return None
    native_rows = [row for row in opening.balance_details if row.mode_of_payment == "Cash KHR"]
    if len(native_rows) != 1 or (native_rows[0].opening_amount and not opening.get("custom_bcn_native_cash_snapshot")):
        return None
    if opening.get("custom_bcn_native_cash_snapshot"):
        native = json.loads(opening.custom_bcn_native_cash_snapshot)
        if native.get("account") != accounts["Cash KHR"] or native.get("version") != 1:
            return None
    try:
        probe = frappe.get_doc({"doctype": "Journal Entry", "company": profile.company})
        probe.check_permission("create")
        probe.check_permission("submit")
    except Exception:
        return None
    for mode in ("Cash USD", "Cash KHR"):
        mode_details[mode].update({"enabled": True, "reason": "", "mixed_cash": True,
            "clearing_account": clearing, "account": accounts[mode], "type": "Cash",
            "currency": mode[-3:]})
    return accounts

# A KHR mixed-cash pilot accepts only exact USD-cent conversions of every
# row, no taxes/discount/rounding. Avoid a stranded clearing balance at merge.
def mixed_khr_eligible(invoice, rate):
    if invoice.currency != "KHR":
        return True
    if (invoice.taxes or frappe.utils.flt(invoice.discount_amount) or frappe.utils.flt(invoice.get("additional_discount_percentage"))
            or frappe.utils.flt(invoice.get("rounding_adjustment")) or frappe.utils.flt(invoice.get("base_rounding_adjustment"))
            or frappe.utils.flt(invoice.get("write_off_amount")) or frappe.utils.flt(invoice.get("loyalty_amount"))):
        return False
    total = frappe.utils.flt(invoice.rounded_total or invoice.grand_total)
    if abs(total - frappe.utils.flt(total / rate, 2) * rate) > 0.000001:
        return False
    for line in invoice.items:
        value = frappe.utils.flt(line.net_amount)
        if abs(value - frappe.utils.flt(value / rate, 2) * rate) > 0.000001:
            return False
    return frappe.utils.flt(invoice.base_rounded_total or invoice.base_grand_total, 2) == frappe.utils.flt(total / rate, 2)

# BCN profile KHR projection v1
def profile_khr_invoice_supported(invoice, rate):
    if invoice.currency != "KHR" or invoice.is_return or invoice.taxes or not invoice.items:
        return False
    for field in ("discount_amount", "additional_discount_percentage", "rounding_adjustment", "base_rounding_adjustment",
            "write_off_amount", "base_write_off_amount", "loyalty_amount", "change_amount", "base_change_amount"):
        if frappe.utils.flt(invoice.get(field)):
            return False
    conversion = frappe.utils.flt(invoice.conversion_rate)
    if not rate > 0 or abs(conversion * rate - 1) > 0.00001:
        return False
    total = frappe.utils.flt(invoice.grand_total)
    if total <= 0 or frappe.utils.flt(invoice.rounded_total or total) != total or frappe.utils.flt(invoice.net_total) != total:
        return False
    native = 0
    base = 0
    for item in invoice.items:
        value = frappe.utils.flt(item.net_amount)
        amount = frappe.utils.flt(item.base_net_amount, 2)
        if amount != frappe.utils.flt(value * conversion, 2):
            return False
        native = native + value
        base = base + amount
    base = frappe.utils.flt(base, 2)
    return (frappe.utils.flt(native) == total and base == frappe.utils.flt(invoice.base_grand_total, 2)
        and base == frappe.utils.flt(invoice.base_net_total, 2)
        and base == frappe.utils.flt(invoice.base_rounded_total or invoice.base_grand_total, 2)
        and base == frappe.utils.flt(total * conversion, 2) and base == frappe.utils.flt(total / rate, 2))


# BCN native KHR cash projection fallback v1
def profile_khr_cash_rounding_ready(invoice, candidate):
    # Only the already supported single native cash rounding lane, never
    # a clearing or bank receipt. Require the matching close and submit code.
    if (len(candidate) != 1 or candidate[0]["mode"] != "Cash KHR"
            or candidate[0].get("type") != "Cash" or not candidate[0]["account"]):
        return False
    for method in ("bcn_pos_complete_payment", "bcn_pos_sync_offline_sales", "bcn_pos_shift"):
        source = frappe.db.get_value("Server Script", {"api_method": method, "disabled": 0}, "script")
        if not source or "BCN native KHR cash projection fallback v1" not in source:
            return False
    guard = frappe.db.get_value("Server Script", "BCN POS Clearing Invoice Submit Guard", ["disabled", "script"], as_dict=True)
    if not guard or guard.disabled or "BCN native KHR cash projection fallback v1" not in (guard.script or ""):
        return False
    hook = frappe.db.get_value("Server Script", "BCN KHR Consolidated Rounding", ["script_type", "reference_doctype", "doctype_event", "disabled", "script"], as_dict=True)
    if (not hook or hook.disabled or hook.script_type != "DocType Event"
            or hook.reference_doctype != "Sales Invoice" or hook.doctype_event != "Before Submit"
            or "BCN KHR consolidated rounding v1" not in (hook.script or "")):
        return False
    profile = frappe.get_doc("POS Profile", invoice.pos_profile)
    if profile.company != invoice.company or profile.get("disable_rounded_total"):
        return False
    config = frappe.db.get_value("Company", invoice.company, ["default_currency", "round_off_account", "round_off_cost_center"], as_dict=True)
    if not config or config.default_currency != "USD" or not config.round_off_account or not config.round_off_cost_center:
        return False
    cash = frappe.db.get_value("Account", candidate[0]["account"], ["company", "account_currency", "root_type", "account_type", "is_group", "disabled"], as_dict=True)
    round_account = frappe.db.get_value("Account", config.round_off_account, ["company", "account_currency", "root_type", "is_group", "disabled"], as_dict=True)
    center = frappe.db.get_value("Cost Center", config.round_off_cost_center, ["company", "is_group"], as_dict=True)
    payment_mode = frappe.get_doc("Mode of Payment", "Cash KHR")
    mapped = [entry.default_account for entry in payment_mode.accounts if entry.company == invoice.company]
    return bool(cash and cash.company == invoice.company and cash.account_currency == "KHR"
        and cash.root_type == "Asset" and cash.account_type == "Cash" and not cash.is_group and not cash.disabled
        and payment_mode.enabled and payment_mode.type == "Cash" and mapped == [candidate[0]["account"]]
        and round_account and round_account.company == invoice.company and round_account.account_currency == "USD"
        and round_account.root_type in ("Income", "Expense") and not round_account.is_group and not round_account.disabled
        and center and center.company == invoice.company and not center.is_group)


# BCN mixed KHR cash rounding v2.2
def profile_khr_mixed_rounding_plan(invoice, prior_invoices, candidate, rate, opening_name, invoice_supported, diagnostic=None):
    # Narrow lane: full single-mode sales, Cash KHR plus USD clearing.
    # Preserve clearing and its paired journals exactly; the only adjustment
    # is a bounded company-currency value on the native Cash KHR row.
    if not opening_name or not invoice.get("debit_to") or len(candidate) != 1 or candidate[0]["mode"] != "Cash KHR":
        if diagnostic is not None:
            diagnostic["reason"] = "candidate must be single native KHR cash with receivable account"
        return None
    for method in ("bcn_pos_complete_payment", "bcn_pos_sync_offline_sales", "bcn_pos_shift"):
        installed = frappe.db.get_value("Server Script", {"api_method": method, "disabled": 0}, "script")
        if not installed or "BCN mixed KHR cash rounding v2.2" not in installed:
            if diagnostic is not None:
                diagnostic["reason"] = "API revision missing: " + method + ""
            return None
    for name in ("BCN POS Clearing Invoice Submit Guard", "BCN KHR Consolidated Rounding"):
        installed = frappe.db.get_value("Server Script", name, ["disabled", "script", "script_type", "reference_doctype", "doctype_event"], as_dict=True)
        expected_doctype = "Sales Invoice" if name == "BCN KHR Consolidated Rounding" else "POS Invoice"
        if (not installed or installed.disabled or installed.script_type != "DocType Event"
                or installed.reference_doctype != expected_doctype or installed.doctype_event != "Before Submit"
                or "BCN mixed KHR cash rounding v2.2" not in (installed.script or "")):
            if diagnostic is not None:
                diagnostic["reason"] = "event revision missing: " + name + ""
            return None
    company = frappe.get_doc("Company", invoice.company)
    profile = frappe.get_doc("POS Profile", invoice.pos_profile)
    opening = frappe.get_doc("POS Opening Entry", opening_name)
    if (company.default_currency != "USD" or profile.company != invoice.company or profile.get("disable_rounded_total")
            or opening.company != invoice.company or opening.pos_profile != invoice.pos_profile
            or opening.get("custom_bcn_cash_snapshot")
            or not company.get("custom_default_pos_clearing_account") or not company.round_off_account or not company.round_off_cost_center):
        if diagnostic is not None:
            diagnostic["reason"] = "company, profile, opening or round-off configuration differs"
        return None
    cash_name = candidate[0]["account"]
    clearing_name = company.custom_default_pos_clearing_account
    if not cash_name or cash_name == clearing_name:
        if diagnostic is not None:
            diagnostic["reason"] = "cash and clearing accounts must be distinct"
        return None
    # Standard shift logic already supports a legacy zero opening without a
    # snapshot. Require exactly one explicit Cash KHR row, never invent cash.
    opening_rows = [r for r in opening.balance_details if r.mode_of_payment == "Cash KHR"]
    if len(opening_rows) != 1 or opening_rows[0].get("opening_amount") is None:
        if diagnostic is not None:
            diagnostic["reason"] = "missing or duplicate Cash KHR opening row"
        return None
    base_opening = frappe.utils.flt(opening_rows[0].opening_amount)
    snapshot_text = opening.get("custom_bcn_native_cash_snapshot")
    if snapshot_text:
        native_snapshot = json.loads(snapshot_text)
        native_opening = frappe.utils.flt(native_snapshot.get("native_opening"))
        snapshot_rate = frappe.utils.flt(native_snapshot.get("usd_to_khr"))
        if (native_snapshot.get("version") != 1 or native_snapshot.get("account") != cash_name
                or native_snapshot.get("currency") != "KHR" or snapshot_rate <= 0
                or native_opening < 0 or native_opening != frappe.utils.flt(native_opening, 0)
                or frappe.utils.flt(native_snapshot.get("base_opening"), 2) != base_opening
                or frappe.utils.flt(native_opening / snapshot_rate, 2) != base_opening):
            if diagnostic is not None:
                diagnostic["reason"] = "native opening snapshot differs from opening balance"
            return None
    elif base_opening != 0:
        if diagnostic is not None:
            diagnostic["reason"] = "nonzero opening requires native cash snapshot"
        return None
    for mode in ("Cash KHR", "BCN POS Clearing"):
        account_name = cash_name if mode == "Cash KHR" else clearing_name
        account = frappe.get_doc("Account", account_name)
        mop = frappe.get_doc("Mode of Payment", mode)
        mapped = [r.default_account for r in mop.accounts if r.company == invoice.company]
        if (account.company != invoice.company or account.root_type != "Asset" or account.is_group or account.disabled
                or account.account_currency != ("KHR" if mode == "Cash KHR" else "USD")
                or account.account_type != ("Cash" if mode == "Cash KHR" else "Bank")
                or not mop.enabled or mop.type != ("Cash" if mode == "Cash KHR" else "General")
                or mapped != [account_name]):
            if diagnostic is not None:
                diagnostic["reason"] = "payment mode or account mapping invalid: " + mode + ""
            return None
    round_account = frappe.get_doc("Account", company.round_off_account)
    center = frappe.get_doc("Cost Center", company.round_off_cost_center)
    receivable = frappe.get_doc("Account", invoice.debit_to)
    if (round_account.company != invoice.company or round_account.account_currency != "USD"
            or round_account.root_type not in ("Income", "Expense") or round_account.is_group or round_account.disabled
            or center.company != invoice.company or center.is_group or receivable.company != invoice.company
            or receivable.account_type != "Receivable" or receivable.account_currency not in ("USD", "KHR")
            or receivable.is_group or receivable.disabled):
        if diagnostic is not None:
            diagnostic["reason"] = "round-off, cost center or receivable configuration invalid"
        return None
    conversion = frappe.utils.flt(invoice.conversion_rate)
    dims = ["cost_center", "project"]
    for dimension in frappe.get_all("Accounting Dimension", filters={"disabled": 0}, fields=["fieldname"]):
        if dimension.fieldname not in dims:
            dims.append(dimension.fieldname)
    groups = {"Cash KHR": {"native": 0, "base": 0}, "BCN POS Clearing": {"native": 0, "base": 0}}
    source_rounding_signed = 0
    source_rounding_abs = 0
    source_count = 0
    for source in list(prior_invoices) + [invoice]:
        if (not invoice_supported(source, rate) or source.company != invoice.company
                or source.customer != invoice.customer or source.pos_profile != invoice.pos_profile
                or source.get("debit_to") != invoice.debit_to or frappe.utils.flt(source.conversion_rate) != conversion
                or any(source.get(d) != invoice.get(d) for d in dims)
                or source.get("is_internal_customer") or source.get("is_internal_invoice") or frappe.utils.flt(source.get("total_advance"))
                or (source is not invoice and (source.docstatus != 1 or source.owner != opening.user
                    or source.get("consolidated_invoice") or frappe.utils.flt(source.get("outstanding_amount"))))):
            if diagnostic is not None:
                diagnostic["reason"] = "source invoice or accounting dimensions differ: " + (source.get("name") or "draft") + ""
            return None
        rows = candidate if source is invoice else [{"mode": p.mode_of_payment, "account": p.account,
            "type": p.type, "native": frappe.utils.flt(p.amount), "base": frappe.utils.flt(p.base_amount, 2)}
            for p in source.payments if p.amount or p.base_amount]
        if len(rows) != 1:
            if diagnostic is not None:
                diagnostic["reason"] = "source must have one payment row: " + (source.get("name") or "draft") + ""
            return None
        row = rows[0]
        mode = row["mode"]
        if mode not in groups or row["account"] != (cash_name if mode == "Cash KHR" else clearing_name):
            if diagnostic is not None:
                diagnostic["reason"] = "source payment account not supported"
            return None
        if (row["type"] != ("Cash" if mode == "Cash KHR" else "General")
                or row["native"] != frappe.utils.flt(source.grand_total) or row["native"] <= 0
                or row["native"] != frappe.utils.flt(row["native"], 0)
                or row["base"] != frappe.utils.flt(source.base_grand_total, 2)
                or row["base"] != frappe.utils.flt(row["native"] * conversion, 2)):
            if diagnostic is not None:
                diagnostic["reason"] = "source payment currency conversion differs"
            return None
        if source is not invoice or source.get("docstatus") == 1:
            detail = json.loads(source.get("custom_bcn_tender_details") or "{}")
            if source.owner != opening.user or source.get("consolidated_invoice"):
                if diagnostic is not None:
                    diagnostic["reason"] = "source owner or consolidation status differs"
                return None
            if detail.get("opening_entry") != opening_name:
                if diagnostic is not None:
                    diagnostic["reason"] = "source opening entry differs"
                return None
            if mode == "BCN POS Clearing":
                if (detail.get("strategy") != "bcn_mixed_currency_v1" or not detail.get("journal_entry")
                        or not detail.get("request_id") or detail.get("accounts", {}).get(mode) != clearing_name
                        or frappe.utils.flt(detail.get("base_payable"), 2) != row["base"]):
                    if diagnostic is not None:
                        diagnostic["reason"] = "source clearing journal metadata differs"
                    return None
                journal = frappe.get_doc("Journal Entry", detail["journal_entry"])
                if (journal.company != invoice.company or journal.docstatus != 1
                        or journal.user_remark != "BCN POS Mixed Cash: " + source.name + " / " + detail["request_id"]):
                    if diagnostic is not None:
                        diagnostic["reason"] = "source clearing journal not submitted or reference differs"
                    return None
                clearing_lines = [j for j in journal.accounts if j.account == clearing_name]
                if (len(clearing_lines) != 1 or frappe.utils.flt(clearing_lines[0].debit)
                        or frappe.utils.flt(clearing_lines[0].credit, 2) != row["base"]
                        or frappe.utils.flt(clearing_lines[0].credit_in_account_currency, 2) != row["base"]):
                    if diagnostic is not None:
                        diagnostic["reason"] = "source clearing journal amount differs"
                    return None
        # Each accepted source has already been verified against its own
        # rounded company-currency conversion and full native payment.
        # Accumulate the actual sub-cent conversion errors, not a fixed
        # per-shift allowance. Nothing may be allocated to clearing.
        source_error = row["base"] - row["native"] * conversion
        if abs(source_error) > 0.005000001:
            if diagnostic is not None:
                diagnostic["reason"] = "source rounding exceeds half a USD cent: " + (source.get("name") or "draft")
            return None
        source_rounding_signed = source_rounding_signed + source_error
        source_rounding_abs = source_rounding_abs + abs(source_error)
        source_count = source_count + 1
        groups[mode]["native"] = groups[mode]["native"] + row["native"]
        groups[mode]["base"] = groups[mode]["base"] + row["base"]
    cash = groups["Cash KHR"]
    clearing = groups["BCN POS Clearing"]
    if not cash["native"] or not clearing["native"]:
        if diagnostic is not None:
            diagnostic["reason"] = "both native cash and clearing sources required"
        return None
    clearing_base = frappe.utils.flt(clearing["base"], 2)
    if frappe.utils.flt(clearing["native"] * conversion, 2) != clearing_base:
        if diagnostic is not None:
            diagnostic["reason"] = "merged clearing valuation would change"
        return None
    cash_base = frappe.utils.flt(cash["base"], 2)
    standard_cash = frappe.utils.flt(cash["native"] * conversion, 2)
    native_total = cash["native"] + clearing["native"]
    target = frappe.utils.flt(native_total * conversion, 2)
    final_cash = frappe.utils.flt(target - clearing_base, 2)
    item_base = frappe.utils.flt(cash_base + clearing_base, 2)
    delta = frappe.utils.flt(final_cash - cash_base, 2)
    adjustment = frappe.utils.flt(target - item_base, 2)
    # The combined target has its own half-cent conversion error. Prove
    # that the entire base difference is exactly explained by verified
    # source rounding plus the final conversion. The final Cash KHR row
    # may differ from its normal aggregate conversion by at most one cent.
    target_error = target - native_total * conversion
    proven_bound = source_rounding_abs + abs(target_error)
    standard_cash_difference = frappe.utils.flt(final_cash - standard_cash, 2)
    if (final_cash <= 0 or abs(target_error) > 0.005000001
            or delta != adjustment
            or adjustment != frappe.utils.flt(target_error - source_rounding_signed, 2)
            or abs(adjustment) > proven_bound + 0.000001
            or abs(standard_cash_difference) > 0.01):
        if diagnostic is not None:
            diagnostic["reason"] = ("cash rounding does not reconcile to verified source conversions"
                + "; source_count=" + str(source_count) + "; recorded_base=" + str(item_base)
                + "; target_base=" + str(target) + "; difference=" + str(adjustment)
                + "; verified_bound=" + str(frappe.utils.flt(proven_bound, 8))
                + "; cash_vs_standard=" + str(standard_cash_difference))
        return None
    if not delta and not standard_cash_difference:
        if diagnostic is not None:
            diagnostic["reason"] = "no mixed KHR rounding difference to adjust"
        return None
    return {"cash_account": cash_name, "clearing_account": clearing_name, "cash_native": cash["native"],
        "clearing_native": clearing["native"], "cash_base": cash_base, "clearing_base": clearing_base,
        "standard_cash_base": standard_cash, "final_cash_base": final_cash, "native_total": native_total,
        "base_item_total": item_base, "base_payable": target, "difference_base": delta, "base_rounding_adjustment": adjustment,
        "source_count": source_count, "source_rounding_signed": frappe.utils.flt(source_rounding_signed, 8),
        "source_rounding_abs": frappe.utils.flt(source_rounding_abs, 8), "target_rounding_error": frappe.utils.flt(target_error, 8),
        "verified_rounding_bound": frappe.utils.flt(proven_bound, 8), "cash_vs_standard": standard_cash_difference}

# BCN KHR row settlement v1
def profile_khr_row_supported(invoice, rate):
    if invoice.currency != "KHR" or invoice.is_return or invoice.taxes or not invoice.items:
        return False
    for field in ("discount_amount", "additional_discount_percentage", "rounding_adjustment",
            "base_rounding_adjustment", "write_off_amount", "base_write_off_amount", "loyalty_amount",
            "change_amount", "base_change_amount", "total_advance", "is_internal_customer", "is_internal_invoice"):
        if frappe.utils.flt(invoice.get(field)):
            return False
    conversion = frappe.utils.flt(invoice.conversion_rate)
    total = frappe.utils.flt(invoice.grand_total)
    if (not rate > 0 or abs(conversion * rate - 1) > 0.00001 or total <= 0
            or total != frappe.utils.flt(total, 0) or frappe.utils.flt(invoice.rounded_total or total) != total
            or frappe.utils.flt(invoice.net_total) != total):
        return False
    native = 0
    base = 0
    for item in invoice.items:
        value = frappe.utils.flt(item.net_amount)
        line_base = frappe.utils.flt(item.base_net_amount, 2)
        if line_base != frappe.utils.flt(value * conversion, 2):
            return False
        native = native + value
        base = base + line_base
    base = frappe.utils.flt(base, 2)
    target = frappe.utils.flt(total * conversion, 2)
    return (frappe.utils.flt(native) == total and base == frappe.utils.flt(invoice.base_grand_total, 2)
        and base == frappe.utils.flt(invoice.base_net_total, 2)
        and base == frappe.utils.flt(invoice.base_rounded_total or invoice.base_grand_total, 2)
        and target == frappe.utils.flt(total / rate, 2)
        and abs(frappe.utils.flt(target - base, 2)) <= 0.01)


def profile_khr_row_ready(invoice):
    for method in ("bcn_pos_complete_payment", "bcn_pos_sync_offline_sales", "bcn_pos_shift"):
        source = frappe.db.get_value("Server Script", {"api_method": method, "disabled": 0}, "script")
        if not source or "BCN KHR row settlement v1" not in source:
            return False
    for name in ("BCN POS Clearing Invoice Submit Guard", "BCN KHR Consolidated Rounding"):
        script = frappe.db.get_value("Server Script", name, ["disabled", "script", "script_type", "reference_doctype", "doctype_event"], as_dict=True)
        doctype = "Sales Invoice" if name == "BCN KHR Consolidated Rounding" else "POS Invoice"
        if (not script or script.disabled or script.script_type != "DocType Event" or script.reference_doctype != doctype
                or script.doctype_event != "Before Submit" or "BCN KHR row settlement v1" not in (script.script or "")):
            return False
    profile = frappe.get_doc("POS Profile", invoice.pos_profile)
    company = frappe.get_doc("Company", invoice.company)
    if (profile.company != invoice.company or profile.get("disable_rounded_total") or company.default_currency != "USD"
            or not company.round_off_account or not company.round_off_cost_center or not invoice.get("debit_to")):
        return False
    account = frappe.get_doc("Account", company.round_off_account)
    center = frappe.get_doc("Cost Center", company.round_off_cost_center)
    receivable = frappe.get_doc("Account", invoice.debit_to)
    return bool(account.company == invoice.company and account.account_currency == "USD"
        and account.root_type in ("Income", "Expense") and not account.is_group and not account.disabled
        and center.company == invoice.company and not center.is_group
        and receivable.company == invoice.company and receivable.account_type == "Receivable"
        and receivable.account_currency in ("USD", "KHR") and not receivable.is_group and not receivable.disabled)


def profile_khr_row_plan(invoice, prior_invoices, candidate, rate, opening_name, supported, ready, diagnostic):
    # Preserve each payment ledger's recorded base, native amounts and paired
    # clearing journals. Only item-base rounding may be adjusted. Any
    # incompatible aggregate payment conversion must fail before posting.
    if not opening_name or not ready(invoice):
        diagnostic["reason"] = "row settlement deployment or round-off configuration missing"
        return None
    opening = frappe.get_doc("POS Opening Entry", opening_name)
    profile = frappe.get_doc("POS Profile", invoice.pos_profile)
    company = frappe.get_doc("Company", invoice.company)
    clearing = company.get("custom_default_pos_clearing_account")
    if opening.company != invoice.company or opening.pos_profile != invoice.pos_profile or opening.get("custom_bcn_cash_snapshot"):
        diagnostic["reason"] = "row settlement opening scope differs"
        return None
    configured = [p.mode_of_payment for p in profile.payments]
    conversion = frappe.utils.flt(invoice.conversion_rate)
    dims = ["cost_center", "project"]
    for d in frappe.get_all("Accounting Dimension", filters={"disabled": 0}, fields=["fieldname"]):
        if d.fieldname not in dims:
            dims.append(d.fieldname)
    groups = {}
    mode_accounts = {}
    total_native = 0
    item_base = 0
    absolute_error = 0
    signed_error = 0
    has_row_rounding = False
    for source in list(prior_invoices) + [invoice]:
        if (not supported(source, rate) or source.company != invoice.company or source.customer != invoice.customer
                or source.pos_profile != invoice.pos_profile or source.get("debit_to") != invoice.get("debit_to")
                or frappe.utils.flt(source.conversion_rate) != conversion
                or any(source.get(d) != invoice.get(d) for d in dims)):
            diagnostic["reason"] = "unsupported row or accounting scope: " + (source.get("name") or "draft")
            return None
        submitted = source is not invoice or source.get("docstatus") == 1
        detail = {}
        if submitted:
            detail = json.loads(source.get("custom_bcn_tender_details") or "{}")
            if (source.docstatus != 1 or source.owner != opening.user or source.get("consolidated_invoice")
                    or frappe.utils.flt(source.get("outstanding_amount")) or detail.get("opening_entry") != opening_name):
                diagnostic["reason"] = "source shift or submitted payment differs"
                return None
        total = frappe.utils.flt(source.grand_total)
        target = frappe.utils.flt(total * conversion, 2)
        revenue = frappe.utils.flt(source.base_net_total, 2)
        if target != revenue:
            has_row_rounding = True
        rows = candidate if source is invoice else [{"mode": p.mode_of_payment, "account": p.account,
            "type": p.type, "native": frappe.utils.flt(p.amount), "base": frappe.utils.flt(p.base_amount, 2)}
            for p in source.payments if p.amount or p.base_amount]
        if not rows:
            return None
        native = 0
        paid = 0
        for row in rows:
            mode = row["mode"]
            if mode not in configured or not row["account"] or row["native"] <= 0 or row["native"] != frappe.utils.flt(row["native"], 0) or row["base"] != frappe.utils.flt(row["native"] * conversion, 2):
                diagnostic["reason"] = "invalid row settlement payment: " + mode
                return None
            account = frappe.get_doc("Account", row["account"])
            mop = frappe.get_doc("Mode of Payment", mode)
            mapped = [r.default_account for r in mop.accounts if r.company == invoice.company]
            kind = row["type"]
            is_clearing = mode == "BCN POS Clearing"
            if (account.company != invoice.company or account.root_type != "Asset" or account.is_group or account.disabled
                    or account.account_currency != ("USD" if is_clearing else "KHR")
                    or kind not in ("Cash", "Bank", "General") or account.account_type != ("Cash" if kind == "Cash" else "Bank")
                    or not mop.enabled or mop.type != kind or mapped != [row["account"]]
                    or (is_clearing and (len(rows) != 1 or kind != "General" or row["account"] != clearing))
                    or (not is_clearing and row["account"] == clearing)):
                diagnostic["reason"] = "payment account mapping differs: " + mode
                return None
            if is_clearing and submitted:
                if (detail.get("strategy") != "bcn_mixed_currency_v1" or detail.get("accounts", {}).get(mode) != clearing
                        or not detail.get("journal_entry") or not detail.get("request_id")
                        or frappe.utils.flt(detail.get("base_payable"), 2) != row["base"]):
                    diagnostic["reason"] = "clearing payment metadata differs"
                    return None
                journal = frappe.get_doc("Journal Entry", detail["journal_entry"])
                if (journal.docstatus != 1 or journal.company != invoice.company
                        or journal.user_remark != "BCN POS Mixed Cash: " + source.name + " / " + detail["request_id"]):
                    diagnostic["reason"] = "clearing journal is not verified"
                    return None
                lines = [j for j in journal.accounts if j.account == clearing]
                if (len(lines) != 1 or frappe.utils.flt(lines[0].debit)
                        or frappe.utils.flt(lines[0].credit, 2) != row["base"]
                        or frappe.utils.flt(lines[0].credit_in_account_currency, 2) != row["base"]):
                    diagnostic["reason"] = "clearing journal base differs"
                    return None
            if mode in mode_accounts and mode_accounts[mode] != row["account"]:
                return None
            mode_accounts[mode] = row["account"]
            key = mode + "|" + row["account"]
            if key not in groups:
                groups[key] = {"mode": mode, "account": row["account"], "type": kind, "native": 0, "base": 0}
            record = groups[key]
            if record["type"] != kind:
                return None
            record["native"] = record["native"] + row["native"]
            record["base"] = record["base"] + row["base"]
            native = native + row["native"]
            paid = paid + row["base"]
        if (native != total or frappe.utils.flt(paid, 2) != target
                or (submitted and (frappe.utils.flt(source.paid_amount) != total or frappe.utils.flt(source.base_paid_amount, 2) != target))):
            diagnostic["reason"] = "source native or base payment does not balance"
            return None
        for item in source.items:
            error = frappe.utils.flt(item.base_net_amount, 2) - frappe.utils.flt(item.net_amount) * conversion
            if abs(error) > 0.005000001:
                return None
            signed_error = signed_error + error
            absolute_error = absolute_error + abs(error)
        total_native = total_native + total
        item_base = item_base + revenue
    if not has_row_rounding:
        diagnostic["reason"] = "no row-rounded source"
        return None
    target = frappe.utils.flt(total_native * conversion, 2)
    paid = 0
    for key in groups:
        row = groups[key]
        row["base"] = frappe.utils.flt(row["base"], 2)
        if row["base"] != frappe.utils.flt(row["native"] * conversion, 2):
            diagnostic["reason"] = "aggregate payment rounding differs: " + row["mode"]
            return None
        paid = paid + row["base"]
    item_base = frappe.utils.flt(item_base, 2)
    difference = frappe.utils.flt(target - item_base, 2)
    target_error = target - total_native * conversion
    if (frappe.utils.flt(paid, 2) != target or abs(target_error) > 0.005000001
            or difference != frappe.utils.flt(target_error - signed_error, 2)
            or abs(difference) > absolute_error + abs(target_error) + 0.000001):
        diagnostic["reason"] = "aggregate base payment or item rounding differs"
        return None
    return {"payments": groups, "native_total": total_native, "base_item_total": item_base,
        "base_payable": target, "base_rounding_adjustment": difference,
        "verified_rounding_bound": frappe.utils.flt(absolute_error + abs(target_error), 8)}


def profile_khr_projection(invoice, prior_invoices, candidate, rate, invoice_supported, allow_native_cash_rounding=False):
    # ERPNext merges payment rows by mode/account. Do not accept a tender
    # that would make the resulting company-currency ledger inconsistent.
    conversion = frappe.utils.flt(invoice.conversion_rate)
    grouped = {}
    mode_accounts = {}
    dimensions = ["cost_center", "project"]
    for dimension in frappe.get_all("Accounting Dimension", filters={"disabled": 0}, fields=["fieldname"]):
        if dimension.fieldname not in dimensions:
            dimensions.append(dimension.fieldname)
    total_native = 0
    total_base = 0
    native_cash_only = bool(allow_native_cash_rounding and invoice.get("debit_to"))
    for source in list(prior_invoices) + [invoice]:
        if (not invoice_supported(source, rate)
                or frappe.utils.flt(source.conversion_rate) != conversion
                or source.get("company") != invoice.get("company")
                or any(source.get(field) != invoice.get(field) for field in dimensions)
                or (source.get("debit_to") and invoice.get("debit_to") and source.get("debit_to") != invoice.get("debit_to"))):
            return False
        rows = candidate if source is invoice else [{"mode": p.mode_of_payment, "account": p.account,
            "type": p.get("type"), "native": frappe.utils.flt(p.amount), "base": frappe.utils.flt(p.base_amount, 2)} for p in source.payments if p.amount or p.base_amount]
        if (len(rows) != 1 or rows[0]["mode"] != "Cash KHR" or rows[0].get("type") != "Cash"
                or not source.get("debit_to") or source.get("debit_to") != invoice.get("debit_to")
                or (source is not invoice and frappe.utils.flt(source.get("outstanding_amount")))):
            native_cash_only = False
        native = 0
        base = 0
        for row in rows:
            if (not row["account"] or row["native"] <= 0 or row["base"] != frappe.utils.flt(row["native"] * conversion, 2)):
                return False
            if row["mode"] in mode_accounts and mode_accounts[row["mode"]] != row["account"]:
                return False
            mode_accounts[row["mode"]] = row["account"]
            key = row["mode"] + "|" + row["account"]
            if key not in grouped:
                grouped[key] = {"native": 0, "base": 0}
            grouped[key]["native"] = grouped[key]["native"] + row["native"]
            grouped[key]["base"] = grouped[key]["base"] + row["base"]
            native = native + row["native"]
            base = base + row["base"]
        if (frappe.utils.flt(native) != frappe.utils.flt(source.grand_total)
                or frappe.utils.flt(base, 2) != frappe.utils.flt(source.base_grand_total, 2)):
            return False
        total_native = total_native + native
        total_base = total_base + base
    for key in grouped:
        row = grouped[key]
        if frappe.utils.flt(row["native"] * conversion, 2) != frappe.utils.flt(row["base"], 2):
            # Existing independently validated closing hook supports at most
            # one USD cent of cash rounding and two cents of item rounding.
            if not (native_cash_only and len(grouped) == 1
                    and abs(frappe.utils.flt(frappe.utils.flt(row["native"] * conversion, 2) - frappe.utils.flt(row["base"], 2), 2)) <= 0.01):
                return False
    difference = frappe.utils.flt(frappe.utils.flt(total_native * conversion, 2) - frappe.utils.flt(total_base, 2), 2)
    return not difference or bool(native_cash_only and len(grouped) == 1 and abs(difference) <= 0.01)


def profile_khr_projection_deployed():
    for method in ("bcn_pos_complete_payment", "bcn_pos_sync_offline_sales", "bcn_pos_shift"):
        source = frappe.db.get_value("Server Script", {"api_method": method, "disabled": 0}, "script")
        if not source or "BCN profile KHR projection v1" not in source:
            return False
    source = frappe.db.get_value("Server Script", "BCN POS Clearing Invoice Submit Guard", ["disabled", "script"], as_dict=True)
    return bool(source and not source.disabled and "BCN profile KHR projection v1" in source.script)


def profile_khr_payment_rows_eligible(invoice, rate):
    rows = [p for p in invoice.payments if p.amount]
    if not rows:
        return False
    if len(rows) == 1:
        return True
    details = json.loads(invoice.get("custom_bcn_tender_details") or "{}")
    if details.get("strategy") != "bcn_profile_direct_v2":
        return False
    total = 0
    for row in rows:
        amount = frappe.utils.flt(row.amount)
        base = frappe.utils.flt(amount / rate, 2)
        if amount <= 0 or abs(base * rate - amount) > 0.000001 or frappe.utils.flt(row.base_amount, 2) != base:
            return False
        total = total + amount
    return frappe.utils.flt(total) == frappe.utils.flt(invoice.rounded_total or invoice.grand_total)


def mixed_cash_values(tenders, total, currency, rate, change_currency, supplied_change, base_total):
    if not tenders or not set(tenders.keys()).issubset(set(("Cash USD", "Cash KHR"))):
        frappe.throw("Mixed payment supports Cash USD and Cash KHR only")
    received = {"USD": 0, "KHR": 0}
    for mode in tenders:
        value = tenders[mode]
        unit = mode[-3:]
        if not isinstance(value, (int, float)) or isinstance(value, bool) or not (0 < value <= 1000000000000) or value != frappe.utils.flt(value, 0 if unit == "KHR" else 2):
            frappe.throw("Invalid native cash amount")
        received[unit] = value
    received_khr = received["USD"] * rate + received["KHR"]
    due_khr = total * rate if currency == "USD" else total
    excess = received_khr - due_khr
    if excess < -0.000001 or change_currency not in ("USD", "KHR"):
        frappe.throw("Insufficient payment or invalid change currency")
    raw_change = max(0, excess) / rate if change_currency == "USD" else max(0, excess)
    # Reject ambiguous midpoint instead of depending on the site's rounding mode.
    scaled = raw_change * (100 if change_currency == "USD" else 1)
    if abs(scaled - int(scaled) - 0.5) < 0.0000001:
        frappe.throw("Change is at a rounding midpoint; use exact payment")
    change = frappe.utils.flt(raw_change, 2 if change_currency == "USD" else 0)
    if change != frappe.utils.flt(supplied_change) or change > received[change_currency]:
        frappe.throw("Change must match the calculation and cannot exceed cash received in that currency")
    net = {"USD": frappe.utils.flt(received["USD"] - (change if change_currency == "USD" else 0), 2),
           "KHR": frappe.utils.flt(received["KHR"] - (change if change_currency == "KHR" else 0), 0)}
    khr_base = net["KHR"] / rate
    if abs(khr_base * 100 - int(khr_base * 100) - 0.5) < 0.0000001:
        frappe.throw("Cash conversion is at a rounding midpoint; use another tender split")
    if frappe.utils.flt(net["USD"] + frappe.utils.flt(khr_base, 2), 2) != base_total:
        frappe.throw("Tender does not balance in company currency; use exact payment")
    native_net = net["USD"] + net["KHR"] / rate if currency == "USD" else net["USD"] * rate + net["KHR"]
    if frappe.utils.flt(native_net, 2 if currency == "USD" else 0) != total:
        frappe.throw("Tender does not settle the invoice currency; use exact payment")
    return received, net, change

def post_mixed_cash_journal(invoice, details):
    accounts = details["accounts"]
    rate = details["usd_to_khr"]
    net = details["net"]
    base_total = details["base_payable"]
    journal = frappe.get_doc({"doctype": "Journal Entry", "voucher_type": "Journal Entry",
        "company": invoice.company, "posting_date": invoice.posting_date, "multi_currency": 1,
        "custom_remark": 1, "user_remark": "BCN POS Mixed Cash: " + invoice.name + " / " + details["request_id"]})
    journal.check_permission("create")
    journal.check_permission("submit")
    for unit in ("USD", "KHR"):
        value = net[unit]
        if value:
            journal.append("accounts", {"account": accounts["Cash " + unit], "account_currency": unit,
                "exchange_rate": 1 if unit == "USD" else 1 / rate,
                "debit_in_account_currency": value, "credit_in_account_currency": 0,
                "cost_center": invoice.cost_center, "project": invoice.project})
    journal.append("accounts", {"account": accounts["BCN POS Clearing"], "account_currency": "USD",
        "exchange_rate": 1, "credit_in_account_currency": base_total, "cost_center": invoice.cost_center,
        "project": invoice.project})
    journal.insert()
    journal.validate_total_debit_and_credit()
    for line in journal.accounts:
        if line.account == accounts["BCN POS Clearing"]:
            if line.credit_in_account_currency != base_total or frappe.utils.flt(line.credit, 2) != base_total or line.debit:
                frappe.throw("Clearing journal credit mismatch")
        else:
            unit = line.account_currency
            if (unit not in net or line.account != accounts["Cash " + unit]
                    or line.credit or line.credit_in_account_currency
                    or frappe.utils.flt(line.debit_in_account_currency, 0 if unit == "KHR" else 2) != net[unit]
                    or frappe.utils.flt(line.debit, 2) != frappe.utils.flt(net[unit] if unit == "USD" else net[unit] / rate, 2)):
                frappe.throw("Journal cash amount changed")
    journal.submit()
    if journal.docstatus != 1:
        frappe.throw("Mixed cash journal not submitted")
    return journal.name

user = frappe.session.user
if user == "Guest":
    frappe.throw("Authentication required")

action = frappe.form_dict.get("action")
request_id = frappe.form_dict.get("request_id")
if not isinstance(request_id, str) or len(request_id) != 36 or not request_id.replace("-", "").isalnum():
    frappe.throw("Invalid payment request ID")
if action not in ("quote", "complete", "status"):
    frappe.throw("Invalid payment action")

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

existing = frappe.db.get_value("POS Invoice", {"custom_bcn_payment_request_id": request_id}, "name")
if existing:
    saved = frappe.get_doc("POS Invoice", existing)
    saved.check_permission("read")
    if saved.owner != user or saved.pos_profile != profile.name or saved.company != profile.company:
        frappe.throw("Payment request access denied")
    details = json.loads(saved.custom_bcn_tender_details or "{}")
    if not details.get("offline") or details.get("opening_entry") != frappe.form_dict.get("opening_entry"):
        frappe.throw("Existing request is not this offline sale")
    saved_details = json.loads(saved.get("custom_bcn_tender_details") or "{}")
    if saved_details.get("strategy") == "bcn_mixed_currency_v1" and not frappe.db.exists("Journal Entry", {"name": saved_details.get("journal_entry"), "docstatus": 1}):
        frappe.throw("Mixed cash journal missing. Administrator review required.")
    frappe.response["message"] = {
        "status": "Submitted" if saved.docstatus == 1 else "Review",
        "name": saved.name,
        "currency": saved.currency,
        "grand_total": saved.grand_total,
        "print_format": profile.get("print_format") or "Standard",
        "request_id": request_id
    }
elif action == "status":
    frappe.response["message"] = {"status": "Missing", "request_id": request_id}
else:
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
    posting_date = str(frappe.utils.today()) if action == "quote" else frappe.form_dict.get("posting_date")
    posting_time = str(frappe.utils.nowtime()).split(".")[0] if action == "quote" else frappe.form_dict.get("posting_time")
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

    for row in items:
        qty = frappe.utils.flt(row.get("qty"))
        if not (0 < qty <= 1000000):
            frappe.throw("Invalid quantity")
        item = frappe.get_doc("Item", row.get("item_code"))
        item.check_permission("read")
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
    actual_total = frappe.utils.flt(invoice.rounded_total or invoice.grand_total)
    total = frappe.utils.flt(actual_total, precision)
    if not (0 < total <= 1000000000000) or total != actual_total:
        frappe.throw("Invoice payable amount has unsupported currency precision")
    conversion = frappe.utils.flt(invoice.conversion_rate)
    if not (conversion > 0) or (currency == "USD" and conversion != 1) or (currency == "KHR" and abs(conversion * rate - 1) > 0.00001):
        frappe.throw("Invoice conversion rate differs from the selling exchange rate")
    # Selling prices and invoice amounts stay in the selected price-list currency.
    # Only company-currency accounting uses the exchange rate.
    invoice_base_total = frappe.utils.flt(invoice.base_rounded_total or invoice.base_grand_total, 2)
    base_by_conversion = frappe.utils.flt(total * conversion, 2)
    base_by_cash_rate = frappe.utils.flt(total if currency == "USD" else total / rate, 2)
    base_total = base_by_conversion
    base_rounding_difference = frappe.utils.flt(invoice_base_total - base_total, 2)
    round_off_account = ""
    round_off_cost_center = ""
    proven_line_rounding = False
    if (currency == "KHR" and abs(base_rounding_difference) == 0.01
            and base_by_conversion == base_by_cash_rate and invoice.items and not invoice.taxes
            and not frappe.utils.flt(invoice.discount_amount)
            and not frappe.utils.flt(invoice.get("additional_discount_percentage"))
            and not frappe.utils.flt(invoice.rounding_adjustment)
            and not frappe.utils.flt(invoice.get("base_rounding_adjustment"))
            and not frappe.utils.flt(invoice.get("write_off_amount"))
            and not frappe.utils.flt(invoice.get("base_write_off_amount"))
            and frappe.utils.flt(invoice.total) == total
            and frappe.utils.flt(invoice.net_total) == total
            and frappe.utils.flt(invoice.grand_total) == total
            and frappe.utils.flt(invoice.base_net_total, 2) == invoice_base_total
            and frappe.utils.flt(invoice.base_grand_total, 2) == invoice_base_total):
        sum_net = 0
        sum_base = 0
        proven_line_rounding = True
        for line in invoice.items:
            net = frappe.utils.flt(line.net_amount)
            line_base = frappe.utils.flt(line.base_net_amount, 2)
            if (frappe.utils.flt(line.amount) != net
                    or frappe.utils.flt(line.discount_percentage)
                    or frappe.utils.flt(line.discount_amount)
                    or line_base != frappe.utils.flt(net * conversion, 2)
                    or frappe.utils.flt(line.base_amount, 2) != line_base):
                proven_line_rounding = False
            sum_net = sum_net + net
            sum_base = sum_base + line_base
        if (frappe.utils.flt(sum_net, precision) != total
                or frappe.utils.flt(sum_base, 2) != invoice_base_total):
            proven_line_rounding = False

    if proven_line_rounding:
        # Keep the legacy snapshot base_payable as the cash conversion.
        # ERPNext must retain its own row-rounded base total; never overwrite it,
        # reduce the KHR receipt, or silently write off an outstanding balance.
        round_off = frappe.db.get_value("Company", profile.company,
            ["round_off_account", "round_off_cost_center"], as_dict=True)
        if round_off:
            round_off_account = round_off.round_off_account or ""
            round_off_cost_center = round_off.round_off_cost_center or ""
        round_account = frappe.db.get_value("Account", round_off_account,
            ["company", "account_currency", "root_type", "is_group", "disabled"], as_dict=True) if round_off_account else None
        round_center = frappe.db.get_value("Cost Center", round_off_cost_center,
            ["company", "is_group"], as_dict=True) if round_off_cost_center else None
        if (not round_account or round_account.company != profile.company
                or round_account.account_currency != "USD" or round_account.root_type not in ("Income", "Expense")
                or round_account.is_group or round_account.disabled
                or not round_center or round_center.company != profile.company or round_center.is_group):
            frappe.throw("Configure a valid USD Round Off Account and Round Off Cost Center on the Company before syncing a row-rounded KHR sale")

    if base_by_conversion != base_by_cash_rate or (invoice_base_total != base_total and not proven_line_rounding):
        # Do not silently reprice a paid sale or weaken the accounting guard.
        # Return diagnostic values so the original stored snapshot can be
        # reconciled with ERPNext's line/base rounding before retrying.
        diagnostic = {
            "request_id": request_id, "currency": currency, "payable": total,
            "usd_to_khr": rate, "invoice_conversion_rate": conversion,
            "invoice_base_payable": invoice_base_total,
            "base_by_conversion": base_by_conversion,
            "base_by_cash_rate": base_by_cash_rate,
            "invoice_total": frappe.utils.flt(invoice.total),
            "grand_total": frappe.utils.flt(invoice.grand_total),
            "rounded_total": frappe.utils.flt(invoice.rounded_total),
            "base_net_total": frappe.utils.flt(invoice.base_net_total),
            "base_grand_total": frappe.utils.flt(invoice.base_grand_total),
            "base_rounded_total": frappe.utils.flt(invoice.base_rounded_total),
            "rounding_adjustment": frappe.utils.flt(invoice.rounding_adjustment),
            "base_rounding_adjustment": frappe.utils.flt(invoice.get("base_rounding_adjustment")),
            "disable_rounded_total": frappe.utils.cint(invoice.get("disable_rounded_total")),
            "line_count": len(invoice.items), "lines": [],
        }
        for line in invoice.items[:20]:
            diagnostic["lines"].append({
                "item_code": line.item_code, "qty": frappe.utils.flt(line.qty),
                "amount": frappe.utils.flt(line.amount),
                "base_amount": frappe.utils.flt(line.base_amount),
                "base_net_amount": frappe.utils.flt(line.base_net_amount),
            })
        frappe.throw("Invoice base total differs from cash exchange calculation. "
            + json.dumps(diagnostic))

    row_ready = currency == "KHR" and profile_khr_row_ready(invoice)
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
    mixed_accounts = None
    profile_modes = {}
    prior_khr = []
    if currency == "KHR":
        for prior in frappe.get_list("POS Invoice", filters={"owner": user, "pos_profile": profile.name, "docstatus": 1,
                "consolidated_invoice": ["is", "not set"], "customer": customer.name}, fields=["name"], limit_page_length=0):
            prior_khr.append(frappe.get_doc("POS Invoice", prior.name))
    row_group = bool(base_rounding_difference)
    for prior_invoice in prior_khr:
        if frappe.utils.flt(prior_invoice.base_net_total, 2) != frappe.utils.flt(prior_invoice.grand_total * conversion, 2):
            row_group = True
    prior_non_cash = False
    for prior_invoice in prior_khr:
        for payment in prior_invoice.payments:
            if payment.amount and payment.mode_of_payment != "Cash KHR":
                prior_non_cash = True
    legacy_compatible = not base_rounding_difference and mixed_khr_eligible(invoice, rate)
    for prior_invoice in prior_khr:
        if (prior_invoice.currency != currency or prior_invoice.is_return or not mixed_khr_eligible(prior_invoice, rate)
                or frappe.utils.flt(prior_invoice.conversion_rate) != conversion or not profile_khr_payment_rows_eligible(prior_invoice, rate)):
            legacy_compatible = False
    projection_ready = currency == "KHR" and profile_khr_projection_deployed()
    profile_compatible = legacy_compatible
    if projection_ready:
        profile_compatible = not base_rounding_difference and profile_khr_invoice_supported(invoice, rate)
        for prior_invoice in prior_khr:
            if not profile_khr_invoice_supported(prior_invoice, rate) or frappe.utils.flt(prior_invoice.conversion_rate) != conversion:
                profile_compatible = False
    if row_group and row_ready:
        profile_compatible = profile_khr_row_supported(invoice, rate)
        for prior_invoice in prior_khr:
            if not profile_khr_row_supported(prior_invoice, rate):
                profile_compatible = False
    if legacy_compatible:
        mixed_accounts = mixed_cash_config(profile, opening, invoice, mode_details)
    if profile_compatible:
        profile_modes = profile_split_config(profile, opening, invoice, mode_details, True)
    if not modes:
        frappe.throw("No payment methods configured in POS Profile")

    # Require a full snapshot, not merely a matching grand total.
    expected_snapshot = frappe.form_dict.get("expected_snapshot")
    if isinstance(expected_snapshot, str):
        expected_snapshot = json.loads(expected_snapshot)
    if action == "complete" and not isinstance(expected_snapshot, dict):
        frappe.throw("Original offline pricing snapshot required")
    snapshot = {
        "subtotal": frappe.utils.flt(invoice.total),
        "discount": frappe.utils.flt(invoice.discount_amount),
        "grand_total": frappe.utils.flt(invoice.grand_total),
        "payable": total,
        "base_payable": base_total,
        "conversion_rate": conversion,
        "items": [],
        "taxes": []
    }
    for line in invoice.items:
        snapshot["items"].append({
            "item_code": line.item_code, "uom": line.uom,
            "qty": frappe.utils.flt(line.qty),
            "rate": frappe.utils.flt(line.rate),
            "amount": frappe.utils.flt(line.amount),
            "net_amount": frappe.utils.flt(line.net_amount),
            "discount_percentage": frappe.utils.flt(line.discount_percentage),
            "discount_amount": frappe.utils.flt(line.discount_amount),
            "conversion_factor": frappe.utils.flt(line.conversion_factor)
        })
    for tax in invoice.taxes:
        snapshot["taxes"].append({
            "account_head": tax.account_head, "charge_type": tax.charge_type,
            "rate": frappe.utils.flt(tax.rate),
            "tax_amount": frappe.utils.flt(tax.tax_amount),
            "included_in_print_rate": frappe.utils.cint(tax.included_in_print_rate)
        })
    if action == "quote":
        cash_modes = []
        for mode in modes:
            if mode_details[mode]["enabled"] and (mode_details[mode]["type"] == "Cash" or mode in profile_modes):
                cash_modes.append(mode)
        if not cash_modes:
            frappe.throw("No same-currency cash payment method available for offline checkout")
        frappe.response["message"] = {"status": "Ready", "request_id": request_id,
            "currency": currency, "payable": total, "usd_to_khr": rate,
            "posting_date": posting_date, "posting_time": posting_time,
            "snapshot": snapshot, "modes": cash_modes, "mode_details": mode_details}
    elif snapshot != expected_snapshot:
        frappe.throw("Offline sale pricing or tax snapshot changed. Administrator review required.")
    if action == "complete":
        if frappe.utils.flt(frappe.form_dict.get("expected_total")) != total or frappe.form_dict.get("expected_currency") != currency or frappe.utils.flt(frappe.form_dict.get("expected_rate")) != rate:
            frappe.throw("Invoice amount, currency or exchange rate changed. Reopen Payment.")
        tenders = frappe.form_dict.get("tenders") or "{}"
        if isinstance(tenders, str):
            tenders = json.loads(tenders)
        if not isinstance(tenders, dict) or not tenders:
            frappe.throw("Select a payment method")
        selected = list(tenders.keys())[0]
        selected_info = mode_details.get(selected) or {}
        change_currency = frappe.form_dict.get("change_currency") or currency
        dynamic = frappe.utils.cint(frappe.form_dict.get("profile_split_version")) == 2 and bool(frappe.form_dict.get("expected_modes"))
        mixed = len(tenders) > 1 or selected_info.get("currency") != currency
        if dynamic:
            if not profile_modes or not set(tenders.keys()).issubset(set(profile_modes.keys())):
                frappe.throw("Profile split configuration changed")
            change_mode = frappe.form_dict.get("change_mode") or ""
            drawer_change = bool(mode_details[selected].get("drawer_change") and change_mode in profile_modes
                and mode_details[change_mode].get("drawer_change"))
            selected_modes = {m: profile_modes[m] for m in tenders}
            if drawer_change and frappe.utils.flt(frappe.form_dict.get("change_amount")) > 0 and change_mode not in selected_modes:
                selected_modes[change_mode] = profile_modes[change_mode]
            expected_modes = frappe.form_dict.get("expected_modes")
            if isinstance(expected_modes, str):
                expected_modes = json.loads(expected_modes)
            if expected_modes != selected_modes:
                frappe.throw("Payment account or currency configuration changed")
            manual = any(selected_modes[m]["type"] != "Cash" for m in selected_modes)
            if manual and frappe.utils.cint(frappe.form_dict.get("manual_confirmed")) != 1:
                frappe.throw("Confirm receipt of non-cash payment before submitting")
            change_mode = frappe.form_dict.get("change_mode") or ""
            rounded_change_enabled = drawer_change
            rounding_limit = 100
            for selected_mode in selected_modes:
                if not mode_details[selected_mode].get("rounded_change"):
                    rounded_change_enabled = False
                rounding_limit = min(rounding_limit, mode_details[selected_mode].get("change_rounding_max_khr", 0))
            split = profile_split_values(tenders, selected_modes, currency, total, rate,
                change_mode, frappe.form_dict.get("change_amount"), base_total, drawer_change,
                rounded_change_enabled, rounding_limit)
            mixed = split["cross"]
            change = split["change"]
            excess = change
            received = split["received"]
            if change and change_currency != selected_modes[change_mode]["currency"]:
                frappe.throw("Change currency differs from cash method")
            mode = selected
            account_name = selected_modes[mode]["account"]
            payment_type = selected_modes[mode]["type"]
            if mixed:
                mode = "BCN POS Clearing"
                account_name = mode_details[selected].get("profile_clearing")
                if not account_name or account_name != frappe.form_dict.get("expected_clearing"):
                    frappe.throw("Cross-currency clearing configuration changed")
                payment_type = "General"
        elif mixed:
            if not mixed_accounts or not set(tenders.keys()).issubset(set(("Cash USD", "Cash KHR"))):
                frappe.throw("Mixed cash is not configured or this invoice requires same-currency cash")
            expected_accounts = frappe.form_dict.get("expected_accounts")
            if isinstance(expected_accounts, str):
                expected_accounts = json.loads(expected_accounts)
            if expected_accounts != mixed_accounts:
                frappe.throw("Offline mixed cash account configuration changed. Administrator review required.")
            # Frappe safe_exec does not expose _unpack_sequence_.
            mixed_values = mixed_cash_values(tenders, total, currency, rate,
                change_currency, frappe.form_dict.get("change_amount"), base_total)
            received_cash = mixed_values[0]
            net_cash = mixed_values[1]
            change = mixed_values[2]
            mode = "BCN POS Clearing"
            account_name = mixed_accounts[mode]
            payment_type = "General"
            received = received_cash
            excess = change
        else:
            mode = list(tenders.keys())[0]
            info = mode_details.get(mode)
            if not info or not info["enabled"]:
                frappe.throw(info["reason"] if info else "Payment method not configured in POS Profile")
            account_name = info["account"]
            payment_type = info["type"]
            if account_name != frappe.form_dict.get("expected_account"):
                frappe.throw("Offline payment account changed. Administrator review required.")
            if payment_type != "Cash":
                frappe.throw("Offline sync supports cash only")
            received = tenders[mode]
            if not isinstance(received, (int, float)) or isinstance(received, bool) or not (total <= received <= 1000000000000) or received != frappe.utils.flt(received, precision):
                frappe.throw("Invalid or insufficient tender")
            excess = frappe.utils.flt(received - total, precision)
            if payment_type != "Cash" and excess:
                frappe.throw("Non-cash payments must equal the invoice total")
            change_currency = frappe.form_dict.get("change_currency") or currency
            if change_currency != currency:
                frappe.throw("Offline checkout requires change in the invoice currency")
            change = excess
            if currency != change_currency:
                change = excess * rate if change_currency == "KHR" else excess / rate
            change = frappe.utils.flt(change, 0 if change_currency == "KHR" else 2)
            if change != frappe.utils.flt(frappe.form_dict.get("change_amount")):
                frappe.throw("Change calculation differs. Reopen Payment.")
        remark = frappe.form_dict.get("remark") or ""
        if not isinstance(remark, str) or len(remark) > 500:
            frappe.throw("Remark must be 500 characters or fewer")
        if not dynamic and not mixed and excess and change_currency != currency and not remark.strip():
            frappe.throw("Enter a remark for change returned in another currency")
        for fieldname in ("custom_bcn_tender_details", "custom_bcn_change_currency", "custom_bcn_change_amount", "custom_bcn_payment_exchange_rate"):
            if not frappe.get_meta("POS Invoice").get_field(fieldname):
                frappe.throw("Missing POS Invoice field: " + fieldname)
        needs_projection = currency == "KHR" and dynamic and projection_ready
        for old in frappe.get_list("POS Invoice", filters={"owner": user, "pos_profile": profile.name, "docstatus": 1,
                "consolidated_invoice": ["is", "not set"], "customer": customer.name},
                fields=["name", "currency", "conversion_rate", "custom_bcn_tender_details"], limit_page_length=0):
            if old.currency != currency or frappe.utils.flt(old.conversion_rate) != conversion:
                frappe.throw("Close shift before changing customer currency or exchange rate")
            if old.custom_bcn_tender_details and json.loads(old.custom_bcn_tender_details).get("strategy") == "bcn_clearing_v1":
                frappe.throw("Close legacy clearing shift first")
            old_details = json.loads(old.custom_bcn_tender_details or "{}")
            if currency == "KHR" and old_details.get("profile_split_version") == 2 and projection_ready:
                needs_projection = True
            if currency == "KHR" and not (projection_ready and (dynamic or old_details.get("profile_split_version") == 2)) and (dynamic or mixed or old_details.get("strategy") in ("bcn_mixed_currency_v1", "bcn_profile_direct_v2")):
                old_invoice = frappe.get_doc("POS Invoice", old.name)
                if (not mixed_khr_eligible(old_invoice, rate) or not mixed_khr_eligible(invoice, rate)
                        or old_invoice.is_return or not profile_khr_payment_rows_eligible(old_invoice, rate)):
                    frappe.throw("Close shift before mixing this KHR sale with rounded or complex sales for the same customer")
        # Post only net sale value to same-currency cash account.
        # Actual received and change are audit details, not automatic FX GL.
        invoice.set("payments", [])
        expected_rows = {}
        if dynamic and not mixed:
            for m in split["net"]:
                if split["net"][m]:
                    info = selected_modes[m]
                    expected_rows[m] = {"account": info["account"], "type": info["type"], "amount": split["net"][m]}
        else:
            expected_rows[mode] = {"account": account_name, "type": payment_type, "amount": total}
        if row_group and row_ready and (needs_projection or prior_non_cash or any(m != "Cash KHR" for m in expected_rows)):
            candidate = [{"mode": m, "account": expected_rows[m]["account"], "type": expected_rows[m]["type"], "native": expected_rows[m]["amount"],
                "base": frappe.utils.flt(expected_rows[m]["amount"] * conversion, 2)} for m in expected_rows]
            diagnostic = {}
            row_plan = profile_khr_row_plan(invoice, prior_khr, candidate, rate, opening.name,
                profile_khr_row_supported, profile_khr_row_ready, diagnostic)
            if not row_plan:
                frappe.throw("KHR row-rounded payment cannot consolidate. " + diagnostic.get("reason", "Unsupported group"))
        elif needs_projection:
            candidate = [{"mode": m, "account": expected_rows[m]["account"], "type": expected_rows[m]["type"], "native": expected_rows[m]["amount"],
                "base": frappe.utils.flt(expected_rows[m]["amount"] * conversion, 2)} for m in expected_rows]
            if not profile_khr_projection(invoice, prior_khr, candidate, rate, profile_khr_invoice_supported,
                    profile_khr_cash_rounding_ready(invoice, candidate)):
                diagnostic = {}
                plan = profile_khr_mixed_rounding_plan(invoice, prior_khr, candidate, rate, opening.name,
                    profile_khr_invoice_supported, diagnostic)
                if not plan:
                    frappe.throw("This KHR payment would cause a shift consolidation rounding difference. " + diagnostic.get("reason", "Unsupported rounding group"))
        elif currency == "KHR" and dynamic and not mixed:
            for m in expected_rows:
                amount = expected_rows[m]["amount"]
                if abs(frappe.utils.flt(amount / rate, 2) * rate - amount) > 0.000001:
                    frappe.throw("Update all KHR split server scripts before non-exact tender.")
        for m in expected_rows:
            info = expected_rows[m]
            invoice.append("payments", {"mode_of_payment": m, "account": info["account"], "type": info["type"], "amount": info["amount"]})
        details = {"strategy": "bcn_same_currency_v1", "offline": 1, "offline_posting_date": posting_date,
            "offline_posting_time": posting_time, "offline_snapshot": snapshot, "request_id": request_id,
            "opening_entry": opening.name, "invoice_currency": currency, "invoice_payable": total,
            "base_payable": base_total, "invoice_base_payable": invoice_base_total,
            "base_rounding_difference": base_rounding_difference, "round_off_account": round_off_account,
            "round_off_cost_center": round_off_cost_center, "received": received, "mode_of_payment": mode, "account": account_name,
            "usd_to_khr": rate, "change_currency": change_currency, "change_amount": change,
            "remark": remark.strip()}
        if dynamic:
            details.update({"strategy": "bcn_mixed_currency_v1" if mixed else "bcn_profile_direct_v2",
                "profile_split_version": 2, "split_modes": selected_modes, "split_received": split["received"],
                "split_net": split["net"], "change_mode": change_mode, "manual_confirmed": 1 if manual else 0})
            if split["rounding_khr"]:
                details["rounded_change_version"] = 1
                details["change_rounding_khr"] = split["rounding_khr"]
            if any(split["net"][m] < 0 for m in split["net"]):
                details["drawer_change_version"] = 1
            if mixed:
                details["accounts"] = {"BCN POS Clearing": account_name}
        elif mixed:
            details.update({"strategy": "bcn_mixed_currency_v1", "accounts": mixed_accounts,
                "received": received_cash, "net": net_cash})
        invoice.custom_bcn_tender_details = json.dumps(details)
        invoice.custom_bcn_change_currency = change_currency
        invoice.custom_bcn_change_amount = change
        invoice.custom_bcn_payment_exchange_rate = rate
        note = ("Received " + "; ".join([m + " " + selected_modes[m]["currency"] + " " + str(split["received"][m]) for m in split["received"]]) if dynamic else ("Received USD " + str(received_cash["USD"]) + "; KHR " + str(received_cash["KHR"]) if mixed else "Received " + currency + " " + str(received))) + "; Change " + change_currency + " " + str(change)
        if remark.strip():
            note = note + "; " + remark.strip()
        if frappe.get_meta("POS Invoice").get_field("remarks"):
            invoice.remarks = note
        invoice.insert()
        if (frappe.utils.flt(invoice.base_rounded_total or invoice.base_grand_total, 2) != invoice_base_total
                or (base_rounding_difference and (frappe.utils.flt(invoice.get("write_off_amount"))
                    or frappe.utils.flt(invoice.get("base_write_off_amount"))
                    or frappe.utils.flt(invoice.get("base_change_amount"))))):
            frappe.throw("Invoice base rounding changed during validation")
        if invoice.currency != currency or frappe.utils.flt(invoice.conversion_rate) != conversion or frappe.utils.flt(invoice.rounded_total or invoice.grand_total) != total or frappe.utils.flt(invoice.paid_amount, precision) != total or frappe.utils.flt(invoice.base_paid_amount, 2) != base_total or invoice.change_amount:
            frappe.throw("Invoice changed during validation")
        verify_profile_payment(invoice, expected_rows)
        if mixed:
            details["journal_entry"] = profile_split_journal(invoice, details) if dynamic else post_mixed_cash_journal(invoice, details)
            invoice.custom_bcn_tender_details = json.dumps(details)
            invoice.save()
        invoice.submit()
        if (frappe.utils.flt(invoice.base_rounded_total or invoice.base_grand_total, 2) != invoice_base_total
                or (base_rounding_difference and (frappe.utils.flt(invoice.get("write_off_amount"))
                    or frappe.utils.flt(invoice.get("base_write_off_amount"))
                    or frappe.utils.flt(invoice.get("base_change_amount"))))):
            frappe.throw("Invoice base rounding changed during validation")
        if str(invoice.posting_date) != posting_date or str(invoice.posting_time).split(".")[0] != posting_time:
            frappe.throw("Original offline posting date or time changed")
        if frappe.utils.flt(invoice.total) != snapshot["subtotal"] or frappe.utils.flt(invoice.discount_amount) != snapshot["discount"] or frappe.utils.flt(invoice.grand_total) != snapshot["grand_total"] or frappe.utils.flt(invoice.rounded_total or invoice.grand_total) != total or frappe.utils.flt(invoice.conversion_rate) != conversion:
            frappe.throw("Offline sale totals changed during submit")
        if len(invoice.items) != len(snapshot["items"]) or len(invoice.taxes) != len(snapshot["taxes"]):
            frappe.throw("Offline sale lines changed during submit")
        for line in invoice.items:
            original = snapshot["items"][line.idx - 1]
            if {"item_code": line.item_code, "uom": line.uom,
                "qty": frappe.utils.flt(line.qty), "rate": frappe.utils.flt(line.rate),
                "amount": frappe.utils.flt(line.amount), "net_amount": frappe.utils.flt(line.net_amount),
                "discount_percentage": frappe.utils.flt(line.discount_percentage),
                "discount_amount": frappe.utils.flt(line.discount_amount),
                "conversion_factor": frappe.utils.flt(line.conversion_factor)} != original:
                frappe.throw("Offline item changed during submit")
        for tax in invoice.taxes:
            original = snapshot["taxes"][tax.idx - 1]
            if {"account_head": tax.account_head, "charge_type": tax.charge_type,
                "rate": frappe.utils.flt(tax.rate), "tax_amount": frappe.utils.flt(tax.tax_amount),
                "included_in_print_rate": frappe.utils.cint(tax.included_in_print_rate)} != original:
                frappe.throw("Offline tax changed during submit")
        verify_profile_payment(invoice, expected_rows)
        if invoice.docstatus != 1 or invoice.currency != currency or frappe.utils.flt(invoice.paid_amount, precision) != total or frappe.utils.flt(invoice.base_paid_amount, 2) != base_total or invoice.change_amount or invoice.outstanding_amount:
            frappe.throw("Invoice payment validation failed")
        frappe.response["message"] = {"status": "Submitted", "name": invoice.name,
            "currency": currency, "grand_total": invoice.grand_total,
            "print_format": profile.get("print_format") or "Standard", "request_id": request_id}


