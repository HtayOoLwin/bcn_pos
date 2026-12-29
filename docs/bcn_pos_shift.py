# BCN profile rounded change policy v1
# BCN native KHR cash projection fallback v1
# BCN base-neutral rounded change v1
# Rounded change is base-neutral; reconcile actual signed split_net, never theoretical change.
# BCN drawer change v1
# BCN profile KHR projection v1
# BCN profile split v2
# BCN mixed cash v1
# Server Script: API / bcn_pos_shift / Allow Guest = No
# Call using POST. Uses standard ERPNext v16 opening and closing documents.
# BCN mixed KHR cash rounding v2.2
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


user = frappe.session.user
if user == "Guest":
    frappe.throw("Authentication required")

action = frappe.form_dict.get("action")
profile = frappe.get_doc("POS Profile", frappe.form_dict.get("pos_profile"))
profile.check_permission("read")
assigned = False
for row in profile.applicable_for_users:
    if row.user == user:
        assigned = True
if not assigned or profile.disabled:
    frappe.throw("POS Profile access denied")

amounts = frappe.form_dict.get("amounts") or "{}"
if isinstance(amounts, str):
    amounts = json.loads(amounts)
if not isinstance(amounts, dict):
    frappe.throw("Invalid amounts")

clearing_mode = "BCN POS Clearing"
configured = [row.mode_of_payment for row in profile.payments]
# New shifts never require clearing configuration. Preserve the old workflow
# only for an existing opening that actually carries a legacy snapshot.
# Keep legacy Account types readable; new mixed payment requires a Bank-type ledger.
clearing_enabled = False
legacy_snapshot = None
if action in ("summary", "close"):
    legacy_opening = frappe.get_doc("POS Opening Entry", frappe.form_dict.get("opening_entry"))
    legacy_opening.check_permission("read")
    if legacy_opening.user != user or legacy_opening.pos_profile != profile.name or legacy_opening.company != profile.company:
        frappe.throw("Opening Entry access denied")
    if legacy_opening.get("custom_bcn_cash_snapshot"):
        legacy_snapshot = json.loads(legacy_opening.custom_bcn_cash_snapshot)
        if legacy_snapshot.get("version") != 1:
            frappe.throw("Unsupported opening snapshot")
        clearing_enabled = True
if legacy_snapshot:
    clearing_account = legacy_snapshot.get("accounts", {}).get(clearing_mode)
    if not clearing_account:
        frappe.throw("Set Default POS Clearing Account in Company")
    clearing_mop = frappe.get_doc("Mode of Payment", clearing_mode)
    if not clearing_mop.enabled or clearing_mop.type != "General":
        frappe.throw("BCN POS Clearing must be an enabled General Mode of Payment")
    mapped = [row.default_account for row in clearing_mop.accounts if row.company == profile.company]
    if mapped != [clearing_account]:
        frappe.throw("BCN POS Clearing company mapping must match Company Default POS Clearing Account")
    clearing_info = frappe.db.get_value("Account", clearing_account, ["company", "account_currency", "root_type", "account_type", "is_group", "disabled"], as_dict=True)
    if not clearing_info or clearing_info.company != profile.company or clearing_info.account_currency != "USD" or clearing_info.root_type != "Asset" or clearing_info.account_type not in ("Bank", "", None, "Current Asset") or clearing_info.is_group or clearing_info.disabled:
        frappe.throw("Invalid Company Default POS Clearing Account")
    if profile.currency != "USD" or frappe.db.get_value("Company", profile.company, "default_currency") != "USD":
        frappe.throw("Clearing shift requires USD company and profile currency")
    if not frappe.get_meta("POS Opening Entry").get_field("custom_bcn_cash_snapshot") or not frappe.get_meta("POS Closing Entry").get_field("custom_bcn_cash_snapshot"):
        frappe.throw("Install cash snapshot fields on POS Opening and Closing Entry")
    if not frappe.db.exists("Server Script", {"name": "BCN POS Clearing Closing Guard", "disabled": 0}):
        frappe.throw("Install clearing closing guard")
    # This first version accepts two physical cash modes only.
    accounts = {clearing_mode: clearing_account}
    for mode in ("Cash USD", "Cash KHR"):
        mop = frappe.get_doc("Mode of Payment", mode)
        for mapping in mop.accounts:
            if mapping.company == profile.company:
                accounts[mode] = mapping.default_account
    if set(accounts.keys()) != set(("Cash USD", "Cash KHR", clearing_mode)) or len(set(accounts.values())) != 3:
        frappe.throw("Configure all three distinct payment accounts")
    for mode in accounts:
        acc = frappe.db.get_value("Account", accounts[mode], ["company", "account_currency", "root_type", "account_type", "is_group", "disabled"], as_dict=True)
        currency = "USD" if mode == clearing_mode else mode[-3:]
        if not acc or acc.company != profile.company or acc.account_currency != currency or acc.root_type != "Asset" or acc.disabled or acc.is_group:
            frappe.throw("Invalid payment account: " + mode)

# The physical Cash KHR mode is independent of the Company USD ledger.
# Do not guess currency from a mode label without validating its account.
company_currency = frappe.db.get_value("Company", profile.company, "default_currency")
native_khr_account = None
if company_currency == "USD" and profile.currency == "USD" and "Cash KHR" in configured:
    khr_mode = frappe.get_doc("Mode of Payment", "Cash KHR")
    khr_accounts = [row.default_account for row in khr_mode.accounts if row.company == profile.company]
    if khr_mode.enabled and khr_mode.type == "Cash" and len(khr_accounts) == 1:
        khr_account = frappe.db.get_value("Account", khr_accounts[0], ["company", "account_currency", "root_type", "is_group", "disabled"], as_dict=True)
        if khr_account and khr_account.company == profile.company and khr_account.account_currency == "KHR" and khr_account.root_type == "Asset" and not khr_account.is_group and not khr_account.disabled:
            native_khr_account = khr_accounts[0]

if action == "opening_config":
    if company_currency != profile.currency:
        frappe.throw("Opening requires POS Profile currency to match Company currency")
    if company_currency == "USD" and "Cash KHR" in configured and not native_khr_account:
        frappe.throw("Configure Cash KHR with an enabled KHR cash account")
    opening_modes = []
    for mode in configured:
        if mode != clearing_mode and mode not in [row["mode_of_payment"] for row in opening_modes]:
            opening_modes.append({"mode_of_payment": mode, "currency": "KHR" if mode == "Cash KHR" and native_khr_account else profile.currency})
    frappe.response["message"] = {"status": "Ready", "native_cash_version": 2, "payments": opening_modes}

elif action == "open":
    modes = []
    for row in profile.payments:
        if row.mode_of_payment != clearing_mode and row.mode_of_payment not in modes:
            modes.append(row.mode_of_payment)
    if not modes or set(amounts.keys()) != set(modes):
        frappe.throw("Enter opening amounts for all configured payment methods")
    if frappe.db.exists("POS Opening Entry", {"user": user, "status": "Open", "docstatus": 1}):
        frappe.throw("An open shift already exists. Sign in again.")
    if frappe.db.exists("POS Opening Entry", {"pos_profile": profile.name, "status": "Open", "docstatus": 1}):
        frappe.throw("This POS Profile is already open")
    opening = frappe.get_doc({
        "doctype": "POS Opening Entry",
        "company": profile.company,
        "pos_profile": profile.name,
        "user": user,
        "posting_date": frappe.utils.today(),
        "period_start_date": frappe.utils.now_datetime()
    })
    native_open = frappe.utils.cint(frappe.form_dict.get("native_cash_version")) == 2
    if native_open and company_currency != profile.currency:
        frappe.throw("Opening requires POS Profile currency to match Company currency")
    if native_open and company_currency == "USD" and "Cash KHR" in modes and not native_khr_account:
        frappe.throw("Configure Cash KHR with an enabled KHR cash account")
    for mode in modes:
        if not isinstance(amounts.get(mode), (int, float)) or isinstance(amounts.get(mode), bool):
            frappe.throw("Invalid opening amount")
        value = frappe.utils.flt(amounts.get(mode))
        if not (0 <= value <= 1000000000000) or amounts.get(mode) is None:
            frappe.throw("Invalid opening amount")
        if native_open:
            digits = 0 if (mode == "Cash KHR" and native_khr_account) or profile.currency == "KHR" else 2
            if value != frappe.utils.flt(value, digits):
                frappe.throw("Invalid counted currency precision: " + mode)
            if mode == "Cash KHR" and native_khr_account and value:
                if not frappe.get_meta("POS Opening Entry").get_field("custom_bcn_native_cash_snapshot"):
                    frappe.throw("Install custom_bcn_native_cash_snapshot (Long Text) on POS Opening Entry for nonzero KHR opening cash")
                if not frappe.get_meta("POS Closing Entry").get_field("custom_bcn_native_cash_snapshot"):
                    frappe.throw("Install custom_bcn_native_cash_snapshot (Long Text) on POS Closing Entry for nonzero KHR opening cash")
                opening_rate = frappe.utils.flt(frappe.call("erpnext.setup.utils.get_exchange_rate",
                    from_currency="USD", to_currency="KHR", transaction_date=opening.posting_date, args="for_selling"))
                if not opening_rate > 0:
                    frappe.throw("Valid USD/KHR opening exchange rate required")
                base_value = frappe.utils.flt(value / opening_rate, 2)
                opening.custom_bcn_native_cash_snapshot = json.dumps({"version": 1, "account": native_khr_account,
                    "currency": "KHR", "native_opening": value, "base_opening": base_value, "usd_to_khr": opening_rate})
                value = base_value
        opening.append("balance_details", {"mode_of_payment": mode, "opening_amount": value})
    opening.insert()
    opening.submit()
    frappe.response["message"] = {"name": opening.name, "status": opening.status}

elif action in ("summary", "close", "status"):
    opening = frappe.get_doc("POS Opening Entry", frappe.form_dict.get("opening_entry"))
    opening.check_permission("read")
    if opening.user != user or opening.pos_profile != profile.name or opening.company != profile.company:
        frappe.throw("Opening Entry access denied")
    existing = frappe.get_list(
        "POS Closing Entry",
        filters={"pos_opening_entry": opening.name, "docstatus": ["<", 2]},
        fields=["name", "status", "docstatus", "error_message"],
        limit_page_length=2
    )
    if existing:
        frappe.response["message"] = {
            "name": existing[0].name,
            "status": existing[0].status,
            "error_message": existing[0].error_message if existing[0].status == "Failed" else "",
            "opening_status": opening.status
        }
    elif action == "status":
        frappe.response["message"] = {"status": "None", "opening_status": opening.status}
    else:
        if opening.docstatus != 1 or opening.status != "Open":
            frappe.throw("Opening Entry is not open")
        end = frappe.utils.now_datetime()
        data = frappe.call(
            "erpnext.accounts.doctype.pos_closing_entry.pos_closing_entry.get_invoices",
            start=opening.period_start_date,
            end=end,
            pos_profile=profile.name,
            user=user
        )
        closing = frappe.get_doc({
            "doctype": "POS Closing Entry",
            "pos_opening_entry": opening.name,
            "company": opening.company,
            "pos_profile": opening.pos_profile,
            "user": user,
            "period_start_date": opening.period_start_date,
            "period_end_date": end,
            "posting_date": frappe.utils.today(),
            "grand_total": 0,
            "net_total": 0,
            "total_quantity": 0,
            "total_taxes_and_charges": 0
        })
        if opening.get("custom_bcn_cash_snapshot"):
            if not clearing_enabled:
                frappe.throw("Restore the Company clearing account to close this shift")
            opened = json.loads(opening.custom_bcn_cash_snapshot)
            if opened.get("version") != 1 or opened.get("accounts") != accounts:
                frappe.throw("Opening payment mapping changed")
            rate = frappe.utils.flt(opened.get("usd_to_khr"))
            if not (rate > 0):
                frappe.throw("Invalid shift rate")
            balances = {}
            for mode in ("Cash USD", "Cash KHR"):
                amount = frappe.utils.flt(opened["native"][mode])
                balances[mode] = {"opening_amount": amount, "expected_amount": amount}
            refs = []
            tax_totals = {}
            groups = {}
            for row in data.get("invoices"):
                if row.get("doctype") != "POS Invoice":
                    frappe.throw("Unexpected Sales Invoice in clearing shift")
                invoice = frappe.get_doc("POS Invoice", row.get("name"))
                invoice.check_permission("read")
                if invoice.company != profile.company or invoice.is_return or not invoice.get("custom_bcn_tender_details"):
                    frappe.throw("Legacy or return invoice in clearing shift; accountant review required")
                details = json.loads(invoice.custom_bcn_tender_details)
                if details.get("strategy") != "bcn_clearing_v1" or details.get("opening_entry") != opening.name or details.get("accounts") != accounts or frappe.utils.flt(details.get("usd_to_khr")) != rate:
                    frappe.throw("Invalid clearing invoice metadata: " + invoice.name)
                if not frappe.db.exists("Journal Entry", {"name": details.get("journal_entry"), "company": profile.company, "docstatus": 1}):
                    frappe.throw("Missing submitted cash journal: " + invoice.name)
                for unit in ("USD", "KHR"):
                    mode = "Cash " + unit
                    balances[mode]["expected_amount"] = frappe.utils.flt(balances[mode]["expected_amount"] + frappe.utils.flt(details["net"][unit]), 0 if unit == "KHR" else 2)
                if len(invoice.payments) != 1 or invoice.payments[0].mode_of_payment != clearing_mode or invoice.payments[0].account != accounts[clearing_mode] or frappe.utils.flt(invoice.base_paid_amount, 2) != frappe.utils.flt(details.get("base_payable"), 2):
                    frappe.throw("Invalid invoice clearing payment")
                customer = invoice.customer
                conversion = frappe.utils.flt(invoice.conversion_rate)
                if customer not in groups:
                    groups[customer] = {"currency": invoice.currency, "conversion": conversion, "native": 0, "base": 0}
                group = groups[customer]
                if group["currency"] != invoice.currency or group["conversion"] != conversion:
                    frappe.throw("Standard consolidation cannot mix rates for one customer")
                group["native"] = group["native"] + frappe.utils.flt(invoice.paid_amount)
                group["base"] = group["base"] + frappe.utils.flt(invoice.base_paid_amount)
                closing.append("pos_invoices", {"pos_invoice": invoice.name, "posting_date": invoice.posting_date,
                    "grand_total": frappe.utils.flt(invoice.base_grand_total), "customer": customer,
                    "is_return": 0})
                closing.grand_total = closing.grand_total + frappe.utils.flt(invoice.base_grand_total)
                closing.net_total = closing.net_total + frappe.utils.flt(invoice.base_net_total)
                closing.total_quantity = closing.total_quantity + frappe.utils.flt(invoice.total_qty)
                closing.total_taxes_and_charges = closing.total_taxes_and_charges + frappe.utils.flt(invoice.base_total_taxes_and_charges)
                for tax in invoice.taxes:
                    tax_totals[tax.account_head] = frappe.utils.flt(tax_totals.get(tax.account_head)) + frappe.utils.flt(tax.base_tax_amount_after_discount_amount)
                refs.append("POS Invoice:" + invoice.name)
            for customer in groups:
                group = groups[customer]
                if frappe.utils.flt(group["native"] * group["conversion"], 2) != frappe.utils.flt(group["base"], 2):
                    merged_base = frappe.utils.flt(group["native"] * group["conversion"], 2)
                    recorded_base = frappe.utils.flt(group["base"], 2)
                    frappe.throw("Consolidated payment rounding mismatch for " + customer + ". Accountant review required. " + json.dumps({"opening_entry": opening.name, "currency": group["currency"], "conversion_rate": group["conversion"], "payment_mode": clearing_mode, "native_payment_total": group["native"], "recorded_base_total": recorded_base, "consolidated_base_total": merged_base, "difference_base": frappe.utils.flt(merged_base - recorded_base, 2)}))
            for account in tax_totals:
                closing.append("taxes", {"account_head": account, "amount": tax_totals[account]})
        else:
            # Normal shifts store opening/counts and closing reconciliation in
            # company currency. Use historical invoice base amounts, not today's
            # exchange rate, and never sum raw USD and KHR invoice amounts.
            company_currency = frappe.db.get_value("Company", profile.company, "default_currency")
            if company_currency != profile.currency:
                frappe.throw("Closing requires POS Profile currency to match Company currency")
            balances = {}
            for row in opening.balance_details:
                balances[row.mode_of_payment] = {
                    "opening_amount": frappe.utils.flt(row.opening_amount),
                    "expected_amount": frappe.utils.flt(row.opening_amount)
                }
            for row in profile.payments:
                if row.mode_of_payment != clearing_mode and row.mode_of_payment not in balances:
                    balances[row.mode_of_payment] = {"opening_amount": 0, "expected_amount": 0}
            # Base balances are retained for ERPNext. Native cash is summed from
            # the original invoice tender amounts, never derived from rounded USD.
            native_khr = None
            native_cash_note = ""
            if native_khr_account and "Cash KHR" in balances:
                base_opening = frappe.utils.flt(balances["Cash KHR"]["opening_amount"], 2)
                native_snapshot = opening.get("custom_bcn_native_cash_snapshot")
                if native_snapshot:
                    opened_native = json.loads(native_snapshot)
                    native_opening = frappe.utils.flt(opened_native.get("native_opening"))
                    opening_rate = frappe.utils.flt(opened_native.get("usd_to_khr"))
                    if (opened_native.get("version") != 1 or opened_native.get("account") != native_khr_account
                            or opened_native.get("currency") != "KHR" or not opening_rate > 0
                            or native_opening < 0 or native_opening != frappe.utils.flt(native_opening, 0)
                            or frappe.utils.flt(opened_native.get("base_opening"), 2) != base_opening
                            or frappe.utils.flt(native_opening / opening_rate, 2) != base_opening):
                        frappe.throw("Opening native KHR cash snapshot does not match recorded opening balance")
                    native_khr = {"opening_amount": native_opening, "expected_amount": native_opening}
                elif not base_opening:
                    native_khr = {"opening_amount": 0, "expected_amount": 0}
                else:
                    native_cash_note = "Legacy nonzero Cash KHR opening was stored in USD; exact native opening was not recorded. This shift retains USD counting."
            elif opening.get("custom_bcn_native_cash_snapshot"):
                frappe.throw("Opening native KHR cash account mapping changed")
            elif company_currency == "USD" and "Cash KHR" in balances:
                native_cash_note = "Cash KHR is not mapped to an enabled native KHR cash account; USD counting retained."
            refs = []
            tax_totals = {}
            groups = {}
            consolidation_rounding = []
            dimension_fields = ["cost_center", "project"]
            for dimension in frappe.get_all("Accounting Dimension", filters={"disabled": 0}, fields=["fieldname"]):
                if dimension.fieldname not in dimension_fields:
                    dimension_fields.append(dimension.fieldname)
            has_pos_return = False
            mixed_native = {"USD": 0, "KHR": 0}
            mixed_base = {"USD": 0, "KHR": 0}
            profile_journal = {}
            profile_direct_khr = {}
            profile_cross_refs = []
            mixed_refs = []
            for row in data.get("invoices"):
                doctype = row.get("doctype")
                if doctype not in ("POS Invoice", "Sales Invoice"):
                    frappe.throw("Unsupported invoice type")
                invoice = frappe.get_doc(doctype, row.get("name"))
                invoice.check_permission("read")
                if invoice.company != profile.company:
                    frappe.throw("Invoice company differs: " + invoice.name)
                if invoice.currency not in ("USD", "KHR") and invoice.currency != company_currency:
                    frappe.throw("Unsupported invoice currency: " + invoice.name)
                conversion = frappe.utils.flt(invoice.conversion_rate)
                if not conversion > 0:
                    frappe.throw("Invalid invoice conversion rate: " + invoice.name)
                if doctype == "POS Invoice":
                    customer = invoice.customer
                    if customer not in groups:
                        groups[customer] = {"currency": invoice.currency, "rate": conversion, "payments": {},
                            "native_payable": 0, "base_item_total": 0, "safe_cash_only": True, "dimensions": [],
                            "receivable_accounts": [], "invoice_count": 0, "profile_split": False, "sources": []}
                    group = groups[customer]
                    if group["currency"] != invoice.currency or group["rate"] != conversion:
                        frappe.throw("Standard consolidation cannot mix currency or exchange rates for customer " + customer)
                    group["invoice_count"] = group["invoice_count"] + 1
                    group["sources"].append(invoice)
                    if invoice.is_return:
                        has_pos_return = True
                    dim_values = [invoice.get(fieldname) for fieldname in dimension_fields]
                    if dim_values not in group["dimensions"]:
                        group["dimensions"].append(dim_values)
                    if invoice.get("debit_to") not in group["receivable_accounts"]:
                        group["receivable_accounts"].append(invoice.get("debit_to"))
                    payable = frappe.utils.flt(invoice.grand_total)
                    line_base = 0
                    line_native = 0
                    for item in invoice.items:
                        line_base = line_base + frappe.utils.flt(item.base_net_amount, 2)
                        line_native = line_native + frappe.utils.flt(item.net_amount)
                        if frappe.utils.flt(item.base_net_amount, 2) != frappe.utils.flt(frappe.utils.flt(item.net_amount) * conversion, 2):
                            group["safe_cash_only"] = False
                    group["native_payable"] = group["native_payable"] + payable
                    group["base_item_total"] = group["base_item_total"] + line_base
                    nonzero_payments = [p for p in invoice.payments if frappe.utils.flt(p.amount) or frappe.utils.flt(p.base_amount)]
                    if (invoice.is_return or invoice.taxes or not invoice.items or payable <= 0
                            or frappe.utils.flt(invoice.rounded_total or payable) != payable
                            or frappe.utils.flt(invoice.net_total) != payable
                            or frappe.utils.flt(line_native) != payable
                            or frappe.utils.flt(line_base, 2) != frappe.utils.flt(invoice.base_grand_total, 2)
                            or frappe.utils.flt(line_base, 2) != frappe.utils.flt(invoice.base_net_total, 2)
                            or frappe.utils.flt(invoice.get("rounding_adjustment"))
                            or frappe.utils.flt(invoice.get("base_rounding_adjustment"))
                            or frappe.utils.flt(invoice.get("change_amount"))
                            or frappe.utils.flt(invoice.get("base_change_amount"))
                            or frappe.utils.flt(invoice.get("write_off_amount"))
                            or frappe.utils.flt(invoice.get("base_write_off_amount"))
                            or frappe.utils.flt(invoice.get("outstanding_amount"))
                            or frappe.utils.flt(invoice.get("loyalty_amount"))
                            or frappe.utils.flt(invoice.get("discount_amount"))
                            or len(nonzero_payments) != 1
                            or nonzero_payments[0].type != "Cash"
                            or frappe.utils.flt(nonzero_payments[0].amount) != payable):
                        group["safe_cash_only"] = False
                details = json.loads(invoice.get("custom_bcn_tender_details") or "{}")
                if doctype == "POS Invoice" and details.get("profile_split_version") == 2:
                    group["profile_split"] = True
                mixed_sale = details.get("strategy") == "bcn_mixed_currency_v1"
                if mixed_sale:
                    dynamic = details.get("profile_split_version") == 2
                    if (doctype != "POS Invoice" or invoice.is_return or details.get("opening_entry") != opening.name
                            or (not dynamic and (native_khr is None or details.get("accounts", {}).get("Cash KHR") != native_khr_account))
                            or len(invoice.payments) != 1 or invoice.payments[0].mode_of_payment != clearing_mode
                            or invoice.payments[0].account != details.get("accounts", {}).get(clearing_mode)
                            or frappe.utils.flt(invoice.payments[0].base_amount, 2) != frappe.utils.flt(details.get("base_payable"), 2)):
                        frappe.throw("Invalid mixed cash sale: " + invoice.name)
                    journal = frappe.get_doc("Journal Entry", details.get("journal_entry"))
                    if (journal.docstatus != 1 or journal.company != invoice.company
                            or journal.user_remark != "BCN POS Mixed Cash: " + invoice.name + " / " + details["request_id"]):
                        frappe.throw("Missing mixed cash journal: " + invoice.name)
                    sale_rate = frappe.utils.flt(details.get("usd_to_khr"))
                    if not sale_rate > 0:
                        frappe.throw("Invalid mixed sale exchange rate")
                    if dynamic:
                        profile_cross_refs.append(invoice.name)
                        for mode_name in details["split_net"]:
                            info = details["split_modes"][mode_name]
                            unit = info["currency"]
                            value = frappe.utils.flt(details["split_net"][mode_name], 0 if unit == "KHR" else 2)
                            if (mode_name not in balances or unit not in ("USD", "KHR")
                                    or (value < 0 and (details.get("drawer_change_version") != 1 or mode_name != details.get("change_mode") or info["type"] != "Cash"))):
                                frappe.throw("Invalid split settlement mode on " + invoice.name)
                            if mode_name not in profile_journal:
                                profile_journal[mode_name] = {"currency": unit, "account": info["account"], "net": 0}
                            record = profile_journal[mode_name]
                            if record["currency"] != unit or record["account"] != info["account"]:
                                frappe.throw("Split settlement mapping changed within shift")
                            record["net"] = record["net"] + value
                    else:
                        for unit in ("USD", "KHR"):
                            value = frappe.utils.flt(details["net"][unit], 0 if unit == "KHR" else 2)
                            if value < 0:
                                frappe.throw("Negative mixed cash net amount")
                            mixed_native[unit] = mixed_native[unit] + value
                            mixed_base[unit] = mixed_base[unit] + frappe.utils.flt(value if unit == "USD" else value / sale_rate, 2)
                    mixed_refs.append(invoice.name)
                # Standard ERPNext change is separate from payment rows. BCN
                # same-currency checkout already records net payment and zero
                # standard change, so its custom change is not deducted again.
                change = frappe.utils.flt(invoice.change_amount)
                change_index = None
                if change:
                    matching_cash = []
                    matching = []
                    cash = []
                    for payment in invoice.payments:
                        if payment.account == invoice.account_for_change_amount:
                            matching.append(payment.idx)
                            if payment.type == "Cash":
                                matching_cash.append(payment.idx)
                        if payment.type == "Cash":
                            cash.append(payment.idx)
                    candidates = matching_cash or matching or cash
                    if not candidates:
                        frappe.throw("Cannot identify change payment row: " + invoice.name)
                    change_index = candidates[0]
                for payment in invoice.payments:
                    mode = payment.mode_of_payment
                    if mode == clearing_mode and frappe.utils.flt(payment.amount) and not mixed_sale:
                        frappe.throw("Legacy clearing payment needs its original shift workflow")
                    if mode == clearing_mode and not mixed_sale:
                        continue
                    if mode not in balances:
                        balances[mode] = {"opening_amount": 0, "expected_amount": 0}
                    native_amount = frappe.utils.flt(payment.amount)
                    base_amount = frappe.utils.flt(payment.base_amount)
                    if native_amount:
                        account = frappe.db.get_value("Account", payment.account, ["company", "account_currency"], as_dict=True)
                        if not account or account.company != profile.company or account.account_currency not in (invoice.currency, company_currency):
                            frappe.throw("Incompatible payment account: " + invoice.name + " / " + mode)
                        if frappe.utils.flt(native_amount * conversion, 2) != frappe.utils.flt(base_amount, 2):
                            frappe.throw("Payment exchange amount mismatch: " + invoice.name)
                    if payment.idx == change_index:
                        native_amount = native_amount - change
                        base_amount = base_amount - frappe.utils.flt(invoice.base_change_amount)
                    if native_khr is not None and mode == "Cash KHR" and (native_amount or base_amount):
                        if (invoice.currency != "KHR" or payment.account != native_khr_account
                                or payment.type != "Cash" or native_amount != frappe.utils.flt(native_amount, 0)):
                            frappe.throw("Cash KHR native amount/account differs: " + invoice.name)
                        native_khr["expected_amount"] = native_khr["expected_amount"] + native_amount
                    if mode != clearing_mode and mode != "Cash KHR" and native_amount and invoice.currency == "KHR" and account.account_currency == "KHR":
                        if not balances[mode]["opening_amount"]:
                            profile_direct_khr[mode] = profile_direct_khr.get(mode, 0) + native_amount
                    balances[mode]["expected_amount"] = balances[mode]["expected_amount"] + base_amount
                    if doctype == "POS Invoice":
                        key = mode + "|" + (payment.account or "")
                        if key not in group["payments"]:
                            group["payments"][key] = {"native": 0, "base": 0}
                        amounts_by_account = group["payments"][key]
                        amounts_by_account["native"] = amounts_by_account["native"] + frappe.utils.flt(payment.amount)
                        amounts_by_account["base"] = amounts_by_account["base"] + frappe.utils.flt(payment.base_amount)
                field = "pos_invoice" if doctype == "POS Invoice" else "sales_invoice"
                table = "pos_invoices" if doctype == "POS Invoice" else "sales_invoices"
                closing.append(table, {
                    field: invoice.name,
                    "posting_date": invoice.posting_date,
                    "grand_total": frappe.utils.flt(invoice.base_grand_total),
                    "customer": invoice.customer,
                    "is_return": invoice.is_return,
                    "return_against": invoice.return_against
                })
                closing.grand_total = closing.grand_total + frappe.utils.flt(invoice.base_grand_total)
                closing.net_total = closing.net_total + frappe.utils.flt(invoice.base_net_total)
                closing.total_quantity = closing.total_quantity + frappe.utils.flt(invoice.total_qty)
                closing.total_taxes_and_charges = closing.total_taxes_and_charges + frappe.utils.flt(invoice.base_total_taxes_and_charges)
                for tax in invoice.taxes:
                    tax_totals[tax.account_head] = frappe.utils.flt(tax_totals.get(tax.account_head)) + frappe.utils.flt(tax.base_tax_amount_after_discount_amount)
                refs.append(doctype + ":" + invoice.name)
            for customer in sorted(groups.keys()):
                group = groups[customer]
                active_keys = sorted([key for key in group["payments"] if group["payments"][key]["native"] or group["payments"][key]["base"]])
                # Row-rounded sources preserve all recorded payment bases.
                # The independent Sales Invoice hook applies only the
                # verified difference between item revenue and payable.
                row_group = False
                for src in group["sources"]:
                    if src.currency == "KHR" and frappe.utils.flt(src.base_net_total, 2) != frappe.utils.flt(src.grand_total * src.conversion_rate, 2):
                        row_group = True
                if row_group:
                    src = group["sources"][0]
                    candidate = [{"mode": p.mode_of_payment, "account": p.account, "type": p.type,
                        "native": frappe.utils.flt(p.amount), "base": frappe.utils.flt(p.base_amount, 2)}
                        for p in src.payments if p.amount or p.base_amount]
                    diagnostic = {}
                    row_plan = profile_khr_row_plan(src, group["sources"][1:], candidate, 1 / group["rate"], opening.name,
                        profile_khr_row_supported, profile_khr_row_ready, diagnostic)
                    if row_plan:
                        row_plan["opening_entry"] = opening.name
                        row_plan["customer"] = customer
                        row_plan["strategy"] = "bcn_khr_row_settlement_v1"
                        consolidation_rounding.append(row_plan)
                        continue
                    if not (len(active_keys) == 1 and active_keys[0].startswith("Cash KHR|")):
                        frappe.throw("KHR row-rounded shift cannot consolidate for " + customer + ": " + diagnostic.get("reason", "Unsupported group"))
                # Only a proven Cash KHR + clearing group can use the v2.1
                # cash-base adjustment. Clearing and all native counts stay unchanged.
                if group["currency"] == "KHR" and len(active_keys) == 2:
                    mode_names = []
                    needs_mixed_rounding = False
                    standard_paid = 0
                    for key in active_keys:
                        mode_names.append(key.split("|", 1)[0])
                        values = group["payments"][key]
                        standard_base = frappe.utils.flt(values["native"] * group["rate"], 2)
                        standard_paid = standard_paid + standard_base
                        if standard_base != frappe.utils.flt(values["base"], 2):
                            needs_mixed_rounding = True
                    target_base = frappe.utils.flt(group["native_payable"] * group["rate"], 2)
                    if (sorted(mode_names) == ["BCN POS Clearing", "Cash KHR"]
                            and (needs_mixed_rounding or target_base != frappe.utils.flt(standard_paid, 2)
                                or target_base != frappe.utils.flt(group["base_item_total"], 2))):
                        selected = None
                        prior_sources = []
                        candidate = []
                        for src in group["sources"]:
                            active = [p for p in src.payments if p.amount or p.base_amount]
                            if selected is None and len(active) == 1 and active[0].mode_of_payment == "Cash KHR":
                                selected = src
                                p = active[0]
                                candidate = [{"mode": p.mode_of_payment, "account": p.account, "type": p.type,
                                    "native": frappe.utils.flt(p.amount), "base": frappe.utils.flt(p.base_amount, 2)}]
                            else:
                                prior_sources.append(src)
                        diagnostic = {}
                        plan = None
                        if selected:
                            plan = profile_khr_mixed_rounding_plan(selected, prior_sources, candidate, 1 / group["rate"],
                                opening.name, profile_khr_invoice_supported, diagnostic)
                        if not plan:
                            frappe.throw("KHR mixed consolidation rounding unavailable for " + customer + ": " + diagnostic.get("reason", "unsupported source group"))
                        # Reconciliation follows the final consolidated Cash KHR
                        # base row; no synthetic native cash and no clearing movement.
                        balances["Cash KHR"]["expected_amount"] = balances["Cash KHR"]["expected_amount"] + plan["difference_base"]
                        plan["customer"] = customer
                        plan["opening_entry"] = opening.name
                        plan["currency"] = "KHR"
                        plan["strategy"] = "bcn_mixed_khr_rounding_v2_2"
                        consolidation_rounding.append(plan)
                        continue
                if group["currency"] == "KHR" and group["profile_split"]:
                    merged_total = frappe.utils.flt(sum([frappe.utils.flt(group["payments"][key]["native"] * group["rate"], 2) for key in active_keys]), 2)
                    # A profile-v2 marker on a prior sale does not make a
                    # fully native single-cash group a mixed settlement.
                    # Route this narrow case through the existing cash-only
                    # rounding verification immediately below.
                    native_cash_group = (group["safe_cash_only"] and len(active_keys) == 1
                        and active_keys[0].startswith("Cash KHR|"))
                    if ((merged_total != frappe.utils.flt(group["base_item_total"], 2) and not native_cash_group)
                            or merged_total != frappe.utils.flt(group["native_payable"] * group["rate"], 2)
                            or len(group["dimensions"]) != 1 or len(group["receivable_accounts"]) != 1):
                        frappe.throw("KHR profile split consolidation does not balance for " + customer)
                for key in active_keys:
                    values = group["payments"][key]
                    merged_base = frappe.utils.flt(values["native"] * group["rate"], 2)
                    recorded_base = frappe.utils.flt(values["base"], 2)
                    difference = frappe.utils.flt(merged_base - recorded_base, 2)
                    base_items = frappe.utils.flt(group["base_item_total"], 2)
                    item_difference = frappe.utils.flt(merged_base - base_items, 2)
                    if difference or (group["currency"] == "KHR" and group["safe_cash_only"] and item_difference):
                        # Cash and item rounding are separate. A base-only item
                        # adjustment requires the independently validating
                        # Sales Invoice Before Submit script to be installed.
                        parts = key.split("|", 1)
                        mode = parts[0]
                        account_name = parts[1]
                        account = frappe.db.get_value("Account", account_name, ["company", "account_currency", "root_type", "is_group", "disabled"], as_dict=True)
                        payment_mode = frappe.get_doc("Mode of Payment", mode)
                        mapped = [entry.default_account for entry in payment_mode.accounts if entry.company == profile.company]
                        native_payable = frappe.utils.flt(group["native_payable"])
                        verified = (company_currency == "USD" and group["currency"] == "KHR"
                            and abs(difference) <= 0.01 and group["safe_cash_only"]
                            and not has_pos_return and len(group["dimensions"]) == 1
                            and len(group["receivable_accounts"]) == 1
                            and bool(group["receivable_accounts"][0])
                            and len(active_keys) == 1 and mode == "Cash KHR"
                            and account and account.company == profile.company
                            and account.account_currency == "KHR" and account.root_type == "Asset"
                            and not account.is_group and not account.disabled
                            and payment_mode.enabled and payment_mode.type == "Cash"
                            and mapped == [account_name]
                            and native_payable == frappe.utils.flt(values["native"])
                            and abs(item_difference) <= 0.02)
                        if verified and item_difference:
                            hook = frappe.db.get_value("Server Script", "BCN KHR Consolidated Rounding", ["script_type", "reference_doctype", "doctype_event", "disabled", "script"], as_dict=True)
                            if (not hook or hook.disabled or hook.script_type != "DocType Event"
                                    or hook.reference_doctype != "Sales Invoice" or hook.doctype_event != "Before Submit"
                                    or "BCN KHR consolidated rounding v1" not in (hook.script or "")):
                                frappe.throw("Install and enable Server Script BCN KHR Consolidated Rounding (Sales Invoice / Before Submit) before closing this shift.")
                            if profile.get("disable_rounded_total"):
                                frappe.throw("BCN KHR rounding requires Rounded Total enabled on POS Profile")
                            config = frappe.db.get_value("Company", profile.company, ["round_off_account", "round_off_cost_center"], as_dict=True)
                            round_account = frappe.db.get_value("Account", config.round_off_account, ["company", "account_currency", "root_type", "is_group", "disabled"], as_dict=True) if config and config.round_off_account else None
                            center = frappe.db.get_value("Cost Center", config.round_off_cost_center, ["company", "is_group"], as_dict=True) if config and config.round_off_cost_center else None
                            if (not round_account or round_account.company != profile.company or round_account.account_currency != "USD"
                                    or round_account.root_type not in ("Income", "Expense") or round_account.is_group or round_account.disabled
                                    or not center or center.company != profile.company or center.is_group):
                                frappe.throw("Configure Company USD Round Off Account and Round Off Cost Center before closing this shift")
                        detail = {"opening_entry": opening.name, "currency": group["currency"],
                            "conversion_rate": group["rate"], "payment_account": key,
                            "native_payment_total": values["native"], "recorded_base_total": recorded_base,
                            "consolidated_base_total": merged_base, "difference_base": difference,
                            "consolidated_base_item_total": base_items, "base_rounding_adjustment": item_difference, "native_payable": native_payable,
                            "safe_cash_only": group["safe_cash_only"], "dimension_groups": len(group["dimensions"]),
                            "contains_return": has_pos_return}
                        if not verified:
                            frappe.throw("Consolidated payment rounding mismatch for " + customer + ". Accountant review required. " + json.dumps(detail))
                        # Expected amounts are USD equivalents, not the native KHR
                        # count. Align the USD cash reconciliation with the standard
                        # consolidated posting; do not edit source invoices.
                        balances[mode]["expected_amount"] = balances[mode]["expected_amount"] + difference
                        detail["customer"] = customer
                        consolidation_rounding.append(detail)
            for account in tax_totals:
                closing.append("taxes", {"account_head": account, "amount": tax_totals[account]})
            for mode in balances:
                balances[mode]["expected_amount"] = frappe.utils.flt(balances[mode]["expected_amount"], 2)
            closing.grand_total = frappe.utils.flt(closing.grand_total, 2)
            closing.net_total = frappe.utils.flt(closing.net_total, 2)
            closing.total_taxes_and_charges = frappe.utils.flt(closing.total_taxes_and_charges, 2)
        if opening.get("custom_bcn_cash_snapshot"):
            mixed_native = {"USD": 0, "KHR": 0}
            mixed_base = {"USD": 0, "KHR": 0}
            mixed_refs = []
            profile_journal = {}
            profile_direct_khr = {}
            profile_cross_refs = []
            consolidation_rounding = []
            native_khr = None
            native_cash_note = ""
        rows = []
        for mode in sorted(balances.keys()):
            if mode == clearing_mode and mixed_refs:
                continue
            row = balances[mode]
            physical = dict(native_khr if mode == "Cash KHR" and native_khr is not None else row)
            if mixed_refs and mode in ("Cash USD", "Cash KHR"):
                physical["expected_amount"] = frappe.utils.flt(physical["expected_amount"] + mixed_native[mode[-3:]], 0 if mode == "Cash KHR" else 2)
            display_currency = "KHR" if mode == "Cash KHR" and native_khr is not None else (mode[-3:] if opening.get("custom_bcn_cash_snapshot") else profile.currency)
            entry = profile_journal.get(mode)
            if mode in profile_direct_khr or (entry and entry["currency"] == "KHR" and mode != "Cash KHR"):
                if row["opening_amount"]:
                    frappe.throw("Additional KHR settlement modes require zero opening")
                display_currency = "KHR"
                physical = {"opening_amount": 0, "expected_amount": profile_direct_khr.get(mode, 0)}
            if entry:
                if entry["currency"] != display_currency:
                    frappe.throw("Profile split currency differs from closing currency")
                physical["expected_amount"] = frappe.utils.flt(physical["expected_amount"] + entry["net"], 0 if display_currency == "KHR" else 2)
            rows.append({
                "mode_of_payment": mode,
                "opening_amount": physical["opening_amount"],
                "expected_amount": physical["expected_amount"],
                "currency": display_currency,
                "base_opening_amount": row["opening_amount"] if not opening.get("custom_bcn_cash_snapshot") else None,
                "base_expected_amount": row["expected_amount"] if not opening.get("custom_bcn_cash_snapshot") else None
            })
        mixed_snapshot = {"invoice_refs": sorted(mixed_refs), "native": mixed_native, "base": mixed_base,
            "clearing_base": balances[clearing_mode]["expected_amount"] if mixed_refs else 0,
            "profile_journal": profile_journal, "profile_cross_refs": sorted(profile_cross_refs),
            "profile_direct_khr": profile_direct_khr}
        snapshot = json.dumps({"invoices": sorted(refs), "payments": rows, "grand_total": closing.grand_total, "consolidation_rounding": consolidation_rounding, "mixed_cash": mixed_snapshot})
        if action == "summary":
            closing.check_permission("create")
            frappe.response["message"] = {
                "status": "Ready",
                "opening_entry": opening.name,
                "currency": profile.currency,
                "native_cash": bool(opening.get("custom_bcn_cash_snapshot")) or native_khr is not None or bool(profile_direct_khr) or bool(profile_journal),
                "native_cash_note": (native_cash_note + " Mixed cash journals included in physical USD/KHR counts; clearing is reconciled automatically.").strip() if mixed_refs else native_cash_note,
                "invoice_count": len(refs),
                "grand_total": closing.grand_total,
                "payments": rows,
                "consolidation_rounding": consolidation_rounding,
                "snapshot": snapshot
            }
        else:
            if frappe.form_dict.get("snapshot") != snapshot:
                frappe.throw("Shift totals changed. Reload closing summary and recount.")
            if set(amounts.keys()) != set([row["mode_of_payment"] for row in rows]):
                frappe.throw("Enter closing amounts for every payment method")
            for row in rows:
                mode = row["mode_of_payment"]
                if not isinstance(amounts.get(mode), (int, float)) or isinstance(amounts.get(mode), bool):
                    frappe.throw("Invalid closing amount")
                value = frappe.utils.flt(amounts.get(mode))
                if not (0 <= value <= 1000000000000) or amounts.get(mode) is None:
                    frappe.throw("Invalid closing amount")
                opening_amount = row["opening_amount"]
                expected_amount = row["expected_amount"]
                digits = 0 if row["currency"] == "KHR" else 2
                if value != frappe.utils.flt(value, digits):
                    frappe.throw("Invalid counted currency precision: " + mode)
                if frappe.utils.flt(value - expected_amount, digits) != 0:
                    frappe.throw("Closing amount must match expected amount for " + mode)
                if opening.get("custom_bcn_cash_snapshot"):
                    digits = 0 if mode == "Cash KHR" else 2
                    if value != frappe.utils.flt(value, digits):
                        frappe.throw("Invalid counted currency precision")
                    divisor = rate if mode == "Cash KHR" else 1
                    opening_amount = frappe.utils.flt(opening_amount / divisor, 2)
                    expected_amount = frappe.utils.flt(expected_amount / divisor, 2)
                    value = frappe.utils.flt(value / divisor, 2)
                elif (mode == "Cash KHR" and native_khr is not None) or (mixed_refs and mode == "Cash USD") or mode in profile_journal or mode in profile_direct_khr:
                    # Actual native cash must match exactly. Its historical base
                    # value already includes any verified consolidation rounding.
                    opening_amount = row["base_opening_amount"]
                    expected_amount = row["base_expected_amount"]
                    value = expected_amount
                closing.append("payment_reconciliation", {
                    "mode_of_payment": mode,
                    "opening_amount": opening_amount,
                    "expected_amount": expected_amount,
                    "closing_amount": value,
                    "difference": frappe.utils.flt(value - expected_amount, 2)
                })
            if mixed_refs:
                clearing_base = mixed_snapshot["clearing_base"]
                closing.append("payment_reconciliation", {"mode_of_payment": clearing_mode, "opening_amount": 0,
                    "expected_amount": clearing_base, "closing_amount": clearing_base, "difference": 0})
            if mixed_refs or profile_direct_khr:
                closing.custom_bcn_cash_snapshot = json.dumps({"version": 2, "opening_entry": opening.name,
                    "invoice_refs": sorted(refs), "mixed_cash": mixed_snapshot, "rows": rows, "counted_native": amounts})
            if opening.get("custom_bcn_cash_snapshot"):
                closing.custom_bcn_cash_snapshot = json.dumps({"version": 1, "opening_entry": opening.name,
                    "usd_to_khr": rate, "accounts": accounts, "rows": rows, "counted_native": amounts,
                    "invoice_refs": sorted(refs)})
            elif native_khr is not None and frappe.get_meta("POS Closing Entry").get_field("custom_bcn_native_cash_snapshot"):
                closing.custom_bcn_native_cash_snapshot = json.dumps({"version": 1, "opening_entry": opening.name,
                    "account": native_khr_account, "currency": "KHR", "native_opening": native_khr["opening_amount"],
                    "native_expected": native_khr["expected_amount"] + mixed_native["KHR"] + profile_journal.get("Cash KHR", {}).get("net", 0), "native_counted": amounts["Cash KHR"],
                    "base_opening": balances["Cash KHR"]["opening_amount"], "base_expected": balances["Cash KHR"]["expected_amount"]})
            closing.insert()
            closing.submit()
            frappe.response["message"] = {
                "name": closing.name,
                "status": closing.status,
                "error_message": closing.get("error_message") if closing.status == "Failed" else "",
                "opening_status": frappe.db.get_value("POS Opening Entry", opening.name, "status")
            }
else:
    frappe.throw("Invalid shift action")


