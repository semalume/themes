#!/usr/bin/env ruby
# frozen_string_literal: true

# Extracts effective Rouge theme styles from the pinned Rouge gem and emits
# Semalume theme DSL sources (.slt) through the shared Rouge-token -> semantic
# role mapping table. Compiled .smlt.json packages are build outputs
# (semalume build --only themes). Repeatable: re-run against a new pinned
# Rouge version and review the diff.

require "digest"
require "json"
require "optparse"
require "rouge"
require_relative "lib/canonical_json"

$LOAD_PATH.unshift(File.expand_path("../../semalume-ruby/lib", __dir__))
require "semalume"

module ExtractRougeThemes
  ROOT = File.expand_path("..", __dir__)
  DEFAULT_MAPPING = File.join(ROOT, "mapping", "rouge-tokens.tsv")

  module_function

  def load_mapping(path)
    mapping = {}
    File.readlines(path, chomp: true).drop(1).each do |line|
      next if line.empty?

      qualname, role, _modifiers, _notes = line.split("\t", -1)
      mapping[qualname] = role
    end
    mapping
  end

  def load_vocabulary(path)
    JSON.parse(File.read(path))
  end

  def normalize_color(value)
    text = value.to_s.strip.downcase
    unless text.match?(/\A#[0-9a-f]{3}\z|\A#[0-9a-f]{6}\z|\A#[0-9a-f]{8}\z/)
      raise "unsupported color value: #{value.inspect}"
    end

    text = "##{text[1] * 2}#{text[2] * 2}#{text[3] * 2}" if text.length == 4
    text
  end

  def resolve_color(value, palette)
    resolved = value.is_a?(Symbol) ? palette[value] : value
    raise "missing palette entry #{value.inspect}" if resolved.nil?

    normalize_color(resolved)
  end

  def style_record(style, palette, base = {})
    # Complete effective style: Rouge's get_style returns the most specific
    # token style without merging ancestor properties, and unstyled
    # foreground/background fall back to the theme base (the page background
    # behind transparent token spans). Pin the exact effective values so
    # Semalume's property-merging resolver reproduces Rouge's rendering.
    out = {}
    out["foreground"] = style.key?(:fg) ? resolve_color(style[:fg], palette) : base["foreground"]
    if style.key?(:bg)
      out["background"] = resolve_color(style[:bg], palette)
    elsif base["background"]
      out["background"] = base["background"]
    else
      out["background"] = "transparent"
    end
    out["bold"] = style[:bold] ? true : false
    out["italic"] = style[:italic] ? true : false
    out["underline"] = style[:underline] ? true : false
    out.delete_if { |_key, value| value.nil? }
    out
  end

  def palette_records(palette, used_colors = [])
    entries = palette.map { |name, value| { "name" => name.to_s, "value" => normalize_color(value) } }
    return entries.sort_by { |entry| entry["name"] } if entries.empty?

    known = entries.map { |entry| entry["value"].downcase }
    used_colors.each do |color|
      next if known.include?(color.downcase)

      entries << { "name" => color.delete_prefix("#").downcase, "value" => color.downcase }
      known << color.downcase
    end
    entries.sort_by { |entry| entry["name"] }
  end

  def base_class_for(klass)
    current = klass
    current = current.superclass until current.nil? || current.to_s.start_with?("Rouge::Themes::")
    current
  end

  def source_file(klass, gem_dir)
    base = base_class_for(klass)
    location = base && Object.const_source_location(base.to_s)
    return nil unless location

    location[0].delete_prefix(gem_dir + File::SEPARATOR)
  rescue NameError
    nil
  end

  def gem_tree_sha256(root)
    files = Dir.glob(File.join(root, "**", "*"), File::FNM_DOTMATCH)
               .select { |path| File.file?(path) }
               .sort
    digest = Digest::SHA256.new
    files.each do |path|
      rel = path.delete_prefix(root + File::SEPARATOR)
      digest.update(rel)
      digest.update("\0")
      digest.update(File.binread(path))
      digest.update("\0")
    end
    digest.hexdigest
  end

  def variant_of(id, registry_keys)
    parts = id.split(".")
    return nil if parts.length == 1

    parts.length.downto(2) do |length|
      prefix = parts.first(length).join(".")
      return prefix if registry_keys.include?(prefix)
    end
    nil
  end

  def extract_theme(id, registry, mapping, vocabulary)
    theme = registry[id]
    palette = theme.palette
    base_effective = theme.get_style(Rouge::Token::Tokens::Text) || {}
    base = {}
    base["foreground"] = resolve_color(base_effective[:fg], palette) if base_effective[:fg]
    base["background"] = resolve_color(base_effective[:bg], palette) if base_effective[:bg]
    selectors = theme.styles.map do |token, _declared_style|
      qualname = token.qualname.to_s
      role = mapping[qualname]
      raise "unmapped Rouge token #{qualname} in theme #{id}" if role.nil?

      effective_style = theme.get_style(token) || {}
      {
        "role" => role,
        "modifiers" => [],
        "style" => style_record(effective_style, palette, base),
        "source_token" => qualname,
      }
    end.sort_by { |entry| entry["role"] }

    duplicate_roles = selectors.group_by { |entry| entry["role"] }
                               .select { |_role, entries| entries.size > 1 }
    unless duplicate_roles.empty?
      raise "duplicate role mapping in theme #{id}: #{duplicate_roles.keys.inspect}"
    end

    text_selector = selectors.find { |entry| entry["role"] == "text" }

    used_colors = [base["foreground"], base["background"]]
    selectors.each do |selector|
      style = selector["style"]
      used_colors << style["foreground"] << style["background"]
    end
    used_colors = used_colors.compact.select { |color| color.start_with?("#") }.map(&:downcase).uniq.sort

    spec = Gem::Specification.find_by_name("rouge")
    gem_dir = spec.full_gem_path
    base_class = base_class_for(theme)
    rouge_class = theme.to_s.start_with?("Rouge::Themes::") ? theme.to_s : base_class&.to_s

    {
      "kind" => "semalume.theme",
      "schema_version" => "1.0.0",
      "id" => id,
      "name" => id,
      "version" => "1.0.0",
      "vocabulary_version" => vocabulary["version"],
      "variant_of" => variant_of(id, registry.keys),
      "palette" => palette_records(palette, used_colors),
      "base" => base,
      "selectors" => selectors,
      "fallback" => {
        "role" => "text",
        "style" => text_selector ? text_selector["style"] : base,
      },
      "media" => {
        "html" => { "class_prefix" => "sl-" },
        "print" => { "inherit" => "html" },
        "ansi" => { "default_mode" => "truecolor", "modes" => %w[16 256 truecolor] },
      },
      "provenance" => {
        "upstream" => "rouge",
        "upstream_version" => Rouge.version.to_s,
        "upstream_checksum" => "sha256:#{gem_tree_sha256(gem_dir)}",
        "rouge_name" => id,
        "rouge_class" => rouge_class,
        "source_file" => source_file(theme, gem_dir),
        "extraction" => "themes/tools/extract_rouge_themes.rb",
        "extracted_at" => "2026-12-16",
        "license" => %w[MIT BSD-2-Clause],
        "attribution" => "Rouge theme by its upstream authors; adapted Pygments material under BSD-2-Clause",
        "pygments_notice" => true,
      },
    }
  end

  def main(argv)
    options = { mapping: DEFAULT_MAPPING, vocabulary: nil, out_dir: File.join(ROOT, "themes") }
    OptionParser.new do |parser|
      parser.on("--mapping PATH") { |value| options[:mapping] = value }
      parser.on("--vocabulary PATH") { |value| options[:vocabulary] = value }
      parser.on("--out-dir DIR") { |value| options[:out_dir] = value }
    end.parse!(argv)

    raise "--vocabulary PATH is required" if options[:vocabulary].nil?

    mapping = load_mapping(options[:mapping])
    vocabulary = load_vocabulary(options[:vocabulary])
    valid_roles = vocabulary["roles"].map { |role| role["name"] }
    unknown = mapping.values.uniq - valid_roles
    raise "mapping references unknown vocabulary roles: #{unknown.inspect}" unless unknown.empty?

    registry = Rouge::Theme.registry
    vocabulary_obj = Semalume::Vocabulary.load(options[:vocabulary])
    registry.keys.sort.each do |id|
      envelope = extract_theme(id, registry, mapping, vocabulary)
      sealed = Semalume::CanonicalJSON.with_checksum(envelope)
      dsl = Semalume::ModelDSL.theme_to_dsl(sealed)
      compiled = Semalume::ModelDSL.compile_theme(dsl, vocabulary: vocabulary_obj,
                                                        source_path: File.join(options[:out_dir], "#{id}.slt"))
      unless compiled["checksum"] == sealed["checksum"]
        raise "DSL roundtrip checksum mismatch for theme #{id}: #{compiled["checksum"]} != #{sealed["checksum"]}"
      end

      path = File.join(options[:out_dir], "#{id}.slt")
      File.write(path, dsl)
    end
    puts "wrote #{registry.keys.size} theme DSL sources to #{options[:out_dir]}"
  end
end

ExtractRougeThemes.main(ARGV) if $PROGRAM_NAME == __FILE__
