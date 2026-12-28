# Authenticated API Server Script: bcn_pos_receipt_config
# Allow Guest = No. Metadata for the local BCN thermal renderer, not executable Jinja.
user = frappe.session.user
if user == "Guest":
    frappe.throw("Authentication required")
name = frappe.form_dict.get("pos_profile")
if not name:
    frappe.throw("POS Profile required")
profile = frappe.get_doc("POS Profile", name)
profile.check_permission("read")
assigned = False
for row in profile.applicable_for_users:
    if row.user == user:
        assigned = True
        break
if not assigned or profile.disabled:
    frappe.throw("POS Profile is not assigned to this user")
company = frappe.get_doc("Company", profile.company)
company.check_permission("read")
format_name = profile.get("print_format") or "Standard"
format_revision = frappe.db.get_value("Print Format", format_name, "modified") if format_name != "Standard" else None
logo = company.get("company_logo") or ""
# Never fetch or expose third-party URLs through the POS session.
if not isinstance(logo, str) or not (logo.startswith("/files/") or logo.startswith("/private/files/")):
    logo = ""
frappe.response["message"] = {
    "version": 1,
    "renderer": "bcn_thermal_v1",
    "user": user,
    "pos_profile": profile.name,
    "company": profile.company,
    "company_name": company.get("company_name") or profile.company,
    "phone": company.get("phone_no") or "",
    "email": company.get("email") or "",
    "tax_id": company.get("tax_id") or "",
    "website": company.get("website") or "",
    "logo_path": logo,
    "print_format": format_name,
    "format_revision": str(format_revision) if format_revision else "",
    "company_revision": str(company.modified)
}
