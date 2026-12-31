# themes

Semalume theme and styling registry: semantic-scope theme DSL sources, derived (document-style
flavor) themes, medium-neutral presentation expressions, and CSS/ANSI/print/PDF/DOCX/LaTeX
projections.

## Layout

- `themes/*.slt` — theme DSL sources (`semalume_theme "<id>" { ... }`): 25 base themes extracted
  from Rouge 5.1.0 (13 theme classes plus light/dark variants), 49 themes extracted from
  Pygments 2.20.0 styles (`pygments.<style>.slt`, BSD-2-Clause), derived flavor themes
  (`example-flavor.slt`, `bold-flavor.slt`) that start with `extends "<base-theme>"`, the
  Metanorma/OGC document themes, the AsciiChem brand themes, and the first-party accessible
  variants (`accessible.light.slt`, `accessible.dark.slt`, WCAG AAA with no contrast
  exceptions). Each base theme declares palette, selectors mapped to canonical
  semantic roles, named styles, fallback style, media hints, and provenance (Rouge MIT +
  Pygments BSD-2-Clause notice as applicable).
- `themes/mapping/rouge-tokens.tsv` — Rouge token taxonomy → Semalume semantic role mapping.
- `themes/mapping/pygments-tokens.tsv` — Pygments token taxonomy → Semalume semantic role mapping.
  The TextMate-scope and Prism-token mapping tables are not duplicated here: the importers and the
  theme bridge read the single source of truth in
  `grammars/mapping/ecosystem/{textmate-scopes,prism-tokens}.tsv` (override with `--mapping` or
  `SEMALUME_GRAMMARS`).
- `mapping/bridge.json` — versioned bidirectional role <-> scope/token mapping manifest
  (`mapping_version`, source `sha256` checksums, `scope_to_role` + derived `role_to_scopes` with
  canonical export scopes, and the Prism token equivalents), generated and drift-checked by
  `tools/build_bridge_mapping.rb`. See `docs/textmate-bridge.md`.
- `fixtures/` — importer fixture themes (`textmate/example.tmTheme`, `vscode/example.json` +
  `example-include.json`, `prism/example.css`) and bridge roundtrip fixtures
  (`bridge/roundtrip-vscode.json`, `bridge/roundtrip.tmTheme`) covering all mapped roles.
- `schema/` — JSON schemas for compiled theme packages (full text style property set:
  foreground/background/highlight, bold, italic, underline, overline, strikethrough, superscript,
  subscript, font family/style/weight/width, named style composition, `extends`).
- `dist/` — deterministic projection snapshots per compiled theme: `css/`, `ansi/`, `print/`,
  `preview/` (self-contained HTML previews on each theme's own background with the embedded
  accessibility contrast receipt), and `validation/` (per-theme + summary receipts: strict schema
  and canonical checksum verification, media and light/dark variant coverage, palette swatches,
  per-role WCAG 2.1 contrast ratios and pass/fail status for every vocabulary role across HTML,
  print and ANSI projections, AAA target flags, and snapshot consistency). Contrast is gated at
  4.5:1 with documented, justified exceptions and large-text/UI tiers in
  `validation/contrast-allowlist.json`; upstream Rouge/Pygments themes keep their upstream colours
  verbatim and are not WCAG-tuned, and the receipt is a contrast check rather than a full
  accessibility certification. See `docs/accessibility.md` for receipt fields, thresholds and
  color-independent role differentiation guidance.
- `validation/contrast-allowlist.json` — policy (thresholds, AAA target, large-text/UI tier
  threshold) and per-theme exception/tier lists for the WCAG contrast gate and palette swatches.
  New violations fail CI; roles that are later fixed fail as stale entries until removed;
  accessible variants may not use exceptions.
- `validation/bridge-conformance.json` — committed mapping receipt and roundtrip conformance
  receipt for the TextMate/VS Code theme bridge (mapping version/checksums, coverage counts,
  fixture roundtrip results, exported artifact checksums, fidelity limits).
- `docs/accessibility.md` — receipt contract, WCAG thresholds/tiers, accessible variants and
  color-independent role differentiation guidance.
- `docs/textmate-bridge.md` — import/export commands, versioned mapping table, fidelity limits,
  roundtrip conformance and receipt contract.
- `tools/` — extractors and ecosystem importers/exporters (Rouge, Pygments, TextMate/VS Code,
  Prism), versioned mapping manifest builder, snapshot builder, CI theme validator, flavor
  validator, and importer/bridge/validation tests.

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
snapshots and receipts to `themes/dist/`. It runs the same validation as the CI gate: schema,
canonical checksum, media/variant/swatch coverage, per-role contrast across HTML, print and ANSI
projections (4.5:1 WCAG 2.1 AA gate, 3.0:1 large-text/UI tiers, 7.0:1 AAA target by default;
`--contrast-gate`, `--aaa-target` and `--large-text-ui-threshold` override), and snapshot
consistency. `validate_themes.rb` runs that gate standalone against compiled theme packages and
committed `dist/` assets without needing `semalume-rs` or compiled language artifacts:

```sh
cd themes
ruby tools/validate_themes.rb \
  --themes-dir ../build/artifacts \
  --vocabulary ../grammars/vocabulary/semalume-vocabulary.json \
  --contrast-gate 4.5 --assets-dir dist --out-dir dist/validation
```

CI compiles every theme source, runs `validate_themes.rb` with the 4.5:1 gate and
`validation/contrast-allowlist.json`, verifies the committed `dist/validation/` receipts match the
freshly generated ones, and uploads the receipts as a build artifact.

First-party themes (`metanorma`, `ogc`, `accessible.light`, `accessible.dark`) meet WCAG 2.1 AA
with no contrast exceptions; `accessible.light` and `accessible.dark` target WCAG AAA (>=7:1) for
every role and pair colour with weight/style/decoration differentiation. Imported Rouge/Pygments
themes are preserved verbatim for provenance fidelity and carry explicit per-theme exclusions or
documented large-text/UI tiers in `validation/contrast-allowlist.json` with the policy plan;
derived flavors inherit their base theme exceptions. Contrast is evaluated for every vocabulary
role against the effective page background: a selector background, else the theme base/print page
background, else white (`transparent` is not a colour); ANSI projections are measured against the
nominal terminal palettes used by the ANSI backend and reported as advisory. See
`docs/accessibility.md` for the full receipt contract and color-independent role differentiation
guidance.

`validate_flavors.rb` proves two derived flavors (underline vs
bold+recolor) render differently across HTML+CSS, ANSI, the medium-neutral presentation, LaTeX,
PDF, and DOCX while sharing the same grammar/semantics packages.

## Ecosystem theme importers

Importers convert external editor/theme formats into `.slt` sources, mapping their token
taxonomies onto canonical Semalume roles through the TSV mapping tables and emitting the
canonical `semalume.theme` envelope via `Semalume::ModelDSL.theme_to_dsl` (with a compile
round-trip checksum check):

```sh
# TextMate .tmTheme XML plist
ruby tools/import_tmtheme.rb --input theme.tmTheme --id tmtheme.mytheme \
  --license MIT --attribution "My Theme (MIT)" \
  --vocabulary ../grammars/vocabulary/semalume-vocabulary.json

# VS Code theme JSON (tokenColors; include chains are merged automatically)
ruby tools/import_tmtheme.rb --input mytheme.json --id vscode.mytheme \
  --license MIT --vocabulary ../grammars/vocabulary/semalume-vocabulary.json

# Prism CSS theme (code[class*="language-"] base + .token.<name> rules)
ruby tools/import_prism.rb --input prism-mytheme.css --id prism.mytheme \
  --license MIT --vocabulary ../grammars/vocabulary/semalume-vocabulary.json
```

Both importers accept `--out-dir`, `--name`, `--mapping`, `--upstream`,
`--upstream-version`, `--extracted-at`, `--report PATH`, and optional `--id` (defaults to
`tmtheme.<slug>` / `vscode.<slug>` / `prism.<slug>`). Repeated rules are resolved per role by
scope specificity and later-rule order (TextMate longest matching mapping prefix; Prism class
count), merging declarations. Context-scoped Prism selectors (descendant selectors such as
`.language-css .token.string`) are skipped because Semalume selectors are language-neutral.

Importers report lossiness instead of dropping constructs silently: stderr warnings plus an
optional `semalume.theme-import-report` JSON manifest (`--report PATH`, `.lossy` flag and
per-bucket `count`/`examples`/`by_reason`) listing skipped selectors (descendant/non-token),
unmapped Prism tokens, unmapped TextMate scopes, discarded descendant-scope contexts, unsupported
colour values (Prism `hsl()`, named colours, `var()` custom properties are dropped and fall back
to the base colour), defaulted base colours, and unimported VS Code `semanticTokenColors`.
Imported themes derive a populated `palette` from the colours actually used.
Pygments and Rouge themes are covered by `extract_pygments_themes.rb` and
`extract_rouge_themes.rb` above; their mapping tables double as the semantic-role contract.

Run the importer tests (fixtures compile to the expected role styles, provenance and role
coverage; HTML/CSS render smoke when a `semalume-rs` binary and build artifacts are present):

```sh
ruby tools/test_theme_importers.rb \
  --vocabulary ../grammars/vocabulary/semalume-vocabulary.json
```

## Bidirectional TextMate / VS Code theme bridge

The bridge maps in both directions through the versioned role <-> scope table in
`mapping/bridge.json` (see `docs/textmate-bridge.md` for the full contract and fidelity limits):

```sh
# Rebuild / verify the versioned mapping manifest against the grammars TSV sources
ruby tools/build_bridge_mapping.rb --grammars ../grammars
ruby tools/build_bridge_mapping.rb --grammars ../grammars --check

# Export a compiled theme (.smlt.json) or theme source (.slt) to VS Code JSON,
# TextMate .tmTheme and CSS variables (all formats; --format vscode|textmate|css)
ruby tools/export_theme.rb --input mytheme.slt --out-dir dist/export \
  --vocabulary ../grammars/vocabulary/semalume-vocabulary.json \
  --report dist/export/mytheme.export-report.json
```

`export_theme.rb` writes `<id>.vscode.json` (`tokenColors` + editor colours), `<id>.tmTheme`
(XML plist) and `<id>.variables.css` (CSS custom properties + `.sl-<role>` classes), retaining
theme checksum, provenance and mapping metadata in each artifact and in a
`semalume.theme-export-report` manifest. Unmapped roles, modifier selectors, unsupported style
properties (`font_family`, `font_width`, `overline`, `superscript`, `subscript`, `highlight`) and
approximations (`font_weight`, `font_style: oblique`) are reported explicitly; the CSS variables
export preserves every resolved property and modifier selector.

Import reports also carry the versioned `mapping` receipt. The mapping manifest and roundtrip
conformance tests (real VS Code/TextMate fixtures covering all 55 mapped roles, re-import
comparison, artifact validity and determinism) run in CI and compare the committed
`validation/bridge-conformance.json` receipt:

```sh
ruby tools/test_theme_bridge.rb \
  --vocabulary ../grammars/vocabulary/semalume-vocabulary.json
```

## Release provenance and reproducibility

The theme registry has no standalone release artifacts: compiled
`semalume.theme` packages are produced deterministically by the Semalume
compiler from `.slt` sources (canonical checksums, sorted selectors, committed
`dist/` snapshots and validation receipts checked in CI) and are distributed
inside the canonical data bundle built by `semalume/grammars`. That bundle's
manifest pins the `semalume/themes` source commit and the compiler version,
and the bundle manifest, registry index, checksums, and tarball are covered
by GitHub artifact attestations (Sigstore, SLSA build provenance predicate
`https://slsa.dev/provenance/v1`). Verify a downloaded bundle before use:

```sh
(cd semalume-data && sha256sum -c SHA256SUMS)
gh attestation verify semalume-data/manifest.json --repo semalume/grammars
gh attestation verify semalume-data/registry/bundles/<bundle_version>.tar.gz --repo semalume/grammars
```

The canonical data bundle is rebuilt twice from pinned commits by
`semalume/grammars` `.github/workflows/reproducibility.yml` and must be
byte-identical. See `semalume/.github/PROVENANCE.md` for the organization
policy and documented SLSA and reproducibility limitations.
