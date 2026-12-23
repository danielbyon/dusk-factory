# Domain docs

How engineering skills should read this repo's domain documentation.

## Before exploring

Read `GLOSSARY.md` at the repo root when it exists. Read relevant decisions in `docs/adr/` before changing an area.

If these files don't exist, continue without flagging their absence. Create them when domain terms or decisions need to be recorded.

## File structure

This repo uses one domain context:

- `GLOSSARY.md` for project terms.
- `docs/adr/` for architecture decisions.

## Use the glossary

Use the terms defined in `GLOSSARY.md` in issue titles, refactor proposals, hypotheses, and test names. If a needed term is missing, reconsider the wording or record the gap for domain modeling.

## Flag ADR conflicts

If a proposal conflicts with an existing ADR, call out the ADR and explain why it may need to be revisited.
