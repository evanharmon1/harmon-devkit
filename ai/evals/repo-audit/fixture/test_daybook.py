import unittest

from daybook import title


class DaybookTests(unittest.TestCase):
    def test_english(self):
        self.assertEqual(title("en"), "New entry")

    def test_french(self):
        self.assertEqual(title("fr"), "Nouvelle entrée")
