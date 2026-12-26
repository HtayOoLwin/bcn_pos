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
            mode = "Cash " + unit
            digits = 0 if unit == "KHR" else 2
            if direct[unit] is None or mode not in rows or mode not in counted:
                frappe.throw("Cannot independently verify mixed shift cash counts")
            start = opening_cash.get(mode, 0) if unit == "USD" else frappe.utils.flt(native.get("native_opening"))
            expected = frappe.utils.flt(start + direct[unit] + journal_net[unit], digits)
            if (frappe.utils.flt(rows[mode]["opening_amount"], digits) != start
                    or frappe.utils.flt(rows[mode]["expected_amount"], digits) != expected
                    or frappe.utils.flt(counted[mode], digits) != expected
                    or frappe.utils.flt(mixed.get("native", {}).get(unit), digits) != frappe.utils.flt(journal_net[unit], digits)):
                frappe.throw("Mixed shift physical cash count mismatch: " + mode)
        clearing_rows = [p for p in doc.payment_reconciliation if p.mode_of_payment == "BCN POS Clearing"]
        if (len(clearing_rows) != 1 or clearing_rows[0].opening_amount
                or clearing_rows[0].difference or frappe.utils.flt(clearing_rows[0].expected_amount, 2) != frappe.utils.flt(clearing_base, 2)
                or frappe.utils.flt(clearing_rows[0].closing_amount, 2) != frappe.utils.flt(clearing_base, 2)):
            frappe.throw("Mixed shift clearing reconciliation mismatch")
