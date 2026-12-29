import ast
import json
from decimal import Decimal, ROUND_HALF_UP
from pathlib import Path
from types import SimpleNamespace
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ("bcn_pos_complete_payment.py", "bcn_pos_sync_offline_sales.py")

class Rejected(Exception):
    pass

def flt(value=None, precision=None):
    number = Decimal(str(value or 0))
    return float(number if precision is None else number.quantize(
        Decimal(1).scaleb(-precision), rounding=ROUND_HALF_UP))

def reject(message):
    raise Rejected(message)

def function(script, name):
    tree = ast.parse((ROOT / "docs" / script).read_text(encoding="utf-8"))
    node = next(x for x in tree.body if isinstance(x, ast.FunctionDef) and x.name == name)
    env = {"frappe": SimpleNamespace(utils=SimpleNamespace(flt=flt), throw=reject)}
    exec(compile(ast.Module(body=[node], type_ignores=[]), script, "exec"), env)
    return env[name]

class MixedCashTest(unittest.TestCase):
    def test_scripts_do_not_require_restricted_unpack_sequence(self):
        for script in SCRIPTS:
            tree = ast.parse((ROOT / "docs" / script).read_text(encoding="utf-8"))
            assignments = [node for node in ast.walk(tree) if isinstance(node, ast.Assign)]
            for node in assignments:
                for target in node.targets:
                    self.assertFalse(isinstance(target, (ast.Tuple, ast.List)),
                        f"{script}:{node.lineno} uses restricted sequence unpacking")

    def test_safe_exec_functions_do_not_resolve_script_local_helpers(self):
        for path in (ROOT / "docs").glob("bcn_pos*.py"):
            tree = ast.parse(path.read_text(encoding="utf-8"))
            names = {node.name for node in tree.body if isinstance(node, ast.FunctionDef)}
            for function_node in tree.body:
                if isinstance(function_node, ast.FunctionDef):
                    calls = {node.func.id for node in ast.walk(function_node) if isinstance(node, ast.Call)
                             and isinstance(node.func, ast.Name) and node.func.id in names}
                    self.assertFalse(calls, f"{path.name}: {function_node.name} relies on local helpers: {calls}")

    def test_exact_small_usd_split(self):
        for script in SCRIPTS:
            settle = function(script, "mixed_cash_values")
            received, net, change = settle({"Cash USD": 0.5, "Cash KHR": 1025},
                0.75, "USD", 4100, "USD", 0, 0.75)
            self.assertEqual(received, {"USD": 0.5, "KHR": 1025})
            self.assertEqual(net, received)
            self.assertEqual(change, 0)

    def test_online_and_offline_settlement(self):
        for script in SCRIPTS:
            settle = function(script, "mixed_cash_values")
            for tender, total, currency, change_currency, expected in (
                ({"Cash USD": 5, "Cash KHR": 20500}, 10, "USD", "USD", 0),
                ({"Cash USD": 5, "Cash KHR": 20500}, 41000, "KHR", "KHR", 0),
                ({"Cash KHR": 41000}, 10, "USD", "KHR", 0),
                ({"Cash USD": 10}, 41000, "KHR", "USD", 0),
                ({"Cash USD": 5, "Cash KHR": 25000}, 10, "USD", "KHR", 4500),
                ({"Cash USD": 6, "Cash KHR": 20500}, 10, "USD", "USD", 1),
            ):
                with self.subTest(script=script, tender=tender, currency=currency):
                    received, net, change = settle(tender, total, currency, 4100,
                        change_currency, expected, 10)
                    self.assertEqual(change, expected)
                    self.assertEqual(flt(net["USD"] + flt(net["KHR"] / 4100, 2), 2), 10)

    def test_reject_unsafe_settlement(self):
        for script in SCRIPTS:
            settle = function(script, "mixed_cash_values")
            for args in (
                ({"Cash USD": 4, "Cash KHR": 20500}, 10, "USD", 4100, "USD", 0, 10),
                ({"Cash USD": 11}, 10, "USD", 4100, "KHR", 4100, 10),
                ({"Cash KHR": 41000.5}, 10, "USD", 4100, "KHR", 0, 10),
                ({"Cash USD": 5, "Cash KHR": 25000}, 10, "USD", 4100, "KHR", 4000, 10),
                ({"Bank USD": 10}, 10, "USD", 4100, "USD", 0, 10),
            ):
                with self.subTest(script=script, args=args), self.assertRaises(Rejected):
                    settle(*args)

class Row(SimpleNamespace):
    def get(self, key, default=None):
        return getattr(self, key, default)

class ClosingGuardTest(unittest.TestCase):
    def run_guard(self, snapshot):
        opening = Row(name="OPEN", balance_details=[Row(mode_of_payment="Cash USD", opening_amount=5),
            Row(mode_of_payment="Cash KHR", opening_amount=0.24)],
            custom_bcn_native_cash_snapshot=json.dumps({"native_opening": 1000}))
        docs = {
            "OPEN": opening,
            "USD": Row(currency="USD", change_amount=0, payments=[Row(mode_of_payment="Cash USD", amount=2)]),
            "KHR": Row(currency="KHR", change_amount=0, payments=[Row(mode_of_payment="Cash KHR", amount=4100)]),
            "MIX": Row(name="MIX", currency="USD", change_amount=0, payments=[
                Row(mode_of_payment="BCN POS Clearing", amount=10, base_amount=10)],
                custom_bcn_tender_details=json.dumps({"strategy": "bcn_mixed_currency_v1",
                    "opening_entry": "OPEN", "journal_entry": "JV", "net": {"USD": 5, "KHR": 20500}})),
        }
        frappe = SimpleNamespace(get_doc=lambda dt,name: docs[name],
            db=SimpleNamespace(exists=lambda dt,filters: filters["name"] == "JV"),
            utils=SimpleNamespace(flt=flt), throw=reject)
        closing = Row(pos_opening_entry="OPEN", pos_invoices=[Row(pos_invoice=n) for n in ("USD","KHR","MIX")],
            payment_reconciliation=[Row(mode_of_payment="BCN POS Clearing", opening_amount=0,
                expected_amount=10, closing_amount=10, difference=0)],
            custom_bcn_cash_snapshot=json.dumps(snapshot))
        exec((ROOT / "docs" / "bcn_pos_clearing_closing_guard.py").read_text(encoding="utf-8"),
            {"frappe": frappe, "doc": closing, "json": json})

    def snapshot(self):
        return {"version": 2, "opening_entry": "OPEN", "mixed_cash": {"invoice_refs": ["MIX"],
            "native": {"USD": 5, "KHR": 20500}, "clearing_base": 10},
            "rows": [{"mode_of_payment": "Cash USD", "opening_amount": 5, "expected_amount": 12},
                {"mode_of_payment": "Cash KHR", "opening_amount": 1000, "expected_amount": 25600}],
            "counted_native": {"Cash USD": 12, "Cash KHR": 25600}}

    def test_combines_direct_and_journal_cash(self):
        self.run_guard(self.snapshot())

    def test_rejects_missing_snapshot_or_wrong_native_count(self):
        with self.assertRaises(Rejected):
            self.run_guard({})
        bad = self.snapshot()
        bad["counted_native"]["Cash KHR"] = 25599
        with self.assertRaises(Rejected):
            self.run_guard(bad)


class MixedCashDiagnosticsTest(unittest.TestCase):
    def config(self, script, *, version=1, missing_guard=False, no_permission=False, clearing_type="Bank"):
        tree = ast.parse((ROOT / "docs" / script).read_text(encoding="utf-8"))
        functions = [node for node in tree.body if isinstance(node, ast.FunctionDef)
                     and node.name in ("mixed_cash_config", "mixed_cash_unavailable")]
        modes = ("Cash USD", "Cash KHR", "BCN POS Clearing")
        accounts = dict(zip(modes, ("USD Cash", "KHR Cash", "USD Clearing")))
        def get_value(doctype, name, field, **kwargs):
            if doctype == "Server Script":
                if isinstance(name, dict):
                    return "BCN mixed cash v1"
                if missing_guard and name == "BCN POS Clearing Invoice Submit Guard":
                    return None
                return Row(disabled=0, script="BCN mixed cash v1")
            if doctype == "Company":
                return "USD Clearing"
            return Row(company="Test Co", account_currency="KHR" if name == "KHR Cash" else "USD",
                       root_type="Asset", account_type=clearing_type if name == "USD Clearing" else "Cash",
                       is_group=0, disabled=0)
        def check_permission(action):
            if no_permission and action == "submit":
                raise Rejected("Not permitted")
        def get_doc(doctype, name=None):
            if isinstance(doctype, dict):
                return Row(check_permission=check_permission)
            return Row(enabled=1, type="General" if name == "BCN POS Clearing" else "Cash",
                       accounts=[Row(company="Test Co", default_account=accounts[name])])
        frappe = Row(utils=Row(cint=int), form_dict={"mixed_cash_version": version},
                     db=Row(get_value=get_value), get_meta=lambda dt: Row(get_field=lambda field: True),
                     get_doc=get_doc)
        env = {"frappe": frappe, "json": json}
        # Frappe safe_exec may use separate globals and locals for scripts.
        local = {}
        exec(compile(ast.Module(body=functions, type_ignores=[]), script, "exec"), env, local)
        profile = Row(company="Test Co", payments=[Row(mode_of_payment=mode) for mode in modes])
        invoice = Row(payments=[Row(mode_of_payment=mode, account=accounts[mode],
                                      type="General" if mode == "BCN POS Clearing" else "Cash") for mode in modes])
        opening = Row(balance_details=[Row(mode_of_payment="Cash KHR", opening_amount=0)])
        details = {"Cash USD": {"enabled": True, "reason": ""},
                   "Cash KHR": {"enabled": False, "reason": "Currency mismatch"}}
        result = local["mixed_cash_config"](profile, opening, invoice, details, local["mixed_cash_unavailable"])
        return result, details

    def test_reports_failed_checks_without_disabling_same_currency(self):
        for script in ("bcn_pos_complete_payment.py", "bcn_pos_offline_price_book.py"):
            for settings, message in (({"version": 0}, "Update the POS app"),
                                      ({"missing_guard": True}, "Invoice Submit Guard"),
                                      ({"no_permission": True}, "Journal Entry Create and Submit"),
                                      ({"clearing_type": "Current Asset"}, "Bank-type clearing ledger"),
                                      ({"clearing_type": "Receivable"}, "Bank-type clearing ledger"),
                                      ({"clearing_type": "Cash"}, "Bank-type clearing ledger")):
                with self.subTest(script=script, settings=settings):
                    result, details = self.config(script, **settings)
                    self.assertIsNone(result)
                    self.assertTrue(details["Cash USD"]["enabled"])
                    self.assertFalse(details["Cash KHR"]["enabled"])
                    self.assertIn(message, details["Cash KHR"]["reason"])

    def test_valid_config_enables_both_cash_modes(self):
        for script in ("bcn_pos_complete_payment.py", "bcn_pos_offline_price_book.py"):
            result, details = self.config(script)
            self.assertEqual(result["BCN POS Clearing"], "USD Clearing")
            self.assertTrue(details["Cash KHR"]["enabled"])
            self.assertEqual(details["Cash KHR"]["reason"], "")
            self.assertTrue(details["Cash USD"]["mixed_cash"])



class ProfileSplitSettlementTest(unittest.TestCase):
    def modes(self):
        return {
            "USD till": {"currency": "USD", "type": "Cash", "account": "USD Cash"},
            "ABA": {"currency": "USD", "type": "Bank", "account": "ABA USD"},
            "KHQR": {"currency": "KHR", "type": "General", "account": "KHQR KHR"},
        }

    def test_profile_split_online_and_offline(self):
        for script in SCRIPTS:
            settle = function(script, "profile_split_values")
            for tender, total, expected_cross in (
                    ({"USD till": 20, "ABA": 80}, 100, False),
                    ({"USD till": 20, "ABA": 60, "KHQR": 82000}, 100, True),
                    ({"KHQR": 3075}, 0.75, True)):
                with self.subTest(script=script, tender=tender):
                    result = settle(tender, self.modes(), "USD", total, 4100, "", 0, total)
                    self.assertEqual(result["cross"], expected_cross)
                    self.assertEqual(result["net"], tender)

    def test_change_from_cash_only(self):
        for script in SCRIPTS:
            settle = function(script, "profile_split_values")
            result = settle({"USD till": 25, "ABA": 80}, self.modes(), "USD", 100, 4100, "USD till", 5, 100)
            self.assertEqual(result["net"], {"USD till": 20, "ABA": 80})
            for change_mode in ("ABA", ""):
                with self.assertRaises(Rejected):
                    settle({"USD till": 25, "ABA": 80}, self.modes(), "USD", 100, 4100, change_mode, 5, 100)

    def test_drawer_change_bidirectional(self):
        modes = {"Cash USD": {"currency": "USD", "type": "Cash", "account": "USD"},
                 "Cash KHR": {"currency": "KHR", "type": "Cash", "account": "KHR"}}
        for script in SCRIPTS:
            settle = function(script, "profile_split_values")
            # KHR invoice, USD received, KHR returned.
            result = settle({"Cash USD": 1}, modes, "KHR", 3100, 4100, "Cash KHR", 1000, 0.76, True)
            self.assertEqual(result["received"], {"Cash USD": 1})
            self.assertEqual(result["net"], {"Cash USD": 1, "Cash KHR": -1000})
            self.assertTrue(result["cross"])
            # USD invoice, KHR received, USD returned.
            result = settle({"Cash KHR": 4100}, modes, "USD", 0.75, 4100, "Cash USD", 0.25, 0.75, True)
            self.assertEqual(result["net"], {"Cash KHR": 4100, "Cash USD": -0.25})
            # USD invoice and USD received, KHR returned.
            result = settle({"Cash USD": 1}, modes, "USD", 0.75, 4100, "Cash KHR", 1025, 0.75, True)
            self.assertTrue(result["cross"])
            self.assertEqual(result["net"]["Cash KHR"], -1025)
            with self.assertRaises(Rejected):
                settle({"Cash USD": 1}, modes, "KHR", 3100, 4100, "Cash KHR", 1000, 0.76)
            with self.assertRaises(Rejected):
                settle({"Cash USD": 1}, modes, "KHR", 3100, 4100, "Cash USD", 0.24, 0.76, True)
            with self.assertRaises(Rejected):
                settle({"Cash KHR": 4000}, modes, "USD", 0.75, 4100, "Cash USD", 0.23, 0.75, True)
            with self.assertRaises(Rejected):
                settle({"Cash USD": 1}, modes, "KHR", 3100, 4100, "Cash KHR", 999, 0.76, True)

    def test_base_neutral_rounded_change(self):
        modes = {"Cash USD": {"currency": "USD", "type": "Cash", "account": "USD"},
                 "Cash KHR": {"currency": "KHR", "type": "Cash", "account": "KHR"}}
        for script in SCRIPTS:
            settle = function(script, "profile_split_values")
            tender = {"Cash USD": 10, "Cash KHR": 4500}
            result = settle(tender, modes, "KHR", 45100, 4100, "Cash USD", 0.10, 11, True, True)
            self.assertEqual(result["net"], {"Cash USD": 9.9, "Cash KHR": 4500})
            self.assertEqual(result["rounding_khr"], -10)
            self.assertTrue(result["cross"])
            # Old clients / offline queues cannot opt into this automatically.
            with self.assertRaises(Rejected):
                settle(tender, modes, "KHR", 45100, 4100, "Cash USD", 0.10, 11, True)
            with self.assertRaises(Rejected):
                settle(tender, modes, "KHR", 45100, 4100, "Cash USD", 0.09, 11, True, True)
            # Company currency mismatch must still be rejected.
            with self.assertRaises(Rejected):
                settle(tender, modes, "KHR", 45100, 4100, "Cash USD", 0.10, 11.01, True, True)
            # POS Profile limit is inclusive; exact change remains available.
            with self.assertRaises(Rejected):
                settle(tender, modes, "KHR", 45100, 4100, "Cash USD", 0.10, 11, True, True, 9)
            self.assertEqual(settle(tender, modes, "KHR", 45100, 4100, "Cash USD", 0.10, 11, True, True, 10)["rounding_khr"], -10)
            self.assertEqual(settle(tender, modes, "KHR", 45100, 4100, "Cash KHR", 400, 11, True)["rounding_khr"], 0)
            self.assertEqual(settle({"Cash KHR": 4000}, modes, "USD", 0.75, 4100, "Cash USD", 0.23, 0.75, True, True, 20)["rounding_khr"], -18)
            # USD 0.22 would shortchange the customer by 13 KHR.
            with self.assertRaises(Rejected):
                settle({"Cash KHR": 3990}, modes, "USD", 0.75, 4100, "Cash USD", 0.22, 0.75, True, True, 20)
            bank_modes = dict(modes, **{"Cash KHR": {"currency": "KHR", "type": "Bank", "account": "KHR"}})
            with self.assertRaises(Rejected):
                settle(tender, bank_modes, "KHR", 45100, 4100, "Cash USD", 0.10, 11, True, True)

    def test_drawer_change_journal_debit_credit(self):
        for script in SCRIPTS:
            post = function(script, "profile_split_journal")
            rows = []
            journal = Row(name="JV-1", docstatus=1, check_permission=lambda _: None,
                          append=lambda table, row: rows.append(row), insert=lambda: None, submit=lambda: None)
            post.__globals__["frappe"].get_doc = lambda _: journal
            invoice = Row(company="SDS", posting_date="2026-12-28", name="INV",
                          cost_center="Main", project=None)
            detail = {"split_modes": {"Cash USD": {"account": "USD", "currency": "USD"},
                                     "Cash KHR": {"account": "KHR", "currency": "KHR"}},
                      "split_net": {"Cash USD": 1, "Cash KHR": -1000},
                      "usd_to_khr": 4100, "base_payable": 0.76, "account": "Clearing", "request_id": "req"}
            self.assertEqual(post(invoice, detail), "JV-1")
            by_account = {row["account"]: row for row in rows}
            self.assertEqual(by_account["USD"]["debit_in_account_currency"], 1)
            self.assertEqual(by_account["KHR"]["credit_in_account_currency"], 1000)
            self.assertEqual(by_account["KHR"]["debit_in_account_currency"], 0)
            self.assertEqual(by_account["Clearing"]["credit_in_account_currency"], 0.76)

    def test_rejects_unknown_or_unbalanced_mode(self):
        for script in SCRIPTS:
            settle = function(script, "profile_split_values")
            for tender in ({"Unconfigured": 100}, {"ABA": 99}, {"KHQR": 410000.1}):
                with self.assertRaises(Rejected):
                    settle(tender, self.modes(), "USD", 100, 4100, "", 0, 100)

    def test_khr_direct_split_exact_conversion(self):
        modes = {"A": {"currency": "KHR", "type": "Cash"}, "B": {"currency": "KHR", "type": "Bank"}}
        for script in SCRIPTS:
            settle = function(script, "profile_split_values")
            result = settle({"A": 20500, "B": 20500}, modes, "KHR", 41000, 4100, "", 0, 10)
            self.assertFalse(result["cross"])
            result = settle({"A": 2050, "B": 2650}, modes, "KHR", 4700, 4100, "", 0, 1.15)
            self.assertFalse(result["cross"])
            with self.assertRaises(Rejected):
                settle({"A": 2350, "B": 2350}, modes, "KHR", 4700, 4100, "", 0, 1.15)

    def test_rounded_khr_cross_tender(self):
        for script in SCRIPTS:
            settle = function(script, "profile_split_values")
            result = settle({"USD till": 0.5, "KHQR": 2650}, self.modes(), "KHR", 4700, 4100, "", 0, 1.15)
            self.assertTrue(result["cross"])

    def test_v22_mixed_khr_plan_preserves_clearing_and_native_cash(self):
        # A previously submitted clearing sale and the failed 3100 KHR cash
        # sale each have 0.76 base. Final merged base 1.51 leaves clearing
        # at 0.76 and the cash row at 0.75; native 3100 is unchanged.
        company = Row(default_currency="USD", custom_default_pos_clearing_account="Clearing",
                      round_off_account="Round", round_off_cost_center="CC")
        profile = Row(company="SDS", disable_rounded_total=0)
        opening = Row(company="SDS", pos_profile="Shop2", user="cashier",
                      balance_details=[Row(mode_of_payment="Cash KHR", opening_amount=0)])
        def account(unit, kind, root="Asset"):
            return Row(company="SDS", root_type=root, account_currency=unit,
                       account_type=kind, is_group=0, disabled=0)
        docs = {
            ("Company", "SDS"): company,
            ("POS Profile", "Shop2"): profile,
            ("POS Opening Entry", "OPEN"): opening,
            ("Account", "Cash"): account("KHR", "Cash"),
            ("Account", "Clearing"): account("USD", "Bank"),
            ("Account", "Round"): account("USD", "", "Expense"),
            ("Account", "AR"): account("USD", "Receivable"),
            ("Cost Center", "CC"): Row(company="SDS", is_group=0),
            ("Mode of Payment", "Cash KHR"): Row(enabled=1, type="Cash",
                accounts=[Row(company="SDS", default_account="Cash")]),
            ("Mode of Payment", "BCN POS Clearing"): Row(enabled=1, type="General",
                accounts=[Row(company="SDS", default_account="Clearing")]),
            ("Journal Entry", "JE1"): Row(company="SDS", docstatus=1,
                user_remark="BCN POS Mixed Cash: MIX / req",
                accounts=[Row(account="Clearing", debit=0, credit=0.76,
                              credit_in_account_currency=0.76)]),
        }
        def get_value(doctype, lookup, fields, **kwargs):
            if isinstance(lookup, dict):
                return "BCN mixed KHR cash rounding v2.2"
            return Row(disabled=0, script="BCN mixed KHR cash rounding v2.2",
                script_type="DocType Event", doctype_event="Before Submit",
                reference_doctype="Sales Invoice" if lookup=="BCN KHR Consolidated Rounding" else "POS Invoice")
        def sale(name, mode, account_name, kind, submitted=False, native=3100, base=0.76):
            return Row(name=name, company="SDS", currency="KHR", customer="Walk In KHR",
                pos_profile="Shop2", owner="cashier", docstatus=1 if submitted else 0,
                conversion_rate=0.000243902, debit_to="AR", cost_center="CC",
                grand_total=native, rounded_total=native, net_total=native,
                base_grand_total=base, base_rounded_total=base, base_net_total=base,
                is_return=0, taxes=[], items=[Row(net_amount=native, base_net_amount=base)],
                payments=[Row(mode_of_payment=mode, account=account_name, type=kind, amount=native, base_amount=base)],
                custom_bcn_tender_details=json.dumps({"strategy":"bcn_mixed_currency_v1" if mode=="BCN POS Clearing" else "bcn_same_currency_v1",
                    "opening_entry":"OPEN", "journal_entry":"JE1", "request_id":"req",
                    "accounts":{"BCN POS Clearing":"Clearing"}, "base_payable":base}))
        mixed = sale("MIX","BCN POS Clearing","Clearing","General",True)
        current = sale("CASH","Cash KHR","Cash","Cash")
        candidate = [{"mode":"Cash KHR","account":"Cash","type":"Cash","native":3100,"base":0.76}]
        # Actual reported prior invoice totals: three native 3100 KHR cash
        # sales plus clearing sales of 21900 and 4700. Add failed 3100 sale.
        actual_prior = [sale("ACC-PSINV-2026-"+i, "Cash KHR", "Cash", "Cash", True)
                        for i in ("17759", "17760", "17761")]
        for suffix, native, base in (("17757", 21900, 5.34), ("17755", 4700, 1.15)):
            source = sale("ACC-PSINV-2026-"+suffix, "BCN POS Clearing", "Clearing", "General", True, native, base)
            detail = json.loads(source.custom_bcn_tender_details)
            detail["journal_entry"] = "JE-"+suffix
            detail["request_id"] = suffix
            source.custom_bcn_tender_details = json.dumps(detail)
            docs[("Journal Entry", "JE-"+suffix)] = Row(company="SDS", docstatus=1,
                user_remark="BCN POS Mixed Cash: "+source.name+" / "+suffix,
                accounts=[Row(account="Clearing", debit=0, credit=base, credit_in_account_currency=base)])
            actual_prior.append(source)
        for script in (*SCRIPTS, "bcn_pos_clearing_invoice_submit_guard.py", "bcn_pos_shift.py", "bcn_khr_consolidated_rounding.py"):
            with self.subTest(script=script):
                project = function(script, "profile_khr_mixed_rounding_plan")
                supported = function(script, "profile_khr_invoice_supported")
                env = project.__globals__
                env["json"] = json
                env["frappe"].db = SimpleNamespace(get_value=get_value)
                env["frappe"].get_doc = lambda dt, name: docs[(dt, name)]
                env["frappe"].get_all = lambda *args, **kwargs: []
                diagnostic = {}
                plan = project(current, [mixed], candidate, 4100, "OPEN", supported, diagnostic)
                self.assertIsNotNone(plan, diagnostic)
                self.assertEqual(plan["cash_native"], 3100)
                self.assertEqual(plan["clearing_base"], 0.76)
                self.assertEqual(plan["final_cash_base"], 0.75)
                self.assertEqual(plan["base_payable"], 1.51)
                self.assertEqual(plan["difference_base"], -0.01)
                self.assertEqual(plan["base_rounding_adjustment"], -0.01)
                actual = project(current, actual_prior, candidate, 4100, "OPEN", supported, diagnostic)
                self.assertIsNotNone(actual, diagnostic)
                self.assertEqual(actual["source_count"], 6)
                self.assertEqual(actual["native_total"], 39000)
                self.assertEqual(actual["cash_native"], 12400)
                self.assertEqual(actual["cash_base"], 3.04)
                self.assertEqual(actual["clearing_base"], 6.49)
                self.assertEqual(actual["final_cash_base"], 3.02)
                self.assertEqual(actual["base_item_total"], 9.53)
                self.assertEqual(actual["base_payable"], 9.51)
                self.assertEqual(actual["difference_base"], -0.02)
                self.assertEqual(actual["base_rounding_adjustment"], -0.02)
                self.assertGreaterEqual(actual["verified_rounding_bound"], 0.02)
                # Invalid original cash base is not rounding and cannot pass.
                actual_prior[0].payments[0].base_amount = 0.77
                self.assertIsNone(project(current, actual_prior, candidate, 4100, "OPEN", supported))
                actual_prior[0].payments[0].base_amount = 0.76
                # Submitted candidate must be equally eligible at closing.
                current.docstatus = 1
                self.assertEqual(project(current, [mixed], candidate, 4100, "OPEN", supported), plan)
                current.docstatus = 0
                # No source from a different opening, no changed clearing journal.
                wrong = json.loads(mixed.custom_bcn_tender_details)
                wrong["opening_entry"] = "OTHER"
                old = mixed.custom_bcn_tender_details
                mixed.custom_bcn_tender_details = json.dumps(wrong)
                self.assertIsNone(project(current, [mixed], candidate, 4100, "OPEN", supported))
                mixed.custom_bcn_tender_details = old
                docs[("Journal Entry","JE1")].accounts[0].credit = 0.75
                self.assertIsNone(project(current, [mixed], candidate, 4100, "OPEN", supported))
                docs[("Journal Entry","JE1")].accounts[0].credit = 0.76
                # Partial deployment must reject the fallback.
                env["frappe"].db.get_value = lambda *args, **kwargs: None
                self.assertIsNone(project(current, [mixed], candidate, 4100, "OPEN", supported))

        # Run the actual Sales Invoice Before Submit script with separate
        # globals/locals as Frappe safe_exec does; verify the GL-facing fields.
        current.docstatus = 1
        docs[("POS Invoice", "MIX")] = mixed
        docs[("POS Invoice", "CASH")] = current
        merged_items = []
        for src in (mixed, current):
            src.outstanding_amount = 0
            original = src.items[0]
            original.name = src.name + "-ROW"
            original.item_code = "SD-0001"
            original.uom = "Nos"
            original.warehouse = "Store"
            original.qty = 1
            original.stock_qty = 1
            original.conversion_factor = 1
            merged_items.append(Row(**vars(original), pos_invoice=src.name, pos_invoice_item=original.name))
        merged = Row(is_pos=1, is_consolidated=1, currency="KHR", is_return=0, pos_profile="Shop2",
            company="SDS", customer="Walk In KHR", debit_to="AR", cost_center="CC", conversion_rate=0.000243902,
            grand_total=6200, net_total=6200, rounded_total=6200, base_net_total=1.52,
            base_grand_total=1.52, base_rounded_total=1.52, base_paid_amount=1.52,
            paid_amount=6200, taxes=[], items=merged_items, discount_amount=0, loyalty_amount=0,
            change_amount=0, base_change_amount=0, rounding_adjustment=0, base_rounding_adjustment=0,
            write_off_amount=0, base_write_off_amount=0, total_advance=0, remarks="",
            precision=lambda field: 2, payments=[
                Row(mode_of_payment="Cash KHR", account="Cash", type="Cash", amount=3100, base_amount=0.76),
                Row(mode_of_payment="BCN POS Clearing", account="Clearing", type="General", amount=3100, base_amount=0.76)])
        frappe = SimpleNamespace(utils=SimpleNamespace(flt=flt, cint=lambda v: int(v or 0)),
            throw=reject, db=SimpleNamespace(get_value=get_value),
            get_doc=lambda dt, name: docs[(dt, name)], get_all=lambda *args, **kwargs: [])
        code = (ROOT / "docs" / "bcn_khr_consolidated_rounding.py").read_text()
        exec(compile(code, "hook", "exec"), {"frappe": frappe, "json": json}, {"doc": merged})
        self.assertEqual(merged.payments[0].base_amount, 0.75)
        self.assertEqual(merged.payments[0].amount, 3100)
        self.assertEqual(merged.payments[1].base_amount, 0.76)
        self.assertEqual(merged.base_paid_amount, 1.51)
        self.assertEqual(merged.base_net_total, 1.52)
        self.assertEqual(merged.base_rounded_total, 1.51)
        self.assertEqual(merged.base_rounding_adjustment, -0.01)
        self.assertEqual(merged.outstanding_amount, 0)

        # Run the real hook against the exact six-sale group as well.
        merged_items = []
        for src in [*actual_prior, current]:
            docs[("POS Invoice", src.name)] = src
            src.outstanding_amount = 0
            original = src.items[0]
            original.name = src.name + "-ROW"
            original.item_code = "SD-0001"
            original.uom = "Nos"
            original.warehouse = "Store"
            original.qty = 1
            original.stock_qty = 1
            original.conversion_factor = 1
            merged_items.append(Row(**vars(original), pos_invoice=src.name, pos_invoice_item=original.name))
        merged.grand_total = merged.net_total = merged.rounded_total = merged.paid_amount = 39000
        merged.base_grand_total = merged.base_net_total = merged.base_rounded_total = 9.53
        merged.base_paid_amount = 9.51
        merged.base_rounding_adjustment = 0
        merged.remarks = ""
        merged.items = merged_items
        merged.payments = [
            Row(mode_of_payment="Cash KHR", account="Cash", type="Cash", amount=12400, base_amount=3.02),
            Row(mode_of_payment="BCN POS Clearing", account="Clearing", type="General", amount=26600, base_amount=6.49)]
        exec(compile(code, "hook", "exec"), {"frappe": frappe, "json": json}, {"doc": merged})
        self.assertEqual(merged.payments[0].base_amount, 3.02)
        self.assertEqual(merged.payments[0].amount, 12400)
        self.assertEqual(merged.payments[1].base_amount, 6.49)
        self.assertEqual(merged.base_paid_amount, 9.51)
        self.assertEqual(merged.base_net_total, 9.53)
        self.assertEqual(merged.base_rounded_total, 9.51)
        self.assertEqual(merged.base_rounding_adjustment, -0.02)
        self.assertEqual(merged.outstanding_amount, 0)

    def test_row_rounded_17200_tender_and_consolidation(self):
        # Screenshot: 3 bananas * 1600 and 4 apples * 3100. Row bases
        # 1.17 + 3.02 = 4.19, aggregate payment base = 4.20.
        company = Row(default_currency="USD", custom_default_pos_clearing_account="Clearing",
            round_off_account="Round", round_off_cost_center="CC")
        profile = Row(company="SDS", disable_rounded_total=0, payments=[
            Row(mode_of_payment=m) for m in ("Cash KHR","KHQR","BCN POS Clearing")])
        opening = Row(company="SDS", pos_profile="Shop2", user="cashier")
        def account(unit, kind, root="Asset"):
            return Row(company="SDS", root_type=root, account_currency=unit,
                account_type=kind, is_group=0, disabled=0)
        docs = {
            ("Company","SDS"):company, ("POS Profile","Shop2"):profile,
            ("POS Opening Entry","OPEN"):opening, ("Account","Cash"):account("KHR","Cash"),
            ("Account","KHQR"):account("KHR","Bank"), ("Account","Clearing"):account("USD","Bank"),
            ("Account","Round"):account("USD","","Expense"), ("Account","AR"):account("USD","Receivable"),
            ("Cost Center","CC"):Row(company="SDS",is_group=0)
        }
        for mode, ledger, kind in (("Cash KHR","Cash","Cash"),("KHQR","KHQR","Bank"),
                ("BCN POS Clearing","Clearing","General")):
            docs[("Mode of Payment",mode)] = Row(enabled=1,type=kind,accounts=[Row(company="SDS",default_account=ledger)])
        def get_value(dt, lookup, fields, **kwargs):
            if isinstance(lookup,dict):
                return "BCN KHR row settlement v1"
            return Row(disabled=0,script="BCN KHR row settlement v1",script_type="DocType Event",
                doctype_event="Before Submit",reference_doctype="Sales Invoice" if lookup=="BCN KHR Consolidated Rounding" else "POS Invoice")
        items = [Row(name="ROW1",item_code="SD-0002",uom="Nos",warehouse="Store",qty=3,stock_qty=3,
                     conversion_factor=1,net_amount=4800,base_net_amount=1.17),
                 Row(name="ROW2",item_code="SD-0001",uom="Nos",warehouse="Store",qty=4,stock_qty=4,
                     conversion_factor=1,net_amount=12400,base_net_amount=3.02)]
        current = Row(name="ROW-SALE",company="SDS",currency="KHR",customer="Walk In KHR",
            owner="cashier",docstatus=0,pos_profile="Shop2",debit_to="AR",cost_center="CC",
            grand_total=17200,net_total=17200,rounded_total=17200,conversion_rate=0.000243902,
            base_grand_total=4.19,base_net_total=4.19,base_rounded_total=4.19,paid_amount=17200,
            base_paid_amount=4.20,outstanding_amount=0,is_return=0,taxes=[],items=items)
        frappe = SimpleNamespace(utils=SimpleNamespace(flt=flt,cint=lambda v:int(v or 0)),throw=reject,
            db=SimpleNamespace(get_value=get_value),get_doc=lambda dt,n:docs[(dt,n)],get_all=lambda *args,**kwargs:[])
        cases = [
            [{"mode":"Cash KHR","account":"Cash","type":"Cash","native":17200,"base":4.20}],
            [{"mode":"KHQR","account":"KHQR","type":"Bank","native":17200,"base":4.20}],
            [{"mode":"BCN POS Clearing","account":"Clearing","type":"General","native":17200,"base":4.20}],
            [{"mode":"Cash KHR","account":"Cash","type":"Cash","native":4800,"base":1.17},
             {"mode":"KHQR","account":"KHQR","type":"Bank","native":12400,"base":3.02}],
            [{"mode":"Cash KHR","account":"Cash","type":"Cash","native":4100,"base":1.00},
             {"mode":"KHQR","account":"KHQR","type":"Bank","native":13100,"base":3.20}],
        ]
        for script in (*SCRIPTS,"bcn_pos_clearing_invoice_submit_guard.py","bcn_pos_shift.py","bcn_khr_consolidated_rounding.py"):
            supported = function(script,"profile_khr_row_supported")
            ready = function(script,"profile_khr_row_ready")
            plan_for = function(script,"profile_khr_row_plan")
            for fn in (supported,ready,plan_for):
                fn.__globals__.update(frappe=frappe,json=json)
            self.assertTrue(supported(current,4100))
            for i, candidate in enumerate(cases):
                diagnostic={}
                plan = plan_for(current,[],candidate,4100,"OPEN",supported,ready,diagnostic)
                if i==3:
                    self.assertIsNone(plan)
                else:
                    self.assertIsNotNone(plan,(script,diagnostic))
                    self.assertEqual(plan["base_item_total"],4.19)
                    self.assertEqual(plan["base_payable"],4.20)
                    self.assertEqual(plan["base_rounding_adjustment"],0.01)
            # Unverified source line base or payment base is not accepted.
            current.items[0].base_net_amount=1.18
            self.assertFalse(supported(current,4100))
            current.items[0].base_net_amount=1.17
            bad = [dict(cases[1][0],base=4.19)]
            self.assertIsNone(plan_for(current,[],bad,4100,"OPEN",supported,ready,{}))

        # Execute the actual merged Sales Invoice hook for each viable lane.
        code=(ROOT/"docs"/"bcn_khr_consolidated_rounding.py").read_text()
        current.docstatus=1
        docs[("POS Invoice",current.name)]=current
        docs[("Journal Entry","JE")]=Row(company="SDS",docstatus=1,user_remark="BCN POS Mixed Cash: ROW-SALE / req",
            accounts=[Row(account="Clearing",debit=0,credit=4.20,credit_in_account_currency=4.20)])
        for i in (0,1,2,4):
            candidate=cases[i]
            current.payments=[Row(mode_of_payment=p["mode"],account=p["account"],type=p["type"],
                amount=p["native"],base_amount=p["base"]) for p in candidate]
            current.custom_bcn_tender_details=json.dumps({"opening_entry":"OPEN","request_id":"req","base_payable":4.20,
                "strategy":"bcn_mixed_currency_v1" if i==2 else "bcn_profile_direct_v2",
                "accounts":{"BCN POS Clearing":"Clearing"},"journal_entry":"JE"})
            merged=Row(is_pos=1,is_consolidated=1,currency="KHR",is_return=0,pos_profile="Shop2",company="SDS",
                customer=current.customer,debit_to="AR",cost_center="CC",conversion_rate=current.conversion_rate,
                grand_total=17200,net_total=17200,rounded_total=17200,base_net_total=4.19,base_grand_total=4.19,
                base_rounded_total=4.19,base_paid_amount=4.20,paid_amount=17200,taxes=[],remarks="",
                items=[Row(**vars(item),pos_invoice=current.name,pos_invoice_item=item.name) for item in items],
                payments=[Row(**vars(p)) for p in current.payments],precision=lambda field:2)
            exec(compile(code,"row_hook","exec"),{"frappe":frappe,"json":json},{"doc":merged})
            self.assertEqual(merged.base_rounded_total,4.20)
            self.assertEqual(merged.base_rounding_adjustment,0.01)
            self.assertEqual(merged.base_net_total,4.19)
            self.assertEqual(merged.base_paid_amount,4.20)
            self.assertEqual(merged.outstanding_amount,0)
            self.assertEqual([vars(p) for p in current.payments],[vars(p) for p in merged.payments])
        # Consecutive clearing sales may not modify paired clearing base.
        current.payments=[Row(mode_of_payment="BCN POS Clearing",account="Clearing",type="General",amount=17200,base_amount=4.20)]
        current.custom_bcn_tender_details=json.dumps({"opening_entry":"OPEN","request_id":"req","base_payable":4.20,
            "strategy":"bcn_mixed_currency_v1","accounts":{"BCN POS Clearing":"Clearing"},"journal_entry":"JE"})
        nxt=Row(**vars(current))
        nxt.docstatus=0
        nxt.name="NEXT"
        diagnostic={}
        self.assertIsNone(plan_for(nxt,[current],cases[2],4100,"OPEN",supported,ready,diagnostic))
        self.assertIn("aggregate payment rounding",diagnostic.get("reason",""))

    def test_native_khr_cash_projection_fallback(self):
        # Two 3,100 KHR sales are each USD 0.76, but consolidated cash is USD 1.51.
        for script in (*SCRIPTS, "bcn_pos_clearing_invoice_submit_guard.py"):
            supported = function(script, "profile_khr_invoice_supported")
            project = function(script, "profile_khr_projection")
            project.__globals__["frappe"].get_all = lambda *args, **kwargs: []
            def invoice(account="Cash", mode="Cash KHR", kind="Cash"):
                return Row(currency="KHR", company="SDS", debit_to="Receivable", is_return=0,
                    taxes=[], items=[Row(net_amount=3100, base_net_amount=0.76)],
                    conversion_rate=0.000243902, grand_total=3100, net_total=3100,
                    rounded_total=3100, base_grand_total=0.76, base_net_total=0.76,
                    base_rounded_total=0.76, payments=[Row(mode_of_payment=mode,
                        account=account, type=kind, amount=3100, base_amount=0.76)])
            current = invoice()
            candidate = [{"mode": "Cash KHR", "account": "Cash", "type": "Cash",
                "native": 3100, "base": 0.76}]
            self.assertFalse(project(current, [invoice()], candidate, 4100, supported))
            self.assertTrue(project(current, [invoice()], candidate, 4100, supported, True))
            self.assertFalse(project(current, [invoice("Bank", "KHQR", "Bank")],
                candidate, 4100, supported, True))
            self.assertFalse(project(current, [invoice("Other Cash")], candidate, 4100, supported, True))
            # Five sales create a two-cent difference, outside the existing
            # closing hook's verified one-cent cash bound.
            self.assertFalse(project(current, [invoice() for _ in range(4)], candidate,
                4100, supported, True))

    def test_khr_consolidation_projection(self):
        for script in (*SCRIPTS, "bcn_pos_clearing_invoice_submit_guard.py"):
            supported = function(script, "profile_khr_invoice_supported")
            project = function(script, "profile_khr_projection")
            project.__globals__["frappe"].get_all = lambda *args, **kwargs: []
            def invoice(native, base, payments):
                return Row(currency="KHR", is_return=0, taxes=[], items=[Row(net_amount=native, base_net_amount=base)],
                           conversion_rate=1/4100, grand_total=native, net_total=native, rounded_total=native,
                           base_grand_total=base, base_net_total=base, base_rounded_total=base, payments=payments)
            first = invoice(4700, 1.15, [Row(mode_of_payment="Clearing", account="USD Clearing", amount=4700, base_amount=1.15)])
            candidate = [{"mode": "Clearing", "account": "USD Clearing", "native": 4700, "base": 1.15}]
            current = invoice(4700, 1.15, [])
            self.assertTrue(supported(current, 4100))
            self.assertTrue(project(current, [], candidate, 4100, supported))
            self.assertFalse(project(current, [first], candidate, 4100, supported))
            direct = [{"mode": "Cash KHR", "account": "Cash", "native": 2050, "base": 0.5},
                      {"mode": "KHQR", "account": "Bank", "native": 2650, "base": 0.65}]
            self.assertTrue(project(current, [], direct, 4100, supported))
            self.assertFalse(project(current, [first], direct, 4100, supported))
            exact = invoice(4100, 1, [Row(mode_of_payment="Clearing", account="USD Clearing", amount=4100, base_amount=1)])
            self.assertTrue(project(current, [exact], candidate, 4100, supported))


class ProfileSplitClosingGuardTest(unittest.TestCase):
    def run_guard(self, wrong=False):
        opening = Row(name="OPEN", balance_details=[
            Row(mode_of_payment="ABA", opening_amount=0),
            Row(mode_of_payment="KHQR", opening_amount=0)])
        source = Row(name="SPLIT", currency="USD", change_amount=0, payments=[
            Row(mode_of_payment="BCN POS Clearing", amount=100, base_amount=100)],
            custom_bcn_tender_details=json.dumps({
                "strategy": "bcn_mixed_currency_v1", "profile_split_version": 2,
                "opening_entry": "OPEN", "journal_entry": "JV",
                "split_net": {"ABA": 80, "KHQR": 82000},
                "split_modes": {"ABA": {"currency": "USD", "account": "ABA Bank"},
                                "KHQR": {"currency": "KHR", "account": "KHQR Bank"}}
            }))
        docs = {"OPEN": opening, "SPLIT": source}
        frappe = Row(get_doc=lambda dt, name: docs[name],
                     db=Row(exists=lambda dt, filters: filters["name"] == "JV"),
                     utils=Row(flt=flt), throw=reject)
        snapshot = {"version": 2, "opening_entry": "OPEN", "mixed_cash": {
            "invoice_refs": ["SPLIT"], "profile_cross_refs": ["SPLIT"], "clearing_base": 100,
            "profile_journal": {"ABA": {"currency": "USD", "account": "ABA Bank", "net": 80},
                                "KHQR": {"currency": "KHR", "account": "KHQR Bank", "net": 82000}}},
            "rows": [{"mode_of_payment": "ABA", "currency": "USD", "opening_amount": 0, "expected_amount": 80},
                     {"mode_of_payment": "KHQR", "currency": "KHR", "opening_amount": 0, "expected_amount": 82000}],
            "counted_native": {"ABA": 80, "KHQR": 81999 if wrong else 82000}}
        closing = Row(pos_opening_entry="OPEN", pos_invoices=[Row(pos_invoice="SPLIT")],
                      payment_reconciliation=[Row(mode_of_payment="BCN POS Clearing", opening_amount=0,
                         expected_amount=100, closing_amount=100, difference=0)],
                      custom_bcn_cash_snapshot=json.dumps(snapshot))
        exec((ROOT / "docs" / "bcn_pos_clearing_closing_guard.py").read_text(),
             {"frappe": frappe, "doc": closing, "json": json})

    def test_signed_drawer_change_closing(self):
        opening = Row(name="OPEN", balance_details=[Row(mode_of_payment="Cash USD", opening_amount=0),
            Row(mode_of_payment="Cash KHR", opening_amount=0.49)],
            custom_bcn_native_cash_snapshot=json.dumps({"native_opening": 2000}))
        detail = {"strategy": "bcn_mixed_currency_v1", "profile_split_version": 2,
                  "drawer_change_version": 1, "change_mode": "Cash KHR",
                  "opening_entry": "OPEN", "journal_entry": "JV",
                  "split_modes": {"Cash USD": {"currency": "USD", "account": "USD", "type": "Cash"},
                                  "Cash KHR": {"currency": "KHR", "account": "KHR", "type": "Cash"}},
                  "split_net": {"Cash USD": 1, "Cash KHR": -1000}}
        source = Row(name="INV", currency="KHR", payments=[Row(mode_of_payment="BCN POS Clearing", amount=3100, base_amount=0.76)],
                     custom_bcn_tender_details=json.dumps(detail))
        docs = {"OPEN": opening, "INV": source}
        frappe = Row(get_doc=lambda dt, name: docs[name],
                     db=Row(exists=lambda dt, filters: filters["name"] == "JV"),
                     utils=Row(flt=flt), throw=reject)
        snapshot = {"version": 2, "opening_entry": "OPEN", "mixed_cash": {
            "invoice_refs": ["INV"], "profile_cross_refs": ["INV"], "clearing_base": 0.76,
            "profile_journal": {"Cash USD": {"currency": "USD", "account": "USD", "net": 1},
                                "Cash KHR": {"currency": "KHR", "account": "KHR", "net": -1000}}},
            "rows": [{"mode_of_payment": "Cash USD", "currency": "USD", "opening_amount": 0, "expected_amount": 1},
                     {"mode_of_payment": "Cash KHR", "currency": "KHR", "opening_amount": 2000, "expected_amount": 1000}],
            "counted_native": {"Cash USD": 1, "Cash KHR": 1000}}
        closing = Row(pos_opening_entry="OPEN", pos_invoices=[Row(pos_invoice="INV")],
                      payment_reconciliation=[Row(mode_of_payment="BCN POS Clearing", opening_amount=0,
                          expected_amount=0.76, closing_amount=0.76, difference=0)],
                      custom_bcn_cash_snapshot=json.dumps(snapshot))
        script = (ROOT / "docs" / "bcn_pos_clearing_closing_guard.py").read_text()
        exec(script, {"frappe": frappe, "json": json}, {"doc": closing})
        snapshot["counted_native"]["Cash KHR"] = 2000
        closing.custom_bcn_cash_snapshot = json.dumps(snapshot)
        with self.assertRaises(Rejected):
            exec(script, {"frappe": frappe, "json": json}, {"doc": closing})

    def test_profile_modes_close_without_named_cash_modes(self):
        self.run_guard()

    def test_profile_counts_must_match(self):
        with self.assertRaises(Rejected):
            self.run_guard(wrong=True)

if __name__ == "__main__":
    unittest.main()

