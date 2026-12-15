TASK
Fork and refactor the uploaded BA-Kit repo (olbboy/BA-Kit, CC BY-NC 4.0) into a compact, Hermes-native skill pack for my private deployment, and build a private BABOK v3 knowledge index from the uploaded PDF. Deliver patched files and a short report.

MY ENVIRONMENT (treat as fixed)
- Hermes Agent (NousResearch) in rootless Podman on Windows 11, driven by PowerShell 7 scripts and docker-compose.yml (project files attached).
- Models are small local Ollama models (qwen3.5:9b, gpt-oss:20b, qwen3:14b), context ~32k. Prompt size is the main constraint.
- Hermes terminal backend is a docker sandbox: container_persistent false, docker_mount_cwd_to_workspace false, image docker.io/nikolaik/python-nodejs:python3.11-nodejs20. Skills live in the hermes-data volume at /opt/data/skills. Config is baked into the image under /opt/hermes-defaults and seeded by hermes-init only if absent.
- Design rules: named volumes only, no Windows host shares, no secrets in images, no new network egress, no new pip/npm dependencies (stdlib Python only).

LICENSING RULES (hard)
1. Keep a NOTICE file crediting olbboy/BA-Kit, the CC BY-NC 4.0 link, and a statement that I changed it. Every file derived from the original keeps that notice; my additions are marked as mine.
2. BABOK v3 is copyrighted by IIBA. Its text must NEVER appear in: the repo, git history, Dockerfile COPY layers, built images, skills, templates, your chat replies, or the report. Add the PDF path, the generated CSV/index and the volume mount path to .gitignore and .dockerignore.
3. BABOK content lives only in a named volume `hermes-ba-knowledge`, populated by a local ingest script I run myself. Skills may refer to BABOK knowledge areas, tasks and techniques by name in your own words, never by pasted prose.
4. In chat and the report, never quote BABOK passages. Verify the ingest with counts and section titles only.

WORK PLAN
Step 1 - Audit. Read the repo. Produce a table of all 44+ skills with size in bytes, estimated tokens, and keep/merge/drop. Keep only: ba-elicitation, ba-writing, ba-test-gen, ba-traceability, ba-quality-gate, ba-business-rules, ba-nfr. You may merge ba-validation or ba-agile content into them if it removes duplication. Drop everything else (ba-master, ba-questioning, ba-ux, ba-diagram, connectors, second-opinion, learn, checkpoint, guard, shotgun, retro, baseline, as-built, autoreview, wiki, setup, using-ba-kit, mcp-bridge, setup.sh, export-antigravity.sh, .claude*, .github, ebooks, outputs, e2e test).

Step 2 - Refactor each kept skill for Hermes.
- Valid Hermes skill layout: one folder per skill with SKILL.md and YAML frontmatter (name, description, version). Check the Hermes skills format against the Hermes source or docs if available; if not available, say so and use the repo's existing frontmatter.
- Target <= 3 KB (~800 tokens) per SKILL.md. Keep: role, when to use / not use, a short numbered workflow, the output format, and a 3-5 line checklist. Remove: @agent handoff chains, "Summon @..." lines, Antigravity/Claude Code/CoWork references, emoji headers, marketing text, duplicated rationalization tables (keep at most 3 rows).
- Replace the System 2 reflection block with one concrete verification step the model can actually do (e.g. run coverage_checker.py, run ba_search.py, re-read the draft against a checklist).
- Replace every hardcoded `.agent/...` path with a single root variable `BA_KIT_ROOT` (default /opt/data/ba-kit) used by skills and scripts. Scripts must also accept --root.
- Keep outputs under a configurable docs dir, default /workspace/docs/{feature}/.

Step 3 - Scripts and data.
- Keep ba_search.py and coverage_checker.py (and their data CSVs/templates they need). Remove all other scripts.
- Add `--data-dir` support so ba_search.py reads the repo CSVs plus extra CSVs from a second directory ($BA_KNOWLEDGE_DIR, default /opt/data/ba-knowledge). Preserve the existing CSV schema: entry_id,domain,type,title,content,tags,agents,source. BABOK rows use domain `babok`.
- Search output must be capped (default top 3, max ~1,500 characters per result, configurable) so tool output cannot flood a 32k context.
- Remove any urllib/network code from kept scripts.

Step 4 - BABOK ingest (private).
- Write `ingest_babok.py` (stdlib only if possible; if PDF text extraction needs a tool, use `pdftotext -layout` in a throwaway container and tell me exactly how to run it with podman, no host mounts beyond the single PDF file passed in explicitly).
- Detect chapters, knowledge areas, tasks (e.g. section numbers like 3.2.x) and technique sections (chapter 10) from headings; chunk by section/subsection to roughly 120-250 words; never split mid-sentence.
- Row fields: entry_id BAB-####, domain babok, type (task | technique | concept | knowledge-area), title = section title, content = chunk, tags = knowledge area + section number + 3-8 keywords, agents = which kept skills should use it, source = "BABOK v3 §<number>" (page numbers allowed, no quotes).
- Write the CSV into the hermes-ba-knowledge volume via a throwaway container; do not write it to the repo. Print only counts per knowledge area and a sample of 10 section titles.
- Idempotent: re-running replaces domain babok rows, never touches others.

Step 5 - Deployment patch to my existing bundle.
- docker-compose.yml: declare volume hermes-ba-knowledge; mount it into hermes at /opt/data/ba-knowledge. Determine (from Hermes docs/source/behavior, not guesses) how the terminal sandbox gets /opt/data/skills and whether it can see /opt/data/ba-kit and /opt/data/ba-knowledge. If it cannot, propose the smallest fix (extra docker volume in config.yaml terminal settings, or running search through a different mechanism). State clearly what is verified versus assumed.
- Dockerfile.hermes: COPY the trimmed ba-kit (skills, scripts, templates, CSVs, NOTICE) to /opt/hermes-defaults/ba-kit. No BABOK material.
- hermes-init: seed /opt/data/skills/<skill> and /opt/data/ba-kit only if absent (same pattern as config.yaml), chown 10000:10000, keep existing cap_drop/cap_add. Add a `-Push` style path in Sync-Config.ps1 or a new Sync-BAKit.ps1 to refresh skills from the image, with a .prev backup like the config sync.
- config.yaml: add BA_KIT_ROOT and BA_KNOWLEDGE_DIR if environment passing is supported; leave skills.write_approval true. Do not enable anything that sends data off the machine.
- Test-Hermes.ps1: add checks (a) ba_search.py runs from inside the sandbox and returns a result for "stakeholder analysis", (b) the babok domain has > 0 rows, printing only the count, (c) skills are visible in `hermes skills list` or the equivalent.
- Update .dockerignore/.gitignore, README (one short section), and CHANGELOG (new dated entry in the existing style).

Step 6 - Verify before reporting.
- Run what can be run in your environment: lint YAML, run ba_search.py against the repo CSVs, run the ingest on the PDF, run a grep proving no BABOK sentence appears in any file under the output tree (check with 20 random chunk sentences, report only pass/fail).
- Do not claim any Hermes, Podman or sandbox behavior works unless you tested it; list untested items for me to check with the PowerShell scripts.

OUTPUT FORMAT
1. A patched project tree (zip) containing only changed/new files, with paths matching my project.
2. REPORT.md: audit table, what was cut and why, token estimate per skill, verified vs assumed list, exact commands to run on my machine in order, rollback steps.
3. Keep chat replies short. No BABOK quotes anywhere.

CONSTRAINTS
- Ask at most one clarifying question, and only if blocked; otherwise state assumptions and proceed.
- Prefer deleting over rewriting. If a skill can't be made useful in <= 3 KB, drop it and say why.
- No new dependencies, no network calls in runtime scripts, no host bind mounts.
