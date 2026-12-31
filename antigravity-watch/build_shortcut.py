#!/usr/bin/env python3
"""Generates and signs Apple Shortcuts ('Antigravity.shortcut' & 'AntigravityActionButton.shortcut')
with Bearer auth and Tailscale / 24/7 Cloud failover support (zero hardcoded secrets in Git)."""
import argparse
import os
import plistlib
import subprocess
from pathlib import Path

# Mirrors `ProductName.display` in Shared/Logic/ProductName.swift, see tests/test_product_name.py.
PRODUCT_NAME = "Agentwhistle"
OUT_DIR = Path(__file__).resolve().parent

UUID_LIST = "11111111-1111-4111-8111-111111111101"
UUID_DICT = "11111111-1111-4111-8111-111111111102"
UUID_PICK = "11111111-1111-4111-8111-111111111103"
UUID_ASK = "11111111-1111-4111-8111-111111111104"
UUID_SEND = "11111111-1111-4111-8111-111111111105"
UUID_MSG = "11111111-1111-4111-8111-111111111106"


def normalize_base(raw: str) -> str:
    clean = raw.strip().rstrip("/")
    if not clean:
        return ""
    if clean.startswith("http://") or clean.startswith("https://"):
        return clean
    is_local = (
        clean.startswith("127.")
        or clean.startswith("100.")
        or clean.startswith("192.168.")
        or clean.startswith("10.")
        or ".local" in clean
        or ".ts.net" in clean
    )
    return f"http://{clean}" if is_local else f"https://{clean}"


def action_output_var(uuid: str, name: str) -> dict:
    return {
        "Value": {
            "OutputName": name,
            "OutputUUID": uuid,
            "Type": "ActionOutput",
        },
        "WFSerializationType": "WFTextTokenAttachment",
    }


def token_string_with_var(uuid: str, name: str) -> dict:
    return {
        "Value": {
            "attachmentsByRange": {
                "{0, 1}": {
                    "OutputName": name,
                    "OutputUUID": uuid,
                    "Type": "ActionOutput",
                }
            },
            "string": "\ufffc",
        },
        "WFSerializationType": "WFTextTokenString",
    }


def make_headers_field(token: str) -> dict:
    if not token:
        return {}
    return {
        "WFHTTPHeaders": {
            "Value": {
                "WFDictionaryFieldValueItems": [
                    {
                        "WFItemType": 0,
                        "WFKey": {
                            "Value": {"string": "Authorization"},
                            "WFSerializationType": "WFTextTokenString",
                        },
                        "WFValue": {
                            "Value": {"string": f"Bearer {token}"},
                            "WFSerializationType": "WFTextTokenString",
                        },
                    }
                ]
            },
            "WFSerializationType": "WFDictionaryFieldValue",
        }
    }


def sign_workflow(workflow: dict, output_name: str) -> Path:
    unsigned_path = OUT_DIR / f".unsigned_{output_name}"
    signed_path = OUT_DIR / output_name
    with open(unsigned_path, "wb") as f:
        plistlib.dump(workflow, f, fmt=plistlib.FMT_BINARY)
    subprocess.run(
        [
            "shortcuts",
            "sign",
            "--mode",
            "anyone",
            "--input",
            str(unsigned_path),
            "--output",
            str(signed_path),
        ],
        check=True,
    )
    unsigned_path.unlink(missing_ok=True)
    return signed_path


def build_watch_voice_shortcut(base_url: str, token: str) -> dict:
    headers = make_headers_field(token)
    list_params = {
        "UUID": UUID_LIST,
        "WFURL": f"{base_url}/api/shortcuts/list",
        "WFHTTPMethod": "GET",
        "ShowHeaders": bool(token),
        **headers,
    }
    send_params = {
        "UUID": UUID_SEND,
        "WFURL": f"{base_url}/api/shortcuts/send",
        "WFHTTPMethod": "POST",
        "ShowHeaders": bool(token),
        **headers,
        "WFHTTPBodyType": "JSON",
        "WFJSONValues": {
            "Value": {
                "WFDictionaryFieldValueItems": [
                    {
                        "WFItemType": 0,
                        "WFKey": {
                            "Value": {"string": "target"},
                            "WFSerializationType": "WFTextTokenString",
                        },
                        "WFValue": token_string_with_var(UUID_PICK, "Chosen Item"),
                    },
                    {
                        "WFItemType": 0,
                        "WFKey": {
                            "Value": {"string": "text"},
                            "WFSerializationType": "WFTextTokenString",
                        },
                        "WFValue": token_string_with_var(UUID_ASK, "Provided Input"),
                    },
                ]
            },
            "WFSerializationType": "WFDictionaryFieldValue",
        },
    }
    return {
        "WFWorkflowClientVersion": "2605.0.5",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowIcon": {
            "WFWorkflowIconStartColor": 4274264319,
            "WFWorkflowIconGlyphNumber": 61440,
        },
        "WFWorkflowImportQuestions": [],
        "WFWorkflowInputContentItemClasses": ["WFStringContentItem"],
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": ["Watch", "NCWidget", "ActionExtension"],
        "WFWorkflowActions": [
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
                "WFWorkflowActionParameters": list_params,
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.detect.dictionary",
                "WFWorkflowActionParameters": {
                    "UUID": UUID_DICT,
                    "WFInput": action_output_var(UUID_LIST, "Contents of URL"),
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.choosefromlist",
                "WFWorkflowActionParameters": {
                    "UUID": UUID_PICK,
                    "WFInput": action_output_var(UUID_DICT, "Dictionary"),
                    "WFChooseFromListActionPrompt": "Choose a chat",
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.ask",
                "WFWorkflowActionParameters": {
                    "UUID": UUID_ASK,
                    "WFAskActionPrompt": "Dictate a message to the chat",
                    "WFInputType": "Text",
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
                "WFWorkflowActionParameters": send_params,
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.getvalueforkey",
                "WFWorkflowActionParameters": {
                    "UUID": UUID_MSG,
                    "WFInput": action_output_var(UUID_SEND, "Contents of URL"),
                    "WFDictionaryKey": "message",
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.notification",
                "WFWorkflowActionParameters": {
                    "WFNotificationActionTitle": PRODUCT_NAME,
                    "WFNotificationActionBody": token_string_with_var(UUID_MSG, "Dictionary Value"),
                },
            },
        ],
    }


def build_action_button_router_shortcut() -> dict:
    """Context-aware iPhone Action Button shortcut triggering antigravity-remote://smart-action."""
    return {
        "WFWorkflowClientVersion": "2605.0.5",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowIcon": {
            "WFWorkflowIconStartColor": 4294934527,
            "WFWorkflowIconGlyphNumber": 59722,
        },
        "WFWorkflowImportQuestions": [],
        "WFWorkflowInputContentItemClasses": ["WFStringContentItem"],
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": ["Watch", "NCWidget"],
        "WFWorkflowActions": [
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.openurl",
                "WFWorkflowActionParameters": {
                    "WFInput": "antigravity-remote://smart-action",
                },
            }
        ],
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=f"Build signed {PRODUCT_NAME} Shortcuts for iPhone & Apple Watch.")
    parser.add_argument("host", nargs="?", default=os.environ.get("BRIDGE_URL", "mac.local:17389"))
    parser.add_argument("--token", default=os.environ.get("BRIDGE_AUTH_TOKEN", ""), help="Optional Bearer token")
    args = parser.parse_args()

    base_url = normalize_base(args.host)
    p1 = sign_workflow(build_watch_voice_shortcut(base_url, args.token.strip()), "Antigravity.shortcut")
    p2 = sign_workflow(build_action_button_router_shortcut(), "AntigravityActionButton.shortcut")
    print(f"Signed shortcuts created:\n  - {p1}\n  - {p2}")


if __name__ == "__main__":
    main()
