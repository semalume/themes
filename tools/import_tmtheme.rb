#!/usr/bin/env ruby
# frozen_string_literal: true

# Imports TextMate/VS Code colour themes (.tmTheme XML plist or VS Code theme
# JSON) into Semalume theme DSL sources (.slt) through the shared
# TextMate-scope -> semantic-role mapping table
# (grammars/mapping/ecosystem/textmate-scopes.tsv — single source of truth).
#
# Repeated rules are resolved to one selector per (role, modifiers) pair by
# scope specificity (deepest matching mapping prefix) then later-rule order,
# mirroring TextMate's selector precedence. The emitted theme round-trips
# through Semalume::ModelDSL.theme_to_dsl / compile_theme with an identical
# checksum. Unmapped scopes, discarded descendant-scope contexts, defaulted
# base colours and unimported VS Code semanticTokenColors are reported
# (stderr warnings plus an optional JSON manifest via --report PATH).

require "date"
require "json"
require "optparse"
require "rexml/document"
require_relative "lib/theme_import"

module ImportTmTheme
  ROOT = File.expand_path("..", __dir__)
  DEFAULT_MAPPING = ThemeImport.default_mapping("textmate-scopes.tsv")

  module_function

  def load_theme_file(path)
    absolute = File.expand_path(path)
    text = File.read(absolute)
    if absolute.downcase.end_with?(".json") || text.lstrip.start_with?("{")
      [load_json_theme(absolute), "vscode"]
    else
      [parse_plist(text), "textmate"]
    end
  end

  def load_json_theme(path, seen = [])
    raise ArgumentError, "theme include cycle: #{(seen + [path]).join(' -> ')}" if seen.include?(path)

    raw = JSON.parse(File.read(path))
    include_path = raw["include"]
    return raw unless include_path.is_a?(String) && !include_path.empty?

    base_path = File.expand_path(include_path, File.dirname(path))
    raise ArgumentError, "included theme not found: #{base_path}" unless File.file?(base_path)

    base = load_json_theme(base_path, seen + [path])
    merged = base.merge(raw)
    merged["colors"] = (base["colors"].is_a?(Hash) ? base["colors"] : {}).merge(
      raw["colors"].is_a?(Hash) ? raw["colors"] : {}
    )
    merged["tokenColors"] = Array(base["tokenColors"]) + Array(raw["tokenColors"])
    merged
  end

  def parse_plist(text)
    document = REXML::Document.new(text)
    root = document.root
    raise ArgumentError, "expected a plist document" unless root && root.name == "plist"

    first = root.elements.to_a.first
    parse_plist_value(first)
  end

  def parse_plist_value(element)
    return nil unless element

    case element.name
    when "dict"
      result = {}
      element.elements.to_a.each_slice(2) do |key_element, value_element|
        break unless value_element

        result[key_element.text.to_s] = parse_plist_value(value_element)
      end
      result
    when "array"
      element.elements.map { |child| parse_plist_value(child) }
    when "true"
      true
    when "false"
      false
    when "integer"
      element.text.to_i
    when "real"
      element.text.to_f
    else
      element.text.to_s
    end
  end

  def theme_settings(raw)
    return [] unless raw.is_a?(Hash)

    if raw.key?("tokenColors")
      colors = raw["colors"].is_a?(Hash) ? raw["colors"] : {}
      base = {}
      base["foreground"] = colors["editor.foreground"] if colors["editor.foreground"]
      base["background"] = colors["editor.background"] if colors["editor.background"]
      entries = []
      entries << { "name" => "editor", "scope" => nil, "settings" => base } unless base.empty?
      entries.concat(Array(raw["tokenColors"]).select { |entry| entry.is_a?(Hash) })
    else
      Array(raw["settings"]).select { |entry| entry.is_a?(Hash) }
    end
  end

  def selectors_of(entry)
    scope = entry["scope"]
    list =
      case scope
      when Array then scope
      when String then scope.split(",")
      else []
      end
    list.map(&:strip).reject(&:empty?)
  end

  def match_role(selector, mapping)
    candidate = selector.split(/\s+/).last.to_s
    candidate = candidate.delete_prefix("-")
    index = mapping[:index]
    return index[candidate] if index.key?(candidate)

    parts = candidate.split(".")
    (parts.length - 1).downto(1) do |length|
      key = parts[0, length].join(".")
      return index[key] if index.key?(key)
    end
    nil
  end

  def font_style_flags(value)
    tokens = value.to_s.downcase.split(/\s+/)
    {
      bold: tokens.include?("bold"),
      italic: tokens.include?("italic"),
      underline: tokens.include?("underline"),
      strikethrough: tokens.include?("strikethrough"),
    }
  end

  def build_theme(id:, name:, entries:, mapping:, vocabulary_version:, provenance:)
    losses = ThemeImport.new_loss_report
    base_settings = {}
    records = []
    order = 0
    entries.each do |entry|
      settings = entry["settings"].is_a?(Hash) ? entry["settings"] : {}
      selectors = selectors_of(entry)
      if selectors.empty?
        base_settings = base_settings.merge(settings)
        next
      end
      selectors.each do |selector|
        if selector.match?(/\s+/)
          ThemeImport.record_loss(losses, "scope_context_dropped", selector, reason: "descendant-scope")
        end
        matched = match_role(selector, mapping)
        if matched.nil?
          ThemeImport.record_loss(losses, "unmapped_scopes", selector)
          next
        end

        records << {
          order: order,
          specificity: matched[:key].split(".").length,
          role: matched[:role],
          modifiers: matched[:modifiers],
          settings: settings,
          token: entry["name"] || selector,
        }
        order += 1
      end
    end

    background = if base_settings["background"]
                   ThemeImport.normalize_color(base_settings["background"])
                 else
                   ThemeImport.record_loss(losses, "defaulted_base", "background")
                   "#ffffff"
                 end
    foreground = if base_settings["foreground"]
                   ThemeImport.normalize_color(base_settings["foreground"])
                 else
                   ThemeImport.record_loss(losses, "defaulted_base", "foreground")
                   ThemeImport.contrast_foreground(background)
                 end
    base = { "foreground" => foreground, "background" => background }
    base_flags = font_style_flags(base_settings["fontStyle"])

    grouped = {}
    records.each do |record|
      key = [record[:role], record[:modifiers].sort.join(".")]
      (grouped[key] ||= []) << record
    end

    selectors = grouped.values.map do |group|
      ordered = group.sort_by { |record| [record[:specificity], record[:order]] }
      merged = {}
      ordered.each { |record| merged = merged.merge(record[:settings]) }
      winning = ordered.last
      flags =
        if merged.key?("fontStyle")
          font_style_flags(merged["fontStyle"])
        else
          base_flags
        end
      style = ThemeImport.build_style(
        {
          foreground: merged["foreground"],
          background: merged["background"],
          bold: flags[:bold],
          italic: flags[:italic],
          underline: flags[:underline],
          strikethrough: flags[:strikethrough],
        },
        base
      )
      selector = {
        "role" => winning[:role],
        "modifiers" => winning[:modifiers],
        "style" => style,
      }
      selector["source_token"] = winning[:token].to_s unless winning[:token].to_s.empty?
      selector
    end

    fallback_style = base.merge(
      "bold" => base_flags[:bold],
      "italic" => base_flags[:italic],
      "underline" => base_flags[:underline]
    )
    fallback_style["strikethrough"] = true if base_flags[:strikethrough]
    envelope = ThemeImport.build_envelope(
      id: id,
      name: name,
      vocabulary_version: vocabulary_version,
      base: base,
      selectors: selectors,
      fallback_style: fallback_style,
      provenance: provenance
    )
    [envelope, losses]
  end

  def main(argv)
    options = {
      mapping: DEFAULT_MAPPING,
      vocabulary: ThemeImport.default_vocabulary_path,
      out_dir: File.join(ROOT, "themes"),
      license: "NOASSERTION",
      extracted_at: Date.today.iso8601,
    }
    OptionParser.new do |parser|
      parser.on("--input PATH") { |value| options[:input] = value }
      parser.on("--id ID") { |value| options[:id] = value }
      parser.on("--name NAME") { |value| options[:name] = value }
      parser.on("--out-dir DIR") { |value| options[:out_dir] = value }
      parser.on("--mapping PATH") { |value| options[:mapping] = value }
      parser.on("--vocabulary PATH") { |value| options[:vocabulary] = value }
      parser.on("--license IDENTIFIER") { |value| options[:license] = value }
      parser.on("--upstream NAME") { |value| options[:upstream] = value }
      parser.on("--upstream-version VERSION") { |value| options[:upstream_version] = value }
      parser.on("--attribution TEXT") { |value| options[:attribution] = value }
      parser.on("--extracted-at DATE") { |value| options[:extracted_at] = value }
      parser.on("--report PATH") { |value| options[:report] = value }
      parser.on("--extract") do
        puts "import_tmtheme: import .tmTheme plist / VS Code JSON themes to .slt"
        exit 0
      end
    end.parse!(argv)

    raise "--input PATH is required" unless options[:input]

    vocabulary = JSON.parse(File.read(options[:vocabulary]))
    mapping = ThemeImport.load_mapping(options[:mapping])
    raw, format = load_theme_file(options[:input])
    entries = theme_settings(raw)
    raise "no theme settings found in #{options[:input]}" if entries.empty?

    source_name = if raw.is_a?(Hash) && raw["name"].is_a?(String) && !raw["name"].empty?
                    raw["name"]
                  else
                    File.basename(options[:input], ".*")
                  end
    namespace = format == "vscode" ? "vscode" : "tmtheme"
    id = options[:id] || "#{namespace}.#{ThemeImport.slug(source_name)}"
    name = options[:name] || source_name
    upstream = options[:upstream] || (format == "vscode" ? "vscode" : "textmate")
    provenance = {
      "upstream" => upstream,
      "upstream_version" => options[:upstream_version] || "1",
      "source_file" => File.basename(options[:input]),
      "extraction" => "themes/tools/import_tmtheme.rb",
      "extracted_at" => options[:extracted_at],
      "license" => options[:license],
      "attribution" => options[:attribution] || "#{upstream} theme #{name}; imported to a Semalume theme",
    }
    envelope, losses = build_theme(
      id: id,
      name: name,
      entries: entries,
      mapping: mapping,
      vocabulary_version: vocabulary["version"],
      provenance: provenance
    )
    if raw.is_a?(Hash) && raw["semanticTokenColors"].is_a?(Hash)
      raw["semanticTokenColors"].keys.each do |key|
        ThemeImport.record_loss(losses, "ignored_semantic_token_colors", key.to_s)
      end
    end
    path = ThemeImport.write_dsl(envelope, out_dir: options[:out_dir], vocabulary_path: options[:vocabulary])
    report = ThemeImport.build_report(
      id: id,
      source: File.basename(options[:input]),
      selectors: envelope["selectors"].length,
      losses: losses,
      mapping: ThemeImport.mapping_metadata(options[:mapping])
    )
    ThemeImport.publish_report(report, tool: "import_tmtheme", path: options[:report])
    puts "imported #{options[:input]} -> #{path} (#{envelope['selectors'].length} selectors)"
  end
end

ImportTmTheme.main(ARGV) if $PROGRAM_NAME == __FILE__
