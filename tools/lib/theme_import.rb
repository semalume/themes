# frozen_string_literal: true

# Shared helpers for ecosystem theme importers (.tmTheme / VS Code JSON theme
# files, Prism CSS themes): colour/style normalisation, TSV mapping tables,
# canonical semalume.theme envelope assembly, and DSL emission through
# Semalume::ModelDSL.theme_to_dsl with a compile round-trip check.

require "digest"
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
    style = {
      "foreground" => record[:foreground] ? normalize_color(record[:foreground]) : base["foreground"],
      "background" => record[:background] ? normalize_color(record[:background]) : base["background"],
      "bold" => record[:bold] ? true : false,
      "italic" => record[:italic] ? true : false,
      "underline" => record[:underline] ? true : false,
    }
    style["strikethrough"] = true if record[:strikethrough]
    style
  end

  def build_palette(base_style, selectors)
    colors = [base_style["foreground"], base_style["background"]]
    selectors.each do |entry|
      style = entry["style"] || {}
      colors << style["foreground"] << style["background"]
    end
    normalized = colors.compact.map { |color| normalize_color(color) }
                       .select { |color| color.match?(/\A#[0-9a-f]{6}([0-9a-f]{2})?\z/) }
    normalized.uniq.sort.map { |color| { "name" => "color-#{color.delete_prefix('#')}", "value" => color } }
  end

  LOSS_EXAMPLE_LIMIT = 20

  def new_loss_report
    {}
  end

  def record_loss(report, bucket, value, reason: nil)
    entry = (report[bucket] ||= { "count" => 0, "examples" => [] })
    entry["count"] += 1
    if reason
      by_reason = (entry["by_reason"] ||= {})
      by_reason[reason] = by_reason.fetch(reason, 0) + 1
    end
    examples = entry["examples"]
    examples << value if examples.length < LOSS_EXAMPLE_LIMIT && !examples.include?(value)
  end

  def lossy?(report)
    report.any? do |_bucket, entry|
      entry.is_a?(Hash) ? entry["count"].to_i.positive? : Array(entry).any?
    end
  end

  def loss_summary(report)
    report.filter_map do |bucket, entry|
      next unless entry.is_a?(Hash) ? entry["count"].to_i.positive? : Array(entry).any?

      count = entry.is_a?(Hash) ? entry["count"] : Array(entry).length
      "#{bucket}=#{count}"
    end.join(", ")
  end

  def build_report(id:, source:, selectors:, losses:, mapping: nil)
    report = {
      "kind" => "semalume.theme-import-report",
      "schema_version" => "1.0.0",
      "theme_id" => id,
      "source_file" => source,
      "selectors" => selectors,
      "lossy" => lossy?(losses),
      "losses" => losses,
    }
    report["mapping"] = mapping if mapping
    report
  end

  # Versioned mapping metadata recorded in import reports: the manifest
  # (mapping/bridge.json) supplies the mapping version and expected content
  # checksum for shared grammars tables; overrides get a computed digest.
  def bridge_manifest_path
    File.join(File.expand_path("../..", __dir__), "mapping", "bridge.json")
  end

  def mapping_metadata(path)
    absolute = File.expand_path(path)
    digest = "sha256:#{Digest::SHA256.file(absolute).hexdigest}"
    manifest = File.file?(bridge_manifest_path) ? JSON.parse(File.read(bridge_manifest_path)) : {}
    tables = manifest["tables"].is_a?(Hash) ? manifest["tables"] : {}
    name, entry = tables.find do |_table_name, table|
      table["source"].is_a?(String) && File.expand_path(table["source"], grammars_root) == absolute
    end
    {
      "table" => name || "custom",
      "version" => entry ? manifest["mapping_version"] : "custom",
      "source" => entry ? entry["source"] : File.basename(absolute),
      "sha256" => digest,
      "manifest_sha256" => entry ? entry["sha256"] : nil,
      "manifest_match" => entry ? entry["sha256"] == digest : true,
    }
  end

  def publish_report(report, tool:, path: nil)
    if path && !path.empty?
      FileUtils.mkdir_p(File.dirname(File.expand_path(path)))
      File.write(path, JSON.pretty_generate(report) + "\n")
    end
    warn "#{tool}: import losses (#{loss_summary(report['losses'])}) for #{report['theme_id']}" if report["lossy"]
  end

  def build_envelope(id:, name:, vocabulary_version:, base:, selectors:, provenance:, fallback_style: nil)
    base_style = {
      "foreground" => normalize_color(base[:foreground] || base["foreground"] || "#000000"),
      "background" => normalize_color(base[:background] || base["background"] || "#ffffff"),
    }
    fallback =
      fallback_style ||
      base_style.merge("bold" => false, "italic" => false, "underline" => false)
    sorted_selectors = selectors.sort_by do |entry|
      [entry["role"], Array(entry["modifiers"]).join("."), entry["source_token"].to_s]
    end
    {
      "kind" => "semalume.theme",
      "schema_version" => "1.0.0",
      "id" => id,
      "name" => name,
      "version" => "1.0.0",
      "vocabulary_version" => vocabulary_version,
      "variant_of" => nil,
      "palette" => build_palette(base_style, sorted_selectors),
      "base" => base_style,
      "selectors" => sorted_selectors,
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

  # Root of the sibling grammars checkout (single source of truth for the
  # shared ecosystem mapping tables and the vocabulary).
  def grammars_root
    env = ENV["SEMALUME_GRAMMARS"]
    return env if env && !env.empty?

    File.expand_path("../../../grammars", __dir__)
  end

  def default_vocabulary_path
    env = ENV["SEMALUME_VOCABULARY"]
    return env if env && !env.empty?

    File.join(grammars_root, "vocabulary", "semalume-vocabulary.json")
  end

  def default_mapping(name)
    File.join(grammars_root, "mapping", "ecosystem", name)
  end
end
