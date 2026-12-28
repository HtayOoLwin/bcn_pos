# BCN profile split v2
# BCN mixed cash v1
# Server Script: DocType Event / Journal Entry / Before Cancel
# Name: BCN POS Clearing Journal Cancel Guard
if (doc.get("user_remark") or "").startswith(("BCN POS Clearing: ", "BCN POS Mixed Cash: ")):
    frappe.throw("This cash journal belongs to a POS invoice. Paired cancellation is not implemented in the pilot; contact accountant.")

