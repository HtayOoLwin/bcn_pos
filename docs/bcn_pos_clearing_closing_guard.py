# BCN profile rounded change policy v1
# BCN base-neutral rounded change v1
# Rounded change is base-neutral; reconcile actual signed split_net, never theoretical change.
# BCN drawer change v1
# BCN profile split v2
# BCN mixed cash v1
# Server Script: DocType Event / POS Closing Entry / Before Submit
# Name: BCN POS Clearing Closing Guard
opening = frappe.get_doc("POS Opening Entry", doc.pos_opening_entry)
if opening.get("custom_bcn_cash_snapshot"):
    if not doc.get("custom_bcn_cash_snapshot"):
        frappe.throw("Close this multi-currency shift through BCN POS")
    start = json.loads(opening.custom_bcn_cash_snapshot)
    end = json.loads(doc.custom_bcn_cash_snapshot)
    if start.get("version") != 1 or end.get("version") != 1 or end.get("opening_entry") != opening.name or end.get("accounts") != start.get("accounts") or end.get("usd_to_khr") != start.get("usd_to_khr"):
        frappe.throw("Invalid closing snapshot")
    if sorted(end.get("invoice_refs") or []) != sorted(["POS Invoice:" + row.pos_invoice for row in doc.pos_invoices]) or doc.sales_invoices:
        frappe.throw("Closing invoice references do not match snapshot")
    rate = frappe.utils.flt(start["usd_to_khr"])
    expected = dict(start["native"])
    for row in doc.pos_invoices:
        invoice = frappe.get_doc("POS Invoice", row.pos_invoice)
        details = json.loads(invoice.get("custom_bcn_tender_details") or "{}")
        if details.get("strategy") != "bcn_clearing_v1" or details.get("opening_entry") != opening.name or not frappe.db.exists("Journal Entry", {"name": details.get("journal_entry"), "docstatus": 1}):
            frappe.throw("Invalid invoice or missing paired journal: " + invoice.name)
        for unit in ("USD", "KHR"):
            mode = "Cash " + unit
            expected[mode] = frappe.utils.flt(expected[mode] + details["net"][unit], 0 if unit == "KHR" else 2)
    seen = []
    for row in doc.payment_reconciliation:
        mode = row.mode_of_payment
        if mode not in expected or mode in seen:
            frappe.throw("Invalid cash reconciliation row")
        seen.append(mode)
        divisor = rate if mode == "Cash KHR" else 1
        opening_amount = frappe.utils.flt(start["native"][mode] / divisor, 2)
        expected_amount = frappe.utils.flt(expected[mode] / divisor, 2)
        counted = frappe.utils.flt(end["counted_native"][mode] / divisor, 2)
        if row.opening_amount != opening_amount or row.expected_amount != expected_amount or row.closing_amount != counted or row.difference != frappe.utils.flt(counted - expected_amount, 2):
            frappe.throw("Closing reconciliation differs from native cash snapshot")
    if set(seen) != set(expected.keys()):
        frappe.throw("Cash reconciliation rows missing")

# Ordinary shifts can contain direct payments and mixed cash journals.
# Require an auditable counted-native snapshot before submitting such a close.
if not opening.get("custom_bcn_cash_snapshot"):
    mixed_names = []
    journal_net = {"USD": 0, "KHR": 0}
    direct = {"USD": 0, "KHR": 0}
    clearing_base = 0
    profile_cross = []
    profile_net = {}
    profile_direct = {}
    invoice_rows = doc.get("pos_invoices") or doc.get("pos_transactions") or []
    for row in invoice_rows:
        source = frappe.get_doc("POS Invoice", row.pos_invoice)
        details = json.loads(source.get("custom_bcn_tender_details") or "{}")
        if details.get("strategy") == "bcn_mixed_currency_v1":
            if (details.get("opening_entry") != opening.name or len(source.payments) != 1
                    or source.payments[0].mode_of_payment != "BCN POS Clearing"
                    or not frappe.db.exists("Journal Entry", {"name": details.get("journal_entry"), "docstatus": 1})):
                frappe.throw("Invalid mixed cash journal on " + source.name)
            mixed_names.append(source.name)
            clearing_base = clearing_base + frappe.utils.flt(source.payments[0].base_amount, 2)
            if details.get("profile_split_version") == 2:
                profile_cross.append(source.name)
                for mode in details["split_net"]:
                    info = details["split_modes"][mode]
                    if mode not in profile_net:
                        profile_net[mode] = {"currency": info["currency"], "account": info["account"], "net": 0}
                    record = profile_net[mode]
                    if record["currency"] != info["currency"] or record["account"] != info["account"]:
                        frappe.throw("Split account mapping changed inside shift")
                    value = frappe.utils.flt(details["split_net"][mode])
                    if value < 0 and (details.get("drawer_change_version") != 1 or mode != details.get("change_mode") or info["type"] != "Cash"):
                        frappe.throw("Invalid signed cash change in shift")
                    record["net"] = record["net"] + value
            else:
                for unit in ("USD", "KHR"):
                    journal_net[unit] = journal_net[unit] + frappe.utils.flt(details["net"][unit])
        else:
            for payment in source.payments:
                if payment.mode_of_payment in ("Cash USD", "Cash KHR") and payment.amount:
                    unit = payment.mode_of_payment[-3:]
                    if source.currency != unit or source.change_amount:
                        # These historical flows cannot be independently reconciled
                        # with the mixed cash pilot.
                        direct[unit] = None
                    elif direct[unit] is not None:
                        direct[unit] = direct[unit] + frappe.utils.flt(payment.amount)
    if mixed_names:
        end = json.loads(doc.get("custom_bcn_cash_snapshot") or "{}")
        mixed = end.get("mixed_cash") or {}
        if (end.get("version") != 2 or end.get("opening_entry") != opening.name
                or sorted(mixed.get("invoice_refs") or []) != sorted(mixed_names)
                or frappe.utils.flt(mixed.get("clearing_base"), 2) != frappe.utils.flt(clearing_base, 2)):
            frappe.throw("Close this mixed cash shift through BCN POS")
        rows = {r["mode_of_payment"]: r for r in end.get("rows", [])}
        counted = end.get("counted_native") or {}
        opening_cash = {}
        for entry in opening.balance_details:
            opening_cash[entry.mode_of_payment] = frappe.utils.flt(entry.opening_amount)
        native = json.loads(opening.get("custom_bcn_native_cash_snapshot") or "{}")
        for unit in ("USD", "KHR"):
            if len(profile_cross) == len(mixed_names):
                break
            mode = "Cash " + unit
            digits = 0 if unit == "KHR" else 2
            if direct[unit] is None or mode not in rows or mode not in counted:
                frappe.throw("Cannot independently verify mixed shift cash counts")
            start = opening_cash.get(mode, 0) if unit == "USD" else frappe.utils.flt(native.get("native_opening"))
            expected = frappe.utils.flt(start + direct[unit] + journal_net[unit] + profile_net.get(mode, {}).get("net", 0), digits)
            if (frappe.utils.flt(rows[mode]["opening_amount"], digits) != start
                    or frappe.utils.flt(rows[mode]["expected_amount"], digits) != expected
                    or frappe.utils.flt(counted[mode], digits) != expected
                    or frappe.utils.flt(mixed.get("native", {}).get(unit), digits) != frappe.utils.flt(journal_net[unit], digits)):
                frappe.throw("Mixed shift physical cash count mismatch: " + mode)
        if profile_cross:
            if sorted(mixed.get("profile_cross_refs") or []) != sorted(profile_cross) or mixed.get("profile_journal") != profile_net:
                frappe.throw("Profile split snapshot differs from journals")
            for source_row in invoice_rows:
                source = frappe.get_doc("POS Invoice", source_row.pos_invoice)
                detail = json.loads(source.get("custom_bcn_tender_details") or "{}")
                if detail.get("strategy") == "bcn_mixed_currency_v1":
                    continue
                for payment in source.payments:
                    if not payment.amount or payment.mode_of_payment not in profile_net:
                        continue
                    mode_name = payment.mode_of_payment
                    acc = frappe.db.get_value("Account", payment.account, "account_currency")
                    if acc != source.currency or source.change_amount:
                        frappe.throw("Cannot verify historic payment for split mode")
                    if mode_name not in profile_direct:
                        profile_direct[mode_name] = {"currency": acc, "net": 0}
                    rec = profile_direct[mode_name]
                    if rec["currency"] != acc:
                        frappe.throw("Direct mode currency changed inside shift")
                    rec["net"] = rec["net"] + frappe.utils.flt(payment.amount)
            for mode in profile_net:
                info = profile_net[mode]
                unit = info["currency"]
                digits = 0 if unit == "KHR" else 2
                direct_info = profile_direct.get(mode, {"currency": unit, "net": 0})
                if direct_info["currency"] != unit or mode not in rows or mode not in counted:
                    frappe.throw("Missing split reconciliation row")
                start = opening_cash.get(mode, 0) if unit == "USD" else (frappe.utils.flt(native.get("native_opening")) if mode == "Cash KHR" else 0)
                if unit == "KHR" and mode != "Cash KHR" and opening_cash.get(mode):
                    frappe.throw("Additional KHR split mode has nonzero opening")
                legacy = journal_net[unit] if mode == "Cash " + unit else 0
                expected = frappe.utils.flt(start + direct_info["net"] + info["net"] + legacy, digits)
                if rows[mode].get("currency") != unit or frappe.utils.flt(rows[mode]["opening_amount"], digits) != start or frappe.utils.flt(rows[mode]["expected_amount"], digits) != expected or frappe.utils.flt(counted[mode], digits) != expected:
                    frappe.throw("Profile split closing total mismatch: " + mode)
        clearing_rows = [p for p in doc.payment_reconciliation if p.mode_of_payment == "BCN POS Clearing"]
        if (len(clearing_rows) != 1 or clearing_rows[0].opening_amount
                or clearing_rows[0].difference or frappe.utils.flt(clearing_rows[0].expected_amount, 2) != frappe.utils.flt(clearing_base, 2)
                or frappe.utils.flt(clearing_rows[0].closing_amount, 2) != frappe.utils.flt(clearing_base, 2)):
            frappe.throw("Mixed shift clearing reconciliation mismatch")


# Additional non-company-currency direct split modes have native counts
# independent of the rounded accounting amounts in ERPNext.
if not opening.get("custom_bcn_cash_snapshot"):
    foreign_direct = {}
    for source_row in doc.get("pos_invoices") or doc.get("pos_transactions") or []:
        source = frappe.get_doc("POS Invoice", source_row.pos_invoice)
        detail = json.loads(source.get("custom_bcn_tender_details") or "{}")
        if detail.get("strategy") != "bcn_profile_direct_v2":
            continue
        for mode in detail.get("split_net", {}):
            info = detail["split_modes"][mode]
            if info["currency"] == "KHR" and mode != "Cash KHR":
                foreign_direct[mode] = True
    if foreign_direct:
        end = json.loads(doc.get("custom_bcn_cash_snapshot") or "{}")
        rows = {r["mode_of_payment"]: r for r in end.get("rows", [])}
        counted = end.get("counted_native") or {}
        mixed = end.get("mixed_cash") or {}
        for mode in foreign_direct:
            for opening_row in opening.balance_details:
                if opening_row.mode_of_payment == mode and opening_row.opening_amount:
                    frappe.throw("Additional KHR modes must begin at zero")
            expected_direct = 0
            for source_row in doc.get("pos_invoices") or doc.get("pos_transactions") or []:
                source = frappe.get_doc("POS Invoice", source_row.pos_invoice)
                for payment in source.payments:
                    if payment.mode_of_payment != mode or not payment.amount:
                        continue
                    if source.currency != "KHR" or source.change_amount or frappe.db.get_value("Account", payment.account, "account_currency") != "KHR":
                        frappe.throw("Cannot verify direct KHR split tender")
                    expected_direct = expected_direct + frappe.utils.flt(payment.amount)
            expected = expected_direct + frappe.utils.flt(mixed.get("profile_journal", {}).get(mode, {}).get("net"))
            if (end.get("version") != 2 or end.get("opening_entry") != opening.name
                    or mode not in rows or mode not in counted or rows[mode].get("currency") != "KHR"
                    or rows[mode]["opening_amount"] or frappe.utils.flt(rows[mode]["expected_amount"], 0) != frappe.utils.flt(expected, 0)
                    or frappe.utils.flt(counted[mode], 0) != frappe.utils.flt(expected, 0)
                    or frappe.utils.flt(mixed.get("profile_direct_khr", {}).get(mode), 0) != frappe.utils.flt(expected_direct, 0)):
                frappe.throw("Close this profile split through BCN POS: " + mode)

