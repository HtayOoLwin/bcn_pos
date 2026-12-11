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
