# Builds Junior's Apple Shortcuts (unsigned). CI signs them on macOS.
# The device token is asked once on import (never stored in the repo).
import plistlib, uuid

URL = "https://glvdqdsxcwhynyljdjbm.supabase.co/functions/v1/junior"
OBJ = "￼"
TOKEN_Q = "הדבק כאן את הקוד של ג'וניור (מתחיל ב-jr_). מקבלים אותו בטלגרם: תכתוב לג'וניור 'קוד לשעון'"


def U():
    return str(uuid.uuid4()).upper()


def ref(out_uuid, name):
    return {"Value": {"string": OBJ, "attachmentsByRange": {"{0, 1}": {
        "OutputUUID": out_uuid, "Type": "ActionOutput", "OutputName": name}}},
        "WFSerializationType": "WFTextTokenString"}


def var(out_uuid, name):   # variable used as a whole parameter (not inside text)
    return {"Value": {"OutputUUID": out_uuid, "Type": "ActionOutput", "OutputName": name},
            "WFSerializationType": "WFTextTokenAttachment"}


def txt(s):
    return {"Value": {"string": s}, "WFSerializationType": "WFTextTokenString"}


def dict_field(items):
    return {"Value": {"WFDictionaryFieldValueItems": [
        {"WFItemType": 0, "WFKey": txt(k), "WFValue": v} for k, v in items]},
        "WFSerializationType": "WFDictionaryFieldValue"}


def token_action(u):
    return {"WFWorkflowActionIdentifier": "is.workflow.actions.gettext",
            "WFWorkflowActionParameters": {"UUID": u, "WFTextActionText": ""}}


def post(u, tok, fields):
    return {"WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
            "WFWorkflowActionParameters": {
                "UUID": u, "WFURL": URL, "WFHTTPMethod": "POST", "ShowHeaders": True,
                "WFHTTPHeaders": dict_field([("x-junior-token", ref(tok, "Text"))]),
                "WFHTTPBodyType": "JSON", "WFJSONValues": dict_field(fields)}}


def speak(src, name="Contents of URL"):
    return {"WFWorkflowActionIdentifier": "is.workflow.actions.speaktext",
            "WFWorkflowActionParameters": {"WFText": ref(src, name), "WFSpeakTextLanguage": "he-IL",
                                           "WFSpeakTextWait": True}}


def wf(actions, types, color, glyph):
    return {
        "WFWorkflowClientVersion": "2605.0.5",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowIcon": {"WFWorkflowIconStartColor": color, "WFWorkflowIconGlyphNumber": glyph},
        "WFWorkflowTypes": types,
        "WFWorkflowInputContentItemClasses": [],
        "WFWorkflowHasShortcutInputVariables": False,
        "WFWorkflowActions": actions,
        "WFWorkflowImportQuestions": [{
            "ActionIndex": 0, "Category": "Parameter", "ParameterKey": "WFTextActionText",
            "Text": TOKEN_Q, "DefaultValue": ""}],
    }


def junior():
    """Talk to Junior: up to 4 back-and-forth turns. Ends on silence or 'תודה / זהו / די'."""
    tok, dev, rep, dic, get = U(), U(), U(), U(), U()
    acts = [
        token_action(tok),
        {"WFWorkflowActionIdentifier": "is.workflow.actions.getdevicedetails",
         "WFWorkflowActionParameters": {"UUID": dev, "WFDeviceDetail": "Device Model"}},
        {"WFWorkflowActionIdentifier": "is.workflow.actions.repeat.count",
         "WFWorkflowActionParameters": {"GroupingIdentifier": rep, "WFControlFlowMode": 0, "WFRepeatCount": 4}},
        {"WFWorkflowActionIdentifier": "is.workflow.actions.dictatetext",
         "WFWorkflowActionParameters": {"UUID": dic, "WFSpeechLanguage": "he-IL",
                                        "WFDictateTextStopListening": "After Pause"}},
    ]
    for word in ["תודה", "זהו", "די"]:
        g = U()
        acts += [
            {"WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
             "WFWorkflowActionParameters": {"GroupingIdentifier": g, "WFControlFlowMode": 0,
                                            "WFCondition": 99, "WFConditionalActionString": word,
                                            "WFInput": {"Type": "Variable", "Variable": var(dic, "Dictated Text")}}},
            {"WFWorkflowActionIdentifier": "is.workflow.actions.exit", "WFWorkflowActionParameters": {}},
            {"WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
             "WFWorkflowActionParameters": {"GroupingIdentifier": g, "WFControlFlowMode": 2}},
        ]
    acts += [
        post(get, tok, [("text", ref(dic, "Dictated Text")), ("channel", ref(dev, "Device Model"))]),
        speak(get),
        {"WFWorkflowActionIdentifier": "is.workflow.actions.repeat.count",
         "WFWorkflowActionParameters": {"GroupingIdentifier": rep, "WFControlFlowMode": 2}},
    ]
    return wf(acts, ["Watch", "NCWidget"], 463140863, 59511)


def driving(on):
    tok, get = U(), U()
    acts = [token_action(tok), post(get, tok, [("mode", txt("driving" if on else "normal")), ("channel", txt("car"))])]
    if on:
        acts.append(speak(get))
    return wf(acts, [], 4282601983 if on else 3031607807, 59460)


for name, w in [("junior", junior()), ("driving-on", driving(True)), ("driving-off", driving(False))]:
    with open(f"{name}.shortcut", "wb") as f:
        plistlib.dump(w, f, fmt=plistlib.FMT_BINARY)
    print("built", name)
