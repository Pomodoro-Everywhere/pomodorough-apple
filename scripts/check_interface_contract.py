#!/usr/bin/env python3
"""Action-independent Apple interface/accessibility/localization contract checks."""
from __future__ import annotations

import json
import re
import sys
from collections import Counter
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]

VISIBLE_APIS = (
    "Text", "Label", "Button", "Toggle", "Picker", "Section", "TextField", "SecureField",
    "LabeledContent", "Link", "ProgressView", "ContentUnavailableView", "navigationTitle",
    "accessibilityLabel", "accessibilityValue", "accessibilityHint", "help", "alert",
    "confirmationDialog", "DisclosureGroup", "configurationDisplayName",
)
VISIBLE_CALL_START_RE = re.compile(
    rf"(?:\b(?:{'|'.join(VISIBLE_APIS)})|\.(?:{'|'.join(VISIBLE_APIS)}))\s*\(\s*"
    r"(?:(?:String|LocalizedStringResource)\s*\(\s*localized\s*:\s*)?"
)
LOCALIZED_RE = re.compile(
    r'(?:String|LocalizedStringResource)\s*\(\s*localized\s*:\s*"((?:\\.|[^"\\])*)"',
    re.DOTALL,
)
SWIFT_LITERAL_RE = re.compile(r'"((?:\\.|[^"\\])*)"', re.DOTALL)
CONTROL_BUTTON_RAW_RE = re.compile(r'controlButton\(\s*"', re.DOTALL)
A11Y_CONDITIONAL_CALL_RE = re.compile(
    r"\.(?:accessibilityLabel|accessibilityHint|accessibilityValue|help)\s*\("
)
LOCALIZED_LITERAL_STRIP_RE = re.compile(
    r'(?:String|LocalizedStringResource)\s*\(\s*localized\s*:\s*"(?:\\.|[^"\\])*"'
)
DEFAULTVALUE_LITERAL_STRIP_RE = re.compile(
    r'defaultValue\s*:\s*"(?:\\.|[^"\\])*"'
)
RAW_A11Y_BRANCH_RE = re.compile(r'[?:]\s*"')
TEXT_CONDITIONAL_CALL_RE = re.compile(r"\bText\s*\(")
RAW_TEXT_BRANCH_RE = re.compile(r'[?:]\s*"[^"]')
RAW_SYNC_A11Y_RES = (
    re.compile(r'\.accessibilityLabel\(\s*"Sync status,'),
    re.compile(r'\.accessibilityLabel\(\s*"Sync needs attention\.'),
    re.compile(r'\?\s*"Account,'),
)
PRINTF_RE = re.compile(r"%(?:(\d+)\$)?(?:[-+#0 ']*\d*(?:\.\d+)?)?(?:hh|h|ll|l|q|z|t|j)?(arg|[@diuoxXfFeEgGaAcCsSp])")
USER_VISIBLE_NAME_RE = re.compile(
    r"(?:title|label|message|description|detail|hint|status|summary|accessibility|spoken|compact|text)$",
    re.IGNORECASE,
)
TECHNICAL_NAME_RE = re.compile(r"(?:symbol|identifier|id|key|url|path|scheme|platform)$", re.IGNORECASE)
VAR_STRING_DECLARATION_RE = re.compile(
    r"\bvar\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*String\??\s*\{"
)
FUNC_STRING_DECLARATION_RE = re.compile(
    r"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*\([^{}]*\)\s*(?:async\s+)?(?:throws\s+)?->\s*String\??\s*\{"
)
TYPE_DECLARATION_RE = re.compile(
    r"\b(?:struct|class|enum|actor|protocol|extension)\s+"
    r"([A-Za-z_][A-Za-z0-9_]*(?:\s*\.\s*[A-Za-z_][A-Za-z0-9_]*)*)"
    r"\s*(?:(?::|\bwhere\b)[^{}]*)?\{"
)
# Exempt only these reviewed members from the computed-name heuristic. Explicit
# UI APIs and localization calls remain subject to catalog coverage everywhere.
LOG_ONLY_COMPUTED_MEMBERS = {
    ("Sources/AppModel.swift", "SyncFailureDiagnostics", "errorDescription"):
        "reportSyncBoundaryFailure sends this to OSLog/Sentry and rethrows the original error.",
    ("Sources/WorkspaceIntentModels.swift", "SuppressedSelectionDiagnostics", "publicMessage"):
        "TimerSessionController.reportSuppressedSelection sends this only to OSLog.notice.",
    ("Sources/AppModel.swift", "AccountSwitchConfirmDiagnostics", "errorDescription"):
        "reportAccountSwitchPersistFailure sends this to Logger.error and SentryCapture and never assigns it to user-visible state.",
    ("Sources/AppModel.swift", "BootstrapInstallDiagnostics", "errorDescription"):
        "reportBootstrapInstallPersistFailure sends this to Logger.error and SentryCapture and never assigns it to user-visible state.",
    ("Sources/AppModel.swift", "IrohForegroundRefreshDiagnostics", "errorDescription"):
        "reportIrohForegroundRefresh sends this to Logger.info and SentryCapture and never assigns it to user-visible state.",
    ("Sources/AccountLifecycleController.swift", "BootstrapBatchPlanDiagnostics", "errorDescription"):
        "invalidBatchPlanTransition sends this to Logger.error and SentryCapture and never assigns it to user-visible state.",
    ("Sources/RoomReplicationController.swift", "IrohForegroundSyncDiagnostics", "errorDescription"):
        "reportForegroundSyncFailure sends this to Logger.error and SentryCapture and never assigns it to user-visible state.",
    ("Sources/AppModel.swift", "AccountSwitchCancelDiagnostics", "errorDescription"):
        "reportAccountSwitchCancelFailure sends this to Logger.error and SentryCapture and never assigns it to user-visible state.",
    ("Sources/AppModel.swift", "SignOutDiagnostics", "errorDescription"):
        "reportSignOutFailure sends this to Logger.error and SentryCapture and never assigns it to user-visible state.",
    ("Sources/AppModel.swift", "SignOutMutationRefusedDiagnostics", "errorDescription"):
        "refuseWorkspaceMutationDuringSignOut sends this to Logger.error and SentryCapture and never assigns it to user-visible state.",
    ("Sources/WatchSyncPayload.swift", "WatchUnknownCommandError", "errorDescription"):
        "reportWatchUnknownCommand sends this to Logger.error and SentryCapture and never assigns it to user-visible state.",
    ("Sources/TimerLiveActivityCoordinator.swift", "WidgetDecodeCountDiagnostics", "errorDescription"):
        "reportWidgetDecodeFailures sends this to SentryCapture and never assigns it to user-visible state.",
    ("Sources/DiagnosticPrivacy.swift", "WorkspaceIntentAdmissionError", "diagnosticDescription"):
        "DiagnosticPrivacy.diagnostic sends this only to SentryCapture and never assigns it to user-visible state.",
}


def has_tagged_primary_destination(source: str, title: str, tab: str) -> bool:
    pattern = rf'Text\("{re.escape(title)}"\)\s*\.tag\(MainTab\.{re.escape(tab)}\)'
    return re.search(pattern, source) is not None


def macos_navigation_failures(main_container: str, app: str, commands: str) -> list[str]:
    """MAC-01 and MAC-02: every section (Today, Mountains, Settings) is a
    toolbar destination with a menu command, and Settings (Command-comma)
    opens Settings in the window instead of an inspector that resizes it.
    With no focused window (menu bar only), the commands open the main window."""
    failures: list[str] = []
    for title, tab in (("Today", "today"), ("Mountains", "mountains"), ("Settings", "settings")):
        require(has_tagged_primary_destination(main_container, title, tab),
                f"macOS {title} primary destination missing", failures)
    require(".inspector(" not in main_container, "macOS Settings must not open as an inspector", failures)
    require("setFrame(" not in main_container, "macOS navigation must not resize the window", failures)
    require(".focusedSceneValue(\\.macOSDestination" in main_container,
            "macOS window does not publish its sections to the menu commands", failures)
    require(".commands { if let model = startup.model { "
            "MacOSAppCommands(model: model, sectionRequests: sectionRequests) } }" in " ".join(app.split()),
            "macOS menu commands are not installed", failures)
    require("CommandGroup(replacing: .appSettings)" in commands, "macOS Settings command missing", failures)
    require("shortcut: MacOSSectionCommands.settingsShortcut" in commands,
            "macOS Settings command lacks Command-comma", failures)
    require('openMainWindow: { openWindow(id: "main") }' in commands
            and ".adoptsRequestedSection(into: destinationState)" in main_container,
            "macOS section commands do nothing without a focused window", failures)
    require('CommandMenu("Timer")' in commands, "macOS Timer menu missing", failures)
    return failures


def require(condition: bool, message: str, failures: list[str]) -> None:
    if not condition:
        failures.append(message)


def read(relative: str) -> str:
    return (ROOT / relative).read_text(encoding="utf-8")


def strip_debug_regions(source: str) -> str:
    """Exclude previews/debug fixtures without hiding production code around them."""
    lines = source.splitlines(keepends=True)
    output: list[str] = []
    depth = 0
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("#if DEBUG"):
            depth += 1
            continue
        if depth and stripped.startswith("#if"):
            depth += 1
            continue
        if depth and stripped.startswith("#endif"):
            depth -= 1
            continue
        if not depth:
            output.append(line)
    return "".join(output)


def swift_string_at(source: str, opening: int) -> tuple[str, int] | None:
    """Return a Swift string literal's contents/end, including nested interpolation text."""
    if opening >= len(source) or source[opening] != '"':
        return None
    index = opening + 1
    interpolation_depth = 0
    nested_string = False
    escaped = False
    while index < len(source):
        character = source[index]
        if nested_string:
            if escaped:
                escaped = False
            elif character == "\\":
                escaped = True
            elif character == '"':
                nested_string = False
            index += 1
            continue
        if interpolation_depth:
            if character == '"':
                nested_string = True
            elif character == "(":
                interpolation_depth += 1
            elif character == ")":
                interpolation_depth -= 1
            index += 1
            continue
        if character == "\\" and index + 1 < len(source):
            if source[index + 1] == "(":
                interpolation_depth = 1
                index += 2
            else:
                index += 2
            continue
        if character == '"':
            return source[opening + 1:index], index + 1
        index += 1
    return None


def replace_swift_interpolations(value: str) -> str:
    """Normalize balanced Swift interpolations, including expressions with strings/calls."""
    output: list[str] = []
    index = 0
    while index < len(value):
        if value.startswith("\\(", index):
            depth = 1
            cursor = index + 2
            in_string = False
            escaped = False
            while cursor < len(value) and depth:
                character = value[cursor]
                if in_string:
                    if escaped:
                        escaped = False
                    elif character == "\\":
                        escaped = True
                    elif character == '"':
                        in_string = False
                elif character == '"':
                    in_string = True
                elif character == "(":
                    depth += 1
                elif character == ")":
                    depth -= 1
                cursor += 1
            output.append("%arg")
            index = cursor
        else:
            output.append(value[index])
            index += 1
    return "".join(output)


def normalize_key(value: str) -> str:
    value = replace_swift_interpolations(value)
    value = PRINTF_RE.sub("%arg", value)
    return value.replace("%1$arg", "%arg").replace("%2$arg", "%arg")


def literals_after(matches: Any, source: str) -> set[str]:
    values: set[str] = set()
    for match in matches:
        opening = match.end()
        if opening < len(source) and source[opening] == '"':
            parsed = swift_string_at(source, opening)
            if parsed is not None:
                values.add(normalize_key(parsed[0]))
    return values


def extract_localizable_keys(source: str) -> set[str]:
    source = strip_debug_regions(source)
    keys = literals_after(VISIBLE_CALL_START_RE.finditer(source), source)
    action_starts = re.finditer(r"\.accessibilityAction\s*\(\s*named\s*:\s*", source)
    keys.update(literals_after(action_starts, source))
    keys.update(normalize_key(match.group(1)) for match in LOCALIZED_RE.finditer(source))
    return {key for key in keys if key}


def string_units(node: Any) -> list[str]:
    if not isinstance(node, dict):
        return []
    values: list[str] = []
    unit = node.get("stringUnit")
    if isinstance(unit, dict) and isinstance(unit.get("value"), str):
        values.append(unit["value"])
    for key in ("variations", "substitutions"):
        child = node.get(key)
        if isinstance(child, dict):
            for value in child.values():
                if isinstance(value, dict):
                    for nested in value.values():
                        values.extend(string_units(nested))
    return values


def placeholder_signature(value: str) -> Counter[tuple[int, str]]:
    implicit_position = 0
    signature: Counter[tuple[int, str]] = Counter()
    for match in PRINTF_RE.finditer(value):
        if match.group(1) is not None:
            position = int(match.group(1))
        else:
            implicit_position += 1
            position = implicit_position
        signature[(position, match.group(2))] += 1
    return signature


def plural_categories(localization: Any) -> set[str] | None:
    if not isinstance(localization, dict):
        return None
    variations = localization.get("variations")
    if isinstance(variations, dict) and isinstance(variations.get("plural"), dict):
        return set(variations["plural"])
    substitutions = localization.get("substitutions")
    if isinstance(substitutions, dict):
        categories: set[str] = set()
        for substitution in substitutions.values():
            if not isinstance(substitution, dict):
                continue
            nested = substitution.get("variations", {}).get("plural")
            if isinstance(nested, dict):
                categories.update(nested)
        if categories:
            return categories
    return None


def validate_shipping_catalog(catalog: dict[str, Any]) -> list[str]:
    failures: list[str] = []
    require(catalog.get("sourceLanguage") == "en", "sourceLanguage must be English", failures)
    strings = catalog.get("strings")
    if not isinstance(strings, dict):
        return failures + ["catalog strings must be an object"]
    for key, entry in sorted(strings.items()):
        if not isinstance(entry, dict):
            failures.append(f"invalid catalog entry: {key}")
            continue
        localizations = entry.get("localizations", {})
        if not isinstance(localizations, dict):
            failures.append(f"missing localizations: {key}")
            continue
        unexpected = set(localizations) - {"en"}
        require(not unexpected, f"non-shipping locale in production catalog for {key}: {sorted(unexpected)}", failures)
        values = string_units(localizations.get("en"))
        require(bool(values), f"missing en localization: {key}", failures)
        for value in values:
            require(bool(value.strip()), f"empty en localization: {key}", failures)
        plural = plural_categories(localizations.get("en"))
        if plural is not None:
            require({"one", "other"} <= plural, f"English plural categories incomplete: {key}", failures)
    return failures


def validate_pseudo_fixture(shipping: dict[str, Any], fixture: dict[str, Any]) -> list[str]:
    failures: list[str] = []
    require(fixture.get("locale") == "ar-XB", "pseudo fixture locale must be ar-XB", failures)
    require(
        fixture.get("layoutDirection") in (None, "right-to-left"),
        "pseudo fixture must use right-to-left layout direction",
        failures,
    )
    shipping_strings = shipping.get("strings", {})
    pseudo_strings = fixture.get("strings", {})
    if not isinstance(shipping_strings, dict) or not isinstance(pseudo_strings, dict):
        return failures + ["shipping and pseudo strings must be objects"]
    require(
        set(shipping_strings) == set(pseudo_strings),
        "shipping and pseudo fixture keys differ",
        failures,
    )
    for key in sorted(set(shipping_strings) & set(pseudo_strings)):
        shipping_entry = shipping_strings[key]
        english = shipping_entry.get("localizations", {}).get("en") if isinstance(shipping_entry, dict) else None
        pseudo = pseudo_strings[key]
        english_values = string_units(english)
        pseudo_values = string_units(pseudo)
        require(bool(pseudo_values), f"missing RTL pseudo localization: {key}", failures)
        for value in pseudo_values:
            require(value.startswith("\u200f⟦") and value.endswith("⟧"), f"invalid RTL pseudo decoration: {key}", failures)
        if english_values and pseudo_values:
            english_signatures = {tuple(sorted(placeholder_signature(value).items())) for value in english_values}
            pseudo_signatures = {tuple(sorted(placeholder_signature(value).items())) for value in pseudo_values}
            require(
                english_signatures == pseudo_signatures,
                f"placeholder parity mismatch for {key}: en={english_signatures}, pseudo={pseudo_signatures}",
                failures,
            )
        english_plural = plural_categories(english)
        pseudo_plural = plural_categories(pseudo)
        if english_plural is not None or pseudo_plural is not None:
            require(
                english_plural is not None and {"one", "other"} <= english_plural,
                f"English plural categories incomplete: {key}",
                failures,
            )
            require(
                pseudo_plural is not None and {"zero", "one", "two", "few", "many", "other"} <= pseudo_plural,
                f"Arabic plural categories incomplete: {key}",
                failures,
            )
    return failures


def matching_brace(source: str, opening: int) -> int:
    depth = 0
    in_string = False
    escaped = False
    for index in range(opening, len(source)):
        character = source[index]
        if in_string:
            if escaped:
                escaped = False
            elif character == "\\":
                escaped = True
            elif character == '"':
                in_string = False
            continue
        if character == '"':
            in_string = True
        elif character == "{":
            depth += 1
        elif character == "}":
            depth -= 1
            if depth == 0:
                return index
    return len(source)


def swift_code_mask(source: str) -> str:
    """Keep offsets/braces while hiding strings and comments from scope matching."""
    masked = list(source)
    index = 0
    while index < len(source):
        end = index
        if source.startswith("//", index):
            end = source.find("\n", index)
            if end == -1:
                end = len(source)
        elif source.startswith("/*", index):
            end = index + 2
            depth = 1
            while end < len(source) and depth:
                if source.startswith("/*", end):
                    depth += 1
                    end += 2
                elif source.startswith("*/", end):
                    depth -= 1
                    end += 2
                else:
                    end += 1
        elif source[index] == '"':
            parsed = swift_string_at(source, index)
            end = parsed[1] if parsed else len(source)
        if end > index:
            masked[index:end] = ("\n" if character == "\n" else " " for character in source[index:end])
            index = end
        else:
            index += 1
    return "".join(masked)


def log_only_computed_declarations(source: str, relative_path: str) -> set[int]:
    if not any(path == relative_path for path, _, _ in LOG_ONLY_COMPUTED_MEMBERS):
        return set()
    code = swift_code_mask(source)
    owners = {
        match.end() - 1: re.sub(r"\s+", "", match.group(1))
        for match in TYPE_DECLARATION_RE.finditer(code)
    }
    scopes: list[int] = []
    exempt: set[int] = set()
    for token in re.finditer(r"[{}]|\bvar\b", code):
        if token.group() == "{":
            scopes.append(token.start())
        elif token.group() == "}":
            if scopes:
                scopes.pop()
        elif len(scopes) == 1:
            # Only direct members of an exact top-level owner are reviewed.
            # Every intervening brace blocks inheritance, even for unknown syntax.
            declaration = VAR_STRING_DECLARATION_RE.match(code, token.start())
            if declaration is not None:
                identity = (relative_path, owners.get(scopes[0]), declaration.group(1))
                if identity in LOG_ONLY_COMPUTED_MEMBERS:
                    exempt.add(declaration.start())
    return exempt


def localized_call_ranges(block: str) -> list[tuple[int, int]]:
    localized_ranges: list[tuple[int, int]] = []
    for match in re.finditer(r"(?:String|LocalizedStringResource)\s*\(\s*localized\s*:\s*", block):
        opening_call = block.find("(", match.start())
        depth = 0
        end = len(block)
        in_string = False
        escaped = False
        for index in range(opening_call, len(block)):
            character = block[index]
            if in_string:
                if escaped:
                    escaped = False
                elif character == "\\":
                    escaped = True
                elif character == '"':
                    in_string = False
                continue
            if character == '"':
                in_string = True
            elif character == "(":
                depth += 1
            elif character == ")":
                depth -= 1
                if depth == 0:
                    end = index + 1
                    break
        localized_ranges.append((match.start(), end))
    return localized_ranges


def find_uncatalogued_computed_literals(source: str, relative_path: str) -> list[str]:
    source = strip_debug_regions(source)
    failures: list[str] = []
    log_only = log_only_computed_declarations(source, relative_path)
    declarations = sorted(
        [*VAR_STRING_DECLARATION_RE.finditer(source), *FUNC_STRING_DECLARATION_RE.finditer(source)],
        key=lambda match: match.start(),
    )
    for declaration in declarations:
        name = declaration.group(1)
        if declaration.start() in log_only:
            continue
        if TECHNICAL_NAME_RE.search(name) or not USER_VISIBLE_NAME_RE.search(name):
            continue
        opening = source.find("{", declaration.start())
        block = source[opening + 1:matching_brace(source, opening)]
        localized_ranges = localized_call_ranges(block)
        for literal in SWIFT_LITERAL_RE.finditer(block):
            value = literal.group(1)
            if not value or any(start <= literal.start(1) < end for start, end in localized_ranges):
                continue
            if re.fullmatch(r"[a-z0-9_.:/+-]+", value):
                continue
            line = source.count("\n", 0, opening + 1 + literal.start()) + 1
            failures.append(
                f"uncatalogued computed user-visible literal: {relative_path}:{line}: {value}"
            )
    return failures


def find_raw_control_button_literals(source: str, relative_path: str) -> list[str]:
    """AP101: controlButton titles are user-visible but bypass VISIBLE_APIS."""
    stripped = strip_debug_regions(source)
    failures: list[str] = []
    for match in CONTROL_BUTTON_RAW_RE.finditer(stripped):
        line = stripped.count("\n", 0, match.start()) + 1
        failures.append(f"raw controlButton literal: {relative_path}:{line}")
    return failures


def iter_conditional_inners(stripped: str, call_re: Any) -> Any:
    """Yield (line, inner) for each call matched by call_re."""
    for match in call_re.finditer(stripped):
        depth = 1
        index = match.end()
        in_string = False
        escaped = False
        while index < len(stripped) and depth:
            character = stripped[index]
            if in_string:
                if escaped:
                    escaped = False
                elif character == "\\":
                    escaped = True
                elif character == '"':
                    in_string = False
            elif character == '"':
                in_string = True
            elif character == "(":
                depth += 1
            elif character == ")":
                depth -= 1
                if depth == 0:
                    break
            index += 1
        inner = stripped[match.end():index]
        line = stripped.count("\n", 0, match.start()) + 1
        yield line, inner


def find_raw_a11y_conditional_literals(source: str, relative_path: str) -> list[str]:
    """AP110-AP114: runtime ternary/?? branches bypass LocalizedStringKey lookup.

    A call-site `? "Static" : "Static"` or `?? "Fallback"` hands the
    accessibility/.help position a runtime String, so the contract
    extractor sees no key and VoiceOver stays English even when each
    branch is catalogued elsewhere. `String(localized:)` branches start
    with `String(`, not `"`, so stripping them first leaves only bare
    `? "` / `: "` branches to flag.
    """
    stripped = strip_debug_regions(source)
    failures: list[str] = []
    for line, inner in iter_conditional_inners(stripped, A11Y_CONDITIONAL_CALL_RE):
        if "?" not in inner:
            continue
        scrubbed = LOCALIZED_LITERAL_STRIP_RE.sub("__LOCALIZED__", inner)
        scrubbed = DEFAULTVALUE_LITERAL_STRIP_RE.sub("__DEFAULT__", scrubbed)
        if RAW_A11Y_BRANCH_RE.search(scrubbed):
            failures.append(f"raw a11y conditional literal: {relative_path}:{line}")
    return failures


def find_raw_text_conditional_literals(source: str, relative_path: str) -> list[str]:
    """AP115: visible Text ternary/?? branches bypass catalog extraction.

    `Text(cond ? "A" : "B")` hands SwiftUI a runtime String, so the
    extractor sees no key and on-device text stays English even when
    each branch is catalogued elsewhere. Empty `?? ""` fallbacks are
    layout placeholders, not user-visible copy, so require non-empty.
    """
    stripped = strip_debug_regions(source)
    failures: list[str] = []
    for line, inner in iter_conditional_inners(stripped, TEXT_CONDITIONAL_CALL_RE):
        if "?" not in inner:
            continue
        scrubbed = LOCALIZED_LITERAL_STRIP_RE.sub("__LOCALIZED__", inner)
        scrubbed = DEFAULTVALUE_LITERAL_STRIP_RE.sub("__DEFAULT__", scrubbed)
        if RAW_TEXT_BRANCH_RE.search(scrubbed):
            failures.append(f"raw Text conditional literal: {relative_path}:{line}")
    return failures


def find_raw_sync_a11y_literals(source: str, relative_path: str) -> list[str]:
    """AP109: sync a11y wrappers interpolate without String(localized:).

    Bare `.accessibilityLabel("Sync status, \\(...")`,
    `.accessibilityLabel("Sync needs attention. \\(...")`, and ternary
    `? "Account, \\(...` stay English at runtime even when the inner label
    is localized. String(localized:) forms start with `String(`, not `"`,
    so they do not match.
    """
    stripped = strip_debug_regions(source)
    failures: list[str] = []
    for pattern in RAW_SYNC_A11Y_RES:
        for match in pattern.finditer(stripped):
            line = stripped.count("\n", 0, match.start()) + 1
            failures.append(f"raw sync a11y literal: {relative_path}:{line}")
    return failures


def validate_source_coverage(root: Path, catalog: dict[str, Any]) -> list[str]:
    failures: list[str] = []
    strings = catalog.get("strings", {})
    catalog_keys = {normalize_key(key) for key in strings} if isinstance(strings, dict) else set()
    paths = sorted({
        path
        for directory_name in ("Sources", "Watch", "LiveActivity", "WatchComplication", "Shared")
        if (root / directory_name).is_dir()
        for path in (root / directory_name).rglob("*.swift")
    })
    for path in paths:
        source = path.read_text(encoding="utf-8")
        relative = str(path.relative_to(root))
        for key in sorted(extract_localizable_keys(source) - catalog_keys):
            failures.append(f"uncatalogued production-visible key: {relative}: {key}")
        failures.extend(find_uncatalogued_computed_literals(source, relative))
        failures.extend(find_raw_control_button_literals(source, relative))
        failures.extend(find_raw_sync_a11y_literals(source, relative))
        failures.extend(find_raw_a11y_conditional_literals(source, relative))
        failures.extend(find_raw_text_conditional_literals(source, relative))
    return failures


def yaml_target_block(project_yml: str, target_name: str) -> str | None:
    targets_section = project_yml.split("\ntargets:\n", 1)
    if len(targets_section) != 2:
        return None
    pattern = re.compile(rf"^  {re.escape(target_name)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:|\Z)", re.MULTILINE | re.DOTALL)
    match = pattern.search(targets_section[1])
    return match.group(1) if match else None


def pbx_target_has_catalog_resource(pbx: str, target_name: str) -> bool:
    quoted = f'"{target_name}"' if "-" in target_name else target_name
    target_re = re.compile(
        rf"isa = PBXNativeTarget;.*?buildPhases = \((.*?)\);.*?name = {re.escape(quoted)};",
        re.DOTALL,
    )
    match = target_re.search(pbx)
    if not match:
        return False
    phase_ids = re.findall(r"([0-9A-F]{24}) /\* Resources \*/", match.group(1))
    for phase_id in phase_ids:
        phase_re = re.compile(
            rf"{phase_id} /\* Resources \*/ = \{{.*?files = \((.*?)\);",
            re.DOTALL,
        )
        phase_match = phase_re.search(pbx)
        if phase_match and "Localizable.xcstrings in Resources" in phase_match.group(1):
            return True
    return False


def validate_target_catalog_membership(project_yml: str, pbx: str) -> list[str]:
    """R56-AP13: Watch and LiveActivity/Widget targets must bundle Localizable.xcstrings."""
    failures: list[str] = []
    resource_re = re.compile(r"path:\s*Resources/Localizable\.xcstrings\s*\n\s*buildPhase:\s*resources")
    for target in ("PomodoroughLiveActivity", "Pomodorough-watchOS", "PomodoroughWatchComplication"):
        block = yaml_target_block(project_yml, target)
        require(
            block is not None and resource_re.search(block) is not None,
            f"project.yml target {target} omits Resources/Localizable.xcstrings resource",
            failures,
        )
    for target in (
        "Pomodorough-iOS",
        "PomodoroughLiveActivity",
        "Pomodorough-macOS",
        "PomodoroughMacTestHost",
        "Pomodorough-watchOS",
        "PomodoroughWatchComplication",
    ):
        require(
            pbx_target_has_catalog_resource(pbx, target),
            f"generated project target {target} omits Localizable.xcstrings in Resources",
            failures,
        )
    return failures


def main() -> int:
    failures: list[str] = []
    catalog_path = ROOT / "Resources/Localizable.xcstrings"
    pseudo_path = ROOT / "UITests/Fixtures/Localizable.ar-XB.json"
    try:
        catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
        pseudo_fixture = json.loads(pseudo_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        print(f"invalid localization resource: {error}", file=sys.stderr)
        return 1

    failures.extend(validate_shipping_catalog(catalog))
    failures.extend(validate_pseudo_fixture(catalog, pseudo_fixture))
    failures.extend(validate_source_coverage(ROOT, catalog))

    # IOS27-22: primary routes keep their content off an active fold.
    for screen in ("TodayScreen.swift", "MountainsScreen.swift", "ServicePatternScreen.swift"):
        require(
            ".avoidsDisplayDivisions()" in read(f"Sources/Views/{screen}"),
            f"primary route lays content across the fold: {screen}", failures,
        )

    today_screen = read("Sources/Views/TodayScreen.swift")
    mountains_screen = read("Sources/Views/MountainsScreen.swift")
    settings_screen = read("Sources/Views/ServicePatternScreen.swift")
    main_container = read("Sources/Views/MainContainer.swift")
    require("settingsButton" in today_screen and "today.settings-button" in today_screen,
            "Today screen lacks Settings/Account entry button", failures)
    require("SyncAttentionBanner(model: model)" in today_screen,
            "Today screen lacks sync attention banner", failures)
    require("SyncAttentionBanner(model: model)" in settings_screen
            and "SettingsSyncCard(model: model)" in settings_screen,
            "Settings screen lacks sync and account section", failures)
    require("MountainsRidgeView(" in mountains_screen and "accessibleList(" in mountains_screen,
            "Mountains screen lacks ridge view and accessible list", failures)
    for route_view in ("TodayScreen(", "MountainsScreen(", "ServicePatternScreen("):
        require(route_view in main_container, f"MainContainer lacks {route_view}", failures)
    for legacy_host in ('"today"', '"timer"', '"tasks"', '"history"', '"mountains"',
                        '"settings"', '"pattern"', '"sync"', '"network"', '"account"'):
        require(legacy_host in main_container, f"MainContainer.route missing deep-link host {legacy_host}", failures)

    failures.extend(macos_navigation_failures(
        main_container,
        read("Sources/PomodoroughApp.swift"),
        read("Sources/Views/MacOSAppCommands.swift"),
    ))

    pattern = read("Sources/Views/ServicePatternCard.swift")
    task_picker = read("Sources/Views/TimerTaskPicker.swift")
    permission = read("Sources/Views/PermissionIntroductionView.swift")
    account = read("Sources/Views/AccountView.swift")
    require('Label("Duration changes apply to next timer"' in pattern, "active pattern edits lack next-timer disclosure", failures)
    # R48-AP09 replaced the native menu Picker (which clipped its second
    # line at accessibility sizes) with a Menu driven by menuTitle plus a
    # localized "Focus task" accessibility label. Accept either form.
    has_legacy_picker = 'Picker("Focus task"' in task_picker
    has_menu_picker = (
        "static func menuTitle(" in task_picker
        and 'accessibilityLabel(String(localized: "Focus task' in task_picker
    )
    require(has_legacy_picker or has_menu_picker, "focus task picker missing", failures)
    require('Picker("Next focus task"' not in task_picker, "focus task picker must not split active/next", failures)
    require('Text("Active timer task")' not in task_picker, "focus task must not duplicate the active assignment label", failures)
    guarantee = "subject to the operating system's delivery policy"
    # IOS18-04: the disclosure copy depends on the alert paths the OS offers,
    # so both screens read it from TimerAlertCopy, whose every summary keeps
    # the delivery-policy guarantee.
    alert_copy = read("Sources/Views/TimerAlertCopy.swift")
    require(alert_copy.count(guarantee) == 4, "timer alert summaries must keep the delivery-policy disclosure", failures)
    require(
        guarantee in permission or "TimerAlertCopy.current.introductionSummary" in permission,
        "pre-permission completion guarantee disclosure missing", failures,
    )
    require(
        guarantee in account or "TimerAlertCopy.current.accountSummary" in account,
        "persistent completion guarantee disclosure missing", failures,
    )
    require("https://pomodorough.egigoka.me/privacy" in account,
            "contractual privacy policy link missing", failures)

    require("TodayMountainsStrip" not in today_screen and "today.mountains-strip" not in today_screen,
            "Today screen must not include the removed TodayMountainsStrip", failures)
    require(".frame(maxWidth: .infinity)" in today_screen and "Self.usesSideControls(" in today_screen and "Self.sideDialMaxWidth(" in today_screen,
            "Today screen must size dial proportionally from container geometry", failures)
    require("TabView(selection:" in main_container,
            "iOS MainContainer must provide a bottom TabView for Today and Mountains", failures)

    pbx = read("Pomodorough.xcodeproj/project.pbxproj")
    project_yml = read("project.yml")
    require("Localizable.xcstrings" in pbx, "localization catalog is not in the generated project", failures)
    require("Localizable.ar-XB.json" in pbx, "RTL pseudo fixture is not in the UI test target", failures)
    require("ar.lproj" not in pbx, "production project must not contain ar.lproj", failures)
    failures.extend(validate_target_catalog_membership(project_yml, pbx))

    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1
    print(
        f"interface contract ok ({len(catalog.get('strings', {}))} English shipping keys; "
        "non-shipping RTL pseudo fixture)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
