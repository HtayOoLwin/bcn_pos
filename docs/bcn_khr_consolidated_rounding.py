# BCN KHR consolidated rounding v1
# Server Script name: BCN KHR Consolidated Rounding
# Script Type: DocType Event / Reference DocType: Sales Invoice / Event: Before Submit
# Enabled. Install before deploying the updated bcn_pos_shift API.
# Only fixes proven base-only rounding on fully paid, untaxed, native KHR cash POS merges.
# ERPNext standard make_precision_loss_gl_entry posts base_net_total - converted net_total
# to Company Round Off Account. Preserve native amounts and the original item base totals.
if (doc.is_pos and doc.get("is_consolidated") and doc.currency == "KHR"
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
            mapped = [row.default_account for row in mode.accounts if row.company == doc.company]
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
                for field, actual, expected in checks:
                    if actual != expected:
                        mismatches.append({"field": field, "actual": actual, "expected": expected})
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
