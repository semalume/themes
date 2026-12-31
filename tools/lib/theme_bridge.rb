# frozen_string_literal: true

# Bidirectional TextMate/VS Code theme bridge: versioned role <-> scope
# mapping tables (mapping/bridge.json derived from the shared grammars TSV
# sources) and export of compiled/SLT Semalume themes to VS Code tokenColors
# JSON, TextMate .tmTheme plist, and CSS variables. Reports every loss and
# approximation explicitly instead of dropping constructs silently.

require "digest"
require "json"
require "rexml/document"

require_relative "theme_import"
require_relative "theme_validation"

module ThemeBridge
  ROOT = File.expand_path("../..", __dir__)
  DEFAULT_MANIFEST = File.join(ROOT, "mapping", "bridge.json")
  TABLE_SOURCES = {
    "textmate-scopes" => "mapping/ecosystem/textmate-scopes.tsv",
    "prism-tokens" => "mapping/ecosystem/prism-tokens.tsv",
  }.freeze

  module_function

  # ---- Mapping table building / loading ---------------------------------

  def parse_tsv(path)
    lines = File.readlines(path, chomp: true).reject { |line| line.empty? || line.start_with?("#") }
    header = lines.shift&.split("\t", -1)
    raise ArgumentError, "#{path}: missing header row" if header.nil? || header.length < 3

    lines.filter_map do |line|
      columns = line.split("\t", -1)
      key = columns[0].to_s.strip
      role = columns[1].to_s.strip
      next if key.empty? || role.empty?

      modifiers = columns[2].to_s.strip.split(/[\s,]+/).reject(&:empty?)
      { "key" => key, "role" => role, "modifiers" => modifiers }
    end
  end

  # Canonical reverse scope/token for a role: prefer the key equal to the
  # role name, then the shallowest/shortest key, then lexical order.
  def canonical_key(role, keys)
    keys.sort_by { |key| [key == role ? 0 : 1, key.split(/[.-]/).length, key.length, key] }.first
  end

  def reverse_index(entries, key_name)
    grouped = entries.group_by { |entry| [entry["role"], entry["modifiers"].sort] }
    grouped.keys.sort.map do |role, modifiers|
      keys = grouped[[role, modifiers]].map { |entry| entry["key"] }
      {
        "role" => role,
        "modifiers" => modifiers,
        key_name => keys,
        "canonical" => canonical_key(role, keys),
      }
    end
  end

  def forward_index(entries)
    entries.sort_by { |entry| entry["key"] }.each_with_object({}) do |entry, out|
      value = { "role" => entry["role"] }
      value["modifiers"] = entry["modifiers"] unless entry["modifiers"].empty?
      out[entry["key"]] = value
    end
  end

  def build_manifest(grammars_root:, vocabulary_path:, mapping_version:, updated_at:)
    vocabulary = JSON.parse(File.read(vocabulary_path))
    known_roles = vocabulary["roles"].map { |role| role["name"] }
    tables = {}
    TABLE_SOURCES.each do |name, relative|
      path = File.join(grammars_root, relative)
      raise "mapping table not found: #{path}" unless File.file?(path)

      entries = parse_tsv(path)
      unknown = entries.map { |entry| entry["role"] }.uniq - known_roles
      raise "#{relative}: unknown vocabulary roles #{unknown.inspect}" unless unknown.empty?

      key_name = name == "prism-tokens" ? "tokens" : "scopes"
      table = {
        "source" => relative,
        "sha256" => "sha256:#{Digest::SHA256.file(path).hexdigest}",
      }
      if name == "textmate-scopes"
        table["direction"] = "bidirectional"
        table["scope_to_role"] = forward_index(entries)
        table["role_to_scopes"] = reverse_index(entries, key_name)
      else
        table["direction"] = "token-to-role"
        table["token_to_role"] = forward_index(entries)
        table["role_to_tokens"] = reverse_index(entries, key_name)
      end
      tables[name] = table
    end
    {
      "kind" => "semalume.theme-bridge-mapping",
      "schema_version" => "1.0.0",
      "mapping_version" => mapping_version,
      "updated_at" => updated_at,
      "vocabulary_version" => vocabulary["version"],
      "tables" => tables,
    }
  end

  def load_manifest(path = DEFAULT_MANIFEST)
    raise ArgumentError, "bridge mapping manifest not found: #{path}" unless File.file?(path)

    manifest = JSON.parse(File.read(path))
    unless manifest["kind"] == "semalume.theme-bridge-mapping" && manifest["mapping_version"].is_a?(String)
      raise ArgumentError, "#{path}: not a semalume.theme-bridge-mapping manifest"
    end

    manifest
  end

  def textmate_table(manifest)
    table = manifest.dig("tables", "textmate-scopes")
    raise ArgumentError, "bridge mapping manifest has no textmate-scopes table" unless table.is_a?(Hash)

    table
  end

  # Mapping receipt recorded in import/export reports and conformance output.
  def mapping_receipt(manifest, mapping_path: nil, grammars_root: ThemeImport.grammars_root)
    table = textmate_table(manifest)
    if mapping_path
      absolute = File.expand_path(mapping_path)
      entries = parse_tsv(absolute)
      digest = "sha256:#{Digest::SHA256.file(absolute).hexdigest}"
      return {
        "table" => "textmate-scopes",
        "version" => "custom",
        "source" => File.basename(absolute),
        "sha256" => digest,
        "mapping_version" => manifest["mapping_version"],
        "direction" => "bidirectional",
        "role_to_scopes" => reverse_index(entries, "scopes"),
        "scope_to_role" => forward_index(entries),
      }
    end
    source_path = File.join(grammars_root, table["source"])
    actual = File.file?(source_path) ? "sha256:#{Digest::SHA256.file(source_path).hexdigest}" : nil
    {
      "table" => "textmate-scopes",
      "version" => manifest["mapping_version"],
      "source" => table["source"],
      "sha256" => table["sha256"],
      "actual_sha256" => actual,
      "manifest_match" => actual == table["sha256"],
      "direction" => table["direction"],
      "role_to_scopes" => table["role_to_scopes"],
      "scope_to_role" => table["scope_to_role"],
    }
  end

  def public_mapping_receipt(item)
    item.reject { |key, _value| %w[role_to_scopes scope_to_role].include?(key) }
  end

  # ---- Theme loading and style resolution -------------------------------

  def load_theme(path, vocabulary_path)
    absolute = File.expand_path(path)
    if absolute.end_with?(".slt")
      text = File.read(absolute)
      vocabulary = Semalume::Vocabulary.load(vocabulary_path)
      theme = Semalume::ModelDSL.compile_theme(text, vocabulary: vocabulary, source_path: absolute)
      [theme, "source"]
    else
      theme = JSON.parse(File.read(absolute))
      raise ArgumentError, "#{path}: not a semalume.theme artifact" unless theme["kind"] == "semalume.theme"

      problem = ThemeValidation.checksum_error(theme)
      raise ArgumentError, "#{path}: #{problem}" if problem

      [theme, "compiled"]
    end
  end

  # Merges two style hashes with `over` winning per property, preserving
  # untouched properties from `base` (mirrors the compiler's merge_style).
  def merge_style(over, base)
    result = {}
    %w[foreground background highlight font_family font_style font_weight font_width].each do |key|
      result[key] = over.key?(key) ? over[key] : base[key] if over.key?(key) || base.key?(key)
    end
    %w[bold italic underline overline strikethrough superscript subscript].each do |key|
      result[key] = over.key?(key) ? over[key] : base[key] if over.key?(key) || base.key?(key)
    end
    result
  end

  def expand_named(theme, style, seen = {})
    return style unless style.is_a?(Hash) && style["named"].is_a?(Array)

    definitions = theme["named_styles"].is_a?(Hash) ? theme["named_styles"] : {}
    out = {}
    style["named"].each do |name|
      definition = definitions[name]
      next unless definition.is_a?(Hash)
      next if seen[name]

      expanded = expand_named(theme, definition, seen.merge(name => true))
      out = merge_style(expanded, out)
    end
    merge_style(style.reject { |key, _value| key == "named" }, out)
  end

  def best_selector(theme, role, modifiers)
    best = nil
    best_score = -1
    Array(theme["selectors"]).each do |selector|
      next unless selector["role"] == role

      selector_modifiers = Array(selector["modifiers"])
      next unless selector_modifiers.all? { |modifier| modifiers.include?(modifier) }

      score = selector_modifiers.length
      next if score <= best_score

      best = selector["style"] || {}
      best_score = score
    end
    best
  end

  def resolve_style(theme, vocabulary, role, modifiers = [])
    normalized_modifiers = Array(modifiers).sort
    style = expand_named(theme, (theme.dig("fallback", "style") || {}).dup)
    vocabulary.chain(role).each do |name|
      selector_style = best_selector(theme, name, normalized_modifiers)
      style = merge_style(expand_named(theme, selector_style), style) if selector_style
    end
    style
  end

  def modifier_selectors(theme)
    Array(theme["selectors"]).select { |selector| !Array(selector["modifiers"]).empty? }
  end

  # ---- TextMate/VS Code style mapping -----------------------------------

  def bold_weight?(font_weight)
    %w[bold bolder 600 700 800 900].include?(font_weight.to_s)
  end

  def font_style_tokens(style)
    tokens = []
    tokens << "bold" if style["bold"] == true || bold_weight?(style["font_weight"])
    tokens << "italic" if style["italic"] == true || %w[italic oblique].include?(style["font_style"])
    tokens << "underline" if style["underline"] == true
    tokens << "strikethrough" if style["strikethrough"] == true
    tokens
  end

  def textmate_settings(style, base_background)
    settings = {}
    foreground = style["foreground"]
    settings["foreground"] = foreground.downcase if ThemeValidation.concrete_color?(foreground)
    background = style["background"]
    if ThemeValidation.concrete_color?(background) && background.downcase != base_background.downcase
      settings["background"] = background.downcase
    end
    tokens = font_style_tokens(style)
    settings["fontStyle"] = tokens.join(" ") unless tokens.empty?
    settings
  end

  def record_style_losses(losses, style, role, target)
    %w[overline superscript subscript font_family font_width highlight].each do |property|
      next unless style.key?(property) && style[property] && style[property] != false

      ThemeImport.record_loss(losses, "#{target}_unsupported_properties", property, reason: role)
    end
    if %w[italic oblique].include?(style["font_style"]) && style["font_style"] == "oblique"
      ThemeImport.record_loss(losses, "#{target}_approximated_properties", "font_style:oblique", reason: role)
    end
    weight = style["font_weight"]
    if weight && !%w[normal bold].include?(weight.to_s)
      ThemeImport.record_loss(losses, "#{target}_approximated_properties", "font_weight:#{weight}", reason: role)
    end
  end

  def export_entries(theme, vocabulary, role_to_scopes, losses)
    index = role_to_scopes.each_with_object({}) do |entry, out|
      out[[entry["role"], Array(entry["modifiers"]).sort]] = entry
    end
    entries = []
    vocabulary.roles.sort.each do |role|
      mapping = index[[role, []]]
      unless mapping
        ThemeImport.record_loss(losses, "roles_without_scope", role)
        next
      end
      style = resolve_style(theme, vocabulary, role, [])
      entries << {
        "role" => role,
        "modifiers" => [],
        "scope" => mapping["canonical"],
        "scopes" => mapping["scopes"],
        "style" => style,
      }
    end
    modifier_selectors(theme).sort_by { |selector| [selector["role"], Array(selector["modifiers"]).join("+")] }.each do |selector|
      modifiers = Array(selector["modifiers"]).sort
      key = [selector["role"], modifiers]
      mapping = index[key]
      unless mapping
        ThemeImport.record_loss(losses, "modifier_selectors_without_scope", "#{selector['role']}+#{modifiers.join('+')}")
        next
      end
      entries << {
        "role" => selector["role"],
        "modifiers" => modifiers,
        "scope" => mapping["canonical"],
        "scopes" => mapping["scopes"],
        "style" => resolve_style(theme, vocabulary, selector["role"], modifiers),
      }
    end
    entries.sort_by { |entry| [entry["scope"], entry["role"], entry["modifiers"].join("+")] }
  end

  # ---- Formats -----------------------------------------------------------

  def theme_type(theme, base_background)
    kind = ThemeValidation.variant_kind(theme["id"])
    return kind if kind

    ThemeValidation.wcag_luminance(base_background) < 0.5 ? "dark" : "light"
  end

  def metadata(theme, manifest, mapping, exported_at: nil)
    data = {
      "kind" => "semalume.theme-export",
      "theme_id" => theme["id"],
      "theme_version" => theme["version"],
      "theme_checksum" => theme["checksum"],
      "mapping_version" => manifest["mapping_version"],
      "mapping_sha256" => mapping["sha256"],
      "provenance" => theme["provenance"],
    }
    data["exported_at"] = exported_at if exported_at
    data
  end

  def entry_name(entry)
    return entry["role"] if entry["modifiers"].empty?

    "#{entry['role']} (#{entry['modifiers'].join(', ')})"
  end

  def vscode_document(theme, entries, vocabulary, manifest, mapping, name:, exported_at: nil)
    base_background = ThemeValidation.base_background(theme)
    base_foreground = ThemeValidation.base_foreground(theme)
    token_colors = entries.map do |entry|
      { "name" => entry_name(entry), "scope" => entry["scope"],
        "settings" => textmate_settings(entry["style"], base_background) }
    end
    document = {
      "$schema" => "vscode://schemas/color-theme",
      "name" => name,
      "type" => theme_type(theme, base_background),
      "colors" => {
        "editor.background" => base_background.downcase,
        "editor.foreground" => base_foreground.downcase,
      },
      "tokenColors" => token_colors,
      "semalume" => metadata(theme, manifest, mapping, exported_at: exported_at),
    }
    "#{JSON.pretty_generate(document)}\n"
  end

  def xml_key_value(parent, key, value)
    parent.add_element("key").text = key.to_s
    xml_value(parent, value)
  end

  def xml_value(parent, value)
    case value
    when Hash
      dict = parent.add_element("dict")
      value.each { |key, item| xml_key_value(dict, key, item) }
    when Array
      array = parent.add_element("array")
      value.each { |item| xml_value(array, item) }
    when true
      parent.add_element("true")
    when false
      parent.add_element("false")
    when Integer
      parent.add_element("integer").text = value.to_s
    when nil
      parent.add_element("string")
    else
      parent.add_element("string").text = value.to_s
    end
  end

  def textmate_plist(theme, entries, manifest, mapping, name:, exported_at: nil)
    base_background = ThemeValidation.base_background(theme)
    base_foreground = ThemeValidation.base_foreground(theme)
    document = REXML::Document.new
    document << REXML::XMLDecl.new("1.0", "UTF-8")
    document << REXML::DocType.new("plist", 'PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"')
    root = document.add_element("plist", "version" => "1.0")
    dict = root.add_element("dict")
    xml_key_value(dict, "name", name)
    xml_key_value(dict, "semalume", metadata(theme, manifest, mapping, exported_at: exported_at))
    dict.add_element("key").text = "settings"
    settings_array = dict.add_element("array")
    base_entry = settings_array.add_element("dict")
    base_entry.add_element("key").text = "settings"
    base_settings = base_entry.add_element("dict")
    xml_key_value(base_settings, "background", base_background.downcase)
    xml_key_value(base_settings, "foreground", base_foreground.downcase)
    entries.each do |entry|
      item = settings_array.add_element("dict")
      xml_key_value(item, "name", entry_name(entry))
      xml_key_value(item, "scope", entry["scope"])
      item.add_element("key").text = "settings"
      settings_dict = item.add_element("dict")
      textmate_settings(entry["style"], base_background).each do |key, value|
        xml_key_value(settings_dict, key, value)
      end
    end
    out = +""
    formatter = REXML::Formatters::Pretty.new(2)
    formatter.compact = true
    formatter.width = 1_000_000
    formatter.write(document, out)
    "#{out}\n"
  end

  def css_declarations(style)
    declarations = {}
    declarations["foreground"] = style["foreground"].downcase if ThemeValidation.concrete_color?(style["foreground"])
    declarations["background"] = style["background"].downcase if ThemeValidation.concrete_color?(style["background"])
    declarations["highlight"] = style["highlight"].downcase if ThemeValidation.concrete_color?(style["highlight"])
    declarations["font-family"] = style["font_family"] if style["font_family"]
    declarations["font-weight"] = style["font_weight"] || "700" if style["font_weight"] || style["bold"] == true
    declarations["font-style"] = style["font_style"] || "italic" if style["font_style"] || style["italic"] == true
    declarations["font-stretch"] = style["font_width"] if style["font_width"]
    decorations = []
    decorations << "underline" if style["underline"] == true
    decorations << "overline" if style["overline"] == true
    decorations << "line-through" if style["strikethrough"] == true
    declarations["text-decoration"] = decorations.join(" ") unless decorations.empty?
    if style["superscript"] == true
      declarations["vertical-align"] = "super"
    elsif style["subscript"] == true
      declarations["vertical-align"] = "sub"
    end
    declarations
  end

  CSS_PROPERTY_BY_VARIABLE = {
    "foreground" => "color",
    "background" => "background-color",
    "font-weight" => "font-weight",
    "font-style" => "font-style",
    "font-family" => "font-family",
    "font-stretch" => "font-stretch",
    "text-decoration" => "text-decoration",
    "vertical-align" => "vertical-align",
  }.freeze

  def css_entries(theme, vocabulary)
    entries = vocabulary.roles.sort.map do |role|
      { "role" => role, "modifiers" => [], "style" => resolve_style(theme, vocabulary, role, []) }
    end
    seen = {}
    modifier_selectors(theme).sort_by do |selector|
      [selector["role"], Array(selector["modifiers"]).join("+")]
    end.each do |selector|
      modifiers = Array(selector["modifiers"]).sort
      key = [selector["role"], modifiers.join("+")]
      next if seen[key]

      seen[key] = true
      entries << {
        "role" => selector["role"],
        "modifiers" => modifiers,
        "style" => resolve_style(theme, vocabulary, selector["role"], modifiers),
      }
    end
    entries
  end

  def css_variables(theme, vocabulary, entries, manifest, mapping, exported_at: nil)
    id = theme["id"]
    class_prefix = theme.dig("media", "html", "class_prefix") || "sl-"
    var_prefix = "--#{class_prefix}#{class_prefix.end_with?('-') ? '' : '-'}"
    provenance = theme["provenance"] || {}
    lines = []
    lines << "/* Semalume theme #{id} v#{theme['version']} — CSS variables export"
    lines << " * theme checksum: #{theme['checksum']}"
    lines << " * mapping: textmate-scopes@#{manifest['mapping_version']} (#{mapping['sha256']})"
    lines << " * provenance: upstream #{provenance['upstream']} #{provenance['upstream_version']}, " \
             "license #{(Array(provenance['license']).join(' / '))}, attribution: #{provenance['attribution']}"
    lines << " * generated by tools/export_theme.rb */"
    lines << ":root {"
    entries.each do |entry|
      suffix = entry["role"].tr(".", "-")
      suffix = "#{suffix}--#{entry['modifiers'].join('-')}" unless entry["modifiers"].empty?
      css_declarations(entry["style"]).each do |name, value|
        lines << "  #{var_prefix}#{suffix}-#{name}: #{value};"
      end
    end
    lines << "}"
    entries.each do |entry|
      class_name = "#{class_prefix}#{entry['role'].tr('.', '-')}"
      class_name = "#{class_name}--#{entry['modifiers'].join('-')}" unless entry["modifiers"].empty?
      suffix = entry["role"].tr(".", "-")
      suffix = "#{suffix}--#{entry['modifiers'].join('-')}" unless entry["modifiers"].empty?
      declarations = css_declarations(entry["style"]).filter_map do |name, _value|
        property = CSS_PROPERTY_BY_VARIABLE[name]
        next unless property

        "#{property}:var(#{var_prefix}#{suffix}-#{name})"
      end
      lines << ".#{class_name} { #{declarations.join('; ')}; }" unless declarations.empty?
    end
    lines << ""
    "#{lines.join("\n")}\n"
  end

  # ---- Public export API -------------------------------------------------

  # Exports a theme to the requested formats. Returns a report plus the
  # rendered artifact strings keyed by format ("vscode", "textmate", "css").
  def export(theme:, vocabulary:, manifest:, mapping_path: nil, name: nil, exported_at: nil)
    mapping = mapping_receipt(manifest, mapping_path: mapping_path)
    losses = ThemeImport.new_loss_report
    entries = export_entries(theme, vocabulary, mapping["role_to_scopes"], losses)
    entries.each do |entry|
      record_style_losses(losses, entry["style"], entry["role"], "textmate")
    end

    export_name = name || theme["name"] || theme["id"]
    css_export_entries = css_entries(theme, vocabulary)
    artifacts = {
      "vscode" => vscode_document(theme, entries, vocabulary, manifest, mapping, name: export_name, exported_at: exported_at),
      "textmate" => textmate_plist(theme, entries, manifest, mapping, name: export_name, exported_at: exported_at),
      "css" => css_variables(theme, vocabulary, css_export_entries, manifest, mapping, exported_at: exported_at),
    }
    vocabulary_roles = vocabulary.roles
    mapped_roles = mapping["role_to_scopes"].select { |entry| entry["modifiers"].empty? }.map { |entry| entry["role"] }
    counts = {
      "roles_total" => vocabulary_roles.length,
      "roles_exported" => entries.length,
      "roles_mapped" => mapped_roles.length,
      "roles_without_scope" => (vocabulary_roles - mapped_roles).length,
      "css_roles_exported" => css_export_entries.length,
    }
    report = {
      "kind" => "semalume.theme-export-report",
      "schema_version" => "1.0.0",
      "theme_id" => theme["id"],
      "theme_version" => theme["version"],
      "theme_checksum" => theme["checksum"],
      "provenance" => theme["provenance"],
      "mapping" => public_mapping_receipt(mapping),
      "counts" => counts,
      "lossy" => ThemeImport.lossy?(losses),
      "losses" => losses,
      "css_lossless" => true,
    }
    report["exported_at"] = exported_at if exported_at
    { "artifacts" => artifacts, "report" => report }
  end
end
