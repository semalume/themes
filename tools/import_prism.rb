#!/usr/bin/env ruby
# frozen_string_literal: true

# Imports Prism CSS themes (code[class*="language-"] base rules plus
# .token.<name> rules) into Semalume theme DSL sources (.slt) through the
# shared Prism-token -> semantic-role mapping table
# (grammars/mapping/ecosystem/prism-tokens.tsv — single source of truth).
#
# Rules are resolved per (role, modifiers) by merging declarations in
# specificity order (more classes win, later rules override), then normalized
# into the canonical semalume.theme envelope and emitted with a compile
# round-trip checksum check. Dropped selectors, unmapped tokens and
# unsupported colour values are reported (stderr warnings plus an optional
# JSON manifest via --report PATH).

require "date"
require "json"
require "optparse"
require_relative "lib/theme_import"

module ImportPrism
  ROOT = File.expand_path("..", __dir__)
  DEFAULT_MAPPING = ThemeImport.default_mapping("prism-tokens.tsv")

  module_function

  def parse_single_color(token)
    text = token.to_s.strip
    return nil if text.empty?
    return ThemeImport.normalize_color(text) if text.start_with?("#")

    match = /\A(rgba?)\(\s*([^)]*)\)\z/i.match(text)
    if match
      parts = match[2].split(",").map(&:strip)
      return nil unless (3..4).include?(parts.length)
      return nil unless parts[0, 3].all? { |part| part.match?(/\A\d+\z/) }

      rgb = parts[0, 3].map { |part| [part.to_i.clamp(0, 255)].pack("C").unpack1("H2") }.join
      if parts.length == 4
        alpha = parts[3].match?(/\A[0-9.]+\z/) ? (parts[3].to_f.clamp(0.0, 1.0) * 255).round : nil
        return nil if alpha.nil?

        return "##{rgb}#{format('%02x', alpha)}"
      end
      return "##{rgb}"
    end
    nil
  rescue ArgumentError
    nil
  end

  def css_color(value)
    text = value.to_s.strip
    return nil if text.empty?
    return nil if text.match?(/\A(none|transparent|inherit|initial|unset|currentcolor)\z/i)

    single = parse_single_color(text)
    return single if single

    text.split(/\s+/).each do |token|
      color = parse_single_color(token)
      return color if color
    end
    nil
  end

  def color_loss_reason(value)
    text = value.to_s.strip
    return nil if text.empty?
    return nil if text.match?(/\A(none|transparent|inherit|initial|unset|currentcolor)\z/i)
    return nil unless css_color(text).nil?
    return "custom-property" if text.match?(/var\(/i)
    return "hsl" if text.match?(/\bhsla?\(/i)
    return "named-color" if text.match?(/\A[a-z]+\z/i)

    "unparsed"
  end

  def note_unsupported_colors(losses, declarations)
    %w[color background-color background].each do |property|
      next unless declarations.key?(property)

      value = declarations[property]
      reason = color_loss_reason(value)
      next if reason.nil?

      ThemeImport.record_loss(losses, "unsupported_colors", "#{property}: #{value}", reason: reason)
    end
  end

  def parse_css_rules(text)
    cleaned = text.gsub(%r{/\*.*?\*/}m, "")
    rules = []
    cleaned.scan(/([^{}]+)\{([^{}]*)\}/m) do |selector_text, body|
      selectors = selector_text.split(",").map(&:strip).reject(&:empty?)
      declarations = {}
      body.split(";").each do |declaration_text|
        property, value = declaration_text.split(":", 2)
        next unless property && value

        declarations[property.strip.downcase] = value.strip.sub(/\s*!important\z/i, "")
      end
      rules << { selectors: selectors, declarations: declarations }
    end
    rules
  end

  def base_selector?(selector)
    return false unless selector.include?("[class*=")

    selector.include?("code[class") || selector.include?("pre[class")
  end

  def token_key_for(selector)
    return nil if selector.match?(/\s/) # descendant/context selectors are language-scoped; skip
    return nil unless selector.include?(".token")

    classes = selector.scan(/\.([A-Za-z0-9_-]+)/).flatten.reject { |name| name == "token" }
    classes.reject! { |name| name.start_with?("language-") }
    return nil if classes.empty?

    classes
  end

  def match_token(classes, mapping)
    index = mapping[:index]
    joined = classes.join(".")
    return index[joined] if index.key?(joined)

    classes.each do |name|
      return index[name] if index.key?(name)
    end
    nil
  end

  def declaration_flags(declarations)
    weight = declarations["font-weight"].to_s.strip.downcase
    bold = weight == "bold" || weight == "bolder" || (weight.match?(/\A\d+\z/) && weight.to_i >= 600)
    style = declarations["font-style"].to_s.strip.downcase
    italic = style == "italic" || style == "oblique"
    decoration = declarations["text-decoration"].to_s.downcase
    underline = decoration.include?("underline")
    { bold: bold, italic: italic, underline: underline }
  end

  def build_theme(id:, name:, rules:, mapping:, vocabulary_version:, provenance:)
    losses = ThemeImport.new_loss_report
    base_background = nil
    base_foreground = nil
    records = []
    order = 0
    rules.each do |rule|
      declarations = rule[:declarations]
      colors_noted = false
      rule[:selectors].each do |selector|
        if base_selector?(selector)
          unless colors_noted
            note_unsupported_colors(losses, declarations)
            colors_noted = true
          end
          foreground = css_color(declarations["color"])
          background = css_color(declarations["background-color"] || declarations["background"])
          base_foreground = foreground if foreground
          base_background = background if background
          order += 1
          next
        end
        classes = token_key_for(selector)
        if classes.nil?
          reason =
            if selector.match?(/\s/) && selector.include?(".token")
              "descendant-selector"
            elsif selector.include?(".token")
              "unclassified-token-selector"
            else
              "non-token-selector"
            end
          ThemeImport.record_loss(losses, "skipped_selectors", selector, reason: reason)
          next
        end

        matched = match_token(classes, mapping)
        if matched.nil?
          ThemeImport.record_loss(losses, "unmapped_tokens", classes.join("."))
          next
        end
        unless colors_noted
          note_unsupported_colors(losses, declarations)
          colors_noted = true
        end

        records << {
          order: order,
          specificity: classes.length,
          role: matched[:role],
          modifiers: matched[:modifiers],
          declarations: declarations,
          token_name: classes.join("."),
        }
        order += 1
      end
    end

    background = base_background || "#ffffff"
    foreground = base_foreground || ThemeImport.contrast_foreground(background)
    base = { "foreground" => foreground, "background" => background }

    grouped = {}
    records.each do |record|
      key = [record[:role], record[:modifiers].sort.join(".")]
      (grouped[key] ||= []) << record
    end

    selectors = grouped.values.map do |group|
      ordered = group.sort_by { |record| [record[:specificity], record[:order]] }
      merged_declarations = {}
      ordered.each { |record| merged_declarations = merged_declarations.merge(record[:declarations]) }
      winning = ordered.last
      flags = declaration_flags(merged_declarations)
      style = ThemeImport.build_style(
        {
          foreground: css_color(merged_declarations["color"]),
          background: css_color(merged_declarations["background-color"] || merged_declarations["background"]),
          bold: flags[:bold],
          italic: flags[:italic],
          underline: flags[:underline],
        },
        base
      )
      {
        "role" => winning[:role],
        "modifiers" => winning[:modifiers],
        "style" => style,
        "source_token" => "token.#{winning[:token_name] || winning[:role]}",
      }
    end

    envelope = ThemeImport.build_envelope(
      id: id,
      name: name,
      vocabulary_version: vocabulary_version,
      base: base,
      selectors: selectors,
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
        puts "import_prism: import Prism CSS themes to .slt"
        exit 0
      end
    end.parse!(argv)

    raise "--input PATH is required" unless options[:input]

    vocabulary = JSON.parse(File.read(options[:vocabulary]))
    mapping = ThemeImport.load_mapping(options[:mapping])
    rules = parse_css_rules(File.read(options[:input]))
    raise "no CSS rules found in #{options[:input]}" if rules.empty?

    stem = File.basename(options[:input], ".*")
    stem = stem.sub(/\A(prism|theme)[-_.]?/i, "")
    id = options[:id] || "prism.#{ThemeImport.slug(stem)}"
    name = options[:name] || stem
    upstream = options[:upstream] || "prism"
    provenance = {
      "upstream" => upstream,
      "upstream_version" => options[:upstream_version] || "1",
      "source_file" => File.basename(options[:input]),
      "extraction" => "themes/tools/import_prism.rb",
      "extracted_at" => options[:extracted_at],
      "license" => options[:license],
      "attribution" => options[:attribution] || "#{upstream} theme #{name}; imported to a Semalume theme",
    }
    envelope, losses = build_theme(
      id: id,
      name: name,
      rules: rules,
      mapping: mapping,
      vocabulary_version: vocabulary["version"],
      provenance: provenance
    )
    path = ThemeImport.write_dsl(envelope, out_dir: options[:out_dir], vocabulary_path: options[:vocabulary])
    report = ThemeImport.build_report(
      id: id,
      source: File.basename(options[:input]),
      selectors: envelope["selectors"].length,
      losses: losses,
      mapping: ThemeImport.mapping_metadata(options[:mapping])
    )
    ThemeImport.publish_report(report, tool: "import_prism", path: options[:report])
    puts "imported #{options[:input]} -> #{path} (#{envelope['selectors'].length} selectors)"
  end
end

ImportPrism.main(ARGV) if $PROGRAM_NAME == __FILE__
