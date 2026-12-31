# TextMate / VS Code theme bridge

Semalume stores themes as semantic role artifacts (`.slt` sources compiled to
`.smlt.json` packages). The bridge converts between those artifacts and the
TextMate / VS Code theme ecosystem in both directions, through a versioned
role <-> scope mapping table and with explicit loss reporting.

## Mapping table

`mapping/bridge.json` (`kind: "semalume.theme-bridge-mapping"`,
`schema_version: "1.0.0"`, `mapping_version: "1.0.0"`) is the versioned
bidirectional mapping table:

- `tables.textmate-scopes` — `scope_to_role` (the forward TextMate scope ->
  role direction) and `role_to_scopes` (the derived reverse role -> scope list
  with a canonical export scope per role + modifier combination). The canonical
  scope prefers the scope equal to the role name, then the shallowest/shortest
  scope, then lexical order.
- `tables.prism-tokens` — `token_to_role` and `role_to_tokens` for the Prism
  importer.

The shared TSV sources in the grammars repository remain the single source of
truth: `mapping/ecosystem/textmate-scopes.tsv` and
`mapping/ecosystem/prism-tokens.tsv`. `mapping/bridge.json` records each
source's `sha256` and the mapping version; importer/export reports embed a
mapping receipt (`table`, `version`, `sha256`, `manifest_match`). Regenerate
and verify the manifest against the grammars checkout:

```sh
ruby tools/build_bridge_mapping.rb --grammars ../grammars            # regenerate
ruby tools/build_bridge_mapping.rb --grammars ../grammars --check    # CI drift gate
# bump the mapping version deliberately when the TSV content changes:
ruby tools/build_bridge_mapping.rb --grammars ../grammars --version 1.1.0
```

CI fails when the grammars TSV checksums no longer match the manifest or when
the committed `validation/bridge-conformance.json` receipt drifts.

## Import (external theme -> SMLT)

```sh
# TextMate .tmTheme XML plist
ruby tools/import_tmtheme.rb --input theme.tmTheme --id tmtheme.mytheme \
  --license MIT --vocabulary ../grammars/vocabulary/semalume-vocabulary.json \
  --report import-report.json

# VS Code theme JSON (include chains are merged automatically)
ruby tools/import_tmtheme.rb --input mytheme.json --id vscode.mytheme \
  --license MIT --vocabulary ../grammars/vocabulary/semalume-vocabulary.json

# Prism CSS theme
ruby tools/import_prism.rb --input prism-mytheme.css --id prism.mytheme \
  --license MIT --vocabulary ../grammars/vocabulary/semalume-vocabulary.json
```

Importers map token taxonomies onto canonical semantic roles, merge repeated
rules per role/modifier by scope specificity and later-rule order, emit `.slt`
through `Semalume::ModelDSL.theme_to_dsl` with a compile round-trip checksum
check, and report losses (`semalume.theme-import-report`) for unmapped scopes
or tokens, dropped descendant contexts, unsupported colour values, defaulted
base colours and unimported VS Code `semanticTokenColors`. TextMate
`fontStyle` carries `bold`, `italic`, `underline` and `strikethrough` (the
latter up to the schema's `strikethrough` property). Import reports include the
versioned `mapping` receipt.

## Export (SMLT -> VS Code / TextMate / CSS variables)

`tools/export_theme.rb` (library: `tools/lib/theme_bridge.rb`,
`ThemeBridge.export`) accepts a compiled `.smlt.json` package or a `.slt` source
(the source is compiled through the vocabulary):

```sh
# All formats (VS Code JSON, TextMate .tmTheme, CSS variables)
ruby tools/export_theme.rb --input mytheme.slt --out-dir dist/export \
  --vocabulary ../grammars/vocabulary/semalume-vocabulary.json \
  --report dist/export/mytheme.export-report.json

# One format only
ruby tools/export_theme.rb --input mytheme.smlt.json --out-dir dist/export \
  --format vscode --vocabulary ../grammars/vocabulary/semalume-vocabulary.json
```

Outputs:

- `<id>.vscode.json` — VS Code colour theme JSON (`type`, `colors`
  `editor.background`/`editor.foreground`, `tokenColors` with `scope` and
  `settings.foreground`/`background`/`fontStyle`, plus a `semalume` metadata
  object carrying theme id/version/checksum, mapping version/checksum and full
  provenance). The `semalume` key is ignored by VS Code/Shiki.
- `<id>.tmTheme` — TextMate XML plist with base settings and per-scope rules;
  provenance and mapping metadata are stored in a `semalume` dict.
- `<id>.variables.css` — CSS custom properties (`--sl-<role>-foreground`,
  `-background`, `-font-weight`, `-font-style`, `-font-family`,
  `-font-stretch`, `-text-decoration`, `-vertical-align`, `-highlight`) for
  every vocabulary role and modifier selector, plus matching `.sl-<role>`
  classes that reference the variables. This export is lossless for the theme
  artifact.

Every export writes a `semalume.theme-export-report` receipt (with `--report`)
containing the theme checksum, provenance, mapping receipt, counts, written
formats and per-bucket losses/approximations. Exports are deterministic for a
given input (pass `--exported-at DATE` only when a timestamp is wanted).

## Fidelity limits

The bridge reports everything it cannot represent rather than dropping it:

| Construct | VS Code JSON / TextMate plist | CSS variables |
| --- | --- | --- |
| 55 mapped vocabulary roles | Exported with canonical scope; round-trips losslessly | Exported (all 90 roles) |
| 35 roles without a TextMate scope | Reported as `roles_without_scope`; omitted | Exported |
| `bold`, `italic`, `underline`, `strikethrough` | `fontStyle` tokens; preserved (import reads `strikethrough` too) | `font-weight`/`font-style`/`text-decoration` |
| `font_family`, `font_width` | Reported as `textmate_unsupported_properties` | `font-family`, `font-stretch` |
| `overline`, `superscript`, `subscript`, `highlight` | Reported as `textmate_unsupported_properties` | `text-decoration` / `vertical-align` / `--sl-<role>-highlight` |
| `font_weight` (non-normal/bold), `font_style: oblique` | Approximated as bold/italic and reported as `textmate_approximated_properties` | Exact |
| Modifier selectors | Exported only when the mapping has a role+modifiers entry; otherwise reported as `modifier_selectors_without_scope` | Exported as `.sl-<role>--<modifier>` |
| Token background equal to base | Omitted (re-import restores base background) | Emitted |
| Contextual descendant scopes, `semanticTokenColors`, unsupported colours | Import loss buckets (see importers) | n/a |
| 8-digit alpha colours | Preserved as `#rrggbbaa` (VS Code supports them) | Emitted as-is |

Roundtrip conformance fixtures (`fixtures/bridge/roundtrip-vscode.json` and
`fixtures/bridge/roundtrip.tmTheme`) cover all 55 mapped roles with
foreground, background override and every supported `fontStyle` token; import
-> export -> re-import is lossless for all mapped roles for both formats.

## Conformance tests and receipt

```sh
ruby tools/test_theme_bridge.rb \
  --vocabulary ../grammars/vocabulary/semalume-vocabulary.json
# regenerate the committed receipt after a deliberate mapping/export change
ruby tools/test_theme_bridge.rb \
  --vocabulary ../grammars/vocabulary/semalume-vocabulary.json --update-receipt
```

The test validates the mapping tables against the grammars TSV checksums, tests
import mapping receipts, exports both fixture formats, validates every emitted
artifact (VS Code JSON structure and scopes, plist parseability/rules, CSS
variable/class consistency), verifies determinism and provenance retention,
verifies loss/approximation reporting (including modifiers, font weight/style,
font family, overline and highlight), and compares the generated conformance
receipt with the committed `validation/bridge-conformance.json`. The receipt
records the mapping receipt, coverage counts, roundtrip results, exported
artifact checksums and the documented fidelity limits.

The registry website (`semalume/semalume.github.io`) renders every registry
theme — including imported themes and newly added accessible variants — from
the same compiled theme packages, while the CSS variables export can be
included directly in any web page to preview an exported theme.
