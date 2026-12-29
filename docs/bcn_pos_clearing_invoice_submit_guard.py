# BCN profile rounded change policy v1
# BCN base-neutral rounded change v1
# BCN drawer change v1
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


# BCN mixed cash v1
# Server Script: DocType Event / POS Invoice / Before Submit
# Name: BCN POS Clearing Invoice Submit Guard
clearing_mode = "BCN POS Clearing"
profile_modes = []
if doc.pos_profile:
    profile = frappe.get_doc("POS Profile", doc.pos_profile)
    profile_modes = [row.mode_of_payment for row in profile.payments]
if doc.is_return and doc.return_against:
    previous = frappe.db.get_value("POS Invoice", doc.return_against, "custom_bcn_tender_details")
    if previous and json.loads(previous).get("strategy") in ("bcn_clearing_v1", "bcn_mixed_currency_v1", "bcn_profile_direct_v2"):
        frappe.throw("Clearing pilot returns require a paired refund workflow; do not submit a standard POS return")
clearing_account = frappe.db.get_value("Company", doc.company, "custom_default_pos_clearing_account") if frappe.get_meta("Company").get_field("custom_default_pos_clearing_account") else None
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

# Reject an unpaired standard clearing payment; mixed metadata and cash
# journal must match the actual submitted invoice and native amounts.
details = json.loads(doc.get("custom_bcn_tender_details") or "{}")
# BCN profile split v2
if details.get("profile_split_version") == 2:
    modes = details.get("split_modes") or {}
    received = details.get("split_received") or {}
    net = details.get("split_net") or {}
    cross = details.get("strategy") == "bcn_mixed_currency_v1"
    drawer_change = details.get("drawer_change_version") == 1
    if (doc.is_return or details.get("strategy") not in ("bcn_mixed_currency_v1", "bcn_profile_direct_v2")
            or details.get("request_id") != doc.get("custom_bcn_payment_request_id")
            or details.get("invoice_currency") != doc.currency or not modes
            or set(modes.keys()) != set(net.keys()) or not received
            or not set(received.keys()).issubset(set(net.keys()))
            or (not drawer_change and set(net.keys()) != set(received.keys()))
            or (drawer_change and (not cross or set(net.keys()) - set(received.keys()) - set([details.get("change_mode")])))):
        frappe.throw("Invalid profile split invoice")
    opening = frappe.get_doc("POS Opening Entry", details.get("opening_entry"))
    if opening.status != "Open" or opening.user != doc.owner or opening.pos_profile != doc.pos_profile or opening.company != doc.company:
        frappe.throw("Split invoice shift mismatch")
    rate = frappe.utils.flt(details.get("usd_to_khr"))
    base = frappe.utils.flt(details.get("base_payable"), 2)
    total = frappe.utils.flt(doc.rounded_total or doc.grand_total)
    change = frappe.utils.flt(details.get("change_amount"))
    change_mode = details.get("change_mode")
    if not rate > 0 or change < 0 or doc.change_amount or doc.outstanding_amount or doc.paid_amount != total or frappe.utils.flt(doc.base_paid_amount, 2) != base:
        frappe.throw("Invalid profile split totals")
    if change and (change_mode not in modes or modes[change_mode]["type"] != "Cash" or modes[change_mode]["currency"] != details.get("change_currency")):
        frappe.throw("Invalid profile split change")
    if drawer_change:
        if not change or not cross:
            frappe.throw("Drawer change requires cash receipts")
        for received_mode in received:
            if modes[received_mode]["type"] != "Cash":
                frappe.throw("Drawer change requires cash receipts")
    expected = {}
    computed_base = 0
    computed_native = 0
    for mode in modes:
        info = modes[mode]
        unit = info["currency"]
        digits = 0 if unit == "KHR" else 2
        value = frappe.utils.flt(net[mode], digits)
        account = frappe.db.get_value("Account", info["account"], ["company", "account_currency", "account_type", "root_type", "is_group", "disabled"], as_dict=True)
        mop = frappe.get_doc("Mode of Payment", mode)
        company_accounts = []
        for mapping in mop.accounts:
            if mapping.company == doc.company:
                company_accounts.append(mapping.default_account)
        if (mode not in profile_modes or mode == clearing_mode or unit not in ("USD","KHR")
                or info["type"] not in ("Cash","Bank","General") or not account or account.company != doc.company
                or account.account_currency != unit or account.root_type != "Asset" or account.is_group or account.disabled
                or account.account_type != ("Cash" if info["type"] == "Cash" else "Bank")
                or not mop.enabled or mop.type != info["type"]
                or company_accounts != [info["account"]]
                or (info["type"] != "Cash" and details.get("manual_confirmed") != 1)
                or (mode in received and (frappe.utils.flt(received[mode]) <= 0 or frappe.utils.flt(received[mode]) != frappe.utils.flt(received[mode], digits)))
                or value > frappe.utils.flt(received.get(mode))
                or (value < 0 and (not drawer_change or mode != change_mode or info["type"] != "Cash"))
                or value != frappe.utils.flt(frappe.utils.flt(received.get(mode)) - (change if mode == change_mode else 0), digits)):
            frappe.throw("Invalid profile split tender: " + mode)
        computed_base = computed_base + frappe.utils.flt(value if unit == "USD" else value / rate, 2)
        computed_native = computed_native + (value if unit == doc.currency else (value * rate if doc.currency == "KHR" else value / rate))
        if value:
            expected[mode] = {"account": info["account"], "currency": unit, "amount": value, "type": info["type"]}
    rounded = details.get("rounded_change_version") == 1
    if rounded:
        if (not doc.pos_profile or not frappe.get_meta("POS Profile").get_field("custom_bcn_allow_rounded_change")
                or not frappe.get_meta("POS Profile").get_field("custom_bcn_max_change_rounding_khr")
                or not profile.get("custom_bcn_allow_rounded_change")):
            frappe.throw("Rounded currency change is disabled")
        limit = frappe.utils.flt(profile.get("custom_bcn_max_change_rounding_khr"))
        if not (0 < limit <= 100 and limit == int(limit)):
            frappe.throw("Invalid maximum rounded currency change")
        if not cross or not change or opening.get("custom_bcn_cash_snapshot"):
            frappe.throw("Rounded change requires cross-currency cash settlement")
        received_khr = 0
        for received_mode in received:
            if modes[received_mode]["type"] != "Cash":
                frappe.throw("Rounded change requires cash receipts")
            received_khr = received_khr + frappe.utils.flt(received[received_mode]) * (rate if modes[received_mode]["currency"] == "USD" else 1)
        due_khr = total * rate if doc.currency == "USD" else total
        unit = modes[change_mode]["currency"]
        quantum = rate / 100 if unit == "USD" else 1
        difference = received_khr - due_khr - change * (rate if unit == "USD" else 1)
        if (received_khr < due_khr or difference >= -0.000001 or -difference > limit or abs(difference) >= quantum / 2
                or change != frappe.utils.flt(change, 2 if unit == "USD" else 0)
                or abs(difference - frappe.utils.flt(details.get("change_rounding_khr"))) > 0.000001):
            frappe.throw("Invalid rounded change difference")
    if frappe.utils.flt(computed_base, 2) != base or (not rounded and frappe.utils.flt(computed_native, 0 if doc.currency == "KHR" else 2) != total):
        frappe.throw("Profile split tender totals differ")
    if drawer_change:
        received_khr = 0
        for received_mode in received:
            received_khr = received_khr + frappe.utils.flt(received[received_mode]) * (rate if modes[received_mode]["currency"] == "USD" else 1)
        returned_khr = change * (rate if modes[change_mode]["currency"] == "USD" else 1)
        due_khr = total * rate if doc.currency == "USD" else total
        if abs(received_khr - returned_khr - due_khr) > 0.000001 and not rounded:
            frappe.throw("Drawer change must return the exact native equivalent")
        if opening.get("custom_bcn_cash_snapshot") or net.get(change_mode, 0) >= 0:
            frappe.throw("Invalid drawer change metadata")
        info = modes[change_mode]
        unit = info["currency"]
        opening_rows = []
        for opening_row in opening.balance_details:
            if opening_row.mode_of_payment == change_mode:
                opening_rows.append(opening_row)
        if len(opening_rows) != 1:
            frappe.throw("Change drawer missing from opening entry")
        available = frappe.utils.flt(opening_rows[0].opening_amount)
        if unit == "KHR":
            if change_mode == "Cash KHR":
                native = json.loads(opening.get("custom_bcn_native_cash_snapshot") or "{}")
                if available and (native.get("account") != info["account"] or native.get("version") != 1):
                    frappe.throw("Native opening balance required for KHR change")
                available = frappe.utils.flt(native.get("native_opening"))
            elif available:
                frappe.throw("Additional KHR drawers must open at zero")
        for prior in frappe.get_list("POS Invoice", filters={"owner": doc.owner, "pos_profile": doc.pos_profile,
                "docstatus": 1, "consolidated_invoice": ["is", "not set"]}, fields=["name"], limit_page_length=0):
            source = frappe.get_doc("POS Invoice", prior.name)
            detail = json.loads(source.get("custom_bcn_tender_details") or "{}")
            if detail.get("opening_entry") != opening.name:
                continue
            if detail.get("strategy") == "bcn_mixed_currency_v1":
                if detail.get("profile_split_version") == 2:
                    old_info = detail.get("split_modes", {}).get(change_mode)
                    if old_info:
                        if old_info["account"] != info["account"] or old_info["currency"] != unit:
                            frappe.throw("Change drawer mapping changed during shift")
                        available = available + frappe.utils.flt(detail["split_net"].get(change_mode))
                elif change_mode == "Cash " + unit and detail.get("accounts", {}).get(change_mode) == info["account"]:
                    available = available + frappe.utils.flt(detail["net"].get(unit))
            else:
                for payment in source.payments:
                    if payment.mode_of_payment == change_mode and payment.amount:
                        if payment.account != info["account"] or source.currency != unit or source.change_amount:
                            frappe.throw("Cannot verify previous drawer movement")
                        available = available + frappe.utils.flt(payment.amount)
        if frappe.utils.flt(available + net[change_mode], 0 if unit == "KHR" else 2) < 0:
            frappe.throw("Insufficient cash in change drawer. Use another method or replenish the drawer.")
    if cross:
        if len(doc.payments) != 1 or doc.payments[0].mode_of_payment != clearing_mode or doc.payments[0].account != clearing_account or doc.payments[0].amount != total:
            frappe.throw("Invalid profile split clearing payment")
        journal = frappe.get_doc("Journal Entry", details.get("journal_entry"))
        if journal.docstatus != 1 or journal.company != doc.company or str(journal.posting_date) != str(doc.posting_date) or journal.user_remark != "BCN POS Mixed Cash: " + doc.name + " / " + details["request_id"]:
            frappe.throw("Missing profile split journal")
        by_account = {}
        for mode in expected:
            info = expected[mode]
            if info["account"] == clearing_account or info["account"] in by_account:
                frappe.throw("Duplicate split journal account")
            by_account[info["account"]] = info
        seen = []
        for row in journal.accounts:
            if row.account in seen:
                frappe.throw("Duplicate split journal row")
            seen.append(row.account)
            if row.account == clearing_account:
                if row.account_currency != "USD" or row.debit or row.debit_in_account_currency or row.credit_in_account_currency != base or frappe.utils.flt(row.credit, 2) != base:
                    frappe.throw("Invalid clearing credit")
            else:
                info = by_account.get(row.account)
                if not info or row.account_currency != info["currency"]:
                    frappe.throw("Invalid split journal account")
                signed = info["amount"]
                signed_base = frappe.utils.flt(signed if info["currency"] == "USD" else signed / rate, 2)
                if (frappe.utils.flt(row.debit_in_account_currency) != max(signed, 0)
                        or frappe.utils.flt(row.credit_in_account_currency) != max(-signed, 0)
                        or frappe.utils.flt(row.debit, 2) != max(signed_base, 0)
                        or frappe.utils.flt(row.credit, 2) != max(-signed_base, 0)):
                    frappe.throw("Invalid split journal cash movement")
        if set(seen) != set(list(by_account.keys()) + [clearing_account]):
            frappe.throw("Split journal rows missing")
    else:
        if details.get("journal_entry"):
            frappe.throw("Direct split must not use a journal")
        for direct_mode in modes:
            if modes[direct_mode]["currency"] != doc.currency:
                frappe.throw("Direct split must use invoice-currency accounts")
        seen = []
        for row in doc.payments:
            info = expected.get(row.mode_of_payment)
            if not info or row.mode_of_payment in seen or row.account != info["account"] or row.type != info["type"] or row.amount != info["amount"]:
                frappe.throw("Invalid direct split payment row")
            seen.append(row.mode_of_payment)
        if set(seen) != set(expected.keys()):
            frappe.throw("Direct split payment rows missing")
elif details.get("strategy") == "bcn_mixed_currency_v1":
    accounts = details.get("accounts") or {}
    if (doc.is_return or details.get("request_id") != doc.get("custom_bcn_payment_request_id")
            or details.get("invoice_currency") != doc.currency or not clearing_account
            or accounts.get(clearing_mode) != clearing_account
            or set(accounts.keys()) != set(("Cash USD", "Cash KHR", clearing_mode))
            or len(set(accounts.values())) != 3):
        frappe.throw("Invalid mixed cash invoice")
    opening = frappe.get_doc("POS Opening Entry", details.get("opening_entry"))
    if opening.status != "Open" or opening.user != doc.owner or opening.pos_profile != doc.pos_profile or opening.company != doc.company:
        frappe.throw("Mixed cash invoice shift mismatch")
    base = frappe.utils.flt(details.get("base_payable"), 2)
    total = frappe.utils.flt(doc.rounded_total or doc.grand_total)
    if (len(doc.payments) != 1 or doc.payments[0].mode_of_payment != clearing_mode
            or doc.payments[0].account != clearing_account or doc.payments[0].amount != total
            or frappe.utils.flt(doc.base_paid_amount, 2) != base
            or frappe.utils.flt(doc.base_rounded_total or doc.base_grand_total, 2) != base
            or doc.paid_amount != total or doc.change_amount or doc.outstanding_amount):
        frappe.throw("Invalid mixed invoice payment")
    journal = frappe.get_doc("Journal Entry", details.get("journal_entry"))
    if (journal.docstatus != 1 or journal.company != doc.company or str(journal.posting_date) != str(doc.posting_date)
            or journal.user_remark != "BCN POS Mixed Cash: " + doc.name + " / " + details["request_id"]):
        frappe.throw("Missing mixed cash journal")
    rate = frappe.utils.flt(details.get("usd_to_khr"))
    if not rate > 0:
        frappe.throw("Invalid mixed cash rate")
    net = details.get("net") or {}
    received = details.get("received") or {}
    change = frappe.utils.flt(details.get("change_amount"))
    change_unit = details.get("change_currency")
    if change < 0 or change_unit not in ("USD", "KHR"):
        frappe.throw("Invalid mixed cash change")
    expected_rows = {clearing_account: ("USD", 0, base)}
    for unit in ("USD", "KHR"):
        digits = 0 if unit == "KHR" else 2
        value = frappe.utils.flt(net.get(unit), digits)
        if value < 0 or value != frappe.utils.flt(frappe.utils.flt(received.get(unit)) - (change if unit == change_unit else 0), digits):
            frappe.throw("Mixed cash native tender does not match")
        if value:
            expected_rows[accounts["Cash " + unit]] = (unit, value, 0)
    seen = []
    for row in journal.accounts:
        expected = expected_rows.get(row.account)
        if (not expected or row.account in seen or row.account_currency != expected[0]
                or row.debit_in_account_currency != expected[1] or row.credit_in_account_currency != expected[2]
                or frappe.utils.flt(row.debit, 2) != frappe.utils.flt(expected[1] / rate if expected[0] == "KHR" else expected[1], 2)
                or frappe.utils.flt(row.credit, 2) != expected[2]):
            frappe.throw("Mixed journal line does not match native cash")
        seen.append(row.account)
    if set(seen) != set(expected_rows.keys()):
        frappe.throw("Mixed journal has missing lines")
elif details.get("strategy") != "bcn_clearing_v1":
    for payment_row in doc.payments:
        if payment_row.mode_of_payment == clearing_mode and payment_row.amount:
            frappe.throw("Use BCN POS mixed checkout for clearing payments")


# Independently check actual ERPNext payment rows, including ordinary sales
# submitted after a profile split in the same consolidation group.
if doc.currency == "KHR" and doc.pos_profile:
    prior_khr = []
    needs_projection = details.get("profile_split_version") == 2
    row_group = frappe.utils.flt(doc.base_net_total, 2) != frappe.utils.flt(doc.grand_total * doc.conversion_rate, 2)
    prior_non_cash = any(p.amount and p.mode_of_payment != "Cash KHR" for p in doc.payments)
    for prior in frappe.get_list("POS Invoice", filters={"owner": doc.owner, "pos_profile": doc.pos_profile,
            "docstatus": 1, "consolidated_invoice": ["is", "not set"], "customer": doc.customer,
            "name": ["!=", doc.name]}, fields=["name"], limit_page_length=0):
        source = frappe.get_doc("POS Invoice", prior.name)
        prior_khr.append(source)
        if frappe.utils.flt(source.base_net_total, 2) != frappe.utils.flt(source.grand_total * source.conversion_rate, 2):
            row_group = True
        for payment in source.payments:
            if payment.amount and payment.mode_of_payment != "Cash KHR":
                prior_non_cash = True
        old_details = json.loads(source.get("custom_bcn_tender_details") or "{}")
        if old_details.get("profile_split_version") == 2:
            needs_projection = True
    if row_group and (needs_projection or prior_non_cash):
        rate = frappe.utils.flt(details.get("usd_to_khr")) or (1 / frappe.utils.flt(doc.conversion_rate))
        candidate = [{"mode": p.mode_of_payment, "account": p.account, "type": p.type, "native": frappe.utils.flt(p.amount),
            "base": frappe.utils.flt(p.base_amount, 2)} for p in doc.payments if p.amount or p.base_amount]
        diagnostic = {}
        row_plan = profile_khr_row_plan(doc, prior_khr, candidate, rate, details.get("opening_entry"),
            profile_khr_row_supported, profile_khr_row_ready, diagnostic)
        if not row_plan:
            frappe.throw("KHR row-rounded payment cannot consolidate. " + diagnostic.get("reason", "Unsupported group"))
    elif needs_projection:
        rate = frappe.utils.flt(details.get("usd_to_khr")) or (1 / frappe.utils.flt(doc.conversion_rate))
        candidate = [{"mode": p.mode_of_payment, "account": p.account, "type": p.type, "native": frappe.utils.flt(p.amount),
            "base": frappe.utils.flt(p.base_amount, 2)} for p in doc.payments if p.amount or p.base_amount]
        if not profile_khr_projection(doc, prior_khr, candidate, rate, profile_khr_invoice_supported,
                profile_khr_cash_rounding_ready(doc, candidate)):
            diagnostic = {}
            plan = profile_khr_mixed_rounding_plan(doc, prior_khr, candidate, rate, details.get("opening_entry"),
                profile_khr_invoice_supported, diagnostic)
            if not plan:
                frappe.throw("KHR payment would cause a consolidation rounding difference. " + diagnostic.get("reason", "Unsupported rounding group"))

