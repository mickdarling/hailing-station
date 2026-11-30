#!/usr/bin/env bash
# Classify changed paths from main at 909ba7446125a6e555b4aea1706694b3f7778c58.
docs_only=false
protocol_changed=true
swift_core_changed=true
app_changed=true
ui_tests_changed=false
ui_only=false
if [[ "$GITHUB_EVENT_NAME" == pull_request ]]; then
  docs_only=true
  protocol_changed=false
  swift_core_changed=false
  app_changed=false
  ui_only=true
  # Count both names of renames, and keep diff failures fatal.
  paths="$RUNNER_TEMP/ci-changed-paths"
  git diff --no-renames --name-only -z "origin/$BASE_REF"...HEAD > "$paths"
  while IFS= read -r -d '' path; do
    case "$path" in
      # Keep verification inputs ahead of the Markdown exclusion.
      docs/testing/*)
        docs_only=false
        swift_core_changed=true
        ui_only=false
        continue ;;
      # Target resources and verification inputs can also have a Markdown extension.
      Apps/*|Sources/*|Tests/*|fixtures/*|scripts/*|.github/workflows/*) ;;
      *.md|.github/ISSUE_TEMPLATE/*) continue ;;
    esac
    docs_only=false
    case "$path" in
      Apps/*) app_changed=true; continue ;;
      Tests/Hail-iOSUITests/*|Tests/StationUIFixtures/*)
        ui_tests_changed=true; swift_core_changed=true; continue ;;
    esac
    ui_only=false
    case "$path" in
      Package.swift|Package.resolved|.github/workflows/ci.yml|Sources/HailProtocol/*|Sources/HailProtocolFixtures/*|Sources/hail-protocol-gen/*)
        swift_core_changed=true; app_changed=true; protocol_changed=true ;;
      fixtures/*|scripts/check_schema.py|scripts/tests/test_check_schema.py)
        swift_core_changed=true; protocol_changed=true ;;
      Sources/*|Brewfile|project.yml|scripts/verify.sh)
        swift_core_changed=true; app_changed=true ;;
      Tests/*|scripts/*|.github/workflows/*|.swiftlint.yml|*/.swiftlint.yml)
        swift_core_changed=true ;;
      # Unclassified inputs may be dependencies of any lane.
      *) swift_core_changed=true; app_changed=true; protocol_changed=true ;;
    esac
  done < "$paths"
fi
{
  echo "docs_only=$docs_only"
  echo "protocol_changed=$protocol_changed"
  echo "swift_core_changed=$swift_core_changed"
  echo "app_changed=$app_changed"
  echo "ui_tests_changed=$ui_tests_changed"
  echo "ui_only=$ui_only"
} >> "$GITHUB_OUTPUT"
