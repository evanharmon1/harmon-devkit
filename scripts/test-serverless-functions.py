"""Exercise the shared JSON input contract at each Python handler entry point."""

import json
import runpy
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch


TEMPLATES = Path(__file__).resolve().parents[1] / "templates/serverlessFunctionTemplates"
lambda_handler = runpy.run_path(str(TEMPLATES / "awsLambda.py"))["lambda_handler"]
# Capture the object passed to Flask's jsonify without requiring a web server.
with patch.dict("sys.modules", {"flask": SimpleNamespace(jsonify=lambda value: value)}):
    calculate = runpy.run_path(str(TEMPLATES / "gcpFunction.py"))["calculate"]


def aws(body):
    response = lambda_handler({"body": body}, None)
    return response["statusCode"], json.loads(response["body"])


def gcp(body):
    # Flask's get_json(silent=True) returns None for absent or malformed JSON.
    try:
        parsed = json.loads(body) if body is not None else None
    except json.JSONDecodeError:
        parsed = None
    request = Mock()
    request.get_json.return_value = parsed
    response, status = calculate(request)
    request.get_json.assert_called_once_with(silent=True)
    return status, response


class CalculationContract(unittest.TestCase):
    def test_returns_sum_of_json_numbers(self):
        for handler in (aws, gcp):
            with self.subTest(handler=handler.__name__):
                status, response = handler('{"num1": 0, "num2": -1.5}')
                self.assertEqual(status, 200)
                self.assertEqual(response["result"], -1.5)

    def test_rejects_bad_input(self):
        for handler in (aws, gcp):
            for body in (
                None, "", "{", "null", "[]", '"abc"', "7", "false", "{}",
                '{"num1": 1}', '{"num1": null, "num2": 2}',
                '{"num1": "3", "num2": 2}', '{"num1": true, "num2": 2}',
                '{"num1": 2, "num2": false}',
            ):
                with self.subTest(handler=handler.__name__, body=body):
                    status, response = handler(body)
                    self.assertEqual(status, 400)
                    self.assertIsInstance(response["error"], str)


if __name__ == "__main__":
    unittest.main()
