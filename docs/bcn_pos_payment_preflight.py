# Server Script: API / bcn_pos_payment_preflight / Allow Guest = No
# Read-only diagnostic. No invoice, journal or payment is created.
user = frappe.session.user
if user == "Guest":
    frappe.throw("Authentication required")
profile = frappe.get_doc("POS Profile", frappe.form_dict.get("pos_profile"))
profile.check_permission("read")
assigned = False
for row in profile.applicable_for_users:
    if row.user == user:
        assigned = True
if not assigned or profile.disabled:
    frappe.throw("POS Profile access denied")
company_currency = frappe.db.get_value("Company", profile.company, "default_currency")
customer = frappe.get_doc("Customer", frappe.form_dict.get("customer"))
customer.check_permission("read")
invoice_currency = customer.get("default_currency") or profile.currency
rate = frappe.utils.flt(frappe.call(
    "erpnext.setup.utils.get_exchange_rate",
    from_currency="USD", to_currency="KHR",
    transaction_date=frappe.utils.today(), args="for_selling"
))
if not (rate > 0):
    frappe.throw("Valid USD/KHR exchange rate required")
payments = []
for row in profile.payments:
    mop = frappe.get_doc("Mode of Payment", row.mode_of_payment)
    mop.check_permission("read")
    account_name = None
    for mapping in mop.accounts:
        if mapping.company == profile.company:
            account_name = mapping.default_account
    account = None
    if account_name:
        account = frappe.get_doc("Account", account_name)
        account.check_permission("read")
    account_currency = account.account_currency if account else None
    valid = bool(account and account.company == profile.company and not account.is_group and not account.disabled)
    # Standard SI POS GL uses base_amount for company currency accounts,
    # and invoice-currency amount for every other payment account.
    gl_currency_compatible = valid and account_currency in (company_currency, invoice_currency)
    payments.append({
        "mode_of_payment": mop.name,
        "type": mop.type,
        "account": account_name,
        "account_currency": account_currency,
        "valid_account": valid,
        "standard_gl_currency_compatible": gl_currency_compatible,
        "requires_separate_payment_posting": valid and not gl_currency_compatible,
        "current_pilot_supported": valid and mop.type == "Cash" and
            invoice_currency == profile.currency == company_currency and
            account_currency == company_currency and mop.name == "Cash " + company_currency
    })
frappe.response["message"] = {
    "profile": profile.name,
    "company": profile.company,
    "company_currency": company_currency,
    "profile_currency": profile.currency,
    "customer": customer.name,
    "invoice_currency": invoice_currency,
    "usd_to_khr": rate,
    "change_account": profile.get("account_for_change_amount"),
    "invoice_type": frappe.db.get_single_value("POS Settings", "invoice_type"),
    "payments": payments
}
