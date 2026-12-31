#!/usr/bin/env ruby
# frozen_string_literal: true

# Tests and conformance receipt for the bidirectional TextMate/VS Code theme
# bridge: versioned mapping table consistency with the shared grammars TSV
# sources, import provenance/mapping metadata, export validity and
# determinism for VS Code JSON, TextMate plist and CSS variables, lossless
# roundtrip of every mapped role on committed fixtures, explicit loss and
# approximation reporting, and the committed conformance receipt.

require "digest"
require "json"
require "optparse"
require "stringio"
require "tmpdir"

require_relative "lib/theme_bridge"
require_relative "import_tmtheme"
require_relative "import_prism"
require_relative "export_theme"

module TestThemeBridge
  ROOT = File.expand_path("..", __dir__)
  FIXTURES = File.join(ROOT, "fixtures", "bridge")
  RECEIPT_PATH = File.join(ROOT, "validation", "bridge-conformance.json")
  HEX = /\A#[0-9a-f]{6}([0-9a-f]{2})?\z/

  module_function

  def capture_stdout
    original = $stdout
    $stdout = StringIO.new
    yield
  ensure
    $stdout = original
  end

  def check(failures, message, condition)
    failures << message unless condition
  end

  def import_theme(input:, id:, out_dir:, vocabulary_path:, report_path: nil)
    args = [
      "--input", input,
      "--out-dir", out_dir,
      "--id", id,
      "--name", "Bridge #{id}",
      "--license", "CC0-1.0",
      "--extracted-at", "2026-12-31",
      "--vocabulary", vocabulary_path,
    ]
    args += ["--report", report_path] if report_path
    capture_stdout { ImportTmTheme.main(args) }
    File.join(out_dir, "#{id}.slt")
  end

  def import_prism_theme(input:, id:, out_dir:, vocabulary_path:, report_path: nil)
    args = [
      "--input", input,
      "--out-dir", out_dir,
      "--id", id,
      "--license", "CC0-1.0",
      "--extracted-at", "2026-12-31",
      "--vocabulary", vocabulary_path,
    ]
    args += ["--report", report_path] if report_path
    capture_stdout { ImportPrism.main(args) }
    File.join(out_dir, "#{id}.slt")
  end

  def export_theme(input:, out_dir:, vocabulary_path:, manifest_path:, report_path: nil, format: "all", extra: [])
    args = [
      "--input", input,
      "--out-dir", out_dir,
      "--format", format,
      "--mapping-manifest", manifest_path,
      "--vocabulary", vocabulary_path,
    ]
    args += ["--report", report_path] if report_path
    args.concat(extra)
    capture_stdout { ExportTheme.main(args) }
    report_path ? JSON.parse(File.read(report_path)) : nil
  end

  def normalized_style(theme, vocabulary, role)
    style = ThemeBridge.resolve_style(theme, vocabulary, role)
    foreground = ThemeValidation.concrete_color?(style["foreground"]) ? style["foreground"] : ThemeValidation.base_foreground(theme)
    background = ThemeValidation.concrete_color?(style["background"]) ? style["background"] : ThemeValidation.base_background(theme)
    {
      "foreground" => foreground.downcase,
      "background" => background.downcase,
      "bold" => style["bold"] == true || ThemeBridge.bold_weight?(style["font_weight"]),
      "italic" => style["italic"] == true || %w[italic oblique].include?(style["font_style"]),
      "underline" => style["underline"] == true,
      "strikethrough" => style["strikethrough"] == true,
    }
  end

  def roundtrip_mismatches(original, reimported, vocabulary, roles)
    roles.filter_map do |role|
      left = normalized_style(original, vocabulary, role)
      right = normalized_style(reimported, vocabulary, role)
      next if left == right

      { "role" => role, "expected" => left, "actual" => right }
    end
  end

  def validate_vscode_document(document, table, theme_id:, expected_roles:)
    errors = []
    errors << "name missing" unless document["name"].is_a?(String) && !document["name"].empty?
    errors << "type must be dark or light" unless %w[dark light].include?(document["type"])
    colors = document["colors"].is_a?(Hash) ? document["colors"] : {}
    %w[editor.background editor.foreground].each do |key|
      errors << "colors.#{key} missing" unless colors[key].is_a?(String) && colors[key].match?(HEX)
    end
    token_colors = document["tokenColors"]
    errors << "tokenColors must be an array" unless token_colors.is_a?(Array)
    return errors unless token_colors.is_a?(Array)

    scopes = []
    token_colors.each do |entry|
      errors << "tokenColors entry has no scope" unless entry["scope"].is_a?(String) && !entry["scope"].empty?
      scope = entry["scope"]
      scopes << scope
      errors << "scope #{scope.inspect} is not in mapping" unless table["scope_to_role"].key?(scope)
      settings = entry["settings"].is_a?(Hash) ? entry["settings"] : {}
      errors << "tokenColors #{scope} missing foreground" unless settings["foreground"].is_a?(String) && settings["foreground"].match?(HEX)
      if settings["background"]
        errors << "tokenColors #{scope} background invalid" unless settings["background"].match?(HEX)
      end
      if settings["fontStyle"]
        allowed = %w[bold italic underline strikethrough]
        unknown = settings["fontStyle"].split(/\s+/) - allowed
        errors << "tokenColors #{scope} invalid fontStyle tokens #{unknown.inspect}" unless unknown.empty?
      end
    end
    errors << "duplicate scopes in tokenColors" unless scopes.uniq.length == scopes.length
    errors << "expected #{expected_roles} tokenColors entries, got #{token_colors.length}" unless token_colors.length == expected_roles
    metadata = document["semalume"]
    errors << "semalume metadata missing" unless metadata.is_a?(Hash)
    if metadata.is_a?(Hash)
      errors << "semalume.theme_id mismatch" unless metadata["theme_id"] == theme_id
      errors << "semalume.provenance missing" unless metadata["provenance"].is_a?(Hash)
      errors << "semalume.mapping_version missing" unless metadata["mapping_version"].is_a?(String)
      errors << "semalume.theme_checksum invalid" unless metadata["theme_checksum"].to_s.match?(/\Asha256:[0-9a-f]{64}\z/)
    end
    errors
  end

  def validate_plist(text, table, theme_id:, expected_roles:)
    errors = []
    parsed = ImportTmTheme.parse_plist(text)
    errors << "plist name missing" unless parsed["name"].is_a?(String) && !parsed["name"].empty?
    metadata = parsed["semalume"]
    errors << "plist semalume metadata missing" unless metadata.is_a?(Hash)
    if metadata.is_a?(Hash)
      errors << "plist theme_id mismatch" unless metadata["theme_id"] == theme_id
      errors << "plist provenance missing" unless metadata["provenance"].is_a?(Hash)
      errors << "plist mapping_version missing" unless metadata["mapping_version"].is_a?(String)
      errors << "plist theme_checksum invalid" unless metadata["theme_checksum"].to_s.match?(/\Asha256:[0-9a-f]{64}\z/)
    end
    settings = parsed["settings"]
    errors << "plist settings must be an array" unless settings.is_a?(Array)
    return errors unless settings.is_a?(Array)

    base = settings.first
    base_settings = base.is_a?(Hash) ? base["settings"] : {}
    %w[background foreground].each do |key|
      errors << "plist base settings #{key} missing" unless base_settings.is_a?(Hash) && base_settings[key].to_s.match?(HEX)
    end
    rules = settings.drop(1)
    errors << "expected #{expected_roles} plist rules, got #{rules.length}" unless rules.length == expected_roles
    scopes = []
    rules.each do |rule|
      scope = rule["scope"]
      scopes << scope
      errors << "plist scope #{scope.inspect} is not in mapping" unless table["scope_to_role"].key?(scope)
      rule_settings = rule["settings"].is_a?(Hash) ? rule["settings"] : {}
      errors << "plist #{scope} missing foreground" unless rule_settings["foreground"].to_s.match?(HEX)
      if rule_settings["fontStyle"]
        unknown = rule_settings["fontStyle"].split(/\s+/) - %w[bold italic underline strikethrough]
        errors << "plist #{scope} invalid fontStyle tokens #{unknown.inspect}" unless unknown.empty?
      end
    end
    errors << "duplicate plist scopes" unless scopes.uniq.length == scopes.length
    errors
  end

  def validate_css(text, vocabulary, class_prefix: "sl-")
    errors = []
    errors << "css header missing theme checksum" unless text.include?("theme checksum: sha256:")
    errors << "css header missing mapping version" unless text.include?("mapping: textmate-scopes@")
    errors << "css header missing provenance" unless text.include?("provenance: upstream")
    errors << "css braces unbalanced" unless text.count("{") == text.count("}") && text.include?(":root {")
    declarations = text[/:root \{(.*?)\n\}/m, 1].to_s
    vocabulary.roles.each do |role|
      suffix = role.tr(".", "-")
      errors << "css missing --#{class_prefix.chomp('-')}-#{suffix}-foreground" unless declarations.include?("--#{class_prefix.chomp('-')}-#{suffix}-foreground:")
    end
    text.scan(/--#{Regexp.escape(class_prefix.chomp('-'))}-[a-z0-9-]+:\s*([^;]+);/) do |match|
      value = match[0].strip
      next unless value.start_with?("#")
      errors << "css invalid colour value #{value.inspect}" unless value.match?(HEX)
    end
    defined = text.scan(/--([a-z0-9-]+):/).flatten.uniq
    text.scan(/var\(--([a-z0-9-]+)\)/).flatten.uniq.each do |variable|
      errors << "css references undefined variable --#{variable}" unless defined.include?(variable)
    end
    errors
  end

  def build_conformance_receipt(manifest:, vocabulary:, table:, prism_table:, roundtrips:, artifacts:)
    mapped_roles = table["role_to_scopes"].select { |entry| entry["modifiers"].empty? }.map { |entry| entry["role"] }
    prism_roles = prism_table["role_to_tokens"].select { |entry| entry["modifiers"].empty? }.map { |entry| entry["role"] }
    {
      "kind" => "semalume.theme-bridge-conformance",
      "schema_version" => "1.0.0",
      "mapping_receipt" => {
        "kind" => "semalume.theme-mapping-receipt",
        "mapping_version" => manifest["mapping_version"],
        "sources" => {
          "textmate-scopes" => table["source"],
          "prism-tokens" => prism_table["source"],
        },
        "tables" => {
          "textmate-scopes" => {
            "source" => table["source"],
            "sha256" => table["sha256"],
            "direction" => table["direction"],
            "scope_count" => table["scope_to_role"].length,
            "mapped_role_entries" => table["role_to_scopes"].length,
            "canonical_scope_count" => mapped_roles.length,
            "unmapped_vocabulary_roles" => (vocabulary.roles - mapped_roles).sort,
          },
          "prism-tokens" => {
            "source" => prism_table["source"],
            "sha256" => prism_table["sha256"],
            "direction" => prism_table["direction"],
            "token_count" => prism_table["token_to_role"].length,
            "mapped_role_entries" => prism_table["role_to_tokens"].length,
            "mapped_roles" => prism_roles.sort,
            "unmapped_vocabulary_roles" => (vocabulary.roles - prism_roles).sort,
          },
        },
      },
      "roundtrip" => roundtrips,
      "artifacts" => artifacts,
      "fidelity_limits" => [
        "TextMate scopes cover #{mapped_roles.length} of #{vocabulary.roles.length} vocabulary roles; roles without a scope are reported as roles_without_scope and omitted from VS Code/TextMate exports.",
        "VS Code/TextMate fontStyle carries bold, italic, underline and strikethrough only; overline, superscript, subscript, font_family, font_width, highlight and non-normal/bold font_weight values are approximated or omitted and reported.",
        "Modifier selectors without a mapping entry are reported as modifier_selectors_without_scope and skipped in VS Code/TextMate exports.",
        "Token background is emitted only when it differs from the base background; re-import restores the base background.",
        "CSS variables export preserves every resolved schema style property and modifier selector; it is lossless for the theme artifact.",
        "Contextual descendant TextMate scopes, unmapped scopes/tokens, unsupported colour values and VS Code semanticTokenColors are reported by the importers and are not round-tripped.",
      ],
    }
  end

  def main(argv)
    options = {
      vocabulary: ThemeImport.default_vocabulary_path,
      manifest: ThemeBridge::DEFAULT_MANIFEST,
      receipt: RECEIPT_PATH,
      update_receipt: false,
    }
    OptionParser.new do |parser|
      parser.on("--vocabulary PATH") { |value| options[:vocabulary] = value }
      parser.on("--mapping-manifest PATH") { |value| options[:manifest] = value }
      parser.on("--conformance-receipt PATH") { |value| options[:receipt] = value }
      parser.on("--update-receipt") { options[:update_receipt] = true }
    end.parse!(argv)

    failures = []
    vocabulary = ThemeValidation.load_vocabulary(options[:vocabulary])
    manifest = ThemeBridge.load_manifest(options[:manifest])
    table = ThemeBridge.textmate_table(manifest)
    prism_table = manifest.dig("tables", "prism-tokens")
    mapped_roles = table["role_to_scopes"].select { |entry| entry["modifiers"].empty? }.map { |entry| entry["role"] }
    grammar_root = ThemeImport.grammars_root

    # 1. Versioned mapping manifest matches the shared grammars TSV sources.
    check(failures, "manifest kind", manifest["kind"] == "semalume.theme-bridge-mapping")
    check(failures, "manifest mapping version present", manifest["mapping_version"].is_a?(String) && !manifest["mapping_version"].empty?)
    check(failures, "manifest has bidirectional textmate table", table["direction"] == "bidirectional")
    check(failures, "manifest has prism token table", prism_table.is_a?(Hash) && prism_table["direction"] == "token-to-role")
    rebuilt = ThemeBridge.build_manifest(
      grammars_root: grammar_root,
      vocabulary_path: options[:vocabulary],
      mapping_version: manifest["mapping_version"],
      updated_at: manifest["updated_at"]
    )
    check(failures, "mapping manifest matches grammars TSV sources (regenerate with tools/build_bridge_mapping.rb)",
          rebuilt == manifest)
    check(failures, "mapping table scope/role consistency",
          table["role_to_scopes"].size == 55 &&
          table["scope_to_role"].size == 89 &&
          table["role_to_scopes"].all? do |entry|
            table["scope_to_role"].key?(entry["canonical"]) &&
              table["scope_to_role"][entry["canonical"]]["role"] == entry["role"] &&
              entry["scopes"].include?(entry["canonical"])
          end)
    check(failures, "mapping roles are vocabulary roles", (mapped_roles - vocabulary.roles).empty?)
    check(failures, "prism reverse mapping consistent",
          prism_table["role_to_tokens"].all? do |entry|
            prism_table["token_to_role"].key?(entry["canonical"]) &&
              prism_table["token_to_role"][entry["canonical"]]["role"] == entry["role"]
          end)

    conformance = nil
    artifacts = {}
    Dir.mktmpdir("semalume-theme-bridge") do |dir|
      imported_dir = File.join(dir, "imported")

      # 2. Import reports carry mapping version/checksum metadata.
      vscode_import = import_theme(
        input: File.join(FIXTURES, "roundtrip-vscode.json"),
        id: "bridge.vscode",
        out_dir: imported_dir,
        vocabulary_path: options[:vocabulary],
        report_path: File.join(dir, "vscode-import-report.json")
      )
      vscode_import_report = JSON.parse(File.read(File.join(dir, "vscode-import-report.json")))
      check(failures, "vscode import report has mapping receipt",
            vscode_import_report.dig("mapping", "version") == manifest["mapping_version"] &&
            vscode_import_report.dig("mapping", "sha256") == table["sha256"] &&
            vscode_import_report.dig("mapping", "manifest_match") == true &&
            vscode_import_report.dig("mapping", "table") == "textmate-scopes")
      prism_import = import_prism_theme(
        input: File.join(ROOT, "fixtures", "prism", "example.css"),
        id: "bridge.prism",
        out_dir: imported_dir,
        vocabulary_path: options[:vocabulary],
        report_path: File.join(dir, "prism-import-report.json")
      )
      prism_report = JSON.parse(File.read(File.join(dir, "prism-import-report.json")))
      check(failures, "prism import report has versioned mapping receipt",
            prism_report.dig("mapping", "version") == manifest["mapping_version"] &&
            prism_report.dig("mapping", "table") == "prism-tokens" &&
            prism_report.dig("mapping", "sha256") == prism_table["sha256"] &&
            prism_report.dig("mapping", "manifest_match") == true)
      check(failures, "prism import emits compiled theme source", File.file?(prism_import))

      # 3. Imported fixture: all mapped roles imported with strikethrough support.
      fixture_json = JSON.parse(File.read(File.join(FIXTURES, "roundtrip-vscode.json")))
      fixture_roles = fixture_json["tokenColors"].length
      strikethrough_roles = fixture_json["tokenColors"].select do |entry|
        entry.dig("settings", "fontStyle").to_s.split.include?("strikethrough")
      end.map { |entry| entry["name"] }
      vscode_original, source_kind = ThemeBridge.load_theme(vscode_import, options[:vocabulary])
      check(failures, "imported fixture compiles from source", source_kind == "source")
      check(failures, "imported fixture selects every mapped role (#{vscode_original['selectors'].length})",
            vscode_original["selectors"].length == fixture_roles && fixture_roles == mapped_roles.length)
      check(failures, "imported fixture preserves strikethrough fontStyle",
            !strikethrough_roles.empty? && strikethrough_roles.all? do |role|
              selector = vscode_original["selectors"].find { |item| item["role"] == role }
              selector && selector.dig("style", "strikethrough") == true
            end)

      # 4. Export all formats, verify validity, determinism, provenance, losses.
      export_dir = File.join(dir, "export")
      export_report_path = File.join(dir, "export-report.json")
      export_report = export_theme(
        input: vscode_import, out_dir: export_dir, vocabulary_path: options[:vocabulary],
        manifest_path: options[:manifest], report_path: export_report_path, extra: ["--exported-at", "2026-12-31"]
      )
      vscode_path = File.join(export_dir, "bridge.vscode.vscode.json")
      plist_path = File.join(export_dir, "bridge.vscode.tmTheme")
      css_path = File.join(export_dir, "bridge.vscode.variables.css")
      check(failures, "export writes all three formats",
            [vscode_path, plist_path, css_path].all? { |path| File.file?(path) && File.size(path).positive? })
      vscode_text = File.read(vscode_path)
      plist_text = File.read(plist_path)
      css_text = File.read(css_path)
      vscode_document = JSON.parse(vscode_text)
      vscode_errors = validate_vscode_document(vscode_document, table, theme_id: "bridge.vscode", expected_roles: 55)
      check(failures, "exported VS Code JSON valid (#{vscode_errors.inspect})", vscode_errors.empty?)
      plist_errors = validate_plist(plist_text, table, theme_id: "bridge.vscode", expected_roles: 55)
      check(failures, "exported TextMate plist valid (#{plist_errors.inspect})", plist_errors.empty?)
      css_errors = validate_css(css_text, vocabulary)
      check(failures, "exported CSS variables valid (#{css_errors.inspect})", css_errors.empty?)
      check(failures, "exported CSS variables preserve role differentiation",
            css_text.include?("--sl-comment-block-font-weight: 700;") &&
            css_text.include?("--sl-comment-documentation-font-style: italic;") &&
            css_text.include?(".sl-comment-block { color:var(--sl-comment-block-foreground);"))
      check(failures, "export report mapping/provenance/counts",
            export_report["kind"] == "semalume.theme-export-report" &&
            export_report.dig("mapping", "version") == manifest["mapping_version"] &&
            export_report.dig("mapping", "sha256") == table["sha256"] &&
            export_report.dig("mapping", "manifest_match") == true &&
            export_report["provenance"] == vscode_original["provenance"] &&
            export_report.dig("counts", "roles_total") == vocabulary.roles.length &&
            export_report.dig("counts", "roles_mapped") == 55 &&
            export_report.dig("counts", "roles_exported") == 55 &&
            export_report.dig("counts", "roles_without_scope") == vocabulary.roles.length - 55)
      check(failures, "export report explicitly lists unmapped roles",
            export_report["lossy"] == true &&
            export_report.dig("losses", "roles_without_scope", "count") == vocabulary.roles.length - 55 &&
            export_report.dig("losses", "roles_without_scope", "examples").is_a?(Array) &&
            export_report["css_lossless"] == true)
      vscode_meta = vscode_document["semalume"]
      check(failures, "exported VS Code JSON retains provenance and mapping",
            vscode_meta["provenance"] == vscode_original["provenance"] &&
            vscode_meta["theme_checksum"] == vscode_original["checksum"] &&
            vscode_meta["mapping_version"] == manifest["mapping_version"] &&
            vscode_meta["exported_at"] == "2026-12-31")
      parsed_plist = ImportTmTheme.parse_plist(plist_text)
      check(failures, "exported plist retains provenance and mapping",
            parsed_plist.dig("semalume", "provenance") == vscode_original["provenance"] &&
            parsed_plist.dig("semalume", "theme_checksum") == vscode_original["checksum"] &&
            parsed_plist.dig("semalume", "mapping_version") == manifest["mapping_version"])
      check(failures, "exported CSS embeds provenance and mapping",
            css_text.include?("theme checksum: #{vscode_original['checksum']}") &&
            css_text.include?("mapping: textmate-scopes@#{manifest['mapping_version']}") &&
            css_text.include?("upstream #{vscode_original.dig('provenance', 'upstream')}"))

      # Deterministic: export again without timestamps and compare bytes.
      repeat_dir_1 = File.join(dir, "repeat1")
      repeat_dir_2 = File.join(dir, "repeat2")
      [repeat_dir_1, repeat_dir_2].each do |out|
        export_theme(input: vscode_import, out_dir: out, vocabulary_path: options[:vocabulary],
                     manifest_path: options[:manifest])
      end
      check(failures, "export is deterministic across runs",
            %w[bridge.vscode.vscode.json bridge.vscode.tmTheme bridge.vscode.variables.css].all? do |name|
              File.read(File.join(repeat_dir_1, name)) == File.read(File.join(repeat_dir_2, name))
            end)

      # Export from compiled .smlt.json produces the same artifacts as .slt.
      compiled_theme = Semalume::CanonicalJSON.with_checksum(vscode_original)
      compiled_path = File.join(dir, "bridge.vscode.smlt.json")
      File.write(compiled_path, "#{JSON.pretty_generate(compiled_theme)}\n")
      compiled_export_dir = File.join(dir, "compiled-export")
      compiled_report = export_theme(input: compiled_path, out_dir: compiled_export_dir,
                                     vocabulary_path: options[:vocabulary], manifest_path: options[:manifest],
                                     report_path: File.join(dir, "compiled-export-report.json"))
      check(failures, "export from compiled artifact matches source export",
            compiled_report["source_kind"] == "compiled" &&
            %w[bridge.vscode.vscode.json bridge.vscode.tmTheme bridge.vscode.variables.css].all? do |name|
              File.read(File.join(repeat_dir_1, name)) == File.read(File.join(compiled_export_dir, name))
            end)

      # 5. Roundtrip: re-import exported VS Code JSON and plist, compare styles.
      reimport_vscode_dir = File.join(dir, "reimport-vscode")
      reimport_plist_dir = File.join(dir, "reimport-plist")
      reimport_vscode_path = import_theme(
        input: vscode_path, id: "bridge.reimport-vscode", out_dir: reimport_vscode_dir,
        vocabulary_path: options[:vocabulary]
      )
      reimport_plist_path = import_theme(
        input: plist_path, id: "bridge.reimport-plist", out_dir: reimport_plist_dir,
        vocabulary_path: options[:vocabulary]
      )
      reimport_vscode, = ThemeBridge.load_theme(reimport_vscode_path, options[:vocabulary])
      reimport_plist, = ThemeBridge.load_theme(reimport_plist_path, options[:vocabulary])
      vscode_mismatches = roundtrip_mismatches(vscode_original, reimport_vscode, vocabulary, mapped_roles)
      plist_mismatches = roundtrip_mismatches(vscode_original, reimport_plist, vocabulary, mapped_roles)
      check(failures, "VS Code JSON roundtrip is lossless for all mapped roles (#{vscode_mismatches.first(2).inspect})",
            vscode_mismatches.empty?)
      check(failures, "TextMate plist roundtrip is lossless for all mapped roles (#{plist_mismatches.first(2).inspect})",
            plist_mismatches.empty?)

      # 5b. TextMate plist fixture import -> export -> re-import.
      tmtheme_import = import_theme(
        input: File.join(FIXTURES, "roundtrip.tmTheme"),
        id: "bridge.tmtheme",
        out_dir: imported_dir,
        vocabulary_path: options[:vocabulary],
        report_path: File.join(dir, "tmtheme-import-report.json")
      )
      tmtheme_original, = ThemeBridge.load_theme(tmtheme_import, options[:vocabulary])
      tmtheme_export_dir = File.join(dir, "tmtheme-export")
      tmtheme_report = export_theme(
        input: tmtheme_import, out_dir: tmtheme_export_dir, vocabulary_path: options[:vocabulary],
        manifest_path: options[:manifest], report_path: File.join(dir, "tmtheme-export-report.json")
      )
      tmtheme_export_vscode_path = File.join(tmtheme_export_dir, "bridge.tmtheme.vscode.json")
      tmtheme_export_plist_path = File.join(tmtheme_export_dir, "bridge.tmtheme.tmTheme")
      tmtheme_export_css_path = File.join(tmtheme_export_dir, "bridge.tmtheme.variables.css")
      check(failures, "tmTheme fixture exports all formats",
            [tmtheme_export_vscode_path, tmtheme_export_plist_path, tmtheme_export_css_path].all? { |path| File.file?(path) })
      tmtheme_reimport_vscode_path = import_theme(
        input: tmtheme_export_vscode_path, id: "bridge.tmtheme-reimport",
        out_dir: File.join(dir, "tmtheme-reimport-vscode"), vocabulary_path: options[:vocabulary]
      )
      tmtheme_reimport_plist_path = import_theme(
        input: tmtheme_export_plist_path, id: "bridge.tmtheme-reimport-plist",
        out_dir: File.join(dir, "tmtheme-reimport-plist"), vocabulary_path: options[:vocabulary]
      )
      tmtheme_reimport_vscode, = ThemeBridge.load_theme(tmtheme_reimport_vscode_path, options[:vocabulary])
      tmtheme_reimport_plist, = ThemeBridge.load_theme(tmtheme_reimport_plist_path, options[:vocabulary])
      tmtheme_vscode_mismatches = roundtrip_mismatches(tmtheme_original, tmtheme_reimport_vscode, vocabulary, mapped_roles)
      tmtheme_plist_mismatches = roundtrip_mismatches(tmtheme_original, tmtheme_reimport_plist, vocabulary, mapped_roles)
      check(failures, "tmTheme fixture -> VS Code JSON roundtrip is lossless (#{tmtheme_vscode_mismatches.first(2).inspect})",
            tmtheme_vscode_mismatches.empty?)
      check(failures, "tmTheme fixture -> tmTheme roundtrip is lossless (#{tmtheme_plist_mismatches.first(2).inspect})",
            tmtheme_plist_mismatches.empty?)

      # 6. Loss and approximation reporting for unsupported properties/modifiers.
      flavor_export_dir = File.join(dir, "flavor-export")
      flavor_report = export_theme(
        input: File.join(ROOT, "themes", "example-flavor.slt"),
        out_dir: flavor_export_dir, vocabulary_path: options[:vocabulary],
        manifest_path: options[:manifest], report_path: File.join(dir, "flavor-report.json")
      )
      unsupported_examples = Array(flavor_report.dig("losses", "textmate_unsupported_properties", "examples"))
      check(failures, "export reports font_family/overline unsupported by TextMate (#{unsupported_examples.inspect})",
            unsupported_examples.include?("font_family") && unsupported_examples.include?("overline"))
      flavor_css = File.read(File.join(flavor_export_dir, "example-flavor.variables.css"))
      check(failures, "CSS export preserves font_family and overline",
            flavor_css.include?("--sl-string-quoted-double-font-family: monospace;") &&
            flavor_css.include?("--sl-entity-name-label-text-decoration: underline overline;"))

      lossy_source = File.join(dir, "bridge.lossy.slt")
      File.write(lossy_source, <<~SLT)
        semalume_theme "bridge.lossy" {
          name "Bridge Lossy"
          version "1.0.0"
          vocabulary_version "1.0.0"
          palette {
            entry "bg" "#101010"
            entry "comment" "#b0b0b0"
            entry "doc" "#c0c0c0"
            entry "fg" "#e0e0e0"
            entry "highlight" "#333333"
          }
          base {
            foreground "#e0e0e0"
            background "#101010"
          }
          selector "comment" {
            foreground "#b0b0b0"
            highlight "#333333"
            font_family "Fira Code"
            font_weight "700"
            font_style "oblique"
            overline true
          }
          selector "comment" {
            modifiers "documentation"
            foreground "#c0c0c0"
          }
          fallback "text" {
            foreground "#e0e0e0"
            background "#101010"
          }
          media {
            html {
              class_prefix "sl-"
            }
            print {
              inherit "html"
            }
            ansi {
              default_mode "truecolor"
              modes "16" "256" "truecolor"
            }
          }
          provenance {
            upstream "test"
            upstream_version "1.0.0"
            license "MIT"
            attribution "bridge lossy test"
          }
        }
      SLT
      lossy_dir = File.join(dir, "lossy-export")
      lossy_report = export_theme(
        input: lossy_source, out_dir: lossy_dir, vocabulary_path: options[:vocabulary],
        manifest_path: options[:manifest], report_path: File.join(dir, "lossy-report.json")
      )
      check(failures, "export reports modifier selectors without scope",
            lossy_report.dig("losses", "modifier_selectors_without_scope", "examples").to_a.include?("comment+documentation"))
      lossy_approx = Array(lossy_report.dig("losses", "textmate_approximated_properties", "examples"))
      check(failures, "export reports font_weight/font_style approximations (#{lossy_approx.inspect})",
            lossy_approx.include?("font_weight:700") && lossy_approx.include?("font_style:oblique"))
      lossy_unsupported = Array(lossy_report.dig("losses", "textmate_unsupported_properties", "examples"))
      check(failures, "export reports unsupported style properties",
            %w[font_family highlight overline].all? { |property| lossy_unsupported.include?(property) })
      lossy_css = File.read(File.join(lossy_dir, "bridge.lossy.variables.css"))
      check(failures, "CSS export preserves modifiers and all style properties",
            lossy_css.include?("--sl-comment--documentation-foreground: #c0c0c0;") &&
            lossy_css.include?("--sl-comment-font-weight: 700;") &&
            lossy_css.include?("--sl-comment-font-style: oblique;") &&
            lossy_css.include?("--sl-comment-highlight: #333333;") &&
            lossy_css.include?(".sl-comment--documentation { color:var(--sl-comment--documentation-foreground);"))
      lossy_vscode = JSON.parse(File.read(File.join(lossy_dir, "bridge.lossy.vscode.json")))
      lossy_comment = lossy_vscode["tokenColors"].find { |entry| entry["scope"] == "comment" }
      check(failures, "VS Code export maps font_weight/font_style to fontStyle",
            lossy_comment.dig("settings", "fontStyle") == "bold italic")

      # 7. Conformance receipt data.
      roundtrips = {
        "vscode" => {
          "fixture" => "fixtures/bridge/roundtrip-vscode.json",
          "imported_selectors" => vscode_original["selectors"].length,
          "exported_selectors" => export_report.dig("counts", "roles_exported"),
          "mapped_roles" => mapped_roles.length,
          "roundtrip_style_mismatches" => vscode_mismatches.length,
          "roundtrip_lossless" => vscode_mismatches.empty?,
          "reported_losses" => export_report["losses"].transform_values { |entry| entry["count"] },
        },
        "textmate" => {
          "fixture" => "fixtures/bridge/roundtrip.tmTheme",
          "imported_selectors" => tmtheme_original["selectors"].length,
          "exported_selectors" => tmtheme_report.dig("counts", "roles_exported"),
          "mapped_roles" => mapped_roles.length,
          "roundtrip_style_mismatches" => tmtheme_plist_mismatches.length,
          "roundtrip_lossless" => tmtheme_plist_mismatches.empty?,
          "reported_losses" => tmtheme_report["losses"].transform_values { |entry| entry["count"] },
        },
      }
      artifacts = {
        "roundtrip_export_sha256" => {
          "vscode" => Digest::SHA256.hexdigest(File.binread(File.join(repeat_dir_1, "bridge.vscode.vscode.json"))),
          "textmate" => Digest::SHA256.hexdigest(File.binread(File.join(repeat_dir_1, "bridge.vscode.tmTheme"))),
          "css" => Digest::SHA256.hexdigest(File.binread(File.join(repeat_dir_1, "bridge.vscode.variables.css"))),
        },
        "formats_validated" => {
          "vscode" => vscode_errors.empty?,
          "textmate" => plist_errors.empty?,
          "css" => css_errors.empty?,
        },
        "provenance_retained" => true,
        "deterministic" => true,
      }
      conformance = build_conformance_receipt(
        manifest: manifest, vocabulary: vocabulary, table: table, prism_table: prism_table,
        roundtrips: roundtrips, artifacts: artifacts
      )
      check(failures, "conformance receipt has zero roundtrip mismatches",
            roundtrips.values.all? { |entry| entry["roundtrip_style_mismatches"].zero? })
      check(failures, "conformance receipt records mapping version",
            conformance.dig("mapping_receipt", "mapping_version") == manifest["mapping_version"])
      check(failures, "bridge library exposes export API",
            ThemeBridge.respond_to?(:export) && ThemeBridge.respond_to?(:load_theme) &&
            ExportTheme.respond_to?(:main) && ImportTmTheme.respond_to?(:main))
      check(failures, "export rejects unknown format",
            begin
              capture_stdout do
                ExportTheme.main(["--input", vscode_import, "--out-dir", File.join(dir, "bad"),
                                  "--format", "not-a-format", "--vocabulary", options[:vocabulary]])
              end
              false
            rescue RuntimeError
              true
            end)
    end

    if conformance
      if options[:update_receipt]
        File.write(options[:receipt], "#{JSON.pretty_generate(conformance)}\n")
        puts "wrote conformance receipt #{options[:receipt]}"
      elsif File.file?(options[:receipt])
        committed = JSON.parse(File.read(options[:receipt]))
        check(failures, "committed conformance receipt matches generated receipt", committed == conformance)
      else
        check(failures, "committed conformance receipt missing at #{options[:receipt]}", false)
      end
    end

    if failures.empty?
      puts "Theme bridge tests: all checks passed"
      0
    else
      warn "Theme bridge test failures:"
      failures.each { |failure| warn "  - #{failure}" }
      1
    end
  end
end

exit(TestThemeBridge.main(ARGV)) if $PROGRAM_NAME == __FILE__
