#!/usr/bin/env python3
"""Generates and signs the Apple Shortcut 'Antigravity.shortcut' for Apple Watch & iPhone."""
import plistlib
import subprocess
import sys
from pathlib import Path

HOST = sys.argv[1] if len(sys.argv) > 1 else "mac.local:17389"
OUT_DIR = Path(__file__).resolve().parent
UNSIGNED_PATH = OUT_DIR / "Antigravity_unsigned.shortcut"
SIGNED_PATH = OUT_DIR / "Antigravity.shortcut"

UUID_LIST = "11111111-1111-4111-8111-111111111101"
UUID_DICT = "11111111-1111-4111-8111-111111111102"
UUID_PICK = "11111111-1111-4111-8111-111111111103"
UUID_ASK  = "11111111-1111-4111-8111-111111111104"
UUID_SEND = "11111111-1111-4111-8111-111111111105"
UUID_MSG  = "11111111-1111-4111-8111-111111111106"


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


workflow = {
    "WFWorkflowClientVersion": "2605.0.5",
    "WFWorkflowMinimumClientVersion": 900,
    "WFWorkflowMinimumClientVersionString": "900",
    "WFWorkflowIcon": {
        "WFWorkflowIconStartColor": 4274264319,  # Cyan/Blue
        "WFWorkflowIconGlyphNumber": 61440,
    },
    "WFWorkflowImportQuestions": [],
    "WFWorkflowInputContentItemClasses": [
        "WFStringContentItem",
    ],
    "WFWorkflowOutputContentItemClasses": [],
    "WFWorkflowTypes": [
        "Watch",
        "NCWidget",
    ],
    "WFWorkflowActions": [
        # 1. GET /api/shortcuts/list
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
            "WFWorkflowActionParameters": {
                "UUID": UUID_LIST,
                "WFURL": f"http://{HOST}/api/shortcuts/list",
                "WFHTTPMethod": "GET",
            },
        },
        # 2. Parse JSON into Dictionary
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.detect.dictionary",
            "WFWorkflowActionParameters": {
                "UUID": UUID_DICT,
                "WFInput": action_output_var(UUID_LIST, "Contents of URL"),
            },
        },
        # 3. Choose chat from list (displays keys, returns value "chatId|projectId")
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.choosefromlist",
            "WFWorkflowActionParameters": {
                "UUID": UUID_PICK,
                "WFInput": action_output_var(UUID_DICT, "Dictionary"),
                "WFChooseFromListActionPrompt": "Choose an Antigravity chat",
            },
        },
        # 4. Ask for voice / text input
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.ask",
            "WFWorkflowActionParameters": {
                "UUID": UUID_ASK,
                "WFAskActionPrompt": "Dictate a message to the chat",
                "WFInputType": "Text",
            },
        },
        # 5. POST /api/shortcuts/send
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
            "WFWorkflowActionParameters": {
                "UUID": UUID_SEND,
                "WFURL": f"http://{HOST}/api/shortcuts/send",
                "WFHTTPMethod": "POST",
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
            },
        },
        # 6. Extract "message" from JSON response
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.getvalueforkey",
            "WFWorkflowActionParameters": {
                "UUID": UUID_MSG,
                "WFInput": action_output_var(UUID_SEND, "Contents of URL"),
                "WFDictionaryKey": "message",
            },
        },
        # 7. Show confirmation notification
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.notification",
            "WFWorkflowActionParameters": {
                "WFNotificationActionTitle": "Antigravity",
                "WFNotificationActionBody": token_string_with_var(UUID_MSG, "Dictionary Value"),
            },
        },
    ],
}

with open(UNSIGNED_PATH, "wb") as f:
    plistlib.dump(workflow, f, fmt=plistlib.FMT_BINARY)

subprocess.run(
    [
        "shortcuts",
        "sign",
        "--mode",
        "anyone",
        "--input",
        str(UNSIGNED_PATH),
        "--output",
        str(SIGNED_PATH),
    ],
    check=True,
)
UNSIGNED_PATH.unlink(missing_ok=True)
print(f"Signed shortcut created at: {SIGNED_PATH}")
