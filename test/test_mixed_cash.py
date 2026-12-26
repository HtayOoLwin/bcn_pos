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

if __name__ == "__main__":
    unittest.main()
