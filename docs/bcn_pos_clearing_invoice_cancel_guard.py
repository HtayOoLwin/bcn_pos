# BCN profile split v2
# BCN mixed cash v1
# Server Script: DocType Event / POS Invoice / Before Cancel
# Name: BCN POS Clearing Invoice Cancel Guard
if doc.get("custom_bcn_tender_details"):
    details = json.loads(doc.custom_bcn_tender_details)
    if details.get("strategy") in ("bcn_clearing_v1", "bcn_mixed_currency_v1", "bcn_profile_direct_v2"):
        frappe.throw("Paired invoice/journal cancellation is not implemented in the clearing pilot. Contact accountant; do not cancel either document separately.")

