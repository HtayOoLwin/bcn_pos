# Server Script: DocType Event / POS Invoice / Before Submit
# Name: BCN POS Clearing Invoice Submit Guard
clearing_mode = "BCN POS Clearing"
profile_modes = []
if doc.pos_profile:
    profile = frappe.get_doc("POS Profile", doc.pos_profile)
    profile_modes = [row.mode_of_payment for row in profile.payments]
if doc.is_return and doc.return_against:
    previous = frappe.db.get_value("POS Invoice", doc.return_against, "custom_bcn_tender_details")
    if previous and json.loads(previous).get("strategy") == "bcn_clearing_v1":
        frappe.throw("Clearing pilot returns require a paired refund workflow; do not submit a standard POS return")
clearing_account = frappe.db.get_value("Company", doc.company, "custom_default_pos_clearing_account")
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
