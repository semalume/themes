# frozen_string_literal: true

# Shared helpers for ecosystem theme importers (.tmTheme / VS Code JSON theme
# files, Prism CSS themes): colour/style normalisation, TSV mapping tables,
# canonical semalume.theme envelope assembly, and DSL emission through
# Semalume::ModelDSL.theme_to_dsl with a compile round-trip check.

require "json"
require "fileutils"

$LOAD_PATH.unshift(File.expand_path("../../../semalume-ruby/lib", __dir__)) unless defined?(Semalume)
require "semalume"

module ThemeImport
  module_function

  def normalize_color(value, prefix: true)
    text = value.to_s.strip.downcase
    text = "##{text}" if prefix && !text.start_with?("#")
    case text
    when /\A#[0-9a-f]{3}\z/
      "##{text[1] * 2}#{text[2] * 2}#{text[3] * 2}"
    when /\A#[0-9a-f]{4}\z/
      "#" + text[1..4].chars.map { |channel| channel * 2 }.join
    when /\A#[0-9a-f]{6}\z/, /\A#[0-9a-f]{8}\z/
      text
    else
      raise ArgumentError, "unsupported color value: #{value.inspect}"
    end
  end

  def luminance(hex)
    rgb = hex.delete_prefix("#")[0, 6].scan(/../).map { |part| part.to_i(16) / 255.0 }
    channels = rgb.map { |channel| channel <= 0.03928 ? channel / 12.92 : ((channel + 0.055) / 1.055)**2.4 }
    0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
  end

  def contrast_foreground(background)
    luminance(background) < 0.5 ? "#ffffff" : "#000000"
  end

  # Loads a TSV mapping table with a header row (key, role, modifiers, notes).
  # Returns { entries: [...], index: { key => entry } }.
  def load_mapping(path)
    lines = File.readlines(path, chomp: true).reject { |line| line.empty? || line.start_with?("#") }
    header = lines.shift&.split("\t", -1)
    raise ArgumentError, "#{path}: missing header row" if header.nil? || header.length < 2

    entries = []
    index = {}
    lines.each do |line|
      columns = line.split("\t", -1)
      key = columns[0].to_s.strip
      role = columns[1].to_s.strip
      next if key.empty? || role.empty?

      modifiers = columns[2].to_s.strip.split(/[\s,]+/).reject(&:empty?)
      entry = { key: key, role: role, modifiers: modifiers }
      entries << entry
      index[key] = entry
    end
    { entries: entries, index: index }
  end

  def build_style(record, base)
    {
      "foreground" => record[:foreground] ? normalize_color(record[:foreground]) : base["foreground"],
      "background" => record[:background] ? normalize_color(record[:background]) : base["background"],
      "bold" => record[:bold] ? true : false,
      "italic" => record[:italic] ? true : false,
      "underline" => record[:underline] ? true : false,
    }
  end

  def build_envelope(id:, name:, vocabulary_version:, base:, selectors:, provenance:, fallback_style: nil)
    base_style = {
      "foreground" => normalize_color(base[:foreground] || base["foreground"] || "#000000"),
      "background" => normalize_color(base[:background] || base["background"] || "#ffffff"),
    }
    fallback =
      fallback_style ||
      base_style.merge("bold" => false, "italic" => false, "underline" => false)
    {
      "kind" => "semalume.theme",
      "schema_version" => "1.0.0",
      "id" => id,
      "name" => name,
      "version" => "1.0.0",
      "vocabulary_version" => vocabulary_version,
      "variant_of" => nil,
      "palette" => [],
      "base" => base_style,
      "selectors" => selectors.sort_by do |entry|
        [entry["role"], Array(entry["modifiers"]).join("."), entry["source_token"].to_s]
      end,
      "fallback" => { "role" => "text", "style" => fallback },
      "media" => {
        "html" => { "class_prefix" => "sl-" },
        "print" => { "inherit" => "html" },
        "ansi" => { "default_mode" => "truecolor", "modes" => %w[16 256 truecolor] },
      },
      "provenance" => provenance,
    }
  end

  def compile_check!(envelope, vocabulary_path)
    vocabulary = Semalume::Vocabulary.load(vocabulary_path)
    sealed = Semalume::CanonicalJSON.with_checksum(envelope)
    dsl = Semalume::ModelDSL.theme_to_dsl(sealed)
    compiled = Semalume::ModelDSL.compile_theme(dsl, vocabulary: vocabulary)
    unless compiled["checksum"] == sealed["checksum"]
      raise "DSL roundtrip checksum mismatch for theme #{envelope['id']}: #{compiled['checksum']} != #{sealed['checksum']}"
    end
    sealed
  end

  def write_dsl(envelope, out_dir:, vocabulary_path:)
    FileUtils.mkdir_p(out_dir)
    sealed = compile_check!(envelope, vocabulary_path)
    path = File.join(out_dir, "#{envelope['id']}.slt")
    File.write(path, Semalume::ModelDSL.theme_to_dsl(sealed))
    path
  end

  def slug(value)
    text = value.to_s.downcase.gsub(/[^a-z0-9._-]+/, "-").gsub(/\A-+|-+\z/, "")
    text.empty? ? "theme" : text
  end

  def default_vocabulary_path
    env = ENV["SEMALUME_VOCABULARY"]
    return env if env && !env.empty?

    File.expand_path("../../../grammars/vocabulary/semalume-vocabulary.json", __dir__)
  end
end
