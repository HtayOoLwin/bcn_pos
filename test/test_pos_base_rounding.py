"""Regression checks for the Server Script's base rounding gate, without Frappe.

Run: python -m unittest discover -s test -p test_pos_base_rounding.py
ERPNext integration and POS Closing Entry still require a test site.
"""
from pathlib import Path
from types import SimpleNamespace
import textwrap
import unittest


class Doc(SimpleNamespace):
    def get(self, key, default=None):
        return getattr(self, key, default)


class Rejected(Exception):
    pass


def flt(value, precision=None):
    value = float(value or 0)
    return round(value, precision) if precision is not None else value


def reject(message):
    raise Rejected(message)


def check(script, amounts=(3100, 7200, 41000, 24600, 16400),
          currency="KHR", rate=4100, conversion=0.000243902,
          with_tax=False, with_discount=False, missing_account=False,
          corrupt_line=False, invoice_base=None):
    rows = [Doc(item_code=str(i), qty=1, amount=a, net_amount=a,
                base_amount=flt(a * conversion, 2),
                base_net_amount=flt(a * conversion, 2),
                discount_percentage=0, discount_amount=0)
            for i, a in enumerate(amounts)]
    base = flt(sum(row.base_amount for row in rows), 2)
    if invoice_base is not None:
        base = invoice_base
    if corrupt_line:
        rows[0].base_amount += 0.01
    total = sum(amounts)
    invoice = Doc(items=rows, taxes=[Doc()] if with_tax else [],
                  discount_amount=1 if with_discount else 0,
                  rounding_adjustment=0, base_rounding_adjustment=0,
                  total=total, net_total=total, grand_total=total, rounded_total=total,
                  base_net_total=base, base_grand_total=base, base_rounded_total=base)
    def get_value(doctype, name, fields, as_dict=False):
        if doctype == "Company":
            return Doc(round_off_account="" if missing_account else "Round Off",
                       round_off_cost_center="Main")
        if doctype == "Account":
            return Doc(company="Test", account_currency="USD", root_type="Expense",
                       is_group=0, disabled=0)
        if doctype == "Cost Center":
            return Doc(company="Test", is_group=0)
        raise AssertionError(doctype)
    frappe = Doc(utils=Doc(flt=flt, cint=lambda x: int(x or 0)),
                 db=Doc(get_value=get_value), throw=reject)
    profile = Doc(company="Test")
    source = (Path(__file__).resolve().parents[1] / "docs" / script).read_text()
    start = source.index("    # Selling prices and invoice amounts")
    end = source.index("    modes = []", start)
    # Exercise the actual guard and diagnostic from both deployed scripts.
    env = dict(invoice=invoice, frappe=frappe, currency=currency, rate=rate,
               conversion=conversion, total=total, profile=profile,
               precision=0 if currency == "KHR" else 2, request_id="test",
               json=__import__("json"))
    exec(textwrap.dedent(source[start:end]), env)
    return env


class BaseRoundingTest(unittest.TestCase):
    scripts = ("bcn_pos_sync_offline_sales.py", "bcn_pos_complete_payment.py")

    def test_reported_khr_sale(self):
        for script in self.scripts:
            with self.subTest(script=script):
                result = check(script)
                self.assertEqual(result["total"], 92300)
                self.assertEqual(result["base_total"], 22.51)
                self.assertEqual(result["invoice_base_total"], 22.52)
                self.assertEqual(result["base_rounding_difference"], 0.01)
                self.assertEqual(result["round_off_account"], "Round Off")
                self.assertEqual(result["invoice"].grand_total, 92300)
                self.assertEqual(result["invoice"].base_grand_total, 22.52)

    def test_exact_normal_currency_amounts(self):
        for script in self.scripts:
            with self.subTest(script=script):
                self.assertEqual(check(script, amounts=(41000,))["base_total"], 10)
                self.assertEqual(check(script, amounts=(12.34,), currency="USD",
                                       conversion=1)["base_total"], 12.34)
                self.assertEqual(check(script, amounts=(41000,),
                                       missing_account=True)["base_total"], 10)

    def test_unsafe_cases_rejected(self):
        for script in self.scripts:
            for params in (
                {"with_tax": True}, {"with_discount": True},
                {"missing_account": True}, {"corrupt_line": True},
                {"invoice_base": 22.53}, {"rate": 4200},
            ):
                with self.subTest(script=script, params=params):
                    with self.assertRaises(Rejected):
                        check(script, **params)


if __name__ == "__main__":
    unittest.main()
