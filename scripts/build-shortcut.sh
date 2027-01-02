#!/bin/bash
# 生成可以直接导入 iPhone 的快捷指令：“同步短信验证码”（包含收到信息时的触发条件）和“同步剪贴板”（循环运行）。
# 用法：scripts/build-shortcut.sh [App 的包名] [输出目录]
# 侧载工具改写过包名时，需要传入改写后的包名，否则快捷指令找不到“韵”的动作。
# 只能在 macOS 27 或更高版本上运行：旧系统签名时会丢掉触发条件。签名需要联网。
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
bundle=${1:-dev.sor85.rime}
output=${2:-$root/Shortcuts}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

python3 - "$bundle" "$work" <<'PY'
import plistlib, sys, uuid

bundle, output = sys.argv[1:]


def identifier(name):
    return str(uuid.uuid5(uuid.NAMESPACE_URL, f"{bundle}/{name}")).upper()


def trigger(word):
    """信息内容包含 word 时运行。"""
    return {
        "WFTriggerIdentifier": "WFMessageTrigger",
        "WFTriggerUUID": identifier("trigger/" + word),
        "WFTriggerSerializedParameters": {"WFMessageConditions": {
            "WFSerializationType": "WFContentPredicateTableTemplate",
            "Value": {
                "WFActionParameterFilterPrefix": 1,
                "WFContentPredicateBoundedDate": False,
                "WFActionParameterFilterTemplates": [
                    {"Property": "Message", "Operator": 1, "Removable": False, "Values": {"Text": word}},
                ],
            },
        }},
    }


def variable(name):
    return {"Type": "Variable", "VariableName": name}


def result(name):
    """前面某个动作的结果，name 是它的标识。"""
    return {"Type": "ActionOutput", "OutputUUID": identifier(name), "OutputName": name}


def attachment(value):
    return {"WFSerializationType": "WFTextTokenAttachment", "Value": value}


def text(string, *values):
    """string 中的每个 ￼ 依次换成 values。"""
    positions = [index for index, character in enumerate(string) if character == "￼"]
    return {"WFSerializationType": "WFTextTokenString", "Value": {
        "string": string,
        "attachmentsByRange": {f"{{{position}, 1}}": value for position, value in zip(positions, values, strict=True)},
    }}


def action(kind, name=None, **parameters):
    if name:
        parameters["UUID"] = identifier(name)
    return {"WFWorkflowActionIdentifier": "is.workflow.actions." + kind, "WFWorkflowActionParameters": parameters}


def intent(kind, name, **parameters):
    return {
        "WFWorkflowActionIdentifier": f"{bundle}.{kind}",
        "WFWorkflowActionParameters": {
            "UUID": identifier(name),
            # 重签名后的团队 ID 各不相同，这里只能填占位值。
            "AppIntentDescriptor": {
                "TeamIdentifier": "0000000000", "BundleIdentifier": bundle,
                "Name": "韵", "AppIntentIdentifier": kind,
            },
            **parameters,
        },
    }


def block(kind, name, body, otherwise=None, **parameters):
    """成对出现的动作，例如“如果”和“重复”。"""
    def part(mode, **extra):
        return action(kind, GroupingIdentifier=identifier("group/" + name), WFControlFlowMode=mode, **extra)
    middle = [] if otherwise is None else [part(1), *otherwise]
    return [part(0, **parameters), *body, *middle, part(2)]


def condition(name, value, code, body, otherwise=None, **parameters):
    return block("conditional", name, body, otherwise, WFCondition=code,
                 WFInput={"Type": "Variable", "Variable": attachment(value)}, **parameters)


def assign(name, value):
    return action("setvariable", WFVariableName=name, WFInput=attachment(value))


HAS_VALUE, CONTAINS = 100, 99

# 类型名称随系统语言变化，所以先取得文字和多信息文本在本机上的名称，再与剪贴板比较。
clipboard_actions = [
    action("gettext", "文字样本", WFTextActionText="sample"),
    action("getitemtype", "文字的类型", WFInput=attachment(result("文字样本"))),
    action("gettext", "多信息文本样本", WFTextActionText="sample.rtf"),
    action("getitemtype", "多信息文本的类型", WFInput=attachment({
        **result("多信息文本样本"),
        "Aggrandizements": [{"Type": "WFCoercionVariableAggrandizement", "CoercionItemClass": "WFRichTextContentItem"}],
    })),
    action("gettext", "可同步的类型", WFTextActionText=text("￼\n￼\nURL", result("文字的类型"), result("多信息文本的类型"))),
    action("gettext", "空", WFTextActionText=""),
    # 内外两层共约 10 小时，实际会先被锁屏中断。
    *block("repeat.count", "外层循环", [
        *block("repeat.count", "循环", [
            assign("文字", result("空")),
            assign("其他内容", result("空")),
            action("getclipboard", "剪贴板"),
            *condition("剪贴板有内容", result("剪贴板"), HAS_VALUE, [
                action("getitemtype", "剪贴板的类型", WFInput=attachment(result("剪贴板"))),
                *condition("是文字", result("可同步的类型"), CONTAINS, [
                    assign("文字", result("剪贴板")),
                ], [
                    assign("其他内容", result("剪贴板的类型")),
                ], WFConditionalActionString=text("￼", result("剪贴板的类型"))),
            ]),
            intent("SyncClipboardIntent", "新内容",
                   text=text("￼", variable("文字")), other=text("￼", variable("其他内容"))),
            *condition("有新内容", result("新内容"), HAS_VALUE, [
                action("setclipboard", WFInput=attachment(result("新内容"))),
            ]),
            action("delay", WFDelayTime=1),
            # “重复”会收集每一轮最后一个动作的结果，用“无内容”结尾避免占用的内存不断增加。
            action("nothing"),
        ], WFRepeatCount=3600),
    ], WFRepeatCount=10),
]

common = {
    "WFWorkflowClientVersion": "4000.0.0",
    "WFWorkflowMinimumClientVersion": 900,
    "WFWorkflowMinimumClientVersionString": "900",
    "WFWorkflowIcon": {"WFWorkflowIconStartColor": 463140863, "WFWorkflowIconGlyphNumber": 59771},
    "WFWorkflowImportQuestions": [],
    "WFWorkflowTypes": [],
    "WFQuickActionSurfaces": [],
    "WFWorkflowOutputContentItemClasses": [],
}
workflows = {"sync-sms-code": {
    **common,
    "WFWorkflowName": "同步短信验证码",
    "WFWorkflowInputContentItemClasses": ["WFMessageContentItem", "WFStringContentItem"],
    "WFWorkflowHasShortcutInputVariables": True,
    "WFWorkflowTriggers": [trigger(word) for word in ["码", "碼", "code"]],
    "WFWorkflowActions": [intent("SyncCodeIntent", "action", message=text("￼", {"Type": "ExtensionInput"}))],
}, "sync-clipboard": {
    **common,
    "WFWorkflowName": "同步剪贴板",
    "WFWorkflowInputContentItemClasses": [],
    "WFWorkflowHasShortcutInputVariables": False,
    "WFWorkflowActions": clipboard_actions,
}}
for name, workflow in workflows.items():
    with open(f"{output}/{name}.unsigned.shortcut", "wb") as file:
        plistlib.dump(workflow, file, fmt=plistlib.FMT_BINARY)
PY

mkdir -p "$output"
for name in sync-sms-code sync-clipboard; do
  shortcuts sign --mode anyone --input "$work/$name.unsigned.shortcut" --output "$work/$name.shortcut"
  mv "$work/$name.shortcut" "$output/$name.shortcut"
  chmod 644 "$output/$name.shortcut"
  echo "已生成：$output/$name.shortcut"
done
