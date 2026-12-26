user = frappe.session.user
requested = frappe.form_dict.get("pos_profile")

if user == "Guest":
    frappe.throw("Authentication required")

profiles = frappe.get_list(
    "POS Profile",
    filters={"disabled": 0},
    fields=["name"],
    limit_page_length=0
)

options = []
for row in profiles:
    profile = frappe.get_doc("POS Profile", row.name)
    profile.check_permission("read")
    for assigned in profile.applicable_for_users:
        if assigned.user == user:
            occupied = bool(frappe.db.exists("POS Opening Entry", {
                "pos_profile": profile.name,
                "docstatus": 1,
                "status": "Open",
                "user": ["!=", user]
            }))
            options.append({
                "name": profile.name,
                "company": profile.company,
                "warehouse": profile.warehouse,
                "default": 1 if assigned.default else 0,
                "occupied": occupied
            })
            break

if not options:
    frappe.throw("No POS Profile assigned to this user")

entries = frappe.get_list(
    "POS Opening Entry",
    filters={"user": user, "docstatus": 1, "status": "Open"},
    fields=["name", "company", "pos_profile", "period_start_date"],
    limit_page_length=0
)

if len(entries) > 1:
    frappe.throw("Multiple open POS shifts found. Contact administrator.")

selected = None
opening = None
shift_close_reason = None
server_date = str(frappe.utils.today())

if entries:
    opening = entries[0]
    for option in options:
        if option["name"] == opening.pos_profile and option["company"] == opening.company:
            selected = option["name"]
            break
    if not selected:
        frappe.throw("Existing shift is not assigned to this user. Contact administrator.")
    if requested and requested != selected:
        frappe.throw("Close the existing POS shift before changing profile.")
    if frappe.db.exists("POS Closing Entry", {"pos_opening_entry": opening.name, "docstatus": ["<", 2]}):
        shift_close_reason = "Closing has already started. Complete or review the existing closing entry."
    elif str(opening.period_start_date)[:10] < server_date:
        shift_close_reason = "Previous day shift is still open. Close it before starting sales."
    elif frappe.get_meta("POS Opening Entry").get_field("custom_bcn_cash_snapshot"):
        legacy_snapshot = frappe.db.get_value("POS Opening Entry", opening.name, "custom_bcn_cash_snapshot")
        if legacy_snapshot:
            shift_close_reason = "Close the legacy clearing shift before using the current checkout."
    if not requested and len(options) > 1 and not shift_close_reason:
        selected = None

elif requested:
    for option in options:
        if option["name"] == requested:
            selected = requested
            break
    if not selected:
        frappe.throw("POS Profile is not assigned to this user")

elif len(options) == 1 and not options[0]["occupied"]:
    selected = options[0]["name"]

if selected:
    for option in options:
        if option["name"] == selected and option["occupied"]:
            frappe.throw("This POS Profile is already open by another cashier. Refresh profile status.")

if not selected:
    frappe.response["message"] = {
        "user": user,
        "requires_profile_selection": True,
        "profiles": options,
        "active_profile": opening.pos_profile if opening else None,
        "active_opening_entry": opening.name if opening else None
    }
else:
    profile = frappe.get_doc("POS Profile", selected)
    profile.check_permission("read")
    payments = []
    for row in profile.payments:
        if row.mode_of_payment == "BCN POS Clearing":
            continue
        payments.append({
            "mode_of_payment": row.mode_of_payment,
            "default": row.default
        })
    frappe.response["message"] = {
        "user": user,
        "full_name": frappe.db.get_value("User", user, "full_name"),
        "requires_profile_selection": False,
        "pos_profile": profile.name,
        "company": profile.company,
        "warehouse": profile.warehouse,
        "currency": profile.currency,
        "selling_price_list": profile.selling_price_list,
        "customer": profile.customer,
        "payments": payments,
        "opening_entry": opening,
        "server_date": server_date,
        "shift_close_reason": shift_close_reason,
        "requires_opening_entry": not bool(opening)
    }
