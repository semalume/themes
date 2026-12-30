#!/usr/bin/env ruby
# frozen_string_literal: true

# Tests for tools/lib/theme_validation.rb: strict schema validation, canonical
# checksums, media/variant/swatch coverage, transparent-background contrast
# resolution, print-media contrast, the documented exception policy (new
# violations fail, stale entries fail), and snapshot consistency checks.

require "fileutils"
require "json"
require "tmpdir"

require_relative "lib/theme_validation"

module TestThemeValidation
  ROOT = File.expand_path("..", __dir__)
  SCHEMA = ThemeValidation.load_schema(File.join(ROOT, "schema", "theme.schema.json"))
  VOCABULARY = ThemeValidation::Vocabulary.new(
    "version" => "1.0.0",
    "roles" => [
      { "name" => "text", "parent" => nil },
      { "name" => "comment", "parent" => "text" },
      { "name" => "comment.line", "parent" => "comment" },
      { "name" => "string", "parent" => "text" },
      { "name" => "invalid", "parent" => nil },
    ]
  )

  module_function

  def build_theme
    theme = {
      "kind" => "semalume.theme",
      "schema_version" => "1.0.0",
      "id" => "test.theme",
      "name" => "Test Theme",
      "version" => "1.0.0",
      "vocabulary_version" => "1.0.0",
      "palette" => [
        { "name" => "bg", "value" => "#ffffff" },
        { "name" => "fg", "value" => "#000000" },
        { "name" => "muted", "value" => "#767676" },
        { "name" => "danger", "value" => "#cc0000" },
      ],
      "base" => { "foreground" => "#000000", "background" => "#ffffff" },
      "selectors" => [
        { "role" => "comment", "modifiers" => [],
          "style" => { "foreground" => "#767676", "background" => "#ffffff",
                       "bold" => false, "italic" => false, "underline" => false } },
        { "role" => "comment.line", "modifiers" => [],
          "style" => { "foreground" => "#767676", "background" => "#ffffff",
                       "bold" => false, "italic" => false, "underline" => false } },
        { "role" => "string", "modifiers" => [],
          "style" => { "foreground" => "#000000", "background" => "#ffffff",
                       "bold" => false, "italic" => false, "underline" => false } },
        { "role" => "invalid", "modifiers" => [],
          "style" => { "foreground" => "#ffffff", "background" => "#cc0000",
                       "bold" => false, "italic" => false, "underline" => false } },
      ],
      "fallback" => { "role" => "text",
                      "style" => { "foreground" => "#000000", "background" => "#ffffff" } },
      "media" => {
        "html" => { "class_prefix" => "sl-" },
        "print" => { "inherit" => "html" },
        "ansi" => { "default_mode" => "truecolor", "modes" => %w[16 256 truecolor] },
      },
      "provenance" => { "upstream" => "semalume", "upstream_version" => "1.0.0", "license" => "MIT" },
    }
    yield theme if block_given?
    theme["checksum"] = Semalume::CanonicalJSON.checksum(theme.reject { |key, _value| key == "checksum" })
    theme
  end

  def empty_allowlist
    { "policy" => {}, "exceptions" => {} }
  end

  def validate(theme, id: "test.theme", assets_dir: nil, allowlist: empty_allowlist, threshold: 4.5)
    ThemeValidation.validate_theme(theme: theme, id: id, vocabulary: VOCABULARY, schema: SCHEMA,
                                  allowlist: allowlist, contrast_gate: threshold, assets_dir: assets_dir)
  end

  def write_assets(dir, theme, id: "test.theme")
    %w[css print ansi preview].each { |sub| FileUtils.mkdir_p(File.join(dir, sub)) }
    class_prefix = theme.dig("media", "html", "class_prefix") || "sl-"
    lines = []
    lines << css_rule(class_prefix, "root", theme.dig("fallback", "style") || {})
    VOCABULARY.roles.each do |role|
      style = ThemeValidation.resolve_style(theme, VOCABULARY, role)
      lines << css_rule(class_prefix, role.gsub(".", "-"), style)
    end
    css = lines.join("\n") + "\n"
    File.write(File.join(dir, "css", "#{id}.css"), css)
    File.write(File.join(dir, "print", "#{id}.css"), "@page { margin: 1in; }\n#{css}")
    File.write(File.join(dir, "ansi", "#{id}.txt"), "\e[31mtest\e[0m\n")
    background = ThemeValidation.preview_background(theme)
    File.write(File.join(dir, "preview", "#{id}.html"),
               "<!doctype html><html><body style=\"margin:0;padding:16px;background:#{background}\"></body></html>\n")
    css
  end

  def css_rule(class_prefix, name, style)
    declarations = []
    if ThemeValidation.concrete_color?(style["foreground"])
      declarations << "color:#{style['foreground'].downcase}"
    end
    if ThemeValidation.concrete_color?(style["background"])
      declarations << "background-color:#{style['background'].downcase}"
    elsif style["background"] == "transparent"
      declarations << "background-color:transparent"
    end
    ".#{class_prefix}#{name}{#{declarations.join(';')}}"
  end

  def check(failures, message, condition)
    failures << message unless condition
  end

  def main
    failures = []

    theme = build_theme
    result = validate(theme)
    check(failures, "valid theme passes schema", ThemeValidation.schema_errors(theme, SCHEMA).empty?)
    check(failures, "valid theme has no errors (#{result['errors'].inspect})", result["errors"].empty?)
    check(failures, "valid receipt gate passed", result.dig("receipt", "contrast_gate_passed") == true)
    check(failures, "valid receipt schema valid", result.dig("receipt", "schema_valid") == true)
    check(failures, "valid receipt checksum verified", result.dig("receipt", "checksum_verified") == true)
    check(failures, "valid receipt minimum contrast 4.54", result.dig("receipt", "minimum_contrast") == 4.54)

    missing_field = build_theme { |t| t.delete("palette") }
    check(failures, "missing required field fails schema",
          ThemeValidation.schema_errors(missing_field, SCHEMA).any? { |e| e.include?("missing required field \"palette\"") })
    extra_field = build_theme { |t| t["bogus"] = true }
    check(failures, "unexpected field fails schema",
          ThemeValidation.schema_errors(extra_field, SCHEMA).any? { |e| e.include?("unexpected field \"bogus\"") })
    upper_color = build_theme { |t| t["palette"][0]["value"] = "#FFFFFF" }
    check(failures, "uppercase palette colour fails schema",
          ThemeValidation.schema_errors(upper_color, SCHEMA).any? { |e| e.include?("does not match") })
    null_variant = build_theme { |t| t["variant_of"] = nil }
    check(failures, "null variant_of accepted",
          ThemeValidation.schema_errors(null_variant, SCHEMA).empty?)
    pygments_prov = build_theme do |t|
      t["provenance"]["upstream"] = "pygments"
      t["provenance"]["pygments_name"] = "monokai"
      t["provenance"]["pygments_class"] = "pygments.styles.monokai.MonokaiStyle"
    end
    check(failures, "pygments provenance fields accepted",
          ThemeValidation.schema_errors(pygments_prov, SCHEMA).empty?)

    tampered = build_theme.dup
    tampered["name"] = "Tampered"
    check(failures, "checksum mismatch detected",
          ThemeValidation.checksum_error(tampered) == "canonical checksum mismatch")

    transparent = build_theme do |t|
      t["base"] = { "foreground" => "#d8d8d8", "background" => "#181818" }
      t["palette"] << { "name" => "dark", "value" => "#181818" }
      t["palette"] << { "name" => "light", "value" => "#d8d8d8" }
      t["fallback"]["style"] = { "foreground" => "#d8d8d8", "background" => "transparent" }
      t["selectors"] = [
        { "role" => "comment", "modifiers" => [],
          "style" => { "foreground" => "#d8d8d8", "background" => "transparent" } },
        { "role" => "invalid", "modifiers" => [],
          "style" => { "foreground" => "#181818", "background" => "#d8d8d8" } },
      ]
    end
    contrasts = ThemeValidation.role_contrasts(transparent, VOCABULARY, medium: :html)
    check(failures, "transparent background falls back to dark base",
          contrasts["comment"]["background"] == "#181818")
    check(failures, "transparent preview background uses base",
          ThemeValidation.preview_background(transparent) == "#181818")
    light_transparent = build_theme do |t|
      t["base"] = { "foreground" => "#383838" }
      t["palette"] << { "name" => "ink", "value" => "#383838" }
      t["fallback"]["style"] = { "foreground" => "#383838", "background" => "transparent" }
      t["selectors"] = [
        { "role" => "comment", "modifiers" => [],
          "style" => { "foreground" => "#383838", "background" => "transparent" } },
        { "role" => "invalid", "modifiers" => [],
          "style" => { "foreground" => "#383838", "background" => "transparent" } },
      ]
    end
    light_contrasts = ThemeValidation.role_contrasts(light_transparent, VOCABULARY, medium: :html)
    check(failures, "transparent background falls back to white page",
          light_contrasts["comment"]["background"] == "#ffffff")

    low = build_theme do |t|
      t["selectors"][0]["style"]["foreground"] = "#999999"
      t["selectors"][1]["style"]["foreground"] = "#999999"
      t["palette"] << { "name" => "low", "value" => "#999999" }
    end
    low_result = validate(low)
    check(failures, "low contrast role fails unallowlisted gate",
          low_result["errors"].any? { |e| e.start_with?("contrast gate: role comment ") })
    allowlist = {
      "policy" => { "threshold" => 4.5 },
      "exceptions" => { "test.theme" => { "roles" => %w[comment comment.line] } },
    }
    allowed_result = validate(low, allowlist: allowlist)
    check(failures, "allowlisted low contrast roles pass",
          allowed_result["errors"].none? { |e| e.include?("contrast gate") })
    check(failures, "receipt records allowlisted roles",
          allowed_result.dig("receipt", "allowlisted_roles") == %w[comment comment.line])
    stale_allowlist = {
      "policy" => { "threshold" => 4.5 },
      "exceptions" => { "test.theme" => { "roles" => %w[comment comment.line string] } },
    }
    stale_result = validate(low, allowlist: stale_allowlist)
    check(failures, "stale allowlist entry fails",
          stale_result["errors"].any? { |e| e.include?("stale contrast allowlist entry: role string") })
    unknown_allowlist = {
      "policy" => { "threshold" => 4.5 },
      "exceptions" => { "test.theme" => { "roles" => %w[comment comment.line missing.role] } },
    }
    unknown_result = validate(low, allowlist: unknown_allowlist)
    check(failures, "unknown allowlist role fails",
          unknown_result["errors"].any? { |e| e.include?("unknown role missing.role") })
    unknown_theme = ThemeValidation.allowlist_theme_errors({ "exceptions" => { "nope" => {} } }, ["test.theme"])
    check(failures, "unknown allowlist theme reported",
          unknown_theme == ["contrast allowlist: unknown theme nope"])

    print_theme = build_theme do |t|
      t["media"]["print"] = { "inherit" => "html", "page_background" => "#000000", "page_foreground" => "#000000" }
      t["selectors"] = []
      t["fallback"]["style"] = { "foreground" => "#000000", "background" => "transparent" }
    end
    print_result = validate(print_theme)
    check(failures, "print page contrast failure detected",
          print_result["errors"].any? { |e| e.start_with?("contrast gate: role text ") && e.include?("#000000 on #000000") })
    check(failures, "print minimum contrast recorded", print_result.dig("receipt", "print_minimum_contrast") == 1.0)
    check(failures, "html contrasts stay unaffected by print page colours",
          print_result.dig("receipt", "minimum_contrast") == 21.0)

    check(failures, "dark variant requires dark base",
          ThemeValidation.variant_errors(theme, "test.dark").size == 1)
    dark_theme = build_theme { |t| t["base"]["background"] = "#111111" }
    check(failures, "dark variant with dark base passes",
          ThemeValidation.variant_errors(dark_theme, "test.dark").empty?)
    check(failures, "light variant with dark base fails",
          ThemeValidation.variant_errors(dark_theme, "test.light").size == 1)

    media_problems = build_theme { |t| t["media"]["ansi"]["modes"] = %w[16 256] }
    check(failures, "missing ansi mode detected",
          ThemeValidation.media_errors(media_problems).any? { |e| e.include?("modes missing truecolor") })

    swatch_missing = build_theme { |t| t["palette"].reject! { |entry| entry["value"] == "#cc0000" } }
    check(failures, "missing swatch detected",
          ThemeValidation.swatch_errors(swatch_missing).include?("palette is missing a swatch for used color #cc0000"))
    check(failures, "swatch exception allows missing swatch",
          ThemeValidation.swatch_errors(swatch_missing, ["#cc0000"]).empty?)
    empty_palette = build_theme { |t| t["palette"] = [] }
    check(failures, "first-party empty palette fails",
          ThemeValidation.swatch_errors(empty_palette).include?("palette is empty (no swatches declared)"))
    rouge_empty = build_theme do |t|
      t["palette"] = []
      t["provenance"]["upstream"] = "rouge"
    end
    check(failures, "upstream empty palette accepted", ThemeValidation.swatch_errors(rouge_empty).empty?)
    duplicate_swatch = build_theme { |t| t["palette"] << { "name" => "fg", "value" => "#000000" } }
    check(failures, "duplicate swatch names detected",
          ThemeValidation.swatch_errors(duplicate_swatch).any? { |e| e.include?("duplicate swatch name") })

    Dir.mktmpdir("theme-validation-assets") do |dir|
      theme = build_theme
      write_assets(dir, theme)
      snap_result = validate(theme, assets_dir: dir)
      check(failures, "matching snapshots pass (#{snap_result['errors'].inspect})", snap_result["errors"].empty?)

      css_path = File.join(dir, "css", "test.theme.css")
      original_css = File.read(css_path)
      File.write(css_path, original_css.sub("color:#767676", "color:#111111"))
      bad_css = validate(theme, assets_dir: dir)
      check(failures, "stale CSS snapshot detected",
            bad_css["errors"].any? { |e| e.include?("css snapshot colour mismatch for role comment") })
      File.write(css_path, original_css)

      preview_path = File.join(dir, "preview", "test.theme.html")
      original_preview = File.read(preview_path)
      File.write(preview_path, original_preview.sub("background:#ffffff", "background:#123456"))
      bad_preview = validate(theme, assets_dir: dir)
      check(failures, "stale preview background detected",
            bad_preview["errors"].any? { |e| e.include?("preview background does not match") })
      File.write(preview_path, original_preview)

      print_path = File.join(dir, "print", "test.theme.css")
      original_print = File.read(print_path)
      File.write(print_path, "#{original_print}\n")
      bad_print = validate(theme, assets_dir: dir)
      check(failures, "stale print snapshot detected",
            bad_print["errors"].any? { |e| e.include?("print stylesheet does not match") })
      File.write(print_path, original_print)

      FileUtils.rm_f(File.join(dir, "ansi", "test.theme.txt"))
      missing_asset = validate(theme, assets_dir: dir)
      check(failures, "missing snapshot asset detected",
            missing_asset["errors"].include?("missing snapshot asset: ansi/test.theme.txt"))
      check(failures, "missing asset receipt", missing_asset.dig("receipt", "assets_present") == false)
    end

    report = ThemeValidation.new_report(VOCABULARY, contrast_gate: 4.5, allowlist: allowlist)
    ok = validate(build_theme).fetch("receipt")
    report["themes"]["test.theme"] = ok
    ThemeValidation.finalize_report(report)
    check(failures, "report summary counts themes", report.dig("summary", "themes") == 1)
    check(failures, "report summary validation passed", report.dig("summary", "validation_passed") == true)
    check(failures, "report summary gate passed", report.dig("summary", "contrast_gate_passed") == true)
    check(failures, "report threshold from allowlist", report["contrast_gate"] == 4.5)
    check(failures, "report exception count", report["contrast_exceptions"] == 2)

    policy_compare = ThemeValidation.load_allowlist(File.join(ROOT, "validation", "contrast-allowlist.json"))
    check(failures, "repository allowlist policy threshold is 4.5",
          policy_compare.dig("policy", "threshold") == 4.5)
    check(failures, "repository allowlist has exceptions",
          !policy_compare["exceptions"].empty?)

    if failures.empty?
      puts "theme validation tests ok"
      0
    else
      failures.each { |failure| warn "FAIL: #{failure}" }
      warn "theme validation tests: #{failures.size} failure(s)"
      1
    end
  end
end

exit(TestThemeValidation.main) if $PROGRAM_NAME == __FILE__
