# BCN KHR consolidated rounding v1
# Server Script name: BCN KHR Consolidated Rounding
# Script Type: DocType Event / Reference DocType: Sales Invoice / Event: Before Submit
# Enabled. Install before deploying the updated bcn_pos_shift API.
# Only fixes proven base-only rounding on fully paid, untaxed, native KHR cash POS merges.
# ERPNext standard make_precision_loss_gl_entry posts base_net_total - converted net_total
# to Company Round Off Account. Preserve native amounts and the original item base totals.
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


# Row-rounded KHR consolidations must be proven again on the actual merged
# source rows before changing the company-currency rounded payable.
row_settled = False
if (doc.is_pos and doc.get("is_consolidated") and doc.currency == "KHR" and not doc.is_return and doc.pos_profile):
    references = {}
    invalid_link = False
    for item in doc.items:
        ref = item.get("pos_invoice")
        row = item.get("pos_invoice_item")
        if ref:
            if ref not in references:
                references[ref] = {}
            if not row or row in references[ref]:
                invalid_link = True
            else:
                references[ref][row] = item
    sources = []
    row_group = False
    for ref in references:
        source = frappe.get_doc("POS Invoice", ref)
        sources.append(source)
        if (source.get("custom_bcn_tender_details") and source.currency == "KHR"
                and frappe.utils.flt(source.base_net_total, 2) != frappe.utils.flt(source.grand_total * source.conversion_rate, 2)):
            row_group = True
    if row_group:
        if invalid_link or not frappe.utils.flt(doc.conversion_rate) > 0:
            frappe.throw("BCN KHR row settlement: invalid source link or conversion")
        payments = [p for p in doc.payments if p.amount or p.base_amount]
        native_cash_only = len(payments) == 1 and payments[0].mode_of_payment == "Cash KHR"
        selected = sources[0]
        detail = json.loads(selected.get("custom_bcn_tender_details") or "{}")
        candidate = [{"mode": p.mode_of_payment, "account": p.account, "type": p.type,
            "native": frappe.utils.flt(p.amount), "base": frappe.utils.flt(p.base_amount, 2)}
            for p in selected.payments if p.amount or p.base_amount]
        diagnostic = {}
        plan = profile_khr_row_plan(selected, sources[1:], candidate, 1 / frappe.utils.flt(doc.conversion_rate),
            detail.get("opening_entry"), profile_khr_row_supported, profile_khr_row_ready, diagnostic)
        if not plan and not native_cash_only:
            frappe.throw("BCN KHR row settlement: " + diagnostic.get("reason", "unsupported consolidation"))
        if plan:
            conversion = frappe.utils.flt(doc.conversion_rate)
            native = frappe.utils.flt(doc.grand_total)
            target = plan["base_payable"]
            item_base = plan["base_item_total"]
            precision_ok = True
            for field in ("base_grand_total", "base_rounded_total", "base_rounding_adjustment", "base_paid_amount"):
                if doc.precision(field) != 2:
                    precision_ok = False
            if (doc.company != selected.company or doc.customer != selected.customer or doc.pos_profile != selected.pos_profile
                    or doc.debit_to != selected.debit_to or conversion != frappe.utils.flt(selected.conversion_rate)
                    or doc.taxes or doc.get("disable_rounded_total") or doc.get("is_internal_customer") or doc.get("is_internal_invoice")
                    or not precision_ok or frappe.utils.flt(native * conversion, doc.precision("net_total")) != target
                    or native != plan["native_total"] or frappe.utils.flt(doc.net_total) != native
                    or frappe.utils.flt(doc.rounded_total or native) != native or frappe.utils.flt(doc.paid_amount) != native
                    or frappe.utils.flt(doc.base_net_total, 2) != item_base or frappe.utils.flt(doc.base_grand_total, 2) != item_base
                    or frappe.utils.flt(doc.base_paid_amount, 2) != target):
                frappe.throw("BCN KHR row settlement: consolidated totals or scope differ")
            for field in ("discount_amount", "loyalty_amount", "rounding_adjustment", "base_rounding_adjustment",
                    "change_amount", "base_change_amount", "write_off_amount", "base_write_off_amount", "total_advance"):
                if frappe.utils.flt(doc.get(field)):
                    frappe.throw("BCN KHR row settlement: unsupported adjustment " + field)
            merged_count = 0
            for source in sources:
                if len(source.items) != len(references[source.name]):
                    frappe.throw("BCN KHR row settlement: source item count differs")
                for original in source.items:
                    merged = references[source.name].get(original.name)
                    if (not merged or original.item_code != merged.item_code or original.uom != merged.uom
                            or original.warehouse != merged.warehouse or frappe.utils.flt(original.qty) != frappe.utils.flt(merged.qty)
                            or frappe.utils.flt(original.stock_qty) != frappe.utils.flt(merged.stock_qty)
                            or frappe.utils.flt(original.conversion_factor) != frappe.utils.flt(merged.conversion_factor)
                            or frappe.utils.cint(original.get("is_free_item")) != frappe.utils.cint(merged.get("is_free_item"))
                            or frappe.utils.flt(original.net_amount) != frappe.utils.flt(merged.net_amount)
                            or frappe.utils.flt(original.base_net_amount, 2) != frappe.utils.flt(merged.base_net_amount, 2)):
                        frappe.throw("BCN KHR row settlement: merged item differs from source")
                    merged_count = merged_count + 1
            if merged_count != len(doc.items):
                frappe.throw("BCN KHR row settlement: unlinked merged item")
            for dimension in ["cost_center", "project"] + [d.fieldname for d in frappe.get_all("Accounting Dimension", filters={"disabled": 0}, fields=["fieldname"])]:
                if doc.get(dimension) != selected.get(dimension):
                    frappe.throw("BCN KHR row settlement: consolidated dimension differs")
            seen = []
            for p in payments:
                key = p.mode_of_payment + "|" + p.account
                expected = plan["payments"].get(key)
                if (not expected or key in seen or p.type != expected["type"]
                        or frappe.utils.flt(p.amount) != expected["native"] or frappe.utils.flt(p.base_amount, 2) != expected["base"]):
                    frappe.throw("BCN KHR row settlement: merged payment differs")
                seen.append(key)
            if set(seen) != set(plan["payments"].keys()):
                frappe.throw("BCN KHR row settlement: missing merged payment")
            doc.base_rounded_total = target
            doc.base_rounding_adjustment = plan["base_rounding_adjustment"]
            doc.outstanding_amount = 0
            doc.write_off_outstanding_amount_automatically = 0
            doc.remarks = (doc.remarks or "") + "\nBCN KHR row settlement v1: " + json.dumps(plan)
            row_settled = True


if (not row_settled and doc.is_pos and doc.get("is_consolidated") and doc.currency == "KHR"
        and not doc.is_return and doc.pos_profile and not doc.taxes
        and not doc.get("discount_amount") and not doc.get("loyalty_amount")):
    company = frappe.get_doc("Company", doc.company)
    conversion = frappe.utils.flt(doc.conversion_rate)
    native_total = frappe.utils.flt(doc.grand_total)
    base_net = frappe.utils.flt(doc.base_net_total, 2)
    converted_total = frappe.utils.flt(native_total * conversion, 2)
    adjustment = frappe.utils.flt(converted_total - base_net, 2)
    if adjustment and company.default_currency == "USD":
        payments = [p for p in doc.payments if frappe.utils.flt(p.amount) or frappe.utils.flt(p.base_amount)]
        if (len(payments) == 1 and payments[0].mode_of_payment == "Cash KHR"
                and payments[0].type == "Cash" and frappe.utils.flt(payments[0].amount) == native_total):
            if (abs(adjustment) > 0.02 or not (native_total > 0 and conversion > 0)
                    or doc.get("disable_rounded_total") or not doc.items
                    or doc.get("is_internal_customer") or doc.get("is_internal_invoice")
                    or frappe.utils.flt(doc.net_total) != native_total
                    or frappe.utils.flt(doc.base_grand_total, 2) != base_net
                    or frappe.utils.flt(doc.rounded_total or native_total) != native_total
                    or frappe.utils.flt(doc.rounding_adjustment)
                    or frappe.utils.flt(doc.base_rounding_adjustment)
                    or frappe.utils.flt(doc.get("change_amount"))
                    or frappe.utils.flt(doc.get("base_change_amount"))
                    or frappe.utils.flt(doc.get("write_off_amount"))
                    or frappe.utils.flt(doc.get("base_write_off_amount"))
                    or frappe.utils.flt(doc.get("total_advance"))
                    or frappe.utils.flt(doc.paid_amount) != native_total
                    or frappe.utils.flt(doc.base_paid_amount, 2) != converted_total
                    or frappe.utils.flt(payments[0].base_amount, 2) != converted_total):
                frappe.throw("BCN KHR rounding: consolidated invoice is not eligible for a base-only adjustment")
            # Standard ERPNext precision-loss GL uses precision(net_total), not a hardcoded 2.
            if (doc.precision("base_grand_total") != 2 or doc.precision("base_rounded_total") != 2
                    or doc.precision("base_rounding_adjustment") != 2
                    or doc.precision("base_paid_amount") != 2
                    or frappe.utils.flt(native_total * conversion, doc.precision("net_total")) != converted_total):
                frappe.throw("BCN KHR rounding: ERPNext currency precision differs from the verified adjustment")
            cash = frappe.get_doc("Account", payments[0].account)
            receivable = frappe.get_doc("Account", doc.debit_to)
            mode = frappe.get_doc("Mode of Payment", "Cash KHR")
            mapped = []
            for mapping in mode.accounts:
                if mapping.company == doc.company:
                    mapped.append(mapping.default_account)
            round_off = frappe.get_doc("Account", company.round_off_account) if company.round_off_account else None
            cost_center = frappe.get_doc("Cost Center", company.round_off_cost_center) if company.round_off_cost_center else None
            if (cash.company != doc.company or cash.account_currency != "KHR" or cash.root_type != "Asset"
                    or cash.is_group or cash.disabled or not mode.enabled or mode.type != "Cash"
                    or mapped != [cash.name] or receivable.company != doc.company
                    or receivable.account_currency not in ("USD", "KHR")
                    or doc.party_account_currency != receivable.account_currency
                    or receivable.is_group or receivable.disabled or receivable.account_type != "Receivable"
                    or not round_off or round_off.company != doc.company or round_off.account_currency != "USD"
                    or round_off.root_type not in ("Income", "Expense") or round_off.is_group or round_off.disabled
                    or not cost_center or cost_center.company != doc.company or cost_center.is_group):
                frappe.throw("BCN KHR rounding: configure valid cash, receivable, USD Round Off Account and Round Off Cost Center")
            # Prove that every merged row is an unmodified rounded source row.
            source_rows = {}
            line_base = 0
            line_native = 0
            for item in doc.items:
                ref = item.get("pos_invoice")
                row_ref = item.get("pos_invoice_item")
                if not ref or not row_ref:
                    frappe.throw("BCN KHR rounding: missing source POS Invoice row link")
                if ref not in source_rows:
                    source_rows[ref] = {}
                if row_ref in source_rows[ref]:
                    frappe.throw("BCN KHR rounding: duplicate source POS Invoice row")
                source_rows[ref][row_ref] = item
                net = frappe.utils.flt(item.net_amount)
                base = frappe.utils.flt(item.base_net_amount, 2)
                if base != frappe.utils.flt(net * conversion, 2):
                    frappe.throw("BCN KHR rounding: item base amount is not a verified line conversion")
                line_base = line_base + base
                line_native = line_native + net
            recorded_cash = 0
            recorded_native = 0
            for ref in source_rows:
                source = frappe.get_doc("POS Invoice", ref)
                source_total = frappe.utils.flt(source.grand_total)
                source_payments = [p for p in source.payments if frappe.utils.flt(p.amount) or frappe.utils.flt(p.base_amount)]
                # Keep each eligibility check, but expose the exact differing
                # fields to make a failed background job actionable.
                checks = [
                    ("docstatus", source.docstatus, 1),
                    ("consolidated_invoice", source.get("consolidated_invoice") or "", ""),
                    ("company", source.company, doc.company),
                    ("customer", source.customer, doc.customer),
                    ("pos_profile", source.pos_profile, doc.pos_profile),
                    ("currency", source.currency, "KHR"),
                    ("debit_to", source.debit_to, doc.debit_to),
                    ("conversion_rate", frappe.utils.flt(source.conversion_rate), conversion),
                    ("is_return", frappe.utils.cint(source.is_return), 0),
                    ("tax_count", len(source.taxes), 0),
                    ("discount_amount", frappe.utils.flt(source.discount_amount), 0),
                    ("loyalty_amount", frappe.utils.flt(source.loyalty_amount), 0),
                    ("outstanding_amount", frappe.utils.flt(source.outstanding_amount), 0),
                    ("change_amount", frappe.utils.flt(source.change_amount), 0),
                    ("base_change_amount", frappe.utils.flt(source.base_change_amount), 0),
                    ("rounding_adjustment", frappe.utils.flt(source.rounding_adjustment), 0),
                    ("base_rounding_adjustment", frappe.utils.flt(source.base_rounding_adjustment), 0),
                    ("write_off_amount", frappe.utils.flt(source.write_off_amount), 0),
                    ("base_write_off_amount", frappe.utils.flt(source.base_write_off_amount), 0),
                    ("positive_payable", source_total > 0, True),
                    ("rounded_total", frappe.utils.flt(source.rounded_total or source_total), source_total),
                    ("nonzero_payment_count", len(source_payments), 1),
                    ("source_item_count", len(source.items), len(source_rows[ref])),
                ]
                if len(source_payments) == 1:
                    payment = source_payments[0]
                    checks.extend([
                        ("payment.type", payment.type, "Cash"),
                        ("payment.mode_of_payment", payment.mode_of_payment, "Cash KHR"),
                        ("payment.account", payment.account, cash.name),
                        ("payment.amount", frappe.utils.flt(payment.amount), source_total),
                        ("payment.base_amount", frappe.utils.flt(payment.base_amount, 2), frappe.utils.flt(source_total * conversion, 2)),
                    ])
                mismatches = []
                for check in checks:
                    if check[1] != check[2]:
                        mismatches.append({"field": check[0], "actual": check[1], "expected": check[2]})
                if mismatches:
                    missing_rows = []
                    for original in source.items:
                        if original.name not in source_rows[ref]:
                            missing_rows.append({"row": original.name, "item_code": original.item_code,
                                "qty": original.qty, "is_free_item": original.get("is_free_item"),
                                "amount": original.amount, "net_amount": original.net_amount,
                                "base_net_amount": original.base_net_amount, "warehouse": original.warehouse})
                    frappe.throw("BCN KHR rounding: source POS Invoice is not an eligible full cash payment: " + ref
                        + " | " + json.dumps({"mismatches": mismatches, "missing_source_rows": missing_rows, "source_native_payable": source_total,
                            "source_base_grand_total": frappe.utils.flt(source.base_grand_total, 2),
                            "source_base_paid_amount": frappe.utils.flt(source.base_paid_amount, 2),
                            "merged_sales_invoice": doc.name}))
                for original in source.items:
                    merged = source_rows[ref].get(original.name)
                    if (not merged or original.item_code != merged.item_code
                            or frappe.utils.flt(original.qty) != frappe.utils.flt(merged.qty)
                            or frappe.utils.flt(original.net_amount) != frappe.utils.flt(merged.net_amount)
                            or frappe.utils.flt(original.base_net_amount, 2) != frappe.utils.flt(merged.base_net_amount, 2)
                            or (original.get("is_free_item") and (not merged.get("is_free_item")
                                or original.uom != merged.uom
                                or frappe.utils.flt(original.conversion_factor) != frappe.utils.flt(merged.conversion_factor)
                                or frappe.utils.flt(original.stock_qty) != frappe.utils.flt(merged.stock_qty)
                                or original.warehouse != merged.warehouse))):
                        frappe.throw("BCN KHR rounding: merged row differs from submitted POS Invoice: " + ref)
                recorded_cash = recorded_cash + frappe.utils.flt(source_payments[0].base_amount, 2)
                recorded_native = recorded_native + source_total
            if (frappe.utils.flt(line_base, 2) != base_net or frappe.utils.flt(line_native) != native_total
                    or frappe.utils.flt(recorded_native) != native_total
                    or abs(frappe.utils.flt(converted_total - recorded_cash, 2)) > 0.01):
                frappe.throw("BCN KHR rounding: source totals do not reconcile")
            # Keep base_grand_total/base_net_total and item revenue unchanged.
            # The native rounding_adjustment stays zero. Standard customer GL uses
            # base_rounded_total; standard precision-loss GL debits/credits Round Off.
            # No native price, payment, tax, change or write-off is modified.
            doc.base_rounded_total = converted_total
            doc.base_rounding_adjustment = adjustment
            doc.outstanding_amount = 0
            doc.write_off_outstanding_amount_automatically = 0
            audit = ("BCN KHR base rounding: native " + str(native_total) + "; source cash USD "
                + str(frappe.utils.flt(recorded_cash, 2)) + "; item net USD " + str(base_net)
                + "; payable USD " + str(converted_total) + "; base adjustment USD " + str(adjustment)
                + "; Round Off Account " + round_off.name)
            doc.remarks = (doc.remarks or "") + "\n" + audit



# Recompute from submitted sources after standard ERPNext validation.
if (not row_settled and doc.is_pos and doc.get("is_consolidated") and doc.currency == "KHR" and not doc.is_return and doc.pos_profile):
    payments = [p for p in doc.payments if p.amount or p.base_amount]
    modes = sorted([p.mode_of_payment for p in payments])
    if modes == ["BCN POS Clearing", "Cash KHR"]:
        conversion = frappe.utils.flt(doc.conversion_rate)
        if conversion <= 0:
            frappe.throw("BCN mixed KHR rounding: invalid conversion")
        native = frappe.utils.flt(doc.grand_total)
        target = frappe.utils.flt(native * conversion, 2)
        standard_paid = frappe.utils.flt(sum([p.base_amount for p in payments]), 2)
        item_base = frappe.utils.flt(doc.base_net_total, 2)
        # Existing exact, balanced mixed groups need no changes.
        if target != standard_paid or target != item_base:
            precision_ok = True
            for field in ("base_grand_total", "base_rounded_total", "base_rounding_adjustment", "base_paid_amount"):
                if doc.precision(field) != 2:
                    precision_ok = False
            if (doc.taxes or doc.get("disable_rounded_total") or not doc.items or doc.get("is_internal_customer")
                    or doc.get("is_internal_invoice") or frappe.utils.flt(doc.net_total) != native
                    or frappe.utils.flt(doc.base_grand_total, 2) != item_base or frappe.utils.flt(doc.rounded_total or native) != native
                    or frappe.utils.flt(doc.rounding_adjustment) or frappe.utils.flt(doc.base_rounding_adjustment)
                    or frappe.utils.flt(doc.discount_amount) or frappe.utils.flt(doc.loyalty_amount)
                    or frappe.utils.flt(doc.change_amount) or frappe.utils.flt(doc.base_change_amount)
                    or frappe.utils.flt(doc.write_off_amount) or frappe.utils.flt(doc.base_write_off_amount)
                    or frappe.utils.flt(doc.total_advance) or frappe.utils.flt(doc.paid_amount) != native
                    or frappe.utils.flt(doc.base_paid_amount, 2) != standard_paid
                    or not precision_ok
                    or frappe.utils.flt(native * conversion, doc.precision("net_total")) != target):
                frappe.throw("BCN mixed KHR rounding: unsupported merged invoice")
            references = {}
            for item in doc.items:
                ref = item.get("pos_invoice")
                row = item.get("pos_invoice_item")
                if not ref or not row:
                    frappe.throw("BCN mixed KHR rounding: missing source link")
                if ref not in references:
                    references[ref] = {}
                if row in references[ref]:
                    frappe.throw("BCN mixed KHR rounding: duplicate source row")
                references[ref][row] = item
            sources = []
            opening_name = None
            for ref in references:
                source = frappe.get_doc("POS Invoice", ref)
                info = json.loads(source.get("custom_bcn_tender_details") or "{}")
                if not opening_name:
                    opening_name = info.get("opening_entry")
                if (not opening_name or info.get("opening_entry") != opening_name or source.docstatus != 1
                        or source.get("consolidated_invoice") or frappe.utils.flt(source.outstanding_amount)
                        or source.company != doc.company or source.customer != doc.customer or source.pos_profile != doc.pos_profile
                        or source.debit_to != doc.debit_to or len(source.items) != len(references[ref])):
                    frappe.throw("BCN mixed KHR rounding: source scope invalid")
                for original in source.items:
                    merged = references[ref].get(original.name)
                    if (not merged or original.item_code != merged.item_code or original.uom != merged.uom
                            or original.warehouse != merged.warehouse or frappe.utils.flt(original.qty) != frappe.utils.flt(merged.qty)
                            or frappe.utils.flt(original.stock_qty) != frappe.utils.flt(merged.stock_qty)
                            or frappe.utils.flt(original.conversion_factor) != frappe.utils.flt(merged.conversion_factor)
                            or frappe.utils.cint(original.get("is_free_item")) != frappe.utils.cint(merged.get("is_free_item"))
                            or frappe.utils.flt(original.net_amount) != frappe.utils.flt(merged.net_amount)
                            or frappe.utils.flt(original.base_net_amount, 2) != frappe.utils.flt(merged.base_net_amount, 2)):
                        frappe.throw("BCN mixed KHR rounding: merged item differs from source")
                sources.append(source)
            direct = []
            for src in sources:
                active = [p for p in src.payments if p.amount or p.base_amount]
                if len(active) == 1 and active[0].mode_of_payment == "Cash KHR" and active[0].amount:
                    direct.append(src)
            if not direct:
                frappe.throw("BCN mixed KHR rounding: missing native cash source")
            selected = direct[0]
            candidate = [{"mode": p.mode_of_payment, "account": p.account, "type": p.type,
                "native": frappe.utils.flt(p.amount), "base": frappe.utils.flt(p.base_amount, 2)}
                for p in selected.payments if p.amount or p.base_amount]
            prior_sources = []
            for src in sources:
                if src.name != selected.name:
                    prior_sources.append(src)
            diagnostic = {}
            plan = profile_khr_mixed_rounding_plan(selected, prior_sources,
                candidate, 1 / conversion, opening_name, profile_khr_invoice_supported, diagnostic)
            if not plan or plan["base_item_total"] != item_base or plan["native_total"] != native or plan["base_payable"] != target:
                frappe.throw("BCN mixed KHR rounding: source plan failed. " + diagnostic.get("reason", ""))
            opening = frappe.get_doc("POS Opening Entry", opening_name)
            if selected.owner != opening.user:
                frappe.throw("BCN mixed KHR rounding: source cashier mismatch")
            for dimension in ["cost_center", "project"] + [d.fieldname for d in frappe.get_all("Accounting Dimension", filters={"disabled": 0}, fields=["fieldname"])]:
                if doc.get(dimension) != selected.get(dimension):
                    frappe.throw("BCN mixed KHR rounding: accounting dimension mismatch")
            cash = [p for p in payments if p.mode_of_payment == "Cash KHR"][0]
            clearing = [p for p in payments if p.mode_of_payment == "BCN POS Clearing"][0]
            if (cash.account != plan["cash_account"] or cash.type != "Cash" or clearing.account != plan["clearing_account"] or clearing.type != "General"
                    or frappe.utils.flt(cash.amount) != plan["cash_native"] or frappe.utils.flt(clearing.amount) != plan["clearing_native"]
                    or frappe.utils.flt(cash.base_amount, 2) != plan["standard_cash_base"] or frappe.utils.flt(clearing.base_amount, 2) != plan["clearing_base"]):
                frappe.throw("BCN mixed KHR rounding: payment rows differ from proof")
            # Revenue stays at sum of original item rates. Standard ERPNext
            # precision-loss GL posts the opposite of base_rounding_adjustment.
            cash.base_amount = plan["final_cash_base"]
            doc.base_paid_amount = target
            doc.base_rounded_total = target
            doc.base_rounding_adjustment = plan["base_rounding_adjustment"]
            doc.outstanding_amount = 0
            doc.write_off_outstanding_amount_automatically = 0
            doc.remarks = (doc.remarks or "") + "\nBCN mixed KHR rounding v2.2: " + json.dumps(plan)
