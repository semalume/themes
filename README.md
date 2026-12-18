# themes

Semalume theme and styling registry: semantic-scope theme DSL sources, derived (document-style
flavor) themes, medium-neutral presentation expressions, and CSS/ANSI/print/PDF/DOCX/LaTeX
projections.

## Layout

- `themes/*.slt` — theme DSL sources (`semalume_theme "<id>" { ... }`): 25 base themes extracted
  from Rouge 5.1.0 (13 theme classes plus light/dark variants), 49 themes extracted from
  Pygments 2.20.0 styles (`pygments.<style>.slt`, BSD-2-Clause), derived flavor themes
  (`example-flavor.slt`, `bold-flavor.slt`) that start with `extends "<base-theme>"`, and the
  Metanorma/OGC document themes. Each base theme declares palette, selectors mapped to canonical
  semantic roles, named styles, fallback style, media hints, and provenance (Rouge MIT +
  Pygments BSD-2-Clause notice as applicable).
- `themes/mapping/rouge-tokens.tsv` — Rouge token taxonomy → Semalume semantic role mapping.
- `themes/mapping/pygments-tokens.tsv` — Pygments token taxonomy → Semalume semantic role mapping.
- `schema/` — JSON schemas for compiled theme packages (full text style property set:
  foreground/background/highlight, bold, italic, underline, overline, strikethrough, superscript,
  subscript, font family/style/weight/width, named style composition, `extends`).
- `dist/` — deterministic projection snapshots per compiled theme: `css/`, `ansi/`, `print/`,
  `preview/` (self-contained HTML previews), and `validation/` (per-theme + summary contrast
  reports).
- `tools/` — extractor (emits `.slt` DSL sources), snapshot builder, and flavor validator.

Compiled theme packages (`kind: "semalume.theme"`) are build outputs written by
`semalume build --only themes` to `../build/artifacts/themes/<id>.smlt.json`. Derived themes
compile to complete resolved packages with `extends` recorded, so a flavor is a first-class theme:
a consumer pipeline (e.g. a Metanorma flavor) selects a base `.slt` or passes a derived flavor
theme plus per-role/modifier style overrides, custom named styles, palette, media settings, and the
full text property set — all without touching grammars or semantics.

## Style expression and precedence

A theme selector carries a style expression over the full text property set (see
`schema/theme.schema.json`). `named "a" ...` composes custom named styles (`style "a" => bold`,
`style "b" => italic+bold+color`). Resolution precedence, shared by every backend:

1. theme fallback style;
2. theme selectors along the vocabulary parent-role chain (root → leaf), with modifier-specific
   selectors winning over general selectors per role;
3. for a derived theme (`extends "<base>"`), overwritten named styles and selector/modifier
   overrides win over the base theme's resolved selectors (merged deterministically at compile
   time);
4. custom `named_styles` expand before inline properties; derived-theme named styles replace base
   named styles of the same name.

## Media projections

One medium-neutral presentation model (`semalume.presentation`: spans with role, modifiers,
language and resolved style expression) is projected by the `semalume-rs` engine to:

- HTML + CSS (`render-html`, `css`) — one backend among several;
- ANSI (`ansi`, modes 16/256/truecolor);
- LaTeX (`latex`: `\textcolor`, `\colorbox`, `\textbf`, `\textit`, `\underline`, `\overline`,
  `\sout`, `\texttt`/`\textsf`/`\textrm`, `\textsuperscript`/`\textsubscript`);
- PDF (`pdf`: deterministic PDF 1.4, Courier family, true-color fill/background and
  underline/strike/overline strokes);
- DOCX (`docx`: OOXML WordprocessingML run properties, optionally in a stored-ZIP `.docx` with
  `--output`);
- editor semantic tokens (`editor-tokens`: legend + relative data under UTF-8/16/32 encodings).

## Reproducing and validating

```sh
ruby themes/tools/extract_rouge_themes.rb \
  --vocabulary grammars/vocabulary/semalume-vocabulary.json
ruby themes/tools/extract_pygments_themes.rb \
  --vocabulary grammars/vocabulary/semalume-vocabulary.json
ruby -I semalume-ruby/lib -e 'require "semalume"; Semalume::CLI.run(%w[build --only themes --roots .])'
ruby themes/tools/build_snapshots.rb --semalume-rs semalume-rs/target/release/semalume-rs
ruby themes/tools/validate_flavors.rb
```

`build_snapshots.rb` reads compiled theme packages from `../build/artifacts/themes/` and writes
snapshots to `themes/dist/`. `validate_flavors.rb` proves two derived flavors (underline vs
bold+recolor) render differently across HTML+CSS, ANSI, the medium-neutral presentation, LaTeX,
PDF, and DOCX while sharing the same grammar/semantics packages.
