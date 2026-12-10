---
name: dartclaw-validate-workflow
description: Validate workflow YAML definitions and packaged workflow assets.
argument-hint: "<workflow-yaml-path>"
user-invocable: true
---

# DartClaw Validate Workflow

Validate workflow definitions and related packaged assets with the local CLI.

## Instructions

- Use `dartclaw workflow validate <path>` (or `dartclaw-workflow validate <path>`) for workflow YAML files.
- Treat validation errors as blocking and warnings as informational.
- When checking a release archive, confirm the packaged workflow skill bundle includes the expected skill files.
- Keep the check focused on workflow definitions and packaging integrity.
- If a previous attempt failed, correct the named failure before returning; only name a path for a file that
  already exists on disk.
