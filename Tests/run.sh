#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -parse-as-library Oranpage/Library/*.swift Oranpage/Assistant/{Provider,Context,ContextPlan,ReadingQuery,SectionIndex,PassageStore,DocumentSearch,Completion,ChatSession,ReadingTools,LiteratureAgent,AgentContext,DocumentWorkflow,ResearchWorkflow,ReadingIntelligence}.swift Oranpage/Views/Desk.swift Tests/*.swift -o "$test_dir/checks"
"$test_dir/checks"
