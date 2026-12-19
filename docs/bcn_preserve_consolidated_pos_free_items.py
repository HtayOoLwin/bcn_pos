# BCN preserve consolidated POS free items v2
# Server Script name: BCN Preserve Consolidated POS Free Items
# Script Type: DocType Event / Reference DocType: Sales Invoice / Event: Before Validate
# Restore only an already submitted, zero-value, non-serialized promotional row
# missing from a native KHR consolidated cash invoice. Never recalculate promotions.
if (doc.get("is_pos") and doc.get("is_consolidated") and doc.currency == "KHR"
        and not doc.get("is_return") and doc.pos_profile and not doc.taxes):
    doc.ignore_pricing_rule = 1
    source_refs = {}
    for item in doc.items:
        ref = item.get("pos_invoice")
        row_ref = item.get("pos_invoice_item")
        if not ref or not row_ref:
            frappe.throw("BCN POS consolidation: missing source row reference")
        if ref not in source_refs:
            source_refs[ref] = {}
        if row_ref in source_refs[ref]:
            frappe.throw("BCN POS consolidation: duplicate source row reference " + row_ref)
        source_refs[ref][row_ref] = item
    target_fields = frappe.get_meta("Sales Invoice Item").get("fields")
    source_fields = frappe.get_meta("POS Invoice Item").get("fields")
    no_copy_fields = [df.fieldname for df in source_fields if df.no_copy or df.fieldtype in ("Table", "Table MultiSelect")]
    source_fieldnames = [df.fieldname for df in source_fields]
    for ref in source_refs:
        source = frappe.get_doc("POS Invoice", ref)
        if (source.docstatus != 1 or source.get("consolidated_invoice")
                or source.company != doc.company or source.customer != doc.customer
                or source.pos_profile != doc.pos_profile or source.currency != doc.currency
                or frappe.utils.flt(source.conversion_rate) != frappe.utils.flt(doc.conversion_rate)
                or source.is_return):
            frappe.throw("BCN POS consolidation: source invoice changed or is already consolidated " + ref)
        # A missing row must not already have been combined into a surviving
        # row. Compare all surviving source quantities and values first.
        originals = {original.name: original for original in source.items}
        for row_ref in source_refs[ref]:
            original = originals.get(row_ref)
            merged = source_refs[ref][row_ref]
            if (not original or original.item_code != merged.item_code
                    or frappe.utils.flt(original.qty) != frappe.utils.flt(merged.qty)
                    or original.uom != merged.uom
                    or frappe.utils.flt(original.conversion_factor) != frappe.utils.flt(merged.conversion_factor)
                    or frappe.utils.flt(original.net_amount) != frappe.utils.flt(merged.net_amount)
                    or frappe.utils.flt(original.base_net_amount, 2) != frappe.utils.flt(merged.base_net_amount, 2)):
                frappe.throw("BCN POS consolidation: existing source row was changed or combined: " + ref + " / " + row_ref)
        for original in source.items:
            if original.name not in source_refs[ref]:
                # The standard merge should copy every source row. Only restore
                # genuine free promotion rows with no financial value, using the
                # original stock quantity/UOM/warehouse and normal validation.
                info = {"source_invoice": ref, "row": original.name, "item_code": original.item_code,
                    "is_free_item": original.get("is_free_item"), "qty": original.qty,
                    "rate": original.rate, "amount": original.amount, "net_amount": original.net_amount,
                    "base_net_amount": original.base_net_amount, "warehouse": original.warehouse}
                item_master = frappe.db.get_value("Item", original.item_code,
                    ["has_serial_no", "has_batch_no", "is_stock_item", "is_fixed_asset"], as_dict=True)
                if (not original.get("is_free_item") or not item_master
                        or frappe.utils.flt(original.qty) <= 0
                        or not original.uom or not frappe.utils.flt(original.conversion_factor) > 0
                        or frappe.utils.flt(original.rate) or frappe.utils.flt(original.net_rate)
                        or frappe.utils.flt(original.amount) or frappe.utils.flt(original.net_amount)
                        or frappe.utils.flt(original.base_amount) or frappe.utils.flt(original.base_net_amount)
                        or item_master.has_serial_no or item_master.has_batch_no or item_master.is_fixed_asset
                        or (item_master.is_stock_item and not original.warehouse)
                        or original.get("serial_no") or original.get("batch_no") or original.get("serial_and_batch_bundle")
                        or frappe.db.exists("Product Bundle", {"new_item_code": original.item_code, "disabled": 0})):
                    frappe.throw("BCN POS consolidation: missing row is not a safely restorable free item. " + json.dumps(info))
                row_data = {}
                for df in target_fields:
                    fieldname = df.fieldname
                    if (fieldname in source_fieldnames and fieldname not in no_copy_fields
                            and not df.no_copy and df.fieldtype not in ("Table", "Table MultiSelect", "Section Break", "Column Break", "Tab Break", "HTML", "Button", "Fold", "Heading")):
                        val = original.get(fieldname)
                        if val is not None:
                            row_data[fieldname] = val
                # Explicit source identity and physical quantities, plus the same
                # net-rate mapping used by the standard POS merge log.
                row_data.update({"pos_invoice": ref, "pos_invoice_item": original.name,
                    "item_code": original.item_code, "item_name": original.item_name,
                    "description": original.description, "qty": original.qty, "uom": original.uom,
                    "stock_uom": original.stock_uom, "conversion_factor": original.conversion_factor,
                    "stock_qty": original.stock_qty, "warehouse": original.warehouse,
                    "is_free_item": 1, "rate": 0, "net_rate": 0, "base_rate": 0, "base_net_rate": 0,
                    "amount": 0, "base_amount": 0, "net_amount": 0, "base_net_amount": 0,
                    "price_list_rate": 0, "base_price_list_rate": 0})
                restored = doc.append("items", row_data)
                source_refs[ref][original.name] = restored
    # ERPNext v15 set_missing_item_details removes free rows when an
    # already saved invoice ignores pricing rules and carries old rule IDs.
    # The merge has already copied the submitted net amounts. Clear executable
    # rule references on the consolidated document only (both paid/free rows),
    # leaving the original POS Invoice and is_free_item markers intact.
    # This also prevents retired rules from resetting the finalized selling rate.
    for item in doc.items:
        item.pricing_rules = ""
    doc.set("pricing_rules", [])
