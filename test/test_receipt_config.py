import ast
import sqlite3
import re
import unittest
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "docs" / "bcn_pos_receipt_config.py"


class Row(dict):
    __getattr__ = dict.__getitem__

    def check_permission(self, _):
        if self.get("denied"):
            raise PermissionError("denied")


class ReceiptConfigTest(unittest.TestCase):
    def run_api(self, user="cashier", assigned=True, disabled=False,
                denied=False, logo="/files/logo.png"):
        profile = Row(name="Shop2", company="Super D", disabled=disabled,
                      applicable_for_users=[Row(user="cashier" if assigned else "other")],
                      print_format="80mm")
        company = Row(company_name="Super D", modified="2026-12-28",
                      phone_no="123", tax_id="TAX", company_logo=logo, denied=denied)
        def get_doc(doctype, name):
            return {"POS Profile": profile, "Company": company}[doctype]
        def reject(message):
            raise PermissionError(message)
        frappe = SimpleNamespace(session=Row(user=user), form_dict=Row(pos_profile="Shop2"),
                                 get_doc=get_doc, throw=reject, response={},
                                 db=SimpleNamespace(get_value=lambda *_: "2026-12-28"))
        exec(compile(ast.parse(SCRIPT.read_text()), str(SCRIPT), "exec"), {"frappe": frappe}, {})
        return frappe.response["message"]

    def test_receipt_configuration(self):
        data = self.run_api()
        self.assertEqual(data["renderer"], "bcn_thermal_v1")
        self.assertEqual(data["print_format"], "80mm")
        self.assertEqual(data["logo_path"], "/files/logo.png")
        self.assertEqual(data["tax_id"], "TAX")
        self.assertNotIn("html", data)

    def test_permission_scope(self):
        for kwargs in ({"user": "Guest"}, {"assigned": False}, {"disabled": True}, {"denied": True}):
            with self.subTest(kwargs=kwargs), self.assertRaises(PermissionError):
                self.run_api(**kwargs)

    def test_external_logo_omitted(self):
        self.assertEqual(self.run_api(logo="https://example.com/logo.png")["logo_path"], "")


class ReceiptArchiveTest(unittest.TestCase):
    def test_scope_and_immutable_archive(self):
        script = (ROOT / "lib/features/pos/offline_sale_store.dart").read_text()
        db = sqlite3.connect(":memory:")
        for sql in re.findall(r"CREATE TABLE IF NOT EXISTS offline_(?:sales|receipt_config|receipt_pdf) \([^']+\)", script):
            db.execute(sql)
        db.execute("INSERT INTO offline_sales VALUES (?,?,?,?,?,?,NULL,NULL)",
                   ("site/user/company/shop", "id", "shift", "now", "{}", "Pending"))
        sql = re.search(r"INSERT OR IGNORE INTO offline_receipt_pdf[^']+", script).group()
        scope = "site/user/company/shop"
        db.execute(sql, [scope, "id", 80, "original", b"%PDF-original", scope, "id"])
        db.execute(sql, [scope, "id", 80, "original", b"%PDF-replacement", scope, "id"])
        db.execute(sql, ["other-scope", "id", 80, "original", b"%PDF-other", "other-scope", "id"])
        db.execute(sql, [scope, "missing", 80, "original", b"%PDF-missing", scope, "missing"])
        db.execute(sql, [scope, "id", 80, "copy:INV-1", b"%PDF-copy", scope, "id"])
        rows = db.execute("SELECT variant,pdf FROM offline_receipt_pdf ORDER BY variant").fetchall()
        self.assertEqual(rows, [("copy:INV-1", b"%PDF-copy"), ("original", b"%PDF-original")])
        db.execute("UPDATE offline_sales SET status='Synced' WHERE request_id='id'")
        self.assertEqual(db.execute("SELECT COUNT(*) FROM offline_receipt_pdf").fetchone()[0], 2)
        config_sql = re.search(r"INSERT OR REPLACE INTO offline_receipt_config[^']+", script).group()
        db.execute(config_sql, (scope, '{"version":1}'))
        db.execute(config_sql, ("other-scope", '{"version":2}'))
        self.assertEqual(db.execute("SELECT payload FROM offline_receipt_config WHERE scope=?", (scope,)).fetchone()[0], '{"version":1}')


if __name__ == "__main__":
    unittest.main()
