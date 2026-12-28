---
title: Schema
type: overview
tags: [conventions]
created: 2026-12-28
updated: 2026-12-28
related_files: []
---

# Schema

- `entities/` has a page per module, `concepts/` patterns and data flows, `queries/` answers worth keeping. Create
  them when first needed.
- Every page has frontmatter: `title`, `type` (`overview`, `entity`, `concept`, `query`), `tags`, `created`,
  `updated`, `related_files`. Link pages with `[[name]]`.
- The code is the source of truth. Update the wiki in the same change, and add an entry to [[log]] with the why.
